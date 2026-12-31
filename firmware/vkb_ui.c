#include "key_bind.h"
#include "settings_ui.h"
#include "softcpu_regs.h"
#include "vkb_draw.h"
#include "vkb_layout.h"
#include "vkb_ui.h"

// D-pad auto-repeat timing, in cycles (the softcore runs at clk_chipset / 6).
#ifndef CHIPSET_HZ
#define CHIPSET_HZ 42954545u
#endif
#define CLK_FREQ      (CHIPSET_HZ / 6u)
#define REPEAT_DELAY  (CLK_FREQ / 2)  // hold this long before the cursor repeats
#define REPEAT_RATE   (CLK_FREQ / 10) // then step at ~10 Hz
#define BTN_SETTLE    (CLK_FREQ / 100u) // a button word must hold ~10 ms before it counts
#define BTN_DPAD      (BTN_UP | BTN_DOWN | BTN_LEFT | BTN_RIGHT)

// The 636x81 keyboard sits flush against the bottom (or top) edge of the 640x200
// framebuffer; the position toggle just redraws it at the other origin.
#define VKB_X 2

// KFPS2KB accepts one Set-2 byte per ~0.88 ms (1136/s); a break is two bytes. Emitting
// a burst of breaks (clearing many latches at once) faster than that overflows
// pocket_keyboard's event queue and drops keys, leaving them stuck down. Pace each break
// by two byte-times; keep this in step with KFPS2KB's inter-byte PACE.
#define PS2_BREAK_CYCLES (2u * CLK_FREQ / 1136u)

static inline uint32_t rdcycle(void)
{
    uint32_t c;
    __asm__ volatile("rdcycle %0" : "=r"(c));
    return c;
}

// Which overlay is on screen; the two are mutually exclusive and drawn on demand.
enum { OSD_NONE = 0, OSD_VKB, OSD_SETTINGS };

static osd_fb_t osd;
static uint16_t ui_prev;          // previous button state, for edge detection
static uint8_t ui_mode;           // OSD_NONE / OSD_VKB / OSD_SETTINGS
static uint8_t osd_reset_prev;     // previous "Reset all to Default" request, for edge detection
static uint8_t ui_osd_top;        // VKB at the top of the screen instead of the bottom
static uint32_t ui_raster;        // presented raster size, {h[25:16], w[9:0]}
static int cur_key;               // selected key index
static int cur_vrow;              // selected visual row
static int held_key;              // key momentarily held by button A, -1 = none
static int bind_target = -1;      // BIND_* being rebound in pick mode, -1 = normal typing
static uint8_t dock_stb_prev;     // last docked-key change toggle seen, to catch a fresh press
static uint32_t latch_bits[3];    // one bit per key index: latched keys stay down
static uint32_t ui_repeat_timer;  // cycle deadline for the next auto-repeat
static uint16_t ui_repeat_btn;    // dpad direction(s) held for repeat
volatile uint32_t vkb_irq_fast[4]; // see vkb_ui.h; ok starts 0, so the first ticks run in full

// Push one make/break event to pocket_keyboard's event queue. The register
// strobe toggles per write, so each call is exactly one queued key event.
static void vkb_emit(int make, uint8_t scancode)
{
    *VKB_KEY = ((uint32_t) (make ? 1 : 0) << 8) | scancode;
}

// Compositor origin: where the framebuffer's top-left lands on the presented raster
// (assumed at least framebuffer-sized). Centred, except the keyboard's edge-hugging
// layout stays aligned to the raster's top or bottom edge.
static void osd_origin_write(void)
{
    uint32_t w = RASTER_W(ui_raster);
    uint32_t h = RASTER_H(ui_raster);
    uint32_t x = (w - OSD_FB_WIDTH) / 2;
    uint32_t y;
    if (ui_mode == OSD_VKB) {
        y = ui_osd_top ? 0 : (h - OSD_FB_HEIGHT);
    } else {
        y = (h - OSD_FB_HEIGHT) / 2;
    }
    *OSD_ORIGIN = (y << 16) | x;
}

// OSD control word: bit0 = an overlay is shown; the origin is refreshed first.
static void osd_ctrl_write(void)
{
    osd_origin_write();
    *VKB_CTRL = (ui_mode != OSD_NONE) ? 1u : 0u;
}

