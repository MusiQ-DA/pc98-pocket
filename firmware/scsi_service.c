// SPDX-License-Identifier: GPL-3.0-or-later
// SCSI (PC-9801-55) service for the PicoRV32 disk softcore.
//
// pc98_scsi.sv is only the board's register window: an indirect index at
// 0xCC0, a data register at 0xCC2 that post-increments it, and a byte port at
// 0xCC6 onto an 8 KB buffer. Writing the CMD register (index 0x18) toggles a
// request; everything after that happens here.
//
// This is a SCSI-1 direct-access target. The guest builds a command descriptor
// block in control registers 0x03 onwards -- SCSICTR_CDB in np21w's table --
// and this code reads it out, works against the HDD image dataslot, fills or
// drains the buffer and writes the status back. The bridge RAM and the
// target-dataslot engine are shared with the floppy path.
//
// Same division of labour np21w uses: its scsibios.res is `CB 90 90` entries
// plus a `55 AA` signature, about a kilobyte of nothing, with every command
// handled on the host side (cbus/scsicmd.c). A command interpreter in RTL was
// never affordable on a device at 91% ALM.
#include <stddef.h>
#include "softcpu_regs.h"
#include "svc.h"

// SCSI-1 group 0 and group 1 opcodes this target answers. Anything else gets
// CHECK CONDITION with ILLEGAL REQUEST, which is what a real target does and
// what lets the BIOS probe without hanging.
#define SCSI_TEST_UNIT_READY 0x00
#define SCSI_REZERO          0x01
#define SCSI_REQUEST_SENSE   0x03
#define SCSI_FORMAT_UNIT     0x04
#define SCSI_READ6           0x08
#define SCSI_WRITE6          0x0A
#define SCSI_SEEK6           0x0B
#define SCSI_INQUIRY         0x12
#define SCSI_MODE_SELECT6    0x15
#define SCSI_MODE_SENSE6     0x1A
#define SCSI_START_STOP      0x1B
#define SCSI_READ_CAPACITY   0x25
#define SCSI_READ10          0x28
#define SCSI_WRITE10         0x2A
#define SCSI_SEEK10          0x2B

// Status byte, index 0x17 on the board.
#define SCSI_GOOD            0x00
#define SCSI_CHECK_CONDITION 0x02

// Sense keys, byte 2 of the sense data.
#define SENSE_NO_SENSE       0x00
#define SENSE_NOT_READY      0x02
#define SENSE_ILLEGAL_REQ    0x05

// The CDB lives at control register 0x03 (np21w cbus/scsiio.tbl, SCSICTR_CDB).
#define CDB_BASE 0x03
#define CDB_MAX  12

static uint32_t scsi_sectors;      // image size in blocks; 0 = no disk
static uint32_t scsi_shift = 9;    // log2 of the block size: 8, 9 or 10
static uint32_t scsi_base;         // file byte offset of LBA 0 (past any header)
static uint32_t scsi_cyls;         // the geometry MODE SENSE pages 3/4 report:
static uint32_t scsi_heads;        //   the header's for an NHD/HDI/VHD image,
static uint32_t scsi_spt;          //   8 x 25 x (size / 200) for a flat one
static uint8_t  scsi_sense_key;
static uint8_t  scsi_asc;          // additional sense code
static int      scsi_ack;          // our copy of the request toggle
static uint32_t scsi_bytes;        // the mounted file's size, for the re-probe
static int      scsi_reprobe;      // mount-time classification is provisional
static volatile int scsi_eject_req; // OSD eject, taken up by the next scsi_poll

static void scsi_mgmt_write(uint32_t reg, uint32_t data)
{
    *FDD_MGMT_ADDR = SCSI_TARGET | (reg & 0xF);
    *FDD_MGMT_WDATA = data & 0xFFFF;
    *FDD_MGMT_TRIG = FDD_MGMT_WR;
}

static uint32_t scsi_mgmt_read(uint32_t reg)
{
    *FDD_MGMT_ADDR = SCSI_TARGET | (reg & 0xF);
    *FDD_MGMT_TRIG = FDD_MGMT_RD;
    return *FDD_MGMT_RDATA;
}

