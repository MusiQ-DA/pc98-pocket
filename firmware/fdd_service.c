// Floppy service loop for the PicoRV32 disk softcore.
//
// The controller (floppy.v) raises a request whenever it needs to move a sector,
// and this code answers it over the management bus. A read request: fetch the LBA
// and drive, pull that sector from the selected drive's image dataslot into the
// bridge RAM over the APF target-dataslot handshake, then stream the 512 bytes into
// the controller's management FIFO. A write request is the mirror: drain the 512
// bytes the controller has queued in that FIFO into the bridge RAM, then persist
// them to the dataslot. Each pass moves one sector and runs again while the request
// holds.
//
// Written sectors reach the SD file through target-dataslot writes.
//
// The geometry table and the register protocol follow MiSTer's x86 support
// (Main_MiSTer support/x86/x86.cpp), retargeted from the HPS to this softcore.

#include "settings_ui.h"
#include "softcpu_regs.h"
#include "svc.h"

// One management-bus write: latch drive + register + 16-bit data, then trigger.
static void mgmt_write(uint32_t drive, uint32_t reg, uint32_t data)
{
    *FDD_MGMT_ADDR = (drive << 4) | (reg & 0xF);
    *FDD_MGMT_WDATA = data & 0xFFFF;
    *FDD_MGMT_TRIG = FDD_MGMT_WR;
}

// One management-bus read: trigger, then return the captured value. The trigger
// and the readback are separate instructions, so the single-cycle bus strobe and
// its capture have completed by the time the readback executes.
static uint32_t mgmt_read(uint32_t drive, uint32_t reg)
{
    *FDD_MGMT_ADDR = (drive << 4) | (reg & 0xF);
    *FDD_MGMT_TRIG = FDD_MGMT_RD;
    return *FDD_MGMT_RDATA & 0xFFFF;
}

// The sector length each drive was mounted with, in words, keyed by drive so
// the sector movers below know how much to move. The controller's request
// carries a drive bit; its FIFO is one per chip, so only the length is
// drive-keyed.
static uint32_t fdd_sector_words[2] = { 128, 128 };

// Where drive X's raw image starts inside its file: zero, or the header an
// FDI wraps it in (see fdd_probe_fdi).
static uint32_t fdd_base[2] = { 0, 0 };

// The geometry a wrapped image (FDI or D88) declared for the mounted
// media, in {spt, cyls, heads, is_1024} -- zero spt means the image is a
// plain raw stream and fdd_mount falls back to the size table. The
// header's geometry wins because the size table only knows the standard
// formats: a 15-sector 2HD or 16-sector BASIC disk lands on the wrong
// row by sector count.
static uint32_t fdd_img_geom[2][4];

// Set when the mounted image is a D88 (track-offset table + per-sector
// headers): fdd_poll then maps LBAs through d88_offset instead of the
// raw base + lba*width arithmetic.
static uint8_t fdd_d88[2];
static uint8_t fdd_d88_wp[2];

// The sector count the controller was given: the end of the media for prefetch.
static uint32_t fdd_total[2];

// What a format probe found. "Could not read the header" is not "not this
// format": treating it as such mounted a wrapped image raw, its header served
// as sector data and open to writes.
enum { PROBE_NO, PROBE_YES, PROBE_REFUSE, PROBE_FAIL };

// Sequential-read prefetch: after a read is served, LBA+1 is staged into the
// bridge RAM's words 512-767 while the guest drains. A hit
// skips the whole dataslot round trip; a miss just fetches normally. The tag
// must be dropped on mount and on any write -- the guest may have rewritten
// the very sector the buffer holds. There is ONE buffer for the two drives, so
// the tag names the drive as well.
#define PREF_WORD 512u
#define PREF_BYTE (PREF_WORD * 4u)
#define PREF_TAG(drive, lba) (((drive) << 16) | (lba))
static uint32_t pref_tag = ~0u;

// Where a sector is staged in the bridge RAM. A 512-byte sector fits words
// 0-127, under the Settings window (words 128-255, the slot's 0x60000200);
// a 1024-byte 2HD sector there would run through that window, so it is
// staged at words 256-511 instead -- otherwise a read clobbers the settings
// APF later saves, and a write persists whatever settings_service last put
// in the window as the sector's second half.
static uint32_t stage_word(uint32_t drive)
{
    return fdd_sector_words[drive] > SECTOR_WORDS ? 256u : 0u;
}