static int is_latched(int i)
{
    return (latch_bits[i >> 5] >> (i & 31)) & 1u;
}

static void set_latched(int i, int on)
{
    uint32_t m = 1u << (i & 31);
    if (on) {
        latch_bits[i >> 5] |= m;
    } else {
        latch_bits[i >> 5] &= ~m;
    }
}

// Border colour for a key, given whether it is the cursor and whether it is latched.
static uint8_t key_color(int i)
{
    if (i == cur_key) {
        return is_latched(i) ? OSD_LATCH_CUR : OSD_CURSOR;
    }
    return is_latched(i) ? OSD_LATCH : OSD_KEYEDGE;
}

// Full redraws (open, R1 flip) reset every border to its resting colour;
// restore the latch highlights so state survives the repaint.
static void repaint_latched(void)
{
    for (int i = 0; i < vkb_key_count; i++) {
        if (is_latched(i)) {
            vkb_key_border(&osd, i, key_color(i));
        }
    }
}

// Visual rows for navigation: each is a contiguous, left-to-right span of
// vkb_keys[] (function block + main block + keypad), matching the compiled
// table in vkb_layout.c.
static const struct {
    uint8_t start, count;
} vrows[] = {
    { 0, 22 },  // row 0: F1 F2 ESC 1..0 -^¥ BS STOP / * / + -
    { 22, 20 }, // row 1: F3 F4 TAB Q..P @ [ RETURN / 7 8 9 ENTER
    { 42, 19 }, // row 2: F5 F6 CTRL CAPS A..L ; : ] / 4 5 6
    { 61, 18 }, // row 3: F7 F8 SHIFT Z..M , . / _ SHIFT / 1 2 3
    { 79, 15 }, // row 4: F9 F10 KANA GRPH NFER SPACE XFER HELP ROLLx2 HMCR INS DEL / 0 .
};
#define NUM_VROWS ((int) (sizeof(vrows) / sizeof(vrows[0])))

// Vertical steps to the adjacent row and picks the key whose horizontal centre is
// nearest (so staggered rows never skip); horizontal steps by index within the
// current row. Both wrap.
static void cursor_move(int dx, int dy)
{
    vkb_key_border(&osd, cur_key, is_latched(cur_key) ? OSD_LATCH : OSD_KEYEDGE);

    if (dy) {
        int new_vrow = cur_vrow + dy;
        if (new_vrow < 0) {
            new_vrow = NUM_VROWS - 1;
        }
        if (new_vrow >= NUM_VROWS) {
            new_vrow = 0;
        }
        int cur_cx = vkb_keys[cur_key].x + vkb_keys[cur_key].w / 2;
        int best = vrows[new_vrow].start;
        int best_dist = 9999;
        for (int i = 0; i < vrows[new_vrow].count; i++) {
            int ki = vrows[new_vrow].start + i;
            int kx = vkb_keys[ki].x + vkb_keys[ki].w / 2;
            int dist = cur_cx - kx;
            if (dist < 0) {
                dist = -dist;
            }
            // On ties, prefer the rightward key when moving down.
            if (dist < best_dist || (dist == best_dist && dy > 0)) {
                best_dist = dist;
                best = ki;
            }
        }
        cur_key = best;
        cur_vrow = new_vrow;
    }

    if (dx) {
        int count = vrows[cur_vrow].count;
        int vcol = (cur_key - vrows[cur_vrow].start) + dx;
        if (vcol < 0) {
            vcol = count - 1;
        }
        if (vcol >= count) {
            vcol = 0;
        }
        cur_key = vrows[cur_vrow].start + vcol;
    }

    vkb_key_border(&osd, cur_key, key_color(cur_key));
}