// Read the CDB. The index register auto-increments on every data access, so
// the index is set once and the block streams out -- the same property the
// guest relies on to write it.
static void scsi_get_cdb(uint8_t *cdb)
{
    scsi_mgmt_write(SMGMT_REGIDX, CDB_BASE);
    for (int i = 0; i < CDB_MAX; i++)
        cdb[i] = (uint8_t) (scsi_mgmt_read(SMGMT_REGDATA) & 0xFF);
}

// Put one byte into the data buffer at the current pointer. Callers rewind the
// pointer once and then stream, so the address is not re-sent per byte.
static inline void scsi_put(uint8_t v)
{
    scsi_mgmt_write(SMGMT_BUFDATA, v);
}

static inline uint8_t scsi_get(void)
{
    return (uint8_t) (scsi_mgmt_read(SMGMT_BUFDATA) & 0xFF);
}

static void scsi_rewind_write(void)  { scsi_mgmt_write(SMGMT_PTRCLR, 2); }
static void scsi_rewind_read(void)   { scsi_mgmt_write(SMGMT_PTRCLR, 1); }
static void scsi_buf_seek(uint32_t p){ scsi_mgmt_write(SMGMT_BUFPTR, p); }

static void scsi_complete(uint8_t status)
{
    scsi_mgmt_write(SMGMT_STATUS, status);
    // auxstatus bit 7 is the WD33C93's INT: the command is finished and there
    // is something to collect. The guest reads 0xCC0, which clears it.
    scsi_mgmt_write(SMGMT_AUXSTAT, 0x80);
}

static void scsi_fail(uint8_t key, uint8_t asc)
{
    scsi_sense_key = key;
    scsi_asc = asc;
    scsi_complete(SCSI_CHECK_CONDITION);
}

static void scsi_ok(void)
{
    scsi_sense_key = SENSE_NO_SENSE;
    scsi_asc = 0x00;
    scsi_complete(SCSI_GOOD);
}

// Move up to 512 bytes at file offset `at` from the image into the buffer. The
// dataslot lands them in the bridge RAM a 32-bit word at a time; the buffer
// takes bytes, little end first, so the image's byte order survives.
static int scsi_push(uint32_t at, uint32_t bytes)
{
    if (!tds_transfer(HDD0_SLOT_ID, at, FDD_TDS_READ, bytes))
        return 0;
    *FDD_BRAM_ADDR = 0;
    for (uint32_t i = 0; i < bytes >> 2; i++) {
        uint32_t w = *FDD_BRAM_RDATA;
        scsi_put((uint8_t) (w & 0xFF));
        scsi_put((uint8_t) ((w >> 8) & 0xFF));
        scsi_put((uint8_t) ((w >> 16) & 0xFF));
        scsi_put((uint8_t) ((w >> 24) & 0xFF));
    }
    HB_MARK(0x32);  // bram drained to scsi buffer
    return 1;
}

static int scsi_drain(uint32_t at, uint32_t bytes)
{
    // A read that timed out earlier may still land in the words filled here.
    if (!tds_idle(DISK_SPIN_LIMIT))
        return 0;
    *FDD_BRAM_ADDR = 0;
    for (uint32_t i = 0; i < bytes >> 2; i++) {
        uint32_t b0 = scsi_get();
        uint32_t b1 = scsi_get();
        uint32_t b2 = scsi_get();
        uint32_t b3 = scsi_get();
        *FDD_BRAM_WDATA = b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
    }
    return tds_transfer(HDD0_SLOT_ID, at, FDD_TDS_WRITE, bytes);
}

// The buffer is 8 KB, so a command moves at most sixteen 512-byte blocks (32 of
// 256 bytes, 8 of 1 KB). It goes in 512-byte pieces whatever the block size: a
// dataslot transfer costs about the same for 256 bytes as for 512. The option ROM
// splits anything larger itself; a longer request from a driver of its own is
// refused before any data moves -- a short transfer reported as GOOD would lose
// the rest of a write.
#define SCSI_MAX_BLOCKS (8192u >> scsi_shift)