// FDI (the T98/np21w family's format): a 0x20-byte header in front of the raw
// image -- {dummy, fddtype, headersize, fddsize, sectorsize, sectors,
// surfaces, cylinders}, little-endian words (np21w diskimage/fd/fdd_xdf.c).
// The slot's sector count cannot tell it from raw -- the header is under one
// sector -- so the mount reads the first 32 bytes and believes the header's
// own arithmetic: headersize + sectorsize*sectors*surfaces*cylinders must
// land within a sector of the size the slot reported.
static int fdd_probe_fdi(uint32_t drive, uint32_t sectors)
{
    uint32_t slot = drive ? FDD1_SLOT_ID : FDD0_SLOT_ID;
    fdd_base[drive] = 0;
    if (sectors < 4) {
        return PROBE_NO;              // nothing that small is an FDI
    }
    if (!tds_transfer(slot, 0, FDD_TDS_READ, 32)) {
        return PROBE_FAIL;
    }
    uint32_t w[8];
    *FDD_BRAM_ADDR = 0;
    for (int i = 0; i < 8; i++) {
        w[i] = *FDD_BRAM_RDATA;       // word i = file bytes 4i..4i+3
    }
    // Virtual98's .fdd ("VFD1.0x"): a per-sector pointer table this service
    // does not walk. Its size would pass for a raw 2HD image.
    if (w[0] == 0x31444656u && (w[1] & 0xFFu) == '.') {
        return PROBE_REFUSE;
    }
    uint32_t hsize = w[2];            // headersize
    uint32_t ssize = w[4];            // sectorsize
    uint32_t spt    = w[5];           // sectors per track
    uint32_t surf   = w[6];           // surfaces
    uint32_t cyl    = w[7];           // cylinders
    uint32_t raw    = ssize * spt * surf * cyl;
    uint32_t file   = sectors * 512;  // the slot's size, truncated to sectors
    fdd_img_geom[drive][0] = 0;
    if (hsize >= 0x20 && hsize <= 0x1000
        && ssize >= 128 && ssize <= 4096
        && spt >= 1 && spt <= 255
        && surf == 2 && cyl >= 1 && cyl <= 127
        && raw + hsize > file - 1024 && raw + hsize < file + 1024) {
        // The controller serves 512- and 1024-byte sectors only; anything else
        // would be read, and written, at the wrong stride.
        if (ssize != 512 && ssize != 1024) {
            return PROBE_REFUSE;
        }
        fdd_base[drive] = hsize;
        fdd_img_geom[drive][0] = spt;
        fdd_img_geom[drive][1] = cyl;
        fdd_img_geom[drive][2] = surf;
        fdd_img_geom[drive][3] = (ssize == 1024) ? 1 : 0;
        return PROBE_YES;
    }
    return PROBE_NO;
}

// D88 (the emulator family's tagged format): a 0x2B0 header -- 0x20 bytes
// of name/type/size, then 164 track-base offsets -- followed by track
// blobs, each a run of 16-byte sector headers {c,h,r,n,count,...} glued
// to their data (np21w diskimage/fd/fdd_head_d88.h). Tracks index as
// cyl*2 + head, which is exactly what the controller's CHS->LBA walk
// produces, so lba/spt is the track slot and lba%spt+1 the R to find.
#define FDD_IO_TRIES 3      // attempts at a transfer before the guest hears of it
#define D88_TRACKS   164
#define D88_HDRSIZE  (0x20 + D88_TRACKS * 4)
#define D88_HDRSIZE_160 (0x20 + 160 * 4)   // the older table, four tracks shorter
#define D88_SECHDR   16
#define D88_CACHE_SPT 32   // sector IDs the offset cache can name
#define D88_WALK_MAX  40   // headers np21w looks at on one track

// Fetch `bytes` from a byte offset into the bridge RAM. Thin wrapper so the
// D88 walkers read headers and data through one path.
static int fdd_read_at(uint32_t drive, uint32_t off, uint32_t bytes)
{
    return tds_transfer(drive ? FDD1_SLOT_ID : FDD0_SLOT_ID, off,
                        FDD_TDS_READ, bytes);
}

// Probe the mounted image for a D88 header. The format has no magic, so the
// check is structural: fd_size must fit the file, the lowest track pointer must
// sit exactly past the header, and every populated track must point inside the
// disk. A file longer than fd_size holds several disks back to back; the first
// one is mounted, as np21w does. On success fdd_img_geom is filled from the
// image's own records (the first populated track's sector count and N, the
// table's last used cylinder), which -- like the FDI path -- beats guessing from
// the byte count.
struct d88_scan {
    uint32_t limit;              // fd_size: every pointer must be below it
    uint32_t first;              // the lowest pointer
    int last, odd;
};

