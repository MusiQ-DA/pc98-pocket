#include "settings_ui.h"

#include <stddef.h>

#include "dpad.h"
#include "key_bind.h"
#include "softcpu_regs.h"
#include "vkb_draw.h"
#include "vkb_layout.h"
#include "vkb_ui.h"

// The settings overlay: a CP437-framed panel of submenus, drawn on demand into the shared OSD
// framebuffer and navigated with the D-pad. Each edit updates the value in RAM and pushes it to the
// softcore settings register that drives the machine.

// Panel geometry in character cells, centred in the framebuffer: 8px columns,
// 16px rows (the GPU CHAR op's tall bank -- font.rom's 8x16 ANK, the machine's
// own text face, twice the VKB legend's height). The title row doubles as the
// control-hint row, right-aligned, which leaves nine item rows -- exactly the
// longest menu.
#define PANEL_COLS 44
#define PANEL_ROWS 12
#define PANEL_W    (PANEL_COLS * 8)
#define PANEL_H    (PANEL_ROWS * 16)
#define PANEL_X    ((OSD_FB_WIDTH - PANEL_W) / 2)
#define PANEL_Y    ((OSD_FB_HEIGHT - PANEL_H) / 2)

// Content cells within the frame.
#define ROW_TITLE  1
#define ROW_FIRST  2 // first menu-item row
#define COL_TITLE  2
#define COL_CURSOR 2
#define COL_LABEL  4
#define COL_VALUE  24

// CP437 box-drawing frame and the right-pointing cursor / submenu marker.
#define G_TL     0xDA
#define G_TR     0xBF
#define G_BL     0xC0
#define G_BR     0xD9
#define G_HORIZ  0xC4
#define G_VERT   0xB3
#define G_MARKER 0x10

static const osd_fb_t panel = { PANEL_X, PANEL_Y, PANEL_W, PANEL_H };

// The save blob stores setting values by enum index, so the enum order (and
// with it every later setting's slot) is frozen: retired settings keep a
// reserved slot rather than shifting the indices that follow.

// Every option-valued setting, addressed by id. `value` is the current selection (an index into
// `opts`); it starts at the first option here, and the option order/default is reconciled with the
// machine when each setting is wired.
enum {
    // System
    SET_CPU_SPEED,
    SET_BIOS_WR,
    // Audio & Video
    SET_BOOST,
    SET_SPK_VOL,
    SET_STEREO,
    SET_DISPLAY,
    // Hardware -- positionally, the way SET_MODE200's slot is Audio & Video
    // below: this index was SET_EMS's reserved slot, and the blob stores
    // values by index, so reusing it keeps the packed layout (and the
    // per-disk table) unchanged. The resting value differs, though: this
    // slot's is 1, not 0 -- the reserved entry's compiled default -- so the
    // option table puts the default (Off) at index 1 and the FPGA inverts
    // the bit. Every blob written while it sat reserved carries that Off;
    // a v6/v7 blob written while the EMS row was still live can hold a 0,
    // which reads as On -- rare, self-correcting, and the price of the slot.
    SET_FDD_TURBO,
    // Audio & Video again, positionally: this index was SET_EMS_FRAME's
    // reserved slot -- the blob stores values by index, so reusing it keeps
    // the packed layout (and the per-disk table) unchanged, and every blob
    // written while it was reserved carries a 0 here anyway, which is this
    // setting's default. The menu row itself is in items_av.
    SET_MODE200,
    // Controls
    SET_DPAD,
    SET_GAMEPAD,
    // OSD
    SET_DISK_LED,
    // Ext Memory: the 80286's memory above 1 MB (z86_cache, up to 8 MB at
    // SDRAM 0x800000).
    SET_EXTMEM,
    // Mouse Speed, in the slot the Drive Sound row left (version 8). Blobs
    // written while it was reserved hold a 0, which is Normal.
    SET_MOUSE_SPEED,
    // Machine -- appended above SET_COUNT, so a version-8 blob has no bytes
    // for these indices and they keep their compiled defaults on load. The
    // menu rows live in items_machine; the index order is the SET_IDX_*
    // decode softcpu_subsystem composes the machine-config bytes from.
    SET_TXT_LINES,
    SET_TXT_COLS,
    SET_BOOT_BSC,
    SET_BOOT_DEV,
    SET_RAM_SZ,
    SET_DEL_BS,
    SET_EXTROM,
    // System -- appended above SET_COUNT (version 10), so older blobs keep
    // the compiled default (On, index 0; the FPGA inverts the bit). The menu
    // row is in items_system.
    SET_CPU_CACHE,
    SET_COUNT // new settings append above: the save blob stores values by index
};

// The four speeds, as the 286 PC-98s they stand for (CPUBENCH 0.980 ratio
// from its CPURACE.TXT): VX2 286 8 MHz (4.57), VX21/UX21
// 286 10 MHz (5.69), RX21/EX/DX 286 12 MHz (7.07), and the unthrottled
// maximum. core_top's throttle sets the first three.
static const char *const opt_cpu[] = { "286 8MHz", "286 10MHz", "286 12MHz", "Turbo (max)" };
static const char *const opt_bios_wr[] = { "None", "EC00", "Main", "All" };
static const char *const opt_boost[] = { "None", "2x", "4x" };
static const char *const opt_level4[] = { "1", "2", "3", "4" };
static const char *const opt_stereo[] = { "None", "25%", "50%", "100%" };
static const char *const opt_dis_en[] = { "Disabled", "Enabled" };
// Extended memory above 1 MB (HIMEM/XMS, HMA). z86_cache and core_top decode
// the index; 1 stays 8 MB because saved settings hold it.
static const char *const opt_extmem[] = { "None", "8 MB", "4 MB", "2 MB" };
// pc98_lcd_screen decodes the index; 0 leaves the picture in colour.
static const char *const opt_display[] = { "Full Color", "Color LCD", "Mono LCD" };
// 200-Line Mode is retired (the program's own port 68h setting decides
// whether a 200-line picture is thinned): the option list stays
// so the blob slot keeps decoding, but no row shows it.
static const char *const opt_mode200[] = { "Double", "Skip" };
// FDD pacing: floppy.v's turbo relaxes the SRT step-train delay and the fixed
// per-sector wait eightfold when the bit is set. The order is On-then-Off on
// purpose -- blob slot 6's resting value is 1 (see the enum), which has to
// mean Off -- and the softcore register inverts the index into the bit.
static const char *const opt_fdd_turbo[] = { "On", "Off" };
// pc98_mouse_src decodes the index. Normal first, because 0 is what older
// saves hold; the row wraps, so Left of Normal is Slow.
static const char *const opt_mouse_speed[] = { "Normal", "Fast", "Faster", "Slow" };

// The machine-config rows drive the dipsw2 / A3FE* compose bytes in
// softcpu_subsystem, where the option index IS the decoded value: Boot
// Device's packed list matches the boot_nib case exactly, and opt_ram_sz
// puts 640 KB at index 0 because an unwritten register reads 0 and the RTL
// maps any index outside 1-4 to the full 640 as well. Boot Order reads
// disks-first at index 0 -- the RTL inverts it into dipsw2 bit 0.
static const char *const opt_txt_lines[] = { "25 Lines", "20 Lines" };
static const char *const opt_txt_cols[] = { "80 Cols", "40 Cols" };
static const char *const opt_boot_bsc[] = { "Disks First", "ROM BASIC" };
static const char *const opt_boot_dev[] = { "Standard", "640KB FDD", "1MB FDD", "ROM BASIC",
    "HDD #1", "HDD #2", "SCSI HDD" };
static const char *const opt_ram_sz[] = { "640 KB", "128 KB", "256 KB", "384 KB", "512 KB" };
static const char *const opt_off_on[] = { "Off", "On" };
static const char *const opt_extrom[] = { "Absent", "Present" };
// On first: an unwritten osd_settings byte is 0, and firmware older than this
// row never writes index 20 -- 0 has to mean the cache stays on.
static const char *const opt_cache[] = { "On", "Off" };