// D-pad cursor stepping, shared by typing and pick modes: a fresh press moves once; holding past
// REPEAT_DELAY repeats at REPEAT_RATE; diagonals resolve to vertical. The press/release edges here
// are already settle-filtered by vkb_ui_tick, so a move needs no further debounce of its own.
static void cursor_navigate(uint16_t pressed, uint16_t buttons)
{
    uint16_t dpad_ev = pressed & BTN_DPAD;
    uint32_t now = rdcycle();
    ui_repeat_btn &= buttons; // drop any direction no longer held (stale-repeat guard)
    if (buttons & BTN_DPAD) {
        if (pressed & BTN_DPAD) {
            ui_repeat_btn = buttons & BTN_DPAD;
            ui_repeat_timer = now + REPEAT_DELAY;
        } else if ((int32_t) (now - ui_repeat_timer) >= 0) {
            dpad_ev |= ui_repeat_btn;
            ui_repeat_timer = now + REPEAT_RATE;
        }
    } else {
        ui_repeat_btn = 0;
    }
    if ((dpad_ev & (BTN_UP | BTN_DOWN)) && (dpad_ev & (BTN_LEFT | BTN_RIGHT))) {
        dpad_ev &= BTN_UP | BTN_DOWN;
    }
    if (dpad_ev & BTN_UP) {
        cursor_move(0, -1);
    }
    if (dpad_ev & BTN_DOWN) {
        cursor_move(0, 1);
    }
    if (dpad_ev & BTN_LEFT) {
        cursor_move(-1, 0);
    }
    if (dpad_ev & BTN_RIGHT) {
        cursor_move(1, 0);
    }
}

void vkb_ui_init(void)
{
    osd.x0 = VKB_X;
    osd.width = vkb_width_px();
    osd.height = vkb_height_px();
    cur_key = 0;
    cur_vrow = 0;
    held_key = -1;
    ui_osd_top = 0;
    ui_raster = *OSD_RASTER;
    osd.y0 = ui_osd_top ? 0 : (OSD_FB_HEIGHT - osd.height);
    latch_bits[0] = latch_bits[1] = latch_bits[2] = 0;
    ui_mode = OSD_NONE; // nothing is shown until an overlay is opened
}

// Busy-wait one break (two byte-times) so a batch of breaks cannot outpace KFPS2KB's
// byte rate and overflow pocket_keyboard's queue (see PS2_BREAK_CYCLES).
static void vkb_pace_break(void)
{
    uint32_t deadline = rdcycle() + PS2_BREAK_CYCLES;
    while ((int32_t) (rdcycle() - deadline) < 0) {
    }
}

// Break every latched key and repaint it to its resting colour (button Y, and part
// of closing). Breaks are paced so clearing a large batch cannot overflow the output.
// Every latched key's make went out when it was latched, so each break lands
// balanced -- the BIOS's keyboard handler XORs every byte into its key matrix,
// and an unbalanced break would press the key instead of releasing it.
static void vkb_clear_latches(void)
{
    for (int i = 0; i < vkb_key_count; i++) {
        if (is_latched(i)) {
            vkb_emit(0, vkb_keys[i].scancode);
            set_latched(i, 0);
            vkb_key_border(&osd, i, (i == cur_key) ? OSD_CURSOR : OSD_KEYEDGE);
            vkb_pace_break();
        }
    }
}

// Release everything held (latched + momentary) so no key stays down after closing.
// The momentary key breaks before the latched ones, mirroring typing order.
static void vkb_release_all(void)
{
    if (held_key >= 0) {
        vkb_emit(0, vkb_keys[held_key].scancode);
        held_key = -1;
    }
    vkb_clear_latches();
}

// Force the settings OSD open from any mode; used by the Select button and the interact opener.
static void osd_enter_settings(void)
{
    bind_target = -1;  // abandon any key-pick session
    vkb_release_all(); // drop any held keyboard keys before switching overlays
    ui_mode = OSD_SETTINGS;
    settings_open();
    osd_ctrl_write();
}

// Return from the key picker to the settings overlay, redrawn where it was left.
static void picker_close(void)
{
    bind_target = -1;
    ui_mode = OSD_SETTINGS;
    settings_reopen();
    osd_ctrl_write();
}

// A banner in the strip the keyboard leaves free, so pick mode reads differently from typing into
// the guest. The message draws in the 8x16 bank, so the 16px bar is exactly one text row.
static void picker_draw_prompt(void)
{
    static const char msg[] = "A: assign    B: cancel";
    int len = (int) sizeof(msg) - 1;
    int bw = (len + 2) * 8;
    int bx = (OSD_FB_WIDTH - bw) / 2;
    int y0 = ui_osd_top ? (osd.y0 + osd.height + 8) : (osd.y0 - 24);
    osd_fb_t bar = { 0, y0, OSD_FB_WIDTH, 16 };
    osd_fill_rect(&bar, bx, 0, bw, 16, OSD_BODY);
    osd_draw_string16(&bar, bx + 8, 0, msg, OSD_LABEL);
}

