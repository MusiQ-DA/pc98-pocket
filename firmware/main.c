// Softcore firmware entry point: bring up the peripherals, then loop servicing disk
// requests and settings while the timer interrupt draws the OSD. The disk and OSD work
// lives in fdd_service.c, scsi_service.c, and the vkb/settings units.

#include "key_bind.h"
#include "settings_ui.h"
#include "softcpu_regs.h"
#include "svc.h"

void gdc_poll(void);
#include "osd_font.h"
#include "vkb_ui.h"

#ifdef DBG_HB
static uint8_t hb_tog;
#endif

// The OSD runs from a periodic timer interrupt (see irq() and start.S) so blocking disk
// transfers cannot starve it. ~1 ms at the softcore clock (clk_chipset / 6).
#ifndef CHIPSET_HZ
#define CHIPSET_HZ 42954545u
#endif
#define TIMER_PERIOD (CHIPSET_HZ / 6u / 1000u)

extern void timer_start(uint32_t cycles);
extern void irq_mask(uint32_t mask);

// Read a disk-size register twice and return it only if the samples agree, else 0. The
// size crosses clock domains per-bit and can tear as it changes from 0 to the image size;
// two matching reads reject a half-updated value, and the caller retries on the next poll.
#define MOUNT_TRIES 16u

static uint32_t stable_size(volatile uint32_t *reg)
{
    uint32_t a = *reg;
    uint32_t b = *reg;
    return (a == b) ? a : 0;
}

// Set by the first floppy mount; file scope so svc_yield gates fdd_poll on it
// the same way the loop does. It stays set after an unbind: a request the
// controller had raised by then still has to be answered.
static uint32_t fdd_used;

// Cooperative yield (svc.h): a long service gives the others a pass about
// once a millisecond. ~1 ms of softcore cycles; an idle pass of the three
// polls costs a few tens of microseconds, so the yields take a few percent
// of a long draw or transfer and cut the others' wait from tens of
// milliseconds to about one.
#define SVC_YIELD_CYCLES (CHIPSET_HZ / 6u / 1000u)
uint32_t svc_yield_due;
static uint8_t svc_in_yield;

// Each poll is entered only when its request is up, so an idle yield is a
// few register reads rather than three function frames.
void svc_yield(uint32_t self)
{
    if (!svc_in_yield) { // one level: a service run from a yield finishes in one go
        svc_in_yield = 1;
        if (!(self & SVC_FDD) && fdd_used && *FDD_REQUEST) {
            fdd_poll();
        }
        if (!(self & SVC_GDC)) {
            gdc_poll();
        }
        if (!(self & SVC_SCSI) && scsi_pending()) {
            scsi_poll();
        }
        svc_in_yield = 0;
    }
    svc_yield_due = svc_rdcycle() + SVC_YIELD_CYCLES;
}