// Take in table entry idx; zero if it cannot be a D88 pointer.
static int d88_scan_entry(struct d88_scan *d, int idx, uint32_t t)
{
    if (!t) {
        return 1;                // unformatted track
    }
    if (t < D88_HDRSIZE_160 || t >= d->limit) {
        return 0;
    }
    if (t < d->first) {
        d->first = t;
    }
    d->last = idx;               // the walk is in index order
    d->odd |= idx & 1;
    return 1;
}

static int fdd_probe_d88(uint32_t drive, uint32_t sectors)
{
    uint32_t file = sectors * 512;
    fdd_d88[drive] = 0;
    fdd_d88_wp[drive] = 0;
    fdd_base[drive] = 0;          // no raw base unless an FDI probe sets it
    fdd_img_geom[drive][0] = 0;   // no wrapped geometry unless a probe sets it
    if (sectors < 2) {
        return PROBE_NO;          // shorter than the header
    }
    // The staging area under the settings window is 512 bytes, so the 688-byte
    // header lands in two reads: 512 B at 0 covers the name/type/size fields
    // plus track entries 0-119, the remaining 176 B at 0x200 the rest. Both are
    // streamed off the RAM rather than buffered: the firmware stack has no room
    // for a 688-byte copy.
    if (!fdd_read_at(drive, 0, 512)) {
        return PROBE_FAIL;
    }
    HB_MARK(0x71);
    struct d88_scan d = { 0, ~0u, 0, 0 };
    uint32_t protect = 0;
    *FDD_BRAM_ADDR = 0;
    for (int i = 0; i < 128; i++) {
        uint32_t t = *FDD_BRAM_RDATA;
        if (i == 6) {
            protect = t;                 // bytes 0x18-0x1B (protect = 0x1A)
        } else if (i == 7) {
            d.limit = t;                 // bytes 0x1C-0x1F, fd_size
            if (t <= D88_HDRSIZE_160 || t >= file + 512) {
                return PROBE_NO;
            }
        } else if (i >= 8 && !d88_scan_entry(&d, i - 8, t)) {
            return PROBE_NO;
        }
    }
    if (d.first != D88_HDRSIZE && d.first != D88_HDRSIZE_160) {
        return PROBE_NO;                 // no track, or not a pointer table
    }
    // With the short table, entries 160-163 are already track data.
    int entries = d.first == D88_HDRSIZE ? D88_TRACKS : 160;
    if (!fdd_read_at(drive, 0x200, 176)) {
        return PROBE_FAIL;
    }
    HB_MARK(0x72);
    *FDD_BRAM_ADDR = 0;
    for (int idx = 120; idx < entries; idx++) {
        if (!d88_scan_entry(&d, idx, *FDD_BRAM_RDATA)) {
            return PROBE_NO;
        }
    }
    // The first track's first sector header supplies spt and the media's N.
    if (!fdd_read_at(drive, d.first, D88_SECHDR)) {
        return PROBE_FAIL;
    }
    HB_MARK(0x73);
    *FDD_BRAM_ADDR = 0;
    uint32_t h0 = *FDD_BRAM_RDATA;
    uint32_t h1 = *FDD_BRAM_RDATA;
    uint32_t n       = (h0 >> 24) & 0xFF;
    uint32_t trk_spt = h1 & 0xFFFF;      // sectors-in-track count
    if (!trk_spt || trk_spt > D88_WALK_MAX) {
        return PROBE_NO;
    }
    if ((n != 2 && n != 3) || trk_spt > D88_CACHE_SPT) {
        return PROBE_REFUSE;             // a D88, but not at a width served here
    }
    fdd_d88[drive] = 1;
    fdd_d88_wp[drive] = (protect & 0x00100000) ? 1 : 0;  // protect bit4, byte 0x1A
    fdd_img_geom[drive][0] = trk_spt;
    // Double-sided media runs tracks cyl*2+head; a D88 can mark a disk
    // single-sided by leaving every odd slot empty.
    fdd_img_geom[drive][1] = d.last / 2 + 1;
    fdd_img_geom[drive][2] = d.odd ? 2 : 1;
    fdd_img_geom[drive][3] = (n == 3) ? 1 : 0;
    return PROBE_YES;
}

