// Shared target-dataslot sector transfer for the floppy and SCSI services.

#include "softcpu_regs.h"

// Move one sector between an image dataslot and the bridge RAM (dir = FDD_TDS_READ
// or FDD_TDS_WRITE) and wait for it. `offset` is a BYTE offset into the file --
// the callers scale their LBAs by their own sector width, which lets a wrapped
// format (an FDI's 0x20-byte header, say) sit in front of the raw image.
// Bounded so a stalled transfer cannot hang the softcore, which serves both disks
// and the OSD. Non-zero on success, zero on timeout or a transfer error.
//
// A transfer that times out is still running on the host's side, and its late
// done looks exactly like the next transfer's: that one would then report
// success before its own data arrived (or, for a write, without being taken at
// all). So a timeout is remembered, and nothing else is issued until the
// abandoned transfer's done has come in.
static uint8_t tds_outstanding;

// Non-zero once no abandoned transfer is left. A caller about to fill the
// bridge RAM for a write asks first: the late data lands there too.
int tds_idle(uint32_t limit)
{
    while (tds_outstanding && limit--) {
        if (*FDD_TDS_STATUS & FDD_TDS_DONE) {
            tds_outstanding = 0;
        }
    }
    return !tds_outstanding;
}

int tds_transfer_lim(uint32_t slot, uint32_t offset, uint32_t dir, uint32_t bytes,
                     uint32_t bridge_addr, uint32_t limit)
{
    if (!tds_idle(limit)) {
        return 0;
    }
    *FDD_TDS_ID = slot;
    *FDD_TDS_OFFSET = offset;
    *FDD_TDS_BRIDGE = bridge_addr;
    *FDD_TDS_LENGTH = bytes;
    *FDD_TDS_CLR = 1;
    *FDD_TDS_TRIG = dir;
    HB_MARK(0x79);
    uint32_t to = limit;
    uint32_t st;
    while (!((st = *FDD_TDS_STATUS) & FDD_TDS_DONE) && --to) {
    }
    HB_MARK(0x7B);
    if (!to) {
        tds_outstanding = 1;
        return 0;
    }
    return !(st & FDD_TDS_ERR);
}

int tds_transfer_to(uint32_t slot, uint32_t offset, uint32_t dir, uint32_t bytes,
                    uint32_t bridge_addr)
{
    return tds_transfer_lim(slot, offset, dir, bytes, bridge_addr, DISK_SPIN_LIMIT);
}

int tds_transfer(uint32_t slot, uint32_t offset, uint32_t dir, uint32_t bytes)
{
    return tds_transfer_to(slot, offset, dir, bytes, FDD_BRIDGE_BASE);
}

// The APF datatable holds two words per slot: word 2k = id, word 2k+1 = size in bytes,
// in data.json declaration order. Return the size word's index for the entry with this
// id, or -1 if the id is not present.
static int dtbl_size_word(uint16_t id)
{
    for (uint32_t k = 0; k < 32; k++) {
        *DTBL_ADDR = 2 * k;
        if ((*DTBL_DATA & 0xFFFF) == id) {
            return (int) (2 * k + 1);
        }
    }
    return -1;
}

// Size in bytes of the slot with this id, or 0 if it is absent or not yet loaded (a
// deferload slot reads 0 until its file lands).
uint32_t slot_bytes(uint16_t id)
{
    int w = dtbl_size_word(id);
    if (w < 0) {
        return 0;
    }
    *DTBL_ADDR = (uint32_t) w;
    return *DTBL_DATA;
}

// Write a slot's size into the datatable so APF flushes a nonvolatile slot whose file
// does not exist yet; it otherwise loads at size 0 and is never written back. Non-zero
// once the entry exists and has been written.
int slot_declare_size(uint16_t id, uint32_t bytes)
{
    int w = dtbl_size_word(id);
    if (w < 0) {
        return 0;
    }
    *DTBL_ADDR = (uint32_t) w;
    *DTBL_DATA = bytes;
    return 1;
}