int main(void)
{
    // Start with both hard disks absent so the BIOS boots from floppy until (and unless)
    // an image mounts.
    // The hard disk is the PC-9801-55 SCSI window.
    scsi_init();
    vkb_ui_init();

    // The guest stays held until settings are staged: wait for the dataslot load (settings_load
    // reads it), adopt the saved settings, then release.
    while (!DATASLOTS_READY(*CONT1_KEY))
        ;
    HB_MARK(0x41); // past the dataslot wait
    // Load the OSD font before anything can draw it: the glyph RAM is blank at
    // reset (its old baked-in image was CP437/NEC-derived and had to leave the
    // bitstream), so the first CHAR op must not run until font.rom's ANK bank
    // and this core's own glyphs have landed. See osd_font.c.
    osd_font_load();
    HB_MARK(0x42);
    key_bind_init(); // stage the default button map, which settings_load then overrides from the
                     // save
    settings_load();
    HB_MARK(0x43);

    // Fill the OPNA rhythm store while the guest is still held: the six ADPCM-A
    // voices then play from the first key-on instead of mid-boot. Returns 0
    // when rhythm.bin is absent or the build is slim -- the service loop
    // retries anyway in case the deferload binding lands late. An OPNA-less
    // build has no voices to fill, so it compiles no loader at all.
#ifdef ENABLE_OPNA
    uint32_t rhythm_done = rhythm_load();
#endif

    scsi_init();
    HB_MARK(0x44); // init done, releasing the guest

    *SOFT_GUEST_HOLD = 0;

    // Arm the timer and enable only its interrupt (bit 0); the fault interrupts stay
    // masked so an illegal instruction still traps rather than looping in irq().
    vkb_irq_fast[3] = TIMER_PERIOD; // the fast path re-arms with this
    timer_start(TIMER_PERIOD);
    irq_mask(0xFFFFFFFEu);

    // Images are deferload (optional, menu-picked at will), so mount lazily on a drive's
    // first non-zero size, and again on each rebind-toggle flip: fdd_mount's eject/insert
    // re-arms floppy.v's media-change line, the only signal a same-size swap gives. All
    // three sizes come from the dataslot-update event (core_top latches it per slot), so
    // a drive stays empty until the user picks an image in the menu this session -- the
    // datatable's entry for a disk slot is the Pocket's persisted last pick, refilled at
    // every launch with no bind behind it, and must not mount anything.
    uint32_t mounted_fdd[2] = { 0, 0 };
    uint32_t fdd_tries[2] = { 0, 0 };
    uint32_t mounted_hdd = 0;
    uint32_t hdd_tries = 0;
    uint32_t settings_sized = 0;        // Settings size declared in the datatable yet
    uint32_t rebind_seen = *FDD_REBIND; // last-seen rebind toggles

    HB_MARK(0x45); // guest released, first loop pass next
    for (;;) {
        HB_TICK(hb_tog++);
        // Declare the Settings size once the datatable is populated (retried because the
        // softcore may run before the host has written the table).
        if (!settings_sized) {
            settings_sized = slot_declare_size(SETTINGS_SLOT_ID, SETTINGS_SLOT_BYTES);
        }
#ifdef ENABLE_OPNA
        if (!rhythm_done) {
            rhythm_done = rhythm_load();
        }
        rhythm_service();
#endif

        uint32_t rebind = *FDD_REBIND;
        for (uint32_t d = 0; d < 2; d++) {
            if ((rebind ^ rebind_seen) & (d ? FDD1_REBIND_BIT : FDD0_REBIND_BIT)) {
                // A re-bind (a swap, or a pick of nothing): the old image goes
                // now, and the new one mounts below once its size reads stable.
                fdd_unbind(d);
                mounted_fdd[d] = 0;
                fdd_tries[d] = 0;
            }
            if (!mounted_fdd[d]) {
                uint32_t sectors = stable_size(d ? FDD1_DISK_SIZE : FDD0_DISK_SIZE);
                if (sectors != 0) {
                    HB_MARK(d ? 0x4A : 0x46);
                    // Retried like the hard disk below: an unreadable header
                    // must not mount as a raw image.
                    fdd_used = 1;
                    if (fdd_mount(d, sectors) || ++fdd_tries[d] >= MOUNT_TRIES) {
                        mounted_fdd[d] = 1;
                    }
                    HB_MARK(d ? 0x76 : 0x75);
                }
            }
        }
        fdd_requests(); // the OSD's eject / insert
        if ((rebind ^ rebind_seen) & HDD0_REBIND_BIT) {
            // A re-bind (a swap, or a pick of nothing): drop the old image now
            // and mount the new one below once its size reads stable.
            scsi_unmount();
            mounted_hdd = 0;
            hdd_tries = 0;
        }
        rebind_seen = rebind;

        if (!mounted_hdd) {
            HB_MARK(0x7C);
            // The whole file: scsi_mount reads an NHD/HDI/VHD header off its
            // front and checks the header's arithmetic against the size.
            uint32_t bytes = stable_size(HDD0_DISK_SIZE);
            if (bytes >= SECTOR_BYTES) {
                HB_MARK(0x49);
                // A failed header read is retried on later passes rather
                // than mounted as a flat image (see scsi_probe); after
                // MOUNT_TRIES the disk stays absent instead.
                if (scsi_mount(bytes) || ++hdd_tries >= MOUNT_TRIES)
                    mounted_hdd = 1;
            }
        }

        // Both polls walk the CHIPSET management bus, which arbitrates with
        // the guest cycle-by-cycle -- on the metal this fires tens of
        // thousands of holds a second through the whole boot, and no bench
        // models it (the benches have no softcore). With nothing mounted
        // there is nothing to poll: gate the traffic on a disk being present,
        // and a diskless boot runs with the guest bus entirely its own.
        // This pass polls everyone, so the next yield is a millisecond out.
        svc_yield_due = svc_rdcycle() + SVC_YIELD_CYCLES;
        if (fdd_used) {
            fdd_poll();
        }
        gdc_poll();
        // scsi_poll stays unconditional: the option ROM posts TEST UNIT READY
        // at POST whether or not an image is mounted, and every post toggles
        // cmd_req -- a toggle nobody acks leaves scsi_request (and so the
        // disk lamp) high forever, which is exactly what a diskless boot
        // showed. When idle the poll is a single register read; when no image
        // is fitted the service answers NOT READY, which also frees the guest
        // from each probe's timeout wait.
        scsi_poll();
        settings_service(); // persist any OSD changes into the save window
#ifdef DBG_HB
        if (!(hb_tog & 0xFF))
            HB_MARK(0x55);   // loop-alive breadcrumb, ~a couple keys/sec
#endif

        // No idle spacing: every poll above goes through the softcore's own
        // register files (the mgmt mailbox is a dedicated port on
        // PERIPHERALS, not a guest-bus cycle), so an idle pass costs the
        // guest nothing and a sleep only stretches whatever is in flight.
        // Between a sector drain and the controller's next request the
        // request line is low for ~1 ms -- a slept pass used to sit out
        // that whole window, and at 40000 iterations the "spacing" was
        // ~100 ms per idle pass, several times a real 2HD sector period.
    }

    return 0;
}

// Timer interrupt handler: re-arm the timer, service the OSD, and return the saved
// context unchanged.
uint32_t *irq(uint32_t *regs, uint32_t irq_bits)
{
    (void) irq_bits;
    timer_start(TIMER_PERIOD);
    vkb_ui_tick();
    return regs;
}