// Resolve an LBA to a data byte offset in a D88 image: the track's base from
// the table, then a walk of the sector headers. As in np21w's searchsector_d88
// a sector is the FIRST header whose C, H, R and N all match -- a protected
// track repeats an R under a different C or N -- and the walk covers the
// track's own header count, which can exceed track 0's. A stored length other
// than the mounted width is no match either: writing it would run into the next
// header. Returns 0 for a sector that is not on the track, D88_FAIL when the
// card could not be read (nothing is cached then, so a retry walks again).
//
// Per-drive cache of the last-walked track's resolved offsets, indexed by
// r-1: the header walk costs a host round trip per sector header, so a
// sequential reader re-pays ~spt transfers per sector without it. Entries
// are zero for IDs not present on the track; the tag also fails fast on a
// remount because every image walk starts cold.
#define D88_FAIL (~0u)
static uint32_t d88_cache_trk[2] = { ~0u, ~0u };
static uint32_t d88_cache_off[2][D88_CACHE_SPT];

static uint32_t d88_offset(uint32_t drive, uint32_t lba)
{
    uint32_t spt = fdd_img_geom[drive][0];
    if (!spt || spt > D88_CACHE_SPT) {
        return 0;
    }
    uint32_t trk = 0, l = lba;
    while (l >= spt) {                    // mul-only softcore: subtract-loop
        l -= spt;
        trk++;
    }
    if (d88_cache_trk[drive] != trk) {
        // The table is indexed cyl*2 + head. The controller counts a
        // single-sided disk's tracks without the empty side.
        uint32_t slot = fdd_img_geom[drive][2] == 1 ? trk * 2 : trk;
        if (slot >= D88_TRACKS) {
            return 0;
        }
        d88_cache_trk[drive] = ~0u;      // claim only after the walk
        for (uint32_t i = 0; i < D88_CACHE_SPT; i++) {
            d88_cache_off[drive][i] = 0;
        }
        if (!fdd_read_at(drive, 0x20 + slot * 4, 4)) {
            return D88_FAIL;
        }
        *FDD_BRAM_ADDR = 0;
        uint32_t pos = *FDD_BRAM_RDATA;
        uint32_t width = fdd_sector_words[drive] * 4;
        // c, h and n as the header's first word holds them, r left out.
        uint32_t want = (slot >> 1) | ((slot & 1) << 8)
                      | ((fdd_img_geom[drive][3] ? 3u : 2u) << 24);
        uint32_t count = pos ? 1 : 0;    // the first header has the real one
        for (uint32_t i = 0; i < count; i++) {
            if (!fdd_read_at(drive, pos, D88_SECHDR)) {
                return D88_FAIL;
            }
            *FDD_BRAM_ADDR = 0;
            uint32_t h0 = *FDD_BRAM_RDATA;   // bytes 0-3: c, h, r, n
            uint32_t h1 = *FDD_BRAM_RDATA;   // bytes 4-7: count, mfm, del, stat
            *FDD_BRAM_RDATA;                 // bytes 8-11: stat tail, seektime, rsv
            uint32_t h3 = *FDD_BRAM_RDATA;   // bytes 12-15: rsv, rpm, size
            uint32_t r     = (h0 >> 16) & 0xFF;
            uint32_t dsize = (h3 >> 16) & 0xFFFF;
            if (!i) {
                count = h1 & 0xFFFF;
                if (count > D88_WALK_MAX) {
                    count = D88_WALK_MAX;
                }
            }
            if ((h0 & 0xFF00FFFFu) == want && dsize == width
                && r >= 1 && r <= spt && !d88_cache_off[drive][r - 1]) {
                d88_cache_off[drive][r - 1] = pos + D88_SECHDR;
            }
            if (dsize > 16384) {
                break;                   // corrupt walk, stop
            }
            pos += D88_SECHDR + dsize;
        }
        d88_cache_trk[drive] = trk;
    }
    return d88_cache_off[drive][l];
}


// The bridge RAM holds the sector little-endian, so the low byte of each word is
// the earlier file byte. The FIFO register address is set once for the whole run.
// The length is the mounted media's sector width -- 512 bytes for every format
// but a PC-98 2HD, whose sectors are 1024.
// A 1024-byte sector takes ~8.5 ms to stream, so it yields (svc.h) every 32
// words -- but only when it is staged at word 256 or above: SCSI's sectors
// land in words 0-127, and a 512-byte sector staged there could be
// overwritten under it. The two pointers the other services also drive are
// re-latched after a yield.
static void push_sector(uint32_t drive, uint32_t woff)
{
    *FDD_BRAM_ADDR = woff;
    *FDD_MGMT_ADDR = (drive << 4) | FMGMT_FIFO;
    for (int i = 0; i < (int) fdd_sector_words[drive]; i++) {
        if (woff >= 256u && i && !(i & 31)) {
            svc_maybe_yield(SVC_FDD);
            *FDD_BRAM_ADDR = woff + (uint32_t) i;
            *FDD_MGMT_ADDR = (drive << 4) | FMGMT_FIFO;
        }
        uint32_t w = *FDD_BRAM_RDATA;
        for (int b = 0; b < 4; b++) {
            *FDD_MGMT_PUSH = (w >> (b * 8)) & 0xFF;
        }
    }
}