static void scsi_do_read(uint32_t lba, uint32_t blocks)
{
    if (!scsi_sectors) { scsi_fail(SENSE_NOT_READY, 0x3A); return; }
    if (blocks == 0) { scsi_ok(); return; }
    if (blocks > SCSI_MAX_BLOCKS) { scsi_fail(SENSE_ILLEGAL_REQ, 0x24); return; }
    if (lba >= scsi_sectors || blocks > scsi_sectors - lba) {
        scsi_fail(SENSE_ILLEGAL_REQ, 0x21);   // LBA out of range
        return;
    }
    scsi_rewind_write();
    scsi_buf_seek(0);
    uint32_t at = scsi_base + (lba << scsi_shift);
    for (uint32_t left = blocks << scsi_shift; left; ) {
        uint32_t n = left < SECTOR_BYTES ? left : SECTOR_BYTES;
        if (!scsi_push(at, n)) {
            scsi_fail(SENSE_NOT_READY, 0x11); // unrecovered read error
            return;
        }
        HB_MARK(0x31);  // piece pushed
        at += n;
        left -= n;
        // Between pieces the bridge RAM and the dataslot engine are free and
        // nothing of ours is half-latched but the buffer pointer, which only
        // this service moves: let a waiting GDC draw or floppy sector in.
        svc_maybe_yield(SVC_SCSI);
    }
    scsi_rewind_read();
    scsi_ok();
}

static void scsi_do_write(uint32_t lba, uint32_t blocks)
{
    // The payload is already in the buffer and is drained from offset 0, so
    // the guest's write pointer goes back however this ends: left past a
    // refused payload, the next write would store the old one.
    scsi_rewind_write();
    if (!scsi_sectors) { scsi_fail(SENSE_NOT_READY, 0x3A); return; }
    if (blocks == 0) { scsi_ok(); return; }
    if (blocks > SCSI_MAX_BLOCKS) { scsi_fail(SENSE_ILLEGAL_REQ, 0x24); return; }
    if (lba >= scsi_sectors || blocks > scsi_sectors - lba) {
        scsi_fail(SENSE_ILLEGAL_REQ, 0x21);
        return;
    }
    scsi_buf_seek(0);
    uint32_t at = scsi_base + (lba << scsi_shift);
    for (uint32_t left = blocks << scsi_shift; left; ) {
        uint32_t n = left < SECTOR_BYTES ? left : SECTOR_BYTES;
        if (!scsi_drain(at, n)) {
            scsi_fail(SENSE_NOT_READY, 0x0C); // write error
            return;
        }
        at += n;
        left -= n;
        svc_maybe_yield(SVC_SCSI); // between pieces, as the read does
    }
    scsi_ok();
}

static void scsi_do_inquiry(uint32_t alloc)
{
    static const char vendor[8]  = {'N','E','C',' ',' ',' ',' ',' '};
    static const char product[16] = {'P','C','-','9','8',' ','H','D',
                                     'D',' ',' ',' ',' ',' ',' ',' '};
    static const char rev[4] = {'1','.','0','0'};
    uint8_t d[36];
    for (int i = 0; i < 36; i++) d[i] = 0;
    d[0] = 0x00;            // direct access device
    d[1] = 0x00;            // not removable
    d[2] = 0x01;            // SCSI-1
    d[3] = 0x01;            // response format
    d[4] = 31;              // additional length
    for (int i = 0; i < 8;  i++) d[8 + i]  = (uint8_t) vendor[i];
    for (int i = 0; i < 16; i++) d[16 + i] = (uint8_t) product[i];
    for (int i = 0; i < 4;  i++) d[32 + i] = (uint8_t) rev[i];

    if (alloc == 0 || alloc > 36) alloc = 36;
    scsi_rewind_write();
    scsi_buf_seek(0);
    for (uint32_t i = 0; i < alloc; i++) scsi_put(d[i]);
    scsi_rewind_read();
    scsi_ok();
}