// Run a button's configured OSD function. Only ever called in normal mode (no overlay open), so
// nothing needs closing first; key-mapped and unmapped buttons carry fn = None and do nothing here.
static void button_function(uint8_t fn)
{
    switch (fn) {
    case BTNFN_SETTINGS:
        osd_enter_settings();
        break;
    case BTNFN_VIDEO:
        *OSD_ACTION = 0;             // re-arm the edge
        *OSD_ACTION = OSD_ACT_VIDEO; // rising edge -> toggle the displayed video card
        break;
    default: // BTNFN_NONE
        break;
    }
}

// The physical button -> binding slot table. File scope so the always-live
// binding check in vkb_ui_tick can see which buttons carry a binding, not
// just the normal-mode dispatch.
static const struct {
    uint16_t mask;
    uint8_t btn;
} bind_map[BIND_COUNT] = {
    { BTN_A, BIND_A },
    { BTN_B, BIND_B },
    { BTN_X, BIND_X },
    { BTN_Y, BIND_Y },
    { BTN_R1, BIND_R1 },
    { BTN_SELECT, BIND_SELECT },
    { BTN_START, BIND_START },
};

// Normal-mode button dispatch: a function binding runs here; a key binding was already typed by
// pocket_keyboard (its cfg carries the key, a function's carries 0). This is the normal-mode input
// owner, the counterpart to settings_input and vkb_input.
static void dispatch_bindings(uint16_t pressed)
{
    for (int i = 0; i < BIND_COUNT; i++) {
        if (pressed & bind_map[i].mask) {
            button_function(key_bind_function(bind_map[i].btn));
        }
    }
}

// Keyboard-mode input: navigation and the key buttons. Nonzero when the user closed
// the keyboard (button B), mirroring settings_input's contract.
static int vkb_input(uint16_t pressed, uint16_t buttons)
{
    if (bind_target >= 0) { // pick mode: A binds the highlighted VKB key; a docked keypress binds
                            // that physical key (reaches the E0 keys the VKB omits); B cancels
        uint32_t raw = *CONT1_KEY;
        if (CONT1_DOCK_STB(raw) != dock_stb_prev) { // a key was pressed on the docked keyboard
            dock_stb_prev = CONT1_DOCK_STB(raw);
            if (!CONT1_DOCK_CODE(raw)) {
                return 0; // a guest reset cleared the toggle and its code: no key
            }
            key_bind_set(bind_target, CONT1_DOCK_CODE(raw), CONT1_DOCK_EXT(raw));
            settings_mark_dirty();
            picker_close();
            return 0;
        }
        if (pressed & BTN_A) {
            key_bind_set(bind_target, vkb_keys[cur_key].scancode, 0);
            settings_mark_dirty(); // the rebind rides the settings save
        }
        if (pressed & (BTN_A | BTN_B)) {
            picker_close();
            return 0; // picker_close already switched back to the settings overlay
        }
        cursor_navigate(pressed, buttons);
        return 0;
    }
    if (pressed & BTN_B) { // close the keyboard
        vkb_release_all();
        return 1;
    }
    if (pressed & BTN_R1) { // swap the OSD between bottom and top, redrawing at the new spot
        ui_osd_top = !ui_osd_top;
        osd.y0 = ui_osd_top ? 0 : (OSD_FB_HEIGHT - osd.height);
        osd_origin_write();
        vkb_draw_keyboard(&osd, cur_key);
        repaint_latched();
    }
    cursor_navigate(pressed, buttons);
    if (pressed & BTN_X) { // toggle: X presses the key down, X again releases it
        uint8_t sc = vkb_keys[cur_key].scancode;
        // A BIOS-TOGGLE key cannot be held: the machine flips its state on
        // the MAKE and no break unflips it, so a latch would only paint a
        // border the machine disagrees with -- first unlatch leaves the
        // guest toggled and every later press inverted. X on one is a
        // single press instead: make, paced break, no latch, no border.
        if (sc == 0x0F /* PC98K_KANA */ || sc == 0x58) {
            vkb_emit(1, sc);
            vkb_pace_break();
            vkb_emit(0, sc);
        } else {
            int on = !is_latched(cur_key);
            set_latched(cur_key, on);
            vkb_emit(on, sc);
            vkb_key_border(&osd, cur_key, key_color(cur_key));
        }
    }
    if (pressed & BTN_Y) { // clear every latched key
        vkb_clear_latches();
    }
    // A momentarily presses a non-latched key; typematic then repeats it while held.
    if ((pressed & BTN_A) && !is_latched(cur_key)) {
        vkb_emit(1, vkb_keys[cur_key].scancode);
        held_key = cur_key;
    }
    return 0;
}