// Copy the sector the controller has queued for a write out of its FIFO into the
// bridge RAM, in order. Mirror of push_sector: the first byte popped is the
// earliest file byte, so it lands in the low byte of the first RAM word. Length
// is the media's sector width, as above.
//
// The last byte is only looked at. The controller takes an empty FIFO as "the
// sector is on the disk", so it is popped (fifo_release) once the image has it.
static void pull_fifo(uint32_t drive)
{
    *FDD_BRAM_ADDR = stage_word(drive);
    *FDD_MGMT_ADDR = (drive << 4) | FMGMT_FIFO;
    uint32_t words = fdd_sector_words[drive];
    for (uint32_t i = 0; i < words; i++) {
        uint32_t w = 0;
        for (uint32_t b = 0; b < 4; b++) {
            if (b == 3 && i == words - 1) {
                *FDD_MGMT_ADDR = (drive << 4) | FMGMT_SERVE;
            }
            *FDD_MGMT_TRIG = FDD_MGMT_RD;
            w |= (*FDD_MGMT_RDATA & 0xFF) << (b * 8);
        }
        *FDD_BRAM_WDATA = w;
    }
}

static void fifo_release(uint32_t drive)
{
    (void) mgmt_read(drive, FMGMT_FIFO);
}

// Standard PC floppy geometries, largest first; the first whose sector count the
// image meets wins. Matches the size thresholds MiSTer's x86 support uses.
struct fdd_geom {
    uint32_t min_sectors;
    uint32_t cyls;
    uint32_t spt;
    uint32_t heads;
    uint32_t is_1024;   // sector length: 512 << this, from the format's N
};

// The PC-98's own formats. A 2HD disk is 77 cylinders, 8 sectors, 2 heads of
// 1024 bytes (N=3) = 1232 KB; a 2DD is 80/8/2 of 512s = 640 KB (with a
// 9-sector 720 KB variant). 1.44 MB is a later PC-9821 format, listed ahead of
// 2HD because its sector count is higher -- each row's count is computed from
// its own sector width, so the ordering picks the right row for every size
// that exists. An 80/15/2 table would answer 1.2 MB for a
// 1232 KB image, which no PC-98 disk is.
static const struct fdd_geom fdd_geoms[] = {
    { 2880, 80, 18, 2, 0 }, // 1.44 MB (PC-9821)
    { 2464, 77,  8, 2, 1 }, // 2HD 1232 KB -- the standard PC-98 disk, N=3
    { 2400, 80, 15, 2, 0 }, // 2HC 1.2 MB, 512-byte sectors
    { 1440, 80,  9, 2, 0 }, // 2DD 720 KB
    { 1280, 80,  8, 2, 0 }, // 2DD 640 KB
    {    0, 80,  8, 2, 0 }, // anything smaller: 2DD shape, sized by the image
};

// Crude busy-wait, long enough to separate the eject from the insert below.
static void spin(uint32_t n)
{
    for (volatile uint32_t i = 0; i < n; i++) {
    }
}

// The drives' media state, for the OSD's Floppy rows. `sectors` is the last
// image mounted (0 = never), `inserted` is whether the controller is being
// told the media is there. An eject only clears PRESENT and keeps the size,
// so the OSD can put the same image back without the Pocket menu.
static uint32_t fdd_sectors[2];
static uint8_t  fdd_inserted[2];