static void scsi_do_read_capacity(void)
{
    if (!scsi_sectors) { scsi_fail(SENSE_NOT_READY, 0x3A); return; }
    // The returned LBA is the LAST one, not the count.
    uint32_t last = scsi_sectors - 1;
    scsi_rewind_write();
    scsi_buf_seek(0);
    scsi_put((uint8_t) (last >> 24));
    scsi_put((uint8_t) (last >> 16));
    scsi_put((uint8_t) (last >> 8));
    scsi_put((uint8_t) last);
    scsi_put(0); scsi_put(0);                             // block length
    scsi_put((uint8_t) (1u << (scsi_shift - 8))); scsi_put(0);
    scsi_rewind_read();
    scsi_ok();
}

static void scsi_do_request_sense(uint32_t alloc)
{
    uint8_t d[18];
    for (int i = 0; i < 18; i++) d[i] = 0;
    d[0] = 0x70;                // current error, fixed format
    d[2] = scsi_sense_key;
    d[7] = 10;                  // additional length
    d[12] = scsi_asc;
    if (alloc == 0 || alloc > 18) alloc = 18;
    scsi_rewind_write();
    scsi_buf_seek(0);
    for (uint32_t i = 0; i < alloc; i++) scsi_put(d[i]);
    scsi_rewind_read();
    // REQUEST SENSE itself succeeds and clears the pending sense.
    scsi_sense_key = SENSE_NO_SENSE;
    scsi_asc = 0x00;
    scsi_complete(SCSI_GOOD);
}

// MODE SENSE(6): the header, an 8-byte block descriptor unless the CDB sets
// DBD, then page 3 (format device: sectors per track) and/or page 4 (rigid
// disk geometry: cylinders, heads) -- both for 0x3F. That pair is how a SCSI
// target states its CHS; np21w's np2stor answers the same pages (cbus/
// scsiio.c, NP2_SCSIOP_MODE_SENSE). The option ROM reads them at POST so
// INT 1Bh's CHS calls (DA 0xA0 -- what a DOS IPL and IO.SYS issue) land
// where the image's own partition table expects. Streamed straight into the
// buffer, truncated at the allocation length: no array on a 2 KB stack.
static uint32_t ms_n, ms_alloc;

static void ms_put(uint32_t v)
{
    if (ms_n < ms_alloc) scsi_put((uint8_t) v);
    ms_n++;
}

static void ms_zero(uint32_t count)
{
    while (count--) ms_put(0);
}

static void scsi_do_mode_sense(const uint8_t *cdb)
{
    uint32_t page = cdb[2] & 0x3F;
    int p3 = (page == 0x03 || page == 0x3F);
    int p4 = (page == 0x04 || page == 0x3F);
    if (!p3 && !p4 && page != 0x00) {
        scsi_fail(SENSE_ILLEGAL_REQ, 0x24);   // invalid field in CDB
        return;
    }
    uint32_t bdl = (cdb[1] & 0x08) ? 0 : 8;
    uint32_t blocks = scsi_sectors > 0xFFFFFF ? 0xFFFFFF : scsi_sectors;
    ms_n = 0;
    ms_alloc = cdb[4];

    scsi_rewind_write();
    scsi_buf_seek(0);
    ms_put(3 + bdl + (p3 ? 24 : 0) + (p4 ? 24 : 0));  // length after byte 0
    ms_put(0);                  // medium type
    ms_put(0);                  // not write protected
    ms_put(bdl);
    if (bdl) {
        ms_put(0);              // density code
        ms_put(blocks >> 16);
        ms_put(blocks >> 8);
        ms_put(blocks);
        ms_put(0);
        ms_put(0);              // block length, 24 bits
        ms_put(1u << (scsi_shift - 8));
        ms_put(0);
    }
    if (p3) {                   // format device page
        ms_put(0x03);
        ms_put(0x16);
        ms_zero(8);             // zone and alternate counts
        ms_put(scsi_spt >> 8);
        ms_put(scsi_spt);
        ms_put(1u << (scsi_shift - 8));   // bytes per sector
        ms_put(0);
        ms_put(0);              // interleave 1
        ms_put(1);
        ms_zero(4);             // track / cylinder skew
        ms_put(0x40);           // HSEC: hard-sectored
        ms_zero(3);
    }
    if (p4) {                   // rigid disk geometry page
        ms_put(0x04);
        ms_put(0x16);
        ms_put(scsi_cyls >> 16);
        ms_put(scsi_cyls >> 8);
        ms_put(scsi_cyls);
        ms_put(scsi_heads);
        ms_zero(18);
    }
    scsi_rewind_read();
    scsi_ok();
}