void vkb_ui_tick(void)
{
    settings_reset_tick(); // the reset's blank/hold walk, cheap while idle

    uint32_t raw = *CONT1_KEY;
    uint16_t buttons = raw & 0xFFFF;

    // The pad word arrives through core_top's ~3.5 ms settle, which only asks that a value
    // hold one plateau -- and a mechanical D-pad can hold a wrong state that long: a hard
    // press trips the opposite rocker contact for a few ms, and switch chatter turns the
    // word into a train of short plateaus. Each plateau landed as a fresh `pressed` edge,
    // which is the cursor sprinting several keys per burst, and an opposite-contact plateau
    // stepped it backward. Adopt a word only after it has read the same for BTN_SETTLE; a
    // shorter excursion never presses, and the frozen last-adopted word hides the wobble.
    static uint16_t btn_cand;       // button word being timed
    static uint32_t btn_cand_since; // rdcycle when it first appeared
    if (buttons != btn_cand) {
        btn_cand = buttons;
        btn_cand_since = rdcycle();
    }
    if ((int32_t) (rdcycle() - btn_cand_since) < (int32_t) BTN_SETTLE) {
        buttons = ui_prev; // still settling: report the last adopted word
    }

    // A raster-size change (the displayed card switched) re-bases any overlay on screen.
    uint32_t raster = *OSD_RASTER;
    if (raster != ui_raster) {
        ui_raster = raster;
        osd_origin_write();
    }

    // The Pocket menu's Reset PC resets the guest without the firmware's help and holds it
    // for ~14 ms: long enough for this tick to hand over the machine settings.
    static uint8_t pc_reset_prev;
    uint8_t pc_reset = CONT1_PC_RESET(raw) != 0;
    if (pc_reset && !pc_reset_prev) {
        settings_apply_at_reset();
    }
    pc_reset_prev = pc_reset;

    // The Pocket menu wrote bridge 0x54: "Reset all to Default", which
    // writes the default of every entry in the list. Edge-detected so a held level cannot
    // double-fire, and deaf for the first seconds: the Pocket may write entries at start-up,
    // and that must never cost the user the saved settings.
    static uint8_t osd_reset_armed;
    if (rdcycle() > 3u * (CHIPSET_HZ / 6u)) {
        osd_reset_armed = 1; // latched: rdcycle wraps after ten minutes
    }
    uint8_t osd_reset = CONT1_SETTINGS_RESET(raw) != 0;
    if (osd_reset && !osd_reset_prev && osd_reset_armed) {
        settings_reset_defaults(ui_mode == OSD_SETTINGS);
    }
    osd_reset_prev = osd_reset;

    uint16_t pressed = buttons & ~ui_prev;
    uint16_t released = ~buttons & ui_prev;
    ui_prev = buttons;

    // L1 is the one always-live control: it opens and closes overlays from any
    // mode, so no binding or picker can strand the panel behind an overlay
    // that will not close. From the VKB -- including a key picker in flight --
    // and from the settings overlay it closes EVERYTHING back to none, where
    // the POST panel draws again; from none it opens the keyboard. The old
    // "L1 stands down during a key pick" rule is what an accidental pick
    // entry looked like to the user: the OSD never came back.
    if (pressed & BTN_L1) {
        if (ui_mode == OSD_NONE) {
            ui_mode = OSD_VKB;
            vkb_draw_keyboard(&osd, cur_key);
            repaint_latched();
        } else {
            bind_target = -1;   // cancel any pick in flight
            vkb_release_all();  // nothing stays down after closing
            ui_mode = OSD_NONE;
        }
        osd_ctrl_write();
    }

    // A SETTINGS binding is always-live like L1: from the menu it closes, from
    // the keyboard it swaps overlays (osd_enter_settings drops held keys and
    // any pick first). Without this the press was dead in both overlays --
    // settings_input only understands A/B/arrows -- which is what "the OSD
    // won't go away" and "can't reach settings with the keyboard up" looked
    // like when the opener was the button tried again.
    uint16_t settings_mask = 0;
    for (int i = 0; i < BIND_COUNT; i++) {
        if (key_bind_function(bind_map[i].btn) == BTNFN_SETTINGS)
            settings_mask |= bind_map[i].mask;
    }
    // B never carries the close shortcut: in every overlay it is the dedicated
    // back/cancel press, and a user binding of Open Settings on it must not turn
    // "back one menu" into "drop the whole overlay".
    // A is the same: it is what enters a row, and types and picks keys.
    settings_mask &= (uint16_t) ~(BTN_A | BTN_B);
    if (pressed & settings_mask) {
        // Consume the bit only where this check acts: from the menu it closes,
        // from the keyboard it swaps. In normal mode the press belongs to
        // dispatch_bindings -- eating it here left a SETTINGS-bound button
        // unable to OPEN the menu at all.
        if (ui_mode == OSD_SETTINGS) {
            ui_mode = OSD_NONE;
            osd_ctrl_write();
            pressed &= ~settings_mask;
        } else if (ui_mode == OSD_VKB) {
            osd_enter_settings();
            pressed &= ~settings_mask;
        }
    }

    // Every other button belongs to the active mode: an overlay consumes it for its own
    // navigation, and normal mode dispatches the bindings (a key was already typed by the RTL, a
    // function runs here). No button acts across modes.
    if (ui_mode == OSD_SETTINGS) {
        if (settings_input(pressed)) { // nonzero = user dismissed the overlay
            ui_mode = OSD_NONE;
            osd_ctrl_write();
        }
    } else if (ui_mode == OSD_VKB) {
        // A held momentary key suspends navigation until released (a key cannot be both momentary
        // and latched at once), so its break is matched here rather than in vkb_input.
        if (held_key >= 0) {
            if (released & BTN_A) {
                vkb_emit(0, vkb_keys[held_key].scancode);
                held_key = -1;
            }
        } else if (vkb_input(pressed, buttons)) { // nonzero = user closed the keyboard
            ui_mode = OSD_NONE;
            osd_ctrl_write();
        }
    } else {
        // Settings must stay reachable: with no button left on Open Settings
        // (every row rolled off it, or an older save like that) Select gets it
        // back once the overlays are closed.
        int openers = 0;
        for (int i = 0; i < BIND_COUNT; i++) {
            openers |= key_bind_function(i) == BTNFN_SETTINGS;
        }
        if (!openers) {
            key_bind_set(BIND_SELECT, 0xF0u + BTNFN_SETTINGS, 0);
            settings_mark_dirty();
        }
        dispatch_bindings(pressed);
    }

    // Re-assert the open overlay's enable and origin every tick so it stays
    // drawn and at its own origin until the next transition.
    if (ui_mode != OSD_NONE) {
        osd_origin_write();
        *VKB_CTRL = 1u;
    }

    // With no overlay up, the button word adopted and no reset walk, the next
    // tick can only act if CONT1_KEY or the raster changes: every press,
    // release, interact opener and docked key is in the first, and the
    // settle timer only runs while the raw buttons differ from the adopted
    // ones. So irq_vec compares those two words and skips the whole tick --
    // the context save and this function were ~313 us of every 1 ms with the
    // OSD closed. Any difference runs the tick in full, as before.
    vkb_irq_fast[1] = raw;
    vkb_irq_fast[2] = raster;
    vkb_irq_fast[0] = (ui_mode == OSD_NONE && (raw & 0xFFFFu) == ui_prev
                       && !settings_reset_active());
}

void vkb_ui_open_picker(int btn)
{
    bind_target = btn;
    dock_stb_prev = CONT1_DOCK_STB(*CONT1_KEY); // only a fresh docked press after this counts
    ui_mode = OSD_VKB;
    vkb_draw_keyboard(&osd, cur_key);
    repaint_latched();
    picker_draw_prompt();
    osd_ctrl_write();
}