static const char *const opt_dpad[] = { "Numpad", "Numpad w/ Diag.", "Arrows", "WASD", "HJKL",
    "HJKL w/ YUBN" };
static const char *const opt_gamepad[] = { "Keyboard", "Joystick", "Mouse" };

typedef struct {
    const char *const *opts;
    uint8_t count;
    uint8_t value;
} setting_t;

#define SETTING(a)      { (a), (uint8_t) (sizeof(a) / sizeof((a)[0])), 0 }
#define SETTING_D(a, d) { (a), (uint8_t) (sizeof(a) / sizeof((a)[0])), (d) }

// Older blobs still load -- settings_load remaps their indices
// through the version tables below -- and the next save writes the
// current version.
static setting_t settings[SET_COUNT] = {
    // The default is 10 MHz, the PC-9801UX's own clock: Turbo is faster than
    // software timed by CPU loops expects. Settings saved under the old
    // 5/10/20 MHz labels keep their index.
    SETTING_D(opt_cpu, 1),    // SET_CPU_SPEED
    SETTING(opt_bios_wr),     // SET_BIOS_WR
    SETTING(opt_boost),       // SET_BOOST
    SETTING(opt_level4),      // SET_SPK_VOL
    SETTING(opt_stereo),      // SET_STEREO
    SETTING(opt_display),     // SET_DISPLAY
    SETTING_D(opt_fdd_turbo, 1), // SET_FDD_TURBO -- the reused slot; index 1 (Off) is its resting value
    SETTING(opt_mode200),     // SET_MODE200 -- retired slot; port 68h decides
    SETTING_D(opt_dpad, DPAD_ARROWS), // SET_DPAD
    SETTING(opt_gamepad),     // SET_GAMEPAD (default Keyboard)
    SETTING(opt_dis_en),      // SET_DISK_LED (default off)
    SETTING(opt_extmem),      // SET_EXTMEM (default None, as the machine shipped)
    SETTING(opt_mouse_speed), // SET_MOUSE_SPEED
    // The v9-appended indices. Everything defaults to option 0 except Ext
    // ROM: the SCSI option ROM at D2000 is always fitted, so the window
    // ships Present.
    SETTING(opt_txt_lines),      // SET_TXT_LINES
    SETTING(opt_txt_cols),       // SET_TXT_COLS
    SETTING(opt_boot_bsc),       // SET_BOOT_BSC
    SETTING(opt_boot_dev),       // SET_BOOT_DEV
    SETTING(opt_ram_sz),         // SET_RAM_SZ -- index 0, like an unwritten slot, means 640 KB
    SETTING(opt_off_on),         // SET_DEL_BS
    SETTING_D(opt_extrom, 1),    // SET_EXTROM
    SETTING(opt_cache),          // SET_CPU_CACHE -- z86's 16 KB cache, Turbo
                                 // only: the paced modes run bus-faithful and
                                 // never cache; index 0 is On
};

// Compiled defaults, snapshotted at boot before the save is adopted, for "Reset all to Default".
static uint8_t settings_default[SET_COUNT];

// Orchestrated reset state machine, advanced one tick at a time by
// settings_reset_tick (called from vkb_ui_tick, the timer IRQ). ACT_RESET_PC
// runs inside that IRQ, so the multi-second blank cannot spin there: it would
// park the softcore -- and with it fdd/gdc service -- for the whole re-POST.
static uint8_t  reset_phase;
static uint32_t reset_ticks;

// A menu row is a submenu link, an editable option, a controller-button binding, an action, or a
// blank grouping spacer; `arg` selects the target menu, the setting id, the BIND_* button, or the
// action respectively (unused for a spacer).
enum { IT_SUBMENU, IT_OPTION, IT_KEYBIND, IT_ACTION, IT_SPACER, IT_FDD, IT_HDD };

typedef struct {
    const char *label;
    uint8_t type;
    uint8_t arg;
} item_t;

enum { MENU_MAIN, MENU_SYSTEM, MENU_AV, MENU_HW, MENU_MACHINE, MENU_CONTROLS, MENU_COUNT };
enum { ACT_RESET_PC };

static const item_t items_main[] = {
    { "System", IT_SUBMENU, MENU_SYSTEM },
    { "Audio & Video", IT_SUBMENU, MENU_AV },
    { "Hardware", IT_SUBMENU, MENU_HW },
    { "Machine", IT_SUBMENU, MENU_MACHINE },
    { "Controls", IT_SUBMENU, MENU_CONTROLS },
    { "", IT_SPACER, 0 },
    { "Reset PC", IT_ACTION, ACT_RESET_PC },
};

// Boot Splash left with the splash itself (the restructure deleted the
// picture module): the setting still exists in the save blob for index
// stability, but there is nothing left to switch.
static const item_t items_system[] = {
    { "CPU Speed", IT_OPTION, SET_CPU_SPEED },
    { "CPU Cache", IT_OPTION, SET_CPU_CACHE },
};

static const item_t items_av[] = {
    { "Audio Boost", IT_OPTION, SET_BOOST },
    // "Beep": the PC-9801's internal piezo buzzer only -- the OPNA board
    // mixes in at fixed gain, so this row has no effect on FM/SSG/rhythm.
    { "Beep Volume", IT_OPTION, SET_SPK_VOL },
    { "Stereo Mix", IT_OPTION, SET_STEREO },
    // "200-Line Mode" went with the presentation choice: the program's own
    // port 68h setting decides whether a doubled mode is thinned, so there is
    // nothing left to pick. The setting keeps its blob slot.
    { "Screen Color", IT_OPTION, SET_DISPLAY },
};

// The four joystick rows are gone with the game port: Peripherals answers
// 0x200-0x207 with a stub (joy_data = FF, "no PCjr port on a PC-98"), so the
// options configured a port that does not exist. The settings stay in the
// save blob, same reason as Boot Splash above.
//
// The two Floppy rows are NOT stored settings: the drives' media lives in
// fdd_service, the Pocket menu's data slots are the only way an image gets
// in, and these rows show the live state and eject/re-insert it (A button).
// Hard Disk is the same kind of live row for the SCSI image (scsi_service):
// A ejects it, and it stays out until a new pick in the Pocket menu re-binds
// slot 5 -- there is no remembered image to put back.
// SET_EMS's slot was reclaimed for SET_FDD_TURBO and SET_EMS_FRAME's for
// SET_MODE200 -- the enum comments say why the blob layout is unchanged.
static const item_t items_hw[] = {
    { "Floppy A", IT_FDD, 0 },
    { "Floppy B", IT_FDD, 1 },
    { "Hard Disk", IT_HDD, 0 },
    { "FDD Turbo", IT_OPTION, SET_FDD_TURBO },
    { "", IT_SPACER, 0 },
    { "Ext Memory", IT_OPTION, SET_EXTMEM },
    { "", IT_SPACER, 0 },
    { "Mouse Speed", IT_OPTION, SET_MOUSE_SPEED }, // here: Controls is a full panel
    { "Disk LED", IT_OPTION, SET_DISK_LED },
};

// The machine-config bytes: DIP SW2's text geometry and boot switches,
// then the A3FE* system-control fields. RAM Size sits unseparated with the
// DEL/Ext-ROM pair it shares those bytes with -- the panel's nine item
// rows leave no room for a third spacer.
static const item_t items_machine[] = {
    { "Text Rows", IT_OPTION, SET_TXT_LINES },
    { "Text Cols", IT_OPTION, SET_TXT_COLS },
    { "", IT_SPACER, 0 },
    { "Boot Order", IT_OPTION, SET_BOOT_BSC },
    { "Boot Device", IT_OPTION, SET_BOOT_DEV },
    { "", IT_SPACER, 0 },
    { "RAM Size", IT_OPTION, SET_RAM_SZ },
    { "DEL as BS", IT_OPTION, SET_DEL_BS },
    { "Ext ROM D0000", IT_OPTION, SET_EXTROM },
};