static int scsi_probe(uint32_t bytes);

static void scsi_execute(const uint8_t *cdb)
{
    uint32_t lba, blocks;

    // The mount runs on the main loop's first pass, while APF is still
    // busy with the boot-time slots, and on the metal that header read
    // came back wrong on every boot: the NHD was classified flat and its
    // header served as LBA 0 -- which the boot sweep then far-called.
    // So the mount's answer is provisional: classify the image again on
    // the first command the guest sends (the POST's probe, seconds later),
    // and keep retrying on later commands until a header read lands.
    if (scsi_reprobe && scsi_bytes && scsi_probe(scsi_bytes)) {
        scsi_reprobe = 0;
        *SOFT_SCSI_MEDIA = (scsi_sectors != 0);
    }

    switch (cdb[0]) {
    case SCSI_TEST_UNIT_READY:
        if (scsi_sectors) scsi_ok();
        else              scsi_fail(SENSE_NOT_READY, 0x3A);
        break;

    case SCSI_REZERO:
    case SCSI_SEEK6:
    case SCSI_SEEK10:
    case SCSI_START_STOP:
    case SCSI_MODE_SELECT6:
    case SCSI_FORMAT_UNIT:
        // Accepted and ignored. The image is already formatted and there is
        // nothing to spin up; failing these makes the BIOS give up on a disk
        // that is perfectly readable.
        scsi_ok();
        break;

    case SCSI_REQUEST_SENSE:
        scsi_do_request_sense(cdb[4]);
        break;

    case SCSI_INQUIRY:
        scsi_do_inquiry(cdb[4]);
        break;

    case SCSI_MODE_SENSE6:
        scsi_do_mode_sense(cdb);
        break;

    case SCSI_READ_CAPACITY:
        scsi_do_read_capacity();
        break;

    case SCSI_READ6:
        // Group 0: 21-bit LBA, the low five bits of byte 1 plus bytes 2-3.
        lba = ((uint32_t) (cdb[1] & 0x1F) << 16)
            | ((uint32_t) cdb[2] << 8) | cdb[3];
        blocks = cdb[4] ? cdb[4] : 256;
        scsi_do_read(lba, blocks);
        break;

    case SCSI_WRITE6:
        lba = ((uint32_t) (cdb[1] & 0x1F) << 16)
            | ((uint32_t) cdb[2] << 8) | cdb[3];
        blocks = cdb[4] ? cdb[4] : 256;
        scsi_do_write(lba, blocks);
        break;

    case SCSI_READ10:
        lba = ((uint32_t) cdb[2] << 24) | ((uint32_t) cdb[3] << 16)
            | ((uint32_t) cdb[4] << 8)  | cdb[5];
        blocks = ((uint32_t) cdb[7] << 8) | cdb[8];
        scsi_do_read(lba, blocks);
        break;

    case SCSI_WRITE10:
        lba = ((uint32_t) cdb[2] << 24) | ((uint32_t) cdb[3] << 16)
            | ((uint32_t) cdb[4] << 8)  | cdb[5];
        blocks = ((uint32_t) cdb[7] << 8) | cdb[8];
        scsi_do_write(lba, blocks);
        break;

    default:
        scsi_fail(SENSE_ILLEGAL_REQ, 0x20);   // invalid command operation code
        break;
    }
}

// n / d by shift-and-subtract: the softcore has no divider, and a bare `/`
// fails the link (see the Makefile). Only the mount divides.
static uint32_t scsi_udiv(uint32_t n, uint32_t d)
{
    uint32_t q = 0, r = 0;
    for (int i = 31; i >= 0; i--) {
        r = (r << 1) | ((n >> i) & 1);
        if (r >= d) { r -= d; q |= 1u << i; }
    }
    return q;
}

