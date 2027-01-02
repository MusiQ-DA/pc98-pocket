# pc98-pocket

A PC-9801 core for the Analogue Pocket (openFPGA, Cyclone V), grown out of
the MiSTer PCXT base. It runs NEC's own ITF BIOS and system ROMs (you supply them),
boots real PC-98 floppy and hard-disk images, and keeps the host plumbing
(disk images, settings, controller bindings) on the Pocket's dataslots and
OSD.

## The machine it is

An 80286-class PC-9801: the VX/UX-era machine, not a 9821. Concretely:

- **CPU**: 80286-class, real and protected mode, paced as a 286 at 8, 10 or
  12 MHz (default 10) or unpaced (Turbo). Implemented by the z86 soft core with a 16 KB
  cache and an SDRAM-backed memory bridge.
- **Memory**: 640 KB conventional (00000h-9FFFFh backed by SDRAM), text
  VRAM A0000h-A3FFFh, the CG window A4000h-A4FFFh, graphics VRAM
  (analog GVRAM for 16-colour modes) and the BIOS shadow in the SDRAM map.
- **Extended memory**: up to 8 MB of 80286 memory above 1 MB (100000h-8FFFFFh,
  in SDRAM at 0x800000-0xFFFFFF) behind the A20 gate (OUT F2h/F0h), which
  the ITF counts into 0:0401h and HIMEM/XMS drivers and DOS=HIGH use. The
  Hardware menu's Ext Memory row picks None, 8, 4 or 2 MB (default None; the
  machine counts it at the next Reset PC); what is not fitted is empty
  (reads FFh, writes dropped). EMS is
  np21w's (io/emsio.c): page registers at 08E1h/08E3h/08E5h/08E7h bank four
  16 KB windows at C0000h-CFFFFh onto that same extended memory (megabyte t
  = linear t MB), 08E9h selects t and reads 00h for each megabyte fitted, FFh otherwise
  (FFh for every t with Ext Memory None).
- **Video**: the μPD7220 GDC pair -- master for text, slave for graphics --
  with GRCG, the EGC raster-op engine, and 8-/16-colour modes. Output is
  a fixed 640x400 panel: 200-line graphics modes are line-doubled to
  fill it, with the second line of each pair black while the program asks
  for that (port 68h), as on the machine.
- **Sound**: OPNA (YM2608, the PC-9801-86 board): FM, SSG and the ADPCM-A
  rhythm voices. The rhythm samples are not included; bind your own WAV
  files to the Rhythm slots, or those voices stay silent.
  The board's sound BIOS (`SOUND.ROM`) is not supported: programs that write
  to the sound chip themselves, as most games do, do not need it, but BASIC's
  music statements and other programs that call it will not play. The -86's
  16-bit PCM and the YM2608's ADPCM playback are not there either.
- **Floppy**: two drives, images mounted from Pocket dataslots, with a
  built-in 3-mode option ROM so 1.44 MB media boot like the real BIOS
  expects.
- **Hard disk**: a PC-9801-55-class SCSI board at 0CC0h-0CC7h with its
  INT 1Bh disk BIOS at D2000, backed by .hdi / .nhd / .hdd (Virtual98) /
  .hdn (flat) images with 256-, 512- or 1024-byte sectors, each served
  with its own geometry. It boots after the floppies, like the real BIOS's standard
  order, or alone with Boot Device = SCSI HD.
- **Input**: PC-98 keyboard interface (8251 at 41h/43h) driven from the
  Pocket's buttons -- remappable in Settings -- plus an on-screen
  keyboard, and the PC-98 bus mouse. A USB keyboard and mouse on the Dock
  work; Settings > Hardware > Mouse Speed sets the pace. Not every mouse
  gets through the Dock: if one does nothing, try another, wired one.
- **RTC / misc**: μPD4990 real-time clock, system control ports, beeper.

## Required ROMs

The core needs NEC's own firmware -- two files from a **PC-9801UX**
dump, and a third if you have it, placed at `Assets/pc98/MusiQ-DA.PC9801/` on the SD card (the
dataslots pin these filenames):

| File | Size | md5 | Role |
|---|---|---|---|
| `bios.rom` | 98,304 B | `3af0ae018c5710eec6e2891064814138` | system BIOS at E8000h |
| `itf.rom` (optional) | 32,768 B | `1d295699ffeab0f0e24e09381299259d` | power-on self-test firmware at F8000h |
| `font.rom` | 288,768 B | `4133b0be0d470920da60b9ed28d2614f` | ANK + kanji glyphs |