// The mounted image's identity for the per-disk settings table
// (settings_ui.c). The bridge never sees the picked file's name, so the disk's
// own bytes stand in: a 32-bit FNV-1a over the first and the middle 512-byte
// block of the raw image, folded with the sector count. The IPL alone would
// collide across same-format DOS disks, and any single sector could be one a
// save game rewrites -- two spread samples keep both failures rare. 0 is the
// "no disk" sentinel to the settings side and is returned only when a sample
// could not be read: a hash without it would name some other disk.
static uint32_t fdd_image_hash(uint32_t drive, uint32_t sectors)
{
    uint32_t h = 2166136261u; // FNV-1a offset basis; the prime is a zmmul mul
    h ^= sectors;
    h *= 16777619u;
    uint32_t bytes = sectors * SECTOR_BYTES;
    for (uint32_t s = 0; s < 2; s++) {
        if (s && bytes < 2 * SECTOR_BYTES) {
            break; // a one-sector image has only the one block to sample
        }
        uint32_t off = fdd_base[drive]
                     + (s ? ((bytes >> 1) & ~(SECTOR_BYTES - 1u)) : 0);
        int tries = FDD_IO_TRIES;
        while (!fdd_read_at(drive, off, SECTOR_BYTES)) {
            if (!--tries) {
                return 0;
            }
        }
        *FDD_BRAM_ADDR = 0;
        for (int i = 0; i < SECTOR_WORDS; i++) {
            uint32_t w = *FDD_BRAM_RDATA;
            h ^= w & 0xFF;         h *= 16777619u;
            h ^= (w >> 8) & 0xFF;  h *= 16777619u;
            h ^= (w >> 16) & 0xFF; h *= 16777619u;
            h ^= w >> 24;          h *= 16777619u;
        }
    }
    return h ? h : 1;
}

// The media state the controller sees: no disk, nothing remembered.
static void fdd_drop(uint32_t drive)
{
    mgmt_write(drive, FMGMT_PRESENT, 0);
    fdd_inserted[drive] = 0;
    fdd_sectors[drive] = 0;
    pref_tag = ~0u;
}

// Derive a drive's geometry from its image size (in sectors) and push it to the
// controller, ejecting first so the controller flags a media change, then marking
// the media present and writable. drive selects the controller's drive A (0) or B
// (1) via the management-bus drive bit. Zero when the header could not be read:
// the drive is left empty and the caller tries again. An image whose format this
// machine cannot serve is settled too -- as an empty drive.
int fdd_mount(uint32_t drive, uint32_t sectors)
{
    // D88 first: its checks (fd_size, the track pointer table) are
    // structural and strong, and an FDI's own arithmetic could otherwise
    // pass on a D88's header words. FDI runs only for non-D88 images.
    d88_cache_trk[drive] = ~0u;
    pref_tag = ~0u;
    HB_MARK(0x61);
    int probe = fdd_probe_d88(drive, sectors);
    HB_MARK(0x66);
    if (probe == PROBE_NO) {
        probe = fdd_probe_fdi(drive, sectors); // sets fdd_base+geometry for an FDI
    }
    HB_MARK(0x69);
    if (probe == PROBE_FAIL || probe == PROBE_REFUSE) {
        fdd_drop(drive);
        return probe == PROBE_REFUSE;
    }
    struct fdd_geom fdi = { 0, fdd_img_geom[drive][1], fdd_img_geom[drive][0],
                            fdd_img_geom[drive][2], fdd_img_geom[drive][3] };
    const struct fdd_geom *g = &fdi;
    if (!fdi.spt) {
        g = &fdd_geoms[0];
        for (int i = 0; i < (int) (sizeof(fdd_geoms) / sizeof(fdd_geoms[0])); i++) {
            if (sectors >= fdd_geoms[i].min_sectors) {
                g = &fdd_geoms[i];
                break;
            }
        }
    }

    mgmt_write(drive, FMGMT_PRESENT, 0);
    spin(100000);
    mgmt_write(drive, FMGMT_CYLS, g->cyls);
    mgmt_write(drive, FMGMT_SPT, g->spt);
    fdd_total[drive] = g->cyls * g->spt * g->heads;
    mgmt_write(drive, FMGMT_TOTAL, fdd_total[drive]);
    mgmt_write(drive, FMGMT_HEADS, g->heads);
    // The controller keys its FIFO-full threshold and the N of a READ ID off
    // this, and the sector movers below key their byte count off the same
    // table row, so both always agree with what the media was declared to be.
    mgmt_write(drive, FMGMT_SECSIZE, g->is_1024);
    fdd_sector_words[drive] = g->is_1024 ? 256 : 128;
    mgmt_write(drive, FMGMT_WRPROT, fdd_d88_wp[drive]);
    mgmt_write(drive, FMGMT_PRESENT, 1);
    fdd_sectors[drive] = sectors;
    fdd_inserted[drive] = 1;
    HB_MARK(0x6B);
    if (!drive) {
        // Drive A's image picks the settings profile: mount applies the disk's
        // own saved settings (or the global set), unbind returns to global.
        settings_disk_mounted(fdd_image_hash(drive, sectors));
    }
    HB_MARK(0x6C);
    return 1;
}