// Gamepad Mode picks what controller 1 drives: the D-pad preset and button binds below take effect
// only in its Keyboard mode. L1 is absent because it stays the fixed VKB toggle. Each button row
// cycles its binding through Unmapped, the OSD functions, the named key set in keybind_cycle, and a
// "pick any key" slot (the virtual keyboard); see the IT_KEYBIND handling in settings_input.
static const item_t items_controls[] = {
    { "Gamepad Mode", IT_OPTION, SET_GAMEPAD },
    { "D-pad", IT_OPTION, SET_DPAD },
    { "Button A", IT_KEYBIND, BIND_A },
    { "Button B", IT_KEYBIND, BIND_B },
    { "Button X", IT_KEYBIND, BIND_X },
    { "Button Y", IT_KEYBIND, BIND_Y },
    { "Button R1", IT_KEYBIND, BIND_R1 },
    { "Button Select", IT_KEYBIND, BIND_SELECT },
    { "Button Start", IT_KEYBIND, BIND_START },
};

typedef struct {
    const char *title;
    const item_t *items;
    uint8_t count;
} menu_t;

#define MENU(title, arr) { (title), (arr), (uint8_t) (sizeof(arr) / sizeof((arr)[0])) }

static const menu_t menus[MENU_COUNT] = {
    MENU("Settings", items_main),
    MENU("System", items_system),
    MENU("Audio & Video", items_av),
    MENU("Hardware", items_hw),
    MENU("Machine", items_machine),
    MENU("Controls", items_controls),
};

static uint8_t cur_menu;       // MENU_* currently shown
static uint8_t cur_row;        // cursor index within that menu
static uint8_t return_row;     // main-menu row to restore when a submenu is left
static volatile uint8_t dirty; // a value changed since the last persist

// Per-disk save context (the per-disk table is described with the blob layout
// below): the mounted drive-A image's content hash, its entry index, whether
// the table magic validated, and the round-robin eviction cursor.
static uint8_t  have_table;
static uint32_t disk_hash;
// The image settings_disk_mounted last reported, while its profile still waits
// for the buttons to be up (see settings_service).
static uint32_t disk_next;
static uint8_t  disk_pending;
static int      disk_slot = -1;
static uint8_t  evict_i;

static void draw_frame(void)
{
    osd_draw_char16(&panel, 0, 0, G_TL, OSD_KEYEDGE);
    osd_draw_char16(&panel, (PANEL_COLS - 1) * 8, 0, G_TR, OSD_KEYEDGE);
    osd_draw_char16(&panel, 0, (PANEL_ROWS - 1) * 16, G_BL, OSD_KEYEDGE);
    osd_draw_char16(&panel, (PANEL_COLS - 1) * 8, (PANEL_ROWS - 1) * 16, G_BR, OSD_KEYEDGE);
    for (int c = 1; c < PANEL_COLS - 1; c++) {
        osd_draw_char16(&panel, c * 8, 0, G_HORIZ, OSD_KEYEDGE);
        osd_draw_char16(&panel, c * 8, (PANEL_ROWS - 1) * 16, G_HORIZ, OSD_KEYEDGE);
    }
    for (int r = 1; r < PANEL_ROWS - 1; r++) {
        osd_draw_char16(&panel, 0, r * 16, G_VERT, OSD_KEYEDGE);
        osd_draw_char16(&panel, (PANEL_COLS - 1) * 8, r * 16, G_VERT, OSD_KEYEDGE);
    }
}

// Names for keys a docked keyboard can bind that neither the 83-key virtual keyboard nor the
// binding roller's keybind_cycle names: the E0 nav block past the arrows and the 101-key extras
// (F11/F12, Print Screen, Pause). Set-2 codes and ext flag per hid_to_ps2; anything rarer falls
// back to its raw code.
static const struct {
    uint8_t ext;
    uint8_t code;
    const char *name;
} extra_names[] = { { 1, 0x6C, "Home" }, { 1, 0x69, "End" }, { 1, 0x7D, "PgUp" },
    { 1, 0x7A, "PgDn" }, { 1, 0x70, "Insert" }, { 1, 0x71, "Delete" }, { 1, 0x4A, "KP /" },
    { 1, 0x5A, "KP Enter" }, { 0, 0x78, "F11" }, { 0, 0x07, "F12" }, { 0, 0xE2, "PrtSc" },
    { 0, 0xE1, "Pause" } };

// An unnamed key's raw Set-2 scancode in hex ("E0 " prefixing an extended one), so it stays
// identifiable rather than blank.
static const char *hex_scancode(int ext, uint8_t code)
{
    static const char digits[] = "0123456789ABCDEF";
    static char buf[6];
    char *p = buf;
    if (ext) {
        *p++ = 'E';
        *p++ = '0';
        *p++ = ' ';
    }
    *p++ = digits[code >> 4];
    *p++ = digits[code & 0xF];
    *p = '\0';
    return buf;
}

// One row of the binding roller: the {ext, code} pair key_bind stores plus the name the row shows.
// Real Set-2 make codes top out at 0xE2 (key_bind.c), so a code byte at 0xF0+ is free for sentinels
// -- the BTNFN_* functions (BTNFN_* + 0xF0) and BIND_KEY_SLOT -- that no {ext, code} pair can spell.
// A NULL name falls through to bind_name's own label (Unmapped, the function names, [Set key]).
typedef struct {
    uint8_t ext;
    uint8_t code;
    const char *name;
} keybind_opt_t;

#define BIND_KEY_SLOT 0xFFu // the roller's "pick a key" marker -- never a stored code

// Left/Right on a binding row rolls this list: Unmapped, the OSD function, then the keys a PC-98
// game is likeliest to want on a button -- action keys, modifiers, answers and weapon numbers, the
// cursor keys, the PC-98's own keys and the function row -- and last a slot that opens the virtual keyboard as a picker instead of storing a code.
//
// The names are the PC-98 keys the codes ARRIVE AS (pc98_kbd_ps2's tables), not host-key names:
// this board has no Alt and no right Ctrl -- a docked keyboard's left Alt is NFER, its right Alt
// XFER, its right Ctrl GRPH -- so the roller offers the key the guest sees, and a docked-keyboard
// pick of the same encoding displays the same name.
static const keybind_opt_t keybind_cycle[] = {
    { 0, 0x00, NULL },                 // Unmapped
    { 0, 0xF0u + BTNFN_SETTINGS, NULL }, // Open Settings
    { 0, 0x5A, "Return" },
    { 0, 0x29, "Space" },
    { 0, 0x76, "Esc" },
    { 0, 0x1A, "Z" },
    { 0, 0x22, "X" },
    { 0, 0x21, "C" },
    { 0, 0x2A, "V" },
    { 0, 0x1C, "A" },
    { 0, 0x1B, "S" },
    { 0, 0x23, "D" },
    { 0, 0x12, "Shift" },              // either shift reaches the guest as the same key
    { 0, 0x14, "Ctrl" },
    { 1, 0x14, "GRPH" },               // docked right Ctrl  -> PC-98 GRPH
    { 1, 0x11, "XFER" },               // docked right Alt   -> PC-98 XFER
    { 0, 0x11, "NFER" },               // docked left Alt    -> PC-98 NFER
    { 0, 0x0D, "Tab" },
    { 0, 0x66, "Backspace" },
    { 0, 0x35, "Y" },
    { 0, 0x31, "N" },
    { 0, 0x16, "1" },
    { 0, 0x1E, "2" },
    { 0, 0x26, "3" },
    { 1, 0x75, "Up" },
    { 1, 0x72, "Down" },
    { 1, 0x6B, "Left" },
    { 1, 0x74, "Right" },
    { 0, 0x73, "Keypad 5" },
    { 0, 0x70, "Keypad 0" },
    { 0, 0x18, "HELP" },               // this and the next six: vkb_layout's synthetic codes
    { 0, 0x19, "ROLL UP" },
    { 0, 0x1F, "ROLL DOWN" },
    { 0, 0x27, "HOME CLR" },
    { 0, 0x20, "INS" },
    { 0, 0x28, "DEL" },
    { 0, 0x08, "STOP" },               // makes and breaks cleanly, unlike a docked Pause's 0xE1 sequence
    { 0, 0x05, "F1" },
    { 0, 0x06, "F2" },
    { 0, 0x04, "F3" },
    { 0, 0x0C, "F4" },
    { 0, 0x03, "F5" },
    { 0, 0x0B, "F6" },
    { 0, 0x83, "F7" },
    { 0, 0x0A, "F8" },
    { 0, 0x01, "F9" },
    { 0, 0x09, "F10" },
    { 0, BIND_KEY_SLOT, NULL },        // [Set key] -- A opens the VKB picker
};
#define KEYBIND_CYCLE_COUNT ((int) (sizeof(keybind_cycle) / sizeof(keybind_cycle[0])))