// Header bytes straight out of the bridge RAM the probe read landed in:
// word-addressed, little-endian, so byte b is lane b&3 of word b>>2.
static uint32_t hdr8(uint32_t b)
{
    *FDD_BRAM_ADDR = b >> 2;
    return (*FDD_BRAM_RDATA >> ((b & 3) * 8)) & 0xFF;
}
static uint32_t hdr16(uint32_t b) { return hdr8(b) | (hdr8(b + 1) << 8); }
static uint32_t hdr32(uint32_t b) { return hdr16(b) | (hdr16(b + 2) << 16); }

// Land LBA 0's raw bytes (the header, if any) in the bridge RAM, and only
// believe them when the transfer provably wrote that RAM and says the same
// thing twice. The staging words are poisoned first: a transfer that
// reports done without delivering (or delivers late) leaves the poison --
// or an earlier user's leftovers -- for hdr_sig to misread, and the mount
// used to classify such a read as "no header" and serve the file flat.
#define HDR_POISON 0xA55AC33Cu
static int hdr_read(void)
{
    uint32_t sum[2];
    for (int k = 0; k < 2; k++) {
        *FDD_BRAM_ADDR = 0;
        for (uint32_t i = 0; i < SECTOR_WORDS; i++)
            *FDD_BRAM_WDATA = HDR_POISON ^ i;
        if (!tds_transfer(HDD0_SLOT_ID, 0, FDD_TDS_READ, SECTOR_BYTES))
            return 0;
        uint32_t s = 0, poisoned = 0;
        *FDD_BRAM_ADDR = 0;
        for (uint32_t i = 0; i < SECTOR_WORDS; i++) {
            uint32_t w = *FDD_BRAM_RDATA;
            if (w == (HDR_POISON ^ i))
                poisoned++;
            s = ((s << 5) | (s >> 27)) ^ w;
        }
        if (poisoned > SECTOR_WORDS / 2)
            return 0;
        sum[k] = s;
    }
    return sum[0] == sum[1];
}

static int hdr_sig(const char *sig)
{
    for (uint32_t i = 0; sig[i]; i++)
        if (hdr8(i) != (uint8_t) sig[i]) return 0;
    return 1;
}