// The OSD's Floppy rows run in the timer IRQ, which can land in the middle of a
// sector transfer, and an eject or a mount drives the same management, bridge
// RAM and dataslot registers. So the rows only post what they want and the main
// loop does it between services, the way scsi_eject works.
enum { FDD_REQ_NONE, FDD_REQ_EJECT, FDD_REQ_INSERT };
static volatile uint8_t fdd_req[2];
static uint8_t fdd_req_tries[2];

// Eject: the controller stops reporting media, so the guest sees NOT READY
// (and the change line for the next insert). The image size is remembered.
void fdd_eject(uint32_t drive)
{
    if (drive < 2 && fdd_is_inserted(drive)) {
        fdd_req[drive] = FDD_REQ_EJECT;
    }
}

// Insert: put the remembered image back. A drive that has never been mounted
// has nothing to put in; the Pocket menu's data slot is the way in for that.
void fdd_insert(uint32_t drive)
{
    if (drive < 2 && !fdd_is_inserted(drive) && fdd_sectors[drive]) {
        fdd_req[drive] = FDD_REQ_INSERT;
    }
}

void fdd_requests(void)
{
    for (uint32_t d = 0; d < 2; d++) {
        uint8_t req = fdd_req[d];
        if (req == FDD_REQ_EJECT && fdd_inserted[d]) {
            mgmt_write(d, FMGMT_PRESENT, 0);
            fdd_inserted[d] = 0;
            pref_tag = ~0u;
        } else if (req == FDD_REQ_INSERT && !fdd_inserted[d]) {
            uint32_t sectors = fdd_sectors[d];
            if (!fdd_mount(d, sectors) && ++fdd_req_tries[d] < 16u) {
                fdd_sectors[d] = sectors; // unreadable: keep the image and retry
                continue;
            }
        }
        fdd_req_tries[d] = 0;
        if (fdd_req[d] == req) {
            fdd_req[d] = FDD_REQ_NONE;
        }
    }
}

// Unbind: eject and forget the image so insert cannot bring it back. The
// dataslot keeps its bytes -- only a host rebind mounts the drive again.
void fdd_unbind(uint32_t drive)
{
    if (drive > 1) {
        return;
    }
    fdd_req[drive] = FDD_REQ_NONE;
    fdd_drop(drive);
    if (!drive) {
        settings_disk_mounted(0); // no image: the settings context is global again
    }
}

// What the OSD shows: a posted request counts as done.
int fdd_is_inserted(uint32_t drive)
{
    if (drive > 1) {
        return 0;
    }
    uint8_t req = fdd_req[drive];
    return req ? req == FDD_REQ_INSERT : fdd_inserted[drive];
}

uint32_t fdd_mounted_sectors(uint32_t drive)
{
    return drive < 2 ? fdd_sectors[drive] : 0;
}

// Answer one pending controller request. Register 0 reports the active request's
// drive in bit 15 and the LBA in the low bits, so it selects which image dataslot
// the sector is moved to or from. A read pulls the sector from that dataslot and
// streams it to the controller FIFO; a write drains the FIFO and persists it to that
// dataslot. The reg-0 read and the FIFO are drive-agnostic in floppy.v, so only the
// slot id and the sector width are keyed on the drive. Writes reach the SD file
// directly, so nothing else is needed here. A sector that cannot be served ends
// the command with an error: ND (0x04) when the image has no such sector -- what
// np21w answers, and what copy-protection checks look for -- and DE (0x20) when
// the card failed FDD_IO_TRIES times.
// POSTMON-visible counters, one per leg of a read request, so a stalled boot
// says which link died: SEEN polls that found the request up, PUSH sectors
// streamed into the controller fifo, ERR dataslot transfers that failed or
// timed out, LBA the last reg-0 (drive bit + lba), AFT the request bits still
// up right after a push (nonzero = the fifo never filled, or the next sector
// was already asked for).
#define FDC_ST1_ND 0x04u
#define FDC_ST1_DE 0x20u

// The file offset of a sector; 0 when a D88 has no such sector, D88_FAIL when
// the walk could not read the card. A raw image's LBA 0 legitimately sits at 0.
static uint32_t fdd_offset(uint32_t drv, uint32_t lba)
{
    return fdd_d88[drv] ? d88_offset(drv, lba)
                        : fdd_base[drv] + lba * (fdd_sector_words[drv] * 4);
}