// The current binding for a button's row value: a function or Unmapped label, a named roller key,
// a plain key's virtual-keyboard legend (blank-legend space bar named), a named extra key, else
// the raw scancode.
static const char *bind_name(int btn)
{
    switch (key_bind_function(btn)) {
    case BTNFN_SETTINGS:
        return "Open Settings";
    case BTNFN_VIDEO:
        return "Switch Video";
    default:
        break;
    }
    uint8_t code = key_bind_code(btn);
    if (code == 0) {
        return "Unmapped";
    }
    int ext = key_bind_ext(btn);
    for (int i = 0; i < KEYBIND_CYCLE_COUNT; i++) {
        if (keybind_cycle[i].name && keybind_cycle[i].code == code && keybind_cycle[i].ext == ext) {
            return keybind_cycle[i].name;
        }
    }
    if (!ext) {
        for (int i = 0; i < vkb_key_count; i++) {
            if (vkb_keys[i].scancode == code) {
                return vkb_keys[i].label[0] ? vkb_keys[i].label : "Space";
            }
        }
    }
    for (uint32_t i = 0; i < sizeof(extra_names) / sizeof(extra_names[0]); i++) {
        if (extra_names[i].ext == ext && extra_names[i].code == code) {
            return extra_names[i].name;
        }
    }
    return hex_scancode(ext, code);
}

// Which cycle slot a button's current binding sits on; a key the roller does not offer (a VKB or
// docked-keyboard pick) rests on the final key slot.
static int keybind_slot(int btn)
{
    uint8_t code = key_bind_code(btn);
    int ext = key_bind_ext(btn);
    for (int i = 0; i < KEYBIND_CYCLE_COUNT; i++) {
        if (keybind_cycle[i].code == code && keybind_cycle[i].ext == ext) {
            return i;
        }
    }
    return KEYBIND_CYCLE_COUNT - 1;
}

// Per-row cursor slot (keybind_sel) and last-held key (keybind_key + keybind_key_ext bitmap), kept
// because neither survives the roller leaving the key slot: rolling off and back restores the key.
static uint8_t keybind_sel[BIND_COUNT];
static uint8_t keybind_key[BIND_COUNT];
static uint8_t keybind_key_ext; // E0 flag of each remembered key, one bit per button

// True when a button holds a real keyboard key (not Unmapped, not a function).
static int keybind_is_key(int btn)
{
    return key_bind_code(btn) != 0 && key_bind_function(btn) == BTNFN_NONE;
}

// Snapshot a button's current key (code + ext) into the row's memory; a non-key clears it.
static void keybind_remember(int btn)
{
    int is_key = keybind_is_key(btn);
    keybind_key[btn] = is_key ? key_bind_code(btn) : 0;
    if (is_key && key_bind_ext(btn)) {
        keybind_key_ext |= (uint8_t) (1u << btn);
    } else {
        keybind_key_ext &= (uint8_t) ~(1u << btn);
    }
}

// Seed each button row's cursor slot and remembered key from its binding; called when the Controls
// menu opens.
static void keybind_sync(void)
{
    for (int b = 0; b < BIND_COUNT; b++) {
        keybind_sel[b] = (uint8_t) keybind_slot(b);
        keybind_remember(b);
    }
}

// Value-text builders for the live media rows. No / and no %: clang 23 turns
// a % /= pair into a divu/mul/sub sequence, and the softcore has no divider,
// so that pair is an illegal instruction on hardware (the Makefile's
// nodiv-verify is the gate). Decimal is by repeated subtraction of the place
// values, clamped to five digits -- a floppy is four at most, an HDD's MB
// count five.
static int put_word(char *buf, int n, const char *w)
{
    while (*w) buf[n++] = *w++;
    return n;
}

static int put_dec(char *buf, int n, uint32_t v)
{
    static const uint16_t place[] = { 10000, 1000, 100, 10, 1 };
    int lead = 1;
    if (v > 99999) v = 99999;
    for (unsigned p = 0; p < sizeof(place) / sizeof(place[0]); p++) {
        int d = 0;
        while (v >= place[p]) { v -= place[p]; d++; }
        if (!lead || d || place[p] == 1) { buf[n++] = (char) ('0' + d); lead = 0; }
    }
    return n;
}

// Repaint one menu row: erase its interior (the frame columns stay), then the cursor, label, and
// either the current value (option/binding) or a submenu marker.
static void draw_row(int i)
{
    const item_t *it = &menus[cur_menu].items[i];
    int y = (ROW_FIRST + i) * 16;

    osd_fill_rect(&panel, 8, y, (PANEL_COLS - 2) * 8, 16, OSD_KEYFACE);
    if (it->type == IT_SPACER) {
        return; // a blank row that visually groups the items around it
    }
    if (i == cur_row) {
        osd_draw_char16(&panel, COL_CURSOR * 8, y, G_MARKER, OSD_CURSOR);
    }
    osd_draw_string16(&panel, COL_LABEL * 8, y, it->label, OSD_LABEL);
    if (it->type == IT_OPTION) {
        const setting_t *s = &settings[it->arg];
        osd_draw_string16(&panel, COL_VALUE * 8, y, s->opts[s->value], OSD_LABEL);
    } else if (it->type == IT_KEYBIND) {
        int on_key = keybind_cycle[keybind_sel[it->arg]].code == BIND_KEY_SLOT;
        const char *val = (on_key && !keybind_is_key(it->arg)) ? "[Set key]" : bind_name(it->arg);
        osd_draw_string16(&panel, COL_VALUE * 8, y, val, OSD_LABEL);
    } else if (it->type == IT_SUBMENU) {
        osd_draw_char16(&panel, COL_VALUE * 8, y, G_MARKER, OSD_LABEL);
    } else if (it->type == IT_FDD) {
        // Live state, formatted here: "Inserted 1232K" or "Ejected". The size
        // is sectors/2 in KB (512-byte sectors), which is what every PC-98
        // format's label quotes (the /2 is a shift; put_dec says why).
        char buf[18];
        int n = 0;
        if (fdd_is_inserted(it->arg)) {
            n = put_word(buf, n, "Inserted ");
            n = put_dec(buf, n, fdd_mounted_sectors(it->arg) >> 1);
            buf[n++] = 'K';
        } else {
            n = put_word(buf, n, "Ejected");
        }
        buf[n] = 0;
        osd_draw_string16(&panel, COL_VALUE * 8, y, buf, OSD_LABEL);
    } else if (it->type == IT_HDD) {
        // "Mounted 40M" (or "Mounted 512K" under a megabyte) or "Ejected".
        // 512-byte blocks: >>11 is MB, >>1 is KB -- shifts, no divider.
        char buf[18];
        int n = 0;
        uint32_t sectors = scsi_mounted_sectors();
        if (sectors) {
            n = put_word(buf, n, "Mounted ");
            if (sectors >= 2048) {
                n = put_dec(buf, n, sectors >> 11);
                buf[n++] = 'M';
            } else {
                n = put_dec(buf, n, sectors >> 1);
                buf[n++] = 'K';
            }
        } else {
            n = put_word(buf, n, "Ejected");
        }
        buf[n] = 0;
        osd_draw_string16(&panel, COL_VALUE * 8, y, buf, OSD_LABEL);
    }
}