// The image formats np21w opens on its SCSI interface (fdd/sxsihdd.c,
// sxsihdd_open), told apart by content -- the firmware never sees the name:
//   NHD  "T98HDDIMAGE.R0"; header size and C/H/S/sector size in the header
//   VHD  Virtual98 "VHD1."; the data follows np21w's 220-byte VHDHDR
//   HDI  Anex86, no signature: dwords {0, type, headersize, hddsize,
//        sectorsize, sectors, surfaces, cylinders}; believed only when that
//        arithmetic fits inside this very file
//   flat anything else: LBA 0 at byte 0 and np21w's .hdn geometry for the -55
//        (RaSCSI's flat image): 8 surfaces x 25 sectors, size / 200 cylinders
// Until this mount the service read every image as flat, so an NHD served its
// header as the IPL and an HDI its 4 KB header -- nothing but a flat file
// could ever boot, though data.json offers all four extensions.
// The header's sector size is the disk's block size: 256, 512 or 1024 bytes, as
// np21w takes on its SCSI interface (256 is what an HDI made for a SASI disk
// has). Any other size is refused, so the BIOS sees NOT READY rather than reads
// at the wrong stride.
//
// Returns 0 when the header read itself failed. That is NOT "no header":
// falling through to flat then served an NHD's 512-byte header as LBA 0 --
// seen on the metal (READ10 LBA 0 answered "T98HDDIMAGE.R0..", READ
// CAPACITY one sector too many) -- and the boot sweep far-calls whatever
// LBA 0 holds. The caller retries the mount instead.
static int scsi_probe(uint32_t bytes)
{
    uint32_t hsize = 0, ssize = 0, c = 0, hd = 0, s = 0, total = 0;

    // A failed read leaves the previous classification standing (the
    // re-probe below must never unmount a disk that was serving).
    if (!hdr_read())
        return 0;
    scsi_base = 0;
    scsi_shift = 9;
    scsi_spt = 25;
    scsi_heads = 8;
    scsi_sectors = 0;
    {
        if (hdr_sig("T98HDDIMAGE.R0")) {
            hsize = hdr32(0x110);
            c     = hdr32(0x114);
            hd    = hdr16(0x118);
            s     = hdr16(0x11A);
            ssize = hdr16(0x11C);
        } else if (hdr_sig("VHD1.")) {
            hsize = 220;
            ssize = hdr16(0x8E);
            s     = hdr8(0x90);
            hd    = hdr8(0x91);
            c     = hdr16(0x92);
            total = hdr32(0x94);
        } else if (hdr32(0) == 0) {
            hsize = hdr32(0x08);
            ssize = hdr32(0x10);
            s     = hdr32(0x14);
            hd    = hdr32(0x18);
            c     = hdr32(0x1C);
            // 64-bit: 255 x 255 x 65535 sectors of 1 KB overflows 32.
            uint32_t sh = (ssize == 256) ? 8 : (ssize == 512) ? 9 : 10;
            if (hsize < 0x20 || hsize > 0x100000 || s == 0 || s > 255
                || hd == 0 || hd > 255 || c == 0 || c > 0xFFFF
                || (ssize != 256 && ssize != 512 && ssize != 1024)
                || ((uint64_t) (s * hd) * c << sh) + hsize > bytes)
                ssize = 0;                     // not an HDI: a flat image
        }
    }
    if (ssize) {
        if ((ssize != 256 && ssize != 512 && ssize != 1024) || (hsize & 3) || hsize >= bytes
            || s == 0 || s > 255 || hd == 0 || hd > 255
            || c == 0 || c > 0xFFFF) {
            scsi_sectors = 0;                  // a format this board cannot serve
            return 1;
        }
        scsi_shift = (ssize == 256) ? 8 : (ssize == 512) ? 9 : 10;
        uint32_t fits = (bytes - hsize) >> scsi_shift;
        if (!total) total = c * hd * s;
        scsi_base = hsize;
        scsi_spt = s;
        scsi_heads = hd;
        scsi_cyls = c;
        scsi_sectors = total < fits ? total : fits;
        return 1;
    }
    scsi_sectors = bytes >> 9;
    scsi_cyls = scsi_udiv(scsi_sectors, 200);
    if (scsi_cyls > 0xFFFF) scsi_cyls = 0xFFFF;
    return 1;
}

// Non-zero once the image is classified (mounted, or refused as a format
// this board cannot serve); 0 when its header could not be read yet, and
// nothing is published -- the caller tries again on a later pass.
int scsi_mount(uint32_t bytes)
{
    scsi_bytes = bytes;
    scsi_reprobe = 1;
    if (!scsi_probe(bytes)) {
        scsi_sectors = 0;
        *SOFT_SCSI_MEDIA = 0;
        return 0;
    }
    // Publish the mount state to RTL for the disk lamp: the probes this poll
    // answers on an empty machine still toggle the request line, so the lamp
    // needs a media flag to tell a real transfer from a probe on nothing.
    *SOFT_SCSI_MEDIA = (scsi_sectors != 0);
    scsi_sense_key = SENSE_NO_SENSE;
    scsi_asc = 0x00;
    return 1;
}

// Eject: the slot was re-bound, so the classification of the old file is void
// until the new one mounts. TEST UNIT READY answers NOT READY meanwhile (and
// stays there if the re-bind carried no file).
void scsi_unmount(void)
{
    scsi_sectors = 0;
    scsi_bytes = 0;
    scsi_reprobe = 0;
    scsi_eject_req = 0;
    *SOFT_SCSI_MEDIA = 0;
}

// OSD eject (the Hard Disk row, settings_ui.c). That row runs in the timer
// IRQ, which can land in the middle of a scsi_poll transfer, so it only posts
// the request: the main loop's next scsi_poll unmounts between commands.
// main.c's mounted_hdd stays set, so nothing re-mounts the image -- the drive
// answers NOT READY until a Pocket-menu pick toggles the slot-5 re-bind.
void scsi_eject(void)
{
    if (scsi_sectors)
        scsi_eject_req = 1;
}