// Move one sector between the image and the staging words. Returns 0, or the
// ST1 bits the command should end with.
static uint32_t fdd_move(uint32_t drv, uint32_t lba, uint32_t dir)
{
    for (int tries = 0; tries < FDD_IO_TRIES; tries++) {
        uint32_t off = fdd_offset(drv, lba);
        if (!off && fdd_d88[drv]) {
            return FDC_ST1_ND;
        }
        if (off != D88_FAIL
            && tds_transfer_to(drv ? FDD1_SLOT_ID : FDD0_SLOT_ID, off, dir,
                               fdd_sector_words[drv] * 4,
                               FDD_BRIDGE_BASE + stage_word(drv) * 4u)) {
            return 0;
        }
    }
    return FDC_ST1_DE;
}

uint32_t fdd_dbg_seen, fdd_dbg_pushed, fdd_dbg_err, fdd_dbg_lba, fdd_dbg_aft;
uint32_t fdd_dbg_gap;
static uint32_t gap_polls;

void fdd_poll(void)
{
    uint32_t req = *FDD_REQUEST;
    if (!req) {
        // Polls between services measure the BIOS's turnaround: a drained
        // sector re-asks within a few loops, a parked drain only after the
        // guest's own timeout, so the gap separates them by orders.
        gap_polls++;
        return;
    }
    fdd_dbg_gap = gap_polls;
    gap_polls = 0;
    HB_MARK(0x33);  // serving a controller request
    uint32_t reg0 = mgmt_read(0, FMGMT_PRESENT);
    uint32_t drv = (reg0 & FDD_LBA_DRIVE) ? 1 : 0;
    uint32_t lba = reg0 & FDD_LBA_MASK;
    uint32_t bytes = fdd_sector_words[drv] * 4;
    if (!fdd_inserted[drv]) {
        // The image went away under a command the controller had accepted.
        mgmt_write(drv, FMGMT_SERVE, FDC_ST1_ND);
    } else if (req & FDD_REQ_READ) {
        fdd_dbg_seen++;
        fdd_dbg_lba = reg0;
        uint32_t st1 = 0;
        if (pref_tag == PREF_TAG(drv, lba)) {
            // Staged during the previous sector's drain: push straight from
            // the prefetch half and skip the dataslot round trip entirely.
            push_sector(drv, PREF_WORD);
        } else if (!(st1 = fdd_move(drv, lba, FDD_TDS_READ))) {
            // Push only on a good read; a failed transfer (or a D88 walk that
            // found no such sector) must not stream stale bytes.
            push_sector(drv, stage_word(drv));
        }
        if (st1) {
            fdd_dbg_err++;
            mgmt_write(drv, FMGMT_SERVE, st1);
            return;
        }
        fdd_dbg_pushed++;
        fdd_dbg_aft = *FDD_REQUEST;
        HB_MARK(0x34);  // sector staged to fifo
        // Stage LBA+1 into the prefetch half while the guest drains. On a D88
        // the offset walk is free when it stays in the cached track.
        pref_tag = ~0u;
        uint32_t nl = lba + 1;
        if (nl < fdd_total[drv]) {
            uint32_t noff = fdd_offset(drv, nl);
            if (noff && noff != D88_FAIL
                && tds_transfer_to(drv ? FDD1_SLOT_ID : FDD0_SLOT_ID, noff, FDD_TDS_READ,
                                   bytes, FDD_BRIDGE_BASE + PREF_BYTE)) {
                pref_tag = PREF_TAG(drv, nl);
            }
            HB_MARK(0x35);  // prefetch staged
        }
    } else if (req & FDD_REQ_WRITE) {
        pref_tag = ~0u;
        // Everything else that lands in the staging words goes first: a D88's
        // header walk (the offset is cached after it) and an abandoned read
        // that is still on its way.
        uint32_t st1 = FDC_ST1_DE;
        uint32_t off = D88_FAIL;
        for (int tries = 0; tries < FDD_IO_TRIES && off == D88_FAIL; tries++) {
            off = fdd_offset(drv, lba);
        }
        if (!off && fdd_d88[drv]) {
            st1 = FDC_ST1_ND;
        } else if (off != D88_FAIL && tds_idle(DISK_SPIN_LIMIT)) {
            pull_fifo(drv);
            st1 = fdd_move(drv, lba, FDD_TDS_WRITE);
        }
        if (st1) {
            fdd_dbg_err++;
            mgmt_write(drv, FMGMT_SERVE, st1);
        } else {
            fifo_release(drv);
        }
    }
}