static void settings_draw(void)
{
    osd_fill_rect(&panel, 0, 0, PANEL_W, PANEL_H, OSD_KEYFACE);
    draw_frame();
    osd_draw_string16(&panel, COL_TITLE * 8, ROW_TITLE * 16,
                      (*FDD_REBIND & ROM_LOAD_ERR_BIT) ? "ROM LOAD ERROR" : menus[cur_menu].title,
                      OSD_LABEL);
    for (int i = 0; i < menus[cur_menu].count; i++) {
        draw_row(i);
    }
    // Control hint on the title row, right-aligned (CP437 arrows for
    // Left/Right), dimmed as secondary text.
    static const char hint[] = "\x1b\x1a Change   A/B Enter/Back";
    int hx = (PANEL_COLS - 1 - (int) (sizeof(hint) - 1)) * 8;
    osd_draw_string16(&panel, hx, ROW_TITLE * 16, hint, OSD_DISABLED);
}

// Move the cursor within the current menu (wrapping), repainting only the two affected rows.
static void move_cursor(int dir)
{
    int n = menus[cur_menu].count;
    int old = cur_row;
    int nr = cur_row;
    // Step over blank spacer rows so the cursor only ever lands on a real item.
    do {
        nr += dir;
        if (nr < 0) {
            nr = n - 1;
        }
        if (nr >= n) {
            nr = 0;
        }
    } while (menus[cur_menu].items[nr].type == IT_SPACER);
    cur_row = (uint8_t) nr;
    draw_row(old);
    draw_row(cur_row);
}

void settings_open(void)
{
    cur_menu = MENU_MAIN;
    cur_row = 0;
    return_row = 0;
    osd_clear_screen(); // erase any previous overlay
    settings_draw();
}

void settings_reopen(void)
{
    osd_clear_screen(); // erase the key picker
    settings_draw();
}

// Settings whose menu row is gone but whose hardware still listens. A value an
// old save carries would act with nothing on screen to explain it or undo it, so
// these always keep the compiled default.
static int setting_retired(uint32_t i)
{
    return i == SET_BIOS_WR;
}

// Drive one setting into the machine: SET_DPAD expands to the D-pad key_cfg slots, every other
// setting drives its osd_settings register.
static void settings_drive(uint32_t i)
{
    if (i == SET_DPAD) {
        dpad_apply(settings[i].value);
    } else {
        *SETTINGS_REG = (i << 8) | settings[i].value;
    }
}

// Settings that make up the machine itself. A change is shown and saved at once
// but reaches the hardware at the next Reset PC, so neither the menu nor a disk's
// own profile alters the machine under a running program. Sound, the lamp and
// the controls are for the player and act at once.
static int setting_at_reset(uint32_t i)
{
    return i == SET_CPU_SPEED || i == SET_CPU_CACHE || i == SET_FDD_TURBO || i == SET_EXTMEM
        || (i >= SET_TXT_LINES && i <= SET_EXTROM);
}

static void settings_push(uint32_t i)
{
    if (!setting_at_reset(i)) {
        settings_drive(i);
    }
}

// The guest is in reset: hand it the machine the settings now describe.
void settings_apply_at_reset(void)
{
    for (uint32_t i = 0; i < SET_COUNT; i++) {
        if (setting_at_reset(i)) {
            settings_drive(i);
        }
    }
}

// Restore every setting and button binding to its compiled default and apply
// it live. Also the mount path's fallback when no blob exists to adopt.
static void apply_defaults(void)
{
    for (uint32_t i = 0; i < SET_COUNT; i++) {
        settings[i].value = settings_default[i];
        settings_push(i);
    }
    key_bind_reset();
}

// Restore every setting and button binding to its compiled default, apply it live, and flag the
// save dirty -- the mounted disk's profile and the global one, or the old
// values would be back as soon as that disk is out. `shown`: the settings panel is up and needs its rows redrawn.
static uint8_t reset_global;
void settings_reset_defaults(int shown)
{
    apply_defaults();
    reset_global = 1;
    dirty = 1;
    if (shown) {
        settings_draw();
    }
}

int settings_input(uint16_t pressed)
{
    if (pressed & BTN_B) {
        if (cur_menu == MENU_MAIN) {
            return 1; // dismiss the overlay
        }
        cur_menu = MENU_MAIN;
        cur_row = return_row;
        settings_draw();
        return 0;
    }
    if (pressed & (BTN_UP | BTN_DOWN)) {
        move_cursor((pressed & BTN_UP) ? -1 : 1);
        return 0;
    }

    // Left/Right change a row's value; A enters (a submenu, an action, or the key picker); B leaves
    // (handled above). The two roles never overlap, so a stray double-press cannot both navigate
    // and edit.
    const item_t *it = &menus[cur_menu].items[cur_row];
    if (it->type == IT_OPTION) {
        setting_t *s = &settings[it->arg];
        int changed = 1;
        // Wrapped by comparison, not by %. picorv32 is built without
        // ENABLE_DIV -- its divider was 216 ALMs for the six division
        // instructions in this firmware, on a device that is 97 per cent full
        // with the GDC still to come -- and a menu index is always already
        // inside its range, so one compare does what a modulo did.
        if (pressed & BTN_RIGHT) {
            uint8_t v = (uint8_t) (s->value + 1u);
            s->value = (v >= s->count) ? 0u : v;
        } else if (pressed & BTN_LEFT) {
            s->value = s->value ? (uint8_t) (s->value - 1u)
                                : (uint8_t) (s->count - 1u);
        } else {
            changed = 0;
        }
        if (changed) {
            // Drive the change into the machine and flag dirty so the main loop refreshes the save.
            settings_push(it->arg);
            dirty = 1;
            draw_row(cur_row);
        }
    } else if (it->type == IT_SUBMENU) {
        if (pressed & BTN_A) {
            return_row = cur_row;
            cur_menu = it->arg;
            cur_row = 0;
            if (cur_menu == MENU_CONTROLS) {
                keybind_sync();
            }
            settings_draw();
        }
    } else if (it->type == IT_KEYBIND) {
        int btn = it->arg;
        int slot = keybind_sel[btn];
        if ((pressed & BTN_A) && keybind_cycle[slot].code == BIND_KEY_SLOT) {
            // Parked on the key slot: open the virtual keyboard as a key picker. It stores the key
            // and returns to this row, or leaves the binding unchanged if cancelled.
            vkb_ui_open_picker(btn);
        } else {
            int dir = (pressed & BTN_RIGHT) ? 1 : (pressed & BTN_LEFT) ? -1 : 0;
            if (dir) {
                // Remember the key being left so rolling back to the key slot restores it.
                if (keybind_cycle[slot].code == BIND_KEY_SLOT) {
                    keybind_remember(btn);
                }
                // dir is +1 or -1, so one step can leave the range by one.
                slot += dir;
                if (slot < 0)                     slot = KEYBIND_CYCLE_COUNT - 1;
                else if (slot >= KEYBIND_CYCLE_COUNT) slot = 0;
                keybind_sel[btn] = (uint8_t) slot;
                const keybind_opt_t *opt = &keybind_cycle[slot];
                if (opt->code == BIND_KEY_SLOT) {
                    key_bind_set(btn, keybind_key[btn], (keybind_key_ext >> btn) & 1);
                } else {
                    key_bind_set(btn, opt->code, opt->ext);
                }
                settings_mark_dirty();
                draw_row(cur_row);
            }
        }
    } else if (it->type == IT_FDD) {
        // A (or either arrow, since there is no value to step) ejects an
        // inserted drive and re-inserts the remembered image in an empty one.
        if (pressed & (BTN_A | BTN_LEFT | BTN_RIGHT)) {
            if (fdd_is_inserted(it->arg)) {
                fdd_eject(it->arg);
            } else {
                fdd_insert(it->arg);
            }
            draw_row(cur_row);
        }
    } else if (it->type == IT_HDD) {
        // A (or an arrow) ejects a mounted disk. An ejected one has nothing
        // to re-insert: the next image comes from a Pocket-menu pick, whose
        // slot-5 re-bind main.c mounts.
        if ((pressed & (BTN_A | BTN_LEFT | BTN_RIGHT)) && scsi_mounted_sectors()) {
            scsi_eject();
            draw_row(cur_row);
        }
    } else if (it->type == IT_ACTION) {
        if (pressed & BTN_A) {
            if (it->arg == ACT_RESET_PC) {
                // Orchestrated guest reset: blank the picture and hold the guest, then let
                // settings_reset_tick walk the release. The raster is free-running, so the
                // GDC keeps scanning the old VRAM and the dead screen would stay up until
                // the BIOS repaints over it -- the blank (SOFT_GUEST_HOLD bit1) hides that.
                *SOFT_GUEST_HOLD = 3;
                settings_apply_at_reset();
                reset_phase = 1;
                reset_ticks = 0;
                return 1; // close the panel so the re-POST shows on a clean screen
            }
        }
    }
    return 0;
}