Without `itf.rom` the core starts with its own replacement,
`pc98_itf.rom` (in the package, source in `fpga/pc98_itf.asm`): it sets the
machine up and tests memory, but has none of NEC's diagnostics or menus.

If the Pocket opens a file browser when the core starts, `bios.rom` or
`font.rom` is missing or misnamed: put it in that folder under exactly that name.

The generation matters. The machine is VX/UX-era: a 286, which cannot
run 9821-era firmware (written for a 386 or later), and a BIOS
with the common `INT 19h` reset-vector patch (CD 19h at FFFF0h, where a
genuine dump has EA 00 00 80 FDh) is refused by `scripts/deploy.sh`,
which also pins the three md5s. A coherent UX set is the only one known
to POST correctly here. The ITF cannot be sliced out of bios.rom:
it is a separate chip banked over the same F8000h window, so bios.rom's
tail is BIOS code, not an ITF. The ROMs are copyrighted NEC data --
dump them from your own machine or source them yourself; they are not
distributed with the core.

Other generations' sets are not refused by the hardware -- the slots
load whatever is placed -- but none are verified: older VX-family dumps
are the nearest candidates, and `PC98_ANY_ROMS=1 scripts/deploy.sh`
skips the md5 pin for an experiment (the reset-vector check still
applies). Expect a generation mismatch to need per-set fixes, not just
a file swap.

`firmware.bin` in the same directory is the softcore's firmware overlay
and comes from the build (`scripts/push_firmware.sh` or a deploy), not
from a NEC dump.

## Using it

**Starting a game:** put its first disk in Floppy A (or a hard-disk image in
Hard Disk), then press Select and choose Reset PC. The machine only boots from
a disk at power-on or reset, so choosing an image while it runs starts nothing.

- "How many files" or "Ok" on the screen is the built-in BASIC: no bootable
  disk was found.
- At a DOS prompt such as `A:\>` the disk did boot; type the name of the
  game's program. L1 opens the on-screen keyboard, and `DIR` lists the files.

The rest:

- Disk images go in the Pocket's data slots (fdd A/B, SCSI HDD); the
  firmware shuttles sectors between the slots and the chipset.
- The Settings overlay (per-gamepad button) configures CPU speed, BIOS
  write protection, sound/stereo, screen colour (full colour, a 98NOTE's
  colour or monochrome LCD), FDD Turbo
  (authentic seek/sector pacing or ~8x), extended memory, the disk-access lamp, the machine
  configuration (text rows/cols, boot order and device, RAM size, DEL
  as BS, ext ROM at D0000) and the controller bindings, and persists
  them per mounted image.
  Sound, screen colour, the lamp and the bindings act at once; what makes up the machine
  (CPU speed, memory, FDD Turbo, boot and text options) takes effect at
  the next Reset PC. A disk's own settings come in when it is mounted.
- Default pad mapping: A = Return, B = Esc, X = Space, Y = Ctrl,
  D-pad = cursor arrows, Select = Settings (Start and R1 are unbound; all
  of it is remappable in Settings > Controls; the Pocket's own Controls
  menu is empty on purpose). The binding names are the keys the
  PC-98 guest receives -- docked Alt arrives as NFER/XFER and right-Ctrl
  as GRPH, the way the real keyboard labels them.
- Disk activity shows as an amber lamp in the top-right of the screen
  (the Pocket's physical LED is not reachable from the core).

## Building

The bitstream is built by GitHub Actions in a Dockerised Quartus Lite
image (`raetro/quartus:pocket`); local full-project Quartus builds are not
the supported path -- see `AGENTS.md` for the workflow, the firmware build
requirements (`firmware.vh` is committed and regenerated by
`firmware/Makefile`), and the simulation benches that gate each push.
`scripts/deploy_jtag.sh` flashes a CI bitstream over JTAG.

## License

GPL-3.0 (`LICENSE`), incorporating work under Apache-2.0, MIT, BSD, ISC and
Analogue's APF licence -- `NOTICE.md` has the per-component breakdown. The
NEC BIOS, IPLware and font ROMs are copyrighted NEC data and are not
distributed; the core reads them from the user-placed data slots.