// The mounted image's size in 512-byte units for the OSD, 0 when there is none
// or an eject is already on its way.
uint32_t scsi_mounted_sectors(void)
{
    return scsi_eject_req ? 0 : (scsi_sectors << (scsi_shift - 8)) >> 1;
}

void scsi_init(void)
{
    scsi_sectors = 0;
    *SOFT_SCSI_MEDIA = 0;
    scsi_sense_key = SENSE_NO_SENSE;
    scsi_asc = 0x00;
    scsi_ack = 0;
    scsi_mgmt_write(SMGMT_AUXSTAT, 0x00);
    scsi_mgmt_write(SMGMT_STATUS, SCSI_GOOD);
}

// Nonzero when scsi_poll has something to do: svc_yield asks first, so an
// idle yield costs one register read instead of scsi_poll's whole frame.
int scsi_pending(void)
{
    return scsi_eject_req || (scsi_mgmt_read(SMGMT_CTRL) & 1);
}

// The command byte the guest wrote to index 0x18. Only the transfer commands run
// the CDB: anything else -- a reset, a negate-ACK -- used to run whatever CDB was
// still in the registers, a disk write included. The other answers are np21w's
// (cbus/scsiio.c scsicmd, cbus/scsicmd.c).
#define SCSICMD_RESET   0x00
#define SCSICMD_NEGATE  0x03
#define SCSICMD_SEL     0x07
#define SCSICMD_SEL_ATNTR 0x08
#define SCSICMD_SEL_TR  0x09
#define SCSICMD_TRANS   0x20    // what the option ROM issues
#define SCSICTR_TARGETLUN 0x0F
#define SCSICTR_DSTID   0x15

static uint32_t scsi_ctrl_reg(uint32_t i)
{
    scsi_mgmt_write(SMGMT_REGIDX, i);
    return scsi_mgmt_read(SMGMT_REGDATA) & 0xFF;
}

// The one disk sits at ID 0, LUN 0.
static int scsi_selects_us(void)
{
    return !(scsi_ctrl_reg(SCSICTR_DSTID) & 7) && !(scsi_ctrl_reg(SCSICTR_TARGETLUN) & 7);
}

// Called from the main loop. Register 0 bit 0 is (cmd_req != our ack), so a
// command is a level we can poll and clear rather than a pulse we can miss.
void scsi_poll(void)
{
    if (scsi_eject_req)
        scsi_unmount();
    uint32_t ctrl = scsi_mgmt_read(SMGMT_CTRL);
    if (!(ctrl & 1))
        return;
    HB_MARK(0x3A);  // command claimed

    // Acknowledge first. A second command cannot arrive until the guest has
    // read the status, and clearing late would re-run this one.
    scsi_mgmt_write(SMGMT_CTRL, 1);
    scsi_ack = !scsi_ack;

    uint32_t cmd = (ctrl >> 8) & 0xFF;
    if (cmd != SCSICMD_TRANS) {
        if (cmd == SCSICMD_RESET) {
            scsi_complete(0x00);
            return;
        }
        if (cmd == SCSICMD_NEGATE) {
            scsi_complete(0x85);             // disconnected
            return;
        }
        if (cmd != SCSICMD_SEL && cmd != SCSICMD_SEL_ATNTR && cmd != SCSICMD_SEL_TR) {
            return;                          // np21w raises nothing for the rest
        }
        if (!scsi_selects_us()) {
            scsi_complete(0x42);             // selection timeout
            return;
        }
        if (cmd == SCSICMD_SEL) {
            scsi_complete(scsi_sectors ? 0x11 : 0x42);
            return;
        }
    }

    uint8_t cdb[CDB_MAX];
    scsi_get_cdb(cdb);
    HB_MARK(0x3B);  // cdb read
    scsi_execute(cdb);
    HB_MARK(0x3D);  // execute done
}