int settings_reset_active(void)
{
    return reset_phase != 0;
}

void settings_reset_tick(void)
{
    if (reset_phase == 1) {
        if (++reset_ticks >= 2) {        // ~2 ms of hold
            *SOFT_GUEST_HOLD = 2;        // release the guest, keep the blank
            reset_phase = 2;
            reset_ticks = 0;
        }
    } else if (reset_phase == 2) {
        if (++reset_ticks >= 4000) {     // ~4 s ceiling, then unblank anyway
            reset_phase = 0;
            *SOFT_GUEST_HOLD = 0;
        }
    }
}

// Persisted settings live in the nonvolatile dataslot's window in the disk bridge RAM (word
// SETTINGS_WORD, the slot's 0x60000200 address; the low 512 bytes are the disk sector buffer). APF
// loads that window from /Saves at boot and flushes it back when the core is shut down, so the
// softcore only keeps it current. Layout: word0 magic, word1 {version[7:0], count[15:8]}, the
// values packed four per word, then the key-binding block (seven codes + ext byte) four per word. A
// blob older than version 4 predates the menu-group value layout, so it is rejected and the
// compiled defaults load.
//
// VERSION 5 REMOVED ELEVEN SETTINGS whose hardware left the machine, and the values are stored BY
// INDEX, so a version-4 blob's bytes no longer line up; version 6 removes one more (A000, whose
// RAM flag was never read). Each old index maps through the tables below to its new index, or is
// read past when the setting is gone; the blob is rewritten at the current version on the next
// save, so each remap runs once.
//
// VERSION 7 APPENDS THE PER-DISK TABLE. The global blob's bytes are unchanged -- the version bump
// only marks the firmware as table-aware -- so the same bytes still load on version-6 readers.
// TABLE_WORD carries a second magic: the table region was never written by older saves and reads
// back bridge-RAM residue, so the magic (not the version) says the table exists. Each entry is
// {hash, ~hash, block}: hash is the mounted drive-A image's identity (fdd_service.c), ~hash is the
// validity tag that keeps a half-written or stale slot from passing for a profile, and block is
// the same values+bindings packing the blob uses. While a disk is mounted saves go to its entry
// and mounting applies it; with no disk mounted, saves and the live set are global.
//
// VERSION 8 APPENDS ONE SETTING (index 12, drive sound -- since retired to
// SET_MOUSE_SPEED, its slot kept), and a thirteenth
// value crosses a word boundary: the block grows to six words, the global
// blob to eight, and the table shifts up a word -- word 136, eight-word
// entries, fourteen of which fit (136 + 1 + 14*8 = 249; version 7's table
// ended exactly on the window's last word). Older blocks still load:
// block_apply walks the header's stored value count, so a version-6/7
// five-word block applies its twelve values and index 12 keeps its compiled
// default. A version-7 table is carried across by table_migrate at load, and
// the blob is rewritten at version 8 so the move runs once.
//
// VERSION 9 APPENDS SEVEN SETTINGS (indices 13-19, the Machine rows), and a
// twentieth value crosses the next word boundary: the block grows to seven
// words, the global blob to nine, and the table shifts up a word -- word
// 137, nine-word entries, thirteen of which fit (137 + 1 + 13*9 = 255).
// Older blocks still load the same way: a version-8 block applies its
// thirteen values and indices 13-19 keep their compiled defaults. A
// version-8 table is carried across by table_migrate at load -- only the
// immediately-prior layout is, so a version-7 table drops -- and the blob
// is rewritten at version 9 so the move runs once.
//
// VERSION 10 APPENDS ONE SETTING (index 20, CPU cache), and a twenty-first
// value crosses the next word boundary: the block grows to eight words, the
// global blob to ten, and the table shifts up a word -- word 138, ten-word
// entries, eleven of which fit (138 + 1 + 11*10 = 249). A version-9 block
// applies its twenty values and index 20 keeps its compiled default; a
// version-9 table is carried across by table_migrate the same way.
#define SETTINGS_MAGIC   0x50435853u
#define SETTINGS_VERSION 10u
#define SETTINGS_WORD    128

// The block a profile is: the packed values, then the binding block (the
// seven codes and the ext byte), everything four bytes per word.
#define VALUE_WORDS ((SET_COUNT + 3) / 4)
#define BIND_WORDS  ((BIND_COUNT + 1 + 3) / 4)
#define BLOCK_WORDS (VALUE_WORDS + BIND_WORDS)

// The table occupies the rest of the window: magic at TABLE_WORD, then the
// entries through the window's last word at 255 -- thirteen 9-word entries
// ending at word 254, the longer block leaving the tail unclaimed.
#define TABLE_WORD   (SETTINGS_WORD + 2 + BLOCK_WORDS) // right after the global blob
#define TABLE_MAGIC  0x504B5444u                       // 'PKTD'
#define ENTRY_WORDS  (BLOCK_WORDS + 2)                 // hash, ~hash, then the block
#define ENTRY_COUNT  ((255 - TABLE_WORD) / ENTRY_WORDS)

// Version 9's table geometry, kept only to carry its entries across at load:
// the blob was a word shorter (twenty values pack into five words), so the
// table began at word 137 and ran thirteen 9-word entries through word 254.
#define V9_TABLE_WORD  (SETTINGS_WORD + 9)
#define V9_ENTRY_WORDS 9
#define V9_ENTRY_COUNT 13

// Version 4's enum order: CPU, gfx0, gfx1, video-1st, BIOS-wr, splash, audio, boost, speaker, stereo,
// C/MS, composite, display, EMS, EMS-frame, A000, joy1, joy2, swap-joy, sync-joy, d-pad, gamepad.
// 0xFF means the row's hardware is gone and its value is dropped. The table lands on the version-5
// index; the v5_to_v6 pass below carries it the rest of the way.
static const uint8_t v4_to_v5[22] = {
    0, 0xFF, 0xFF, 0xFF, 1, 0xFF, 0xFF, 2, 3, 4, 0xFF, 0xFF, 5, 6, 7, 8, 0xFF, 0xFF, 0xFF, 0xFF,
    9, 10,
};
#define SETTINGS_V4_COUNT 22

// Version 5's enum order: CPU, BIOS-wr, boost, speaker, stereo, display, EMS, EMS-frame, A000,
// d-pad, gamepad. EMS lands nowhere: the slot is FDD turbo's now and a live
// EMS row meant a 0 there was user-chosen, so the byte is dropped and the
// slot keeps its default rather than reading the old switch as a speed pick.
static const uint8_t v5_to_v6[11] = {
    0, 1, 2, 3, 4, 5, 0xFF, 7, 0xFF, 8, 9,
};
#define SETTINGS_V5_COUNT 11

// Write the live values+bindings as one BLOCK_WORDS block at `addr`: the
// values packed four per word, then the seven binding codes and the ext
// bitmap. The layout the global blob and every per-disk entry share.
static void block_write(uint32_t addr)
{
    *FDD_BRAM_ADDR = addr;
    uint32_t word = 0;
    for (uint32_t i = 0; i < SET_COUNT; i++) {
        word |= (uint32_t) settings[i].value << ((i & 3) * 8);
        if ((i & 3) == 3 || i == SET_COUNT - 1) {
            *FDD_BRAM_WDATA = word;
            word = 0;
        }
    }
    uint8_t ext = 0;
    for (uint32_t i = 0; i < BIND_COUNT; i++) {
        ext |= (uint8_t) (key_bind_ext(i) << i);
    }
    word = 0;
    for (uint32_t i = 0; i < BIND_COUNT + 1; i++) {
        uint8_t b = (i < BIND_COUNT) ? key_bind_code(i) : ext;
        word |= (uint32_t) b << ((i & 3) * 8);
        if ((i & 3) == 3 || i == BIND_COUNT) {
            *FDD_BRAM_WDATA = word;
            word = 0;
        }
    }
}

// Adopt a block (the layout block_write makes) as the live settings and
// bindings. `count` is the value byte count the block was WRITTEN with -- the
// blob header's count field, or SET_COUNT for a per-disk entry, which is
// always current-version. The binding words follow ceil(count/4) value words,
// so the read pointer walks the stored count even though only the first
// SET_COUNT bytes can land: a version-6/7 block carries twelve, and index 12
// keeps its compiled default. Values are index-checked the way
// settings_load's are, so an out-of-range byte keeps the index it had.
static void block_apply(uint32_t addr, uint32_t count)
{
    *FDD_BRAM_ADDR = addr;
    uint32_t word = 0;
    for (uint32_t i = 0; i < count; i++) {
        if ((i & 3) == 0) {
            word = *FDD_BRAM_RDATA;
        }
        uint8_t v = (word >> ((i & 3) * 8)) & 0xFF;
        if (i < SET_COUNT && v < settings[i].count && !setting_retired(i)) {
            settings[i].value = v;
        }
    }
    // The binding block follows the values (auto-incrementing read pointer):
    // seven code bytes then the ext bitmap.
    uint8_t codes[BIND_COUNT];
    uint8_t ext = 0;
    for (uint32_t i = 0; i < BIND_COUNT + 1; i++) {
        if ((i & 3) == 0) {
            word = *FDD_BRAM_RDATA;
        }
        uint8_t b = (word >> ((i & 3) * 8)) & 0xFF;
        if (i < BIND_COUNT) {
            codes[i] = b;
        } else {
            ext = b;
        }
    }
    for (uint32_t i = 0; i < BIND_COUNT; i++) {
        key_bind_set(i, codes[i], (ext >> i) & 1);
    }
    // Drive every setting into the machine so the adopted block takes effect.
    for (uint32_t i = 0; i < SET_COUNT; i++) {
        settings_push(i);
    }
}

// The global blob, whole: magic, {version, count} and the block.
// settings_load calls this to normalise a remapped older blob in place;
// settings_service calls it on every flush while no disk is mounted.
static void global_write(void)
{
    *FDD_BRAM_ADDR = SETTINGS_WORD;
    *FDD_BRAM_WDATA = SETTINGS_MAGIC;
    *FDD_BRAM_WDATA = SETTINGS_VERSION | ((uint32_t) SET_COUNT << 8);
    block_write(SETTINGS_WORD + 2);
}

// The context when no profiled disk is mounted -- and the starting point for a
// disk the table has never seen: the global blob if a save exists, else the
// compiled defaults. Older-version blobs were normalised at load, so the block
// is always readable here.
static void apply_global(void)
{
    *FDD_BRAM_ADDR = SETTINGS_WORD;
    uint32_t magic = *FDD_BRAM_RDATA;
    uint32_t head = *FDD_BRAM_RDATA;
    uint32_t version = head & 0xFF;
    if (magic == SETTINGS_MAGIC && version >= 6 && version <= SETTINGS_VERSION) {
        block_apply(SETTINGS_WORD + 2, (head >> 8) & 0xFF);
    } else {
        apply_defaults();
    }
}

// The table index for a mounted image's hash, or -1. Both hash words must
// agree -- ~hash is the entry's validity tag, so a half-written or stale slot
// never matches.
static int table_find(uint32_t hash)
{
    if (!have_table) {
        return -1;
    }
    for (int e = 0; e < ENTRY_COUNT; e++) {
        *FDD_BRAM_ADDR = (uint32_t) (TABLE_WORD + 1 + e * ENTRY_WORDS);
        uint32_t h = *FDD_BRAM_RDATA;
        uint32_t nh = *FDD_BRAM_RDATA;
        if (h == hash && nh == ~hash) {
            return e;
        }
    }
    return -1;
}

// Where a new disk's profile goes: the first free or corrupt slot, else the
// round-robin victim -- the evicted disk reverts to the global blob next mount.
static int table_alloc(void)
{
    int free_e = -1;
    for (int e = 0; e < ENTRY_COUNT; e++) {
        *FDD_BRAM_ADDR = (uint32_t) (TABLE_WORD + 1 + e * ENTRY_WORDS);
        uint32_t h = *FDD_BRAM_RDATA;
        uint32_t nh = *FDD_BRAM_RDATA;
        if (free_e < 0 && (h == 0 || nh != ~h)) {
            free_e = e;
        }
    }
    if (free_e >= 0) {
        return free_e;
    }
    int e = evict_i;
    evict_i = (uint8_t) ((evict_i + 1) >= ENTRY_COUNT ? 0 : evict_i + 1);
    return e;
}

// Rewrite a version-9 table entry at new-format slot e: the hash pair and
// the five value words unmoved, then the appended index 20 (and the unused
// 21-23) as one word of compiled defaults packed the way block_write packs
// them, and the two binding words unmoved.
static void entry_write(int e, const uint32_t *b)
{
    *FDD_BRAM_ADDR = (uint32_t) (TABLE_WORD + 1 + e * ENTRY_WORDS);
    for (int w = 0; w < 7; w++) {
        *FDD_BRAM_WDATA = b[w];
    }
    uint32_t word = 0;
    for (uint32_t i = SET_CPU_CACHE; i < SET_COUNT; i++) {
        word |= (uint32_t) settings_default[i] << ((i & 3) * 8);
    }
    *FDD_BRAM_WDATA = word;
    *FDD_BRAM_WDATA = b[7];
    *FDD_BRAM_WDATA = b[8];
}

// Move a version-9 table to the version-10 layout. The two regions overlap --
// new entry k lands k+1 words into old entry k and reaches into old k+1/k+2 --
// so every source word has to be read before its slot can be rewritten. Old
// slots 11 and 12 have no same-index destination, so their valid tails are
// stashed first; the shared range then copies top-down, each
// old entry read whole before its new-format rewrite, and the stashed tail
// fills whichever new slot stayed free.
static void table_migrate(void)
{
    *FDD_BRAM_ADDR = V9_TABLE_WORD;
    if (*FDD_BRAM_RDATA != TABLE_MAGIC) {
        return; // a pre-table blob: nothing to carry across
    }
    // Drop the old magic before touching anything: a reset mid-move then finds
    // no table at all, rather than re-running over half-rewritten entries.
    *FDD_BRAM_ADDR = V9_TABLE_WORD;
    *FDD_BRAM_WDATA = 0;
    uint32_t stash[V9_ENTRY_COUNT - ENTRY_COUNT][V9_ENTRY_WORDS];
    int tails = 0;
    for (int e = V9_ENTRY_COUNT - 1; e >= ENTRY_COUNT; e--) {
        *FDD_BRAM_ADDR = (uint32_t) (V9_TABLE_WORD + 1 + e * V9_ENTRY_WORDS);
        uint32_t h = *FDD_BRAM_RDATA;
        uint32_t nh = *FDD_BRAM_RDATA;
        if (h != 0 && nh == ~h) {
            stash[tails][0] = h;
            stash[tails][1] = nh;
            for (int w = 2; w < V9_ENTRY_WORDS; w++) {
                stash[tails][w] = *FDD_BRAM_RDATA;
            }
            tails++;
        }
    }
    uint16_t filled = 0; // bitmask of new slots holding a migrated profile
    for (int e = ENTRY_COUNT - 1; e >= 0; e--) {
        uint32_t b[V9_ENTRY_WORDS];
        *FDD_BRAM_ADDR = (uint32_t) (V9_TABLE_WORD + 1 + e * V9_ENTRY_WORDS);
        for (int w = 0; w < V9_ENTRY_WORDS; w++) {
            b[w] = *FDD_BRAM_RDATA;
        }
        if (b[0] != 0 && b[1] == ~b[0]) {
            entry_write(e, b);
            filled |= (uint16_t) (1u << e);
        } else {
            // A free slot is a null hash pair, never a fragment of the old
            // layout posing as a profile.
            *FDD_BRAM_ADDR = (uint32_t) (TABLE_WORD + 1 + e * ENTRY_WORDS);
            for (int w = 0; w < ENTRY_WORDS; w++) {
                *FDD_BRAM_WDATA = 0;
            }
        }
    }
    int e = 0;
    for (int t = 0; t < tails; t++) {
        while (e < ENTRY_COUNT && (filled & (uint16_t) (1u << e))) {
            e++;
        }
        if (e >= ENTRY_COUNT) {
            break; // the table was full -- the extra tail drops
        }
        entry_write(e, stash[t]);
        e++;
    }
    *FDD_BRAM_ADDR = TABLE_WORD;
    *FDD_BRAM_WDATA = TABLE_MAGIC;
}

void settings_load(void)
{
    for (uint32_t i = 0; i < SET_COUNT; i++) {
        settings_default[i] = settings[i].value; // capture defaults before the save overwrites them
    }
    *FDD_BRAM_ADDR = SETTINGS_WORD;
    uint32_t magic = *FDD_BRAM_RDATA;
    uint32_t head = *FDD_BRAM_RDATA;
    uint32_t version = head & 0xFF;
    if (magic != SETTINGS_MAGIC) {
        // A version-9 save made only with a disk mounted has a table and no
        // global blob, so the table's own magic has to speak for it.
        table_migrate();
    }
    if (magic == SETTINGS_MAGIC && version >= 4 && version <= SETTINGS_VERSION) {
        if (version >= 6) {
            // The block layout is unchanged since version 6 apart from the
            // packed value count, which the header carries; the per-disk
            // table lives behind its own magic.
            block_apply(SETTINGS_WORD + 2, (head >> 8) & 0xFF);
        } else {
            uint32_t count = (head >> 8) & 0xFF;
            uint32_t values = count;
            if (version == 4) {
                // The v4 blob's count is 22; read every byte (the words are consumed
                // in fours, so the block must be walked whole) and land each on its
                // v5 index where one exists.
                if (values > SETTINGS_V4_COUNT) {
                    values = SETTINGS_V4_COUNT;
                }
            } else {
                // v5 wrote eleven values; all eleven are read so the d-pad and
                // gamepad bytes at the tail still reach their v6 indices.
                if (values > SETTINGS_V5_COUNT) {
                    values = SETTINGS_V5_COUNT;
                }
            }
            uint32_t word = 0;
            for (uint32_t i = 0; i < values; i++) {
                if ((i & 3) == 0) {
                    word = *FDD_BRAM_RDATA;
                }
                uint8_t v = (word >> ((i & 3) * 8)) & 0xFF;
                uint32_t t = i;
                if (version == 4) {
                    t = v4_to_v5[i];
                }
                if (version <= 5 && t != 0xFF) {
                    t = v5_to_v6[t];
                }
                // Ignore an out-of-range value from an older blob.
                if (t != 0xFF && v < settings[t].count && !setting_retired(t)) {
                    settings[t].value = v;
                }
            }
            // The binding block follows the values (auto-incrementing read pointer): seven code
            // bytes then the ext bitmap.
            uint8_t codes[BIND_COUNT];
            uint8_t ext = 0;
            for (uint32_t i = 0; i < BIND_COUNT + 1; i++) {
                if ((i & 3) == 0) {
                    word = *FDD_BRAM_RDATA;
                }
                uint8_t b = (word >> ((i & 3) * 8)) & 0xFF;
                if (i < BIND_COUNT) {
                    codes[i] = b;
                } else {
                    ext = b;
                }
            }
            for (uint32_t i = 0; i < BIND_COUNT; i++) {
                key_bind_set(i, codes[i], (ext >> i) & 1);
            }
        }
        if (version < SETTINGS_VERSION) {
            // Only the immediately-prior blob version's per-disk table is
            // carried -- an older blob's table sits at an offset this
            // firmware does not read, so it drops. Migrate whatever
            // validates there, then normalise the blob to the current
            // version in place -- so the global block the mount paths
            // re-apply is current, and the move never re-runs.
            if (version == SETTINGS_VERSION - 1) {
                table_migrate();
            }
            global_write();
        }
    }
    // Drive every setting into the machine so it follows the compiled defaults on a fresh boot and
    // the saved values once a blob exists.
    for (uint32_t i = 0; i < SET_COUNT; i++) {
        settings_push(i);
    }
    settings_apply_at_reset(); // start-up: the guest is still held
    // The table magic sits right after the blob; its presence decides whether
    // the per-disk entries mean anything at all.
    *FDD_BRAM_ADDR = TABLE_WORD;
    have_table = (uint8_t) (*FDD_BRAM_RDATA == TABLE_MAGIC);
}

void settings_mark_dirty(void)
{
    dirty = 1;
}

static void settings_flush(void);
static void disk_context(uint32_t hash);

// Called from the main loop. Besides persisting edits, it switches to a newly
// mounted disk's profile -- once no button is down: pocket_keyboard sends a
// release under the binding in force at that moment, so a switch under a held
// button would leave the old key stuck in the guest.
void settings_service(void)
{
    if (disk_pending && !(*CONT1_KEY & 0xFFFFu)) {
        disk_pending = 0;
        disk_context(disk_next);
    }
    settings_flush();
}

static void settings_flush(void)
{
    if (!dirty) {
        return;
    }
    dirty = 0;
    if (!have_table) {
        // First table-aware save: claim the region with its magic and clear
        // every entry, so an older blob's tail or bridge-RAM residue can
        // never read as a profile.
        have_table = 1;
        *FDD_BRAM_ADDR = TABLE_WORD;
        *FDD_BRAM_WDATA = TABLE_MAGIC;
        for (uint32_t w = 0; w < ENTRY_COUNT * ENTRY_WORDS; w++) {
            *FDD_BRAM_WDATA = 0;
        }
    }
    if (!disk_hash || reset_global) {
        reset_global = 0;
        global_write();
        if (!disk_hash) {
            return;
        }
    }
    int e = disk_slot;
    if (e < 0 || e >= ENTRY_COUNT) {
        e = table_find(disk_hash);
        if (e < 0) {
            e = table_alloc();
        }
        disk_slot = e;
    }
    *FDD_BRAM_ADDR = (uint32_t) (TABLE_WORD + 1 + e * ENTRY_WORDS);
    *FDD_BRAM_WDATA = disk_hash;
    *FDD_BRAM_WDATA = ~disk_hash;
    block_write((uint32_t) (TABLE_WORD + 1 + e * ENTRY_WORDS + 2));
}

// Follow the image mounted in drive A -- fdd_service calls this with the
// image's content hash on every mount and 0 on unbind. The profile itself is
// taken up by settings_service.
void settings_disk_mounted(uint32_t hash)
{
    disk_next = hash;
    disk_pending = 1;
}

// Whatever the outgoing
// context still owes is flushed first, then the incoming disk's profile goes
// live; a disk the table has never seen inherits the global blob, and unbind
// returns to it.
static void disk_context(uint32_t hash)
{
    if (hash == disk_hash) {
        return; // the re-insert or re-mount of the image already in context
    }
    settings_flush(); // pending edits belong to the outgoing disk
    disk_hash = hash;
    if (!hash) {
        disk_slot = -1;
        apply_global();
    } else {
        disk_slot = table_find(hash);
        if (disk_slot >= 0) {
            // Table entries are always written at the current block layout.
            block_apply((uint32_t) (TABLE_WORD + 1 + disk_slot * ENTRY_WORDS + 2), SET_COUNT);
        } else {
            apply_global();
        }
    }
    keybind_sync(); // the Controls rows cache each button's slot and key
}
