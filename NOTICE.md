# Notices and Credits

This project is a PC-98 (PC-9801VX-class) machine core for the Analogue
Pocket's openFPGA, distributed under the GNU General Public License v3.0
(see `LICENSE`).

It is derived from and incorporates work by the following projects and
authors. Each component retains its own license as noted; the license text
for a vendored component ships beside it or in its file headers.

## Upstream port base

**desaster/openfpga-PCXT** — <https://github.com/desaster/openfpga-PCXT>
GPL-3.0 (`LICENSE.upstream`). The openFPGA framework integration, the
PicoRV32 disk-service softcore, the OSD/virtual-keyboard machinery and the
pocket_keyboard path descend from this port, which itself ported the MiSTer
PCXT core (spark2k06, MicroCoreLabs, kitune-san and others) to the Pocket.

## Vendored cores

**z86** -- <https://github.com/nand2mario/z86>, Apache-2.0
(`fpga/core/z86/LICENSE.z86`). The CPU, modified for this project; what
changed is in `fpga/core/z86/UPSTREAM`.

**JT12/JT49** — <https://github.com/jotego/jt12>, GPL-3.0
(`fpga/core/sound/jt12/LICENSE`), (c) Jose Tejada. The YM2608 (OPNA)
implementation. Modified here since 2026-10: `jt10_acc.v`, `jt12_acc.v` and
`jt12_top.v` (output resolution, wrap and mixing); `jt12_lfo.v`, `jt12_eg.v`,
`jt12_eg_final.v`, `jt12_mmr.v`, `jt12_top.v`, `jt49.v` and `jt49_exp.v` (LFO
rates, tremolo, SSG-EG release, channel 3 latch, SSG volumes and level), after
<https://github.com/doublej472/MiSTer_PC9821> (GPL-3.0-or-later for these
files), which measured them on a real PC-9821Xe10.

**kitune-san's chipset cores** — MIT
(`fpga/core/chipset/**/LICENSE` files): 8253 PIT, 8259 PIC, 8288 bus
controller, uPD71071 DMAC, KFPS2KB PS/2 keyboard.

**floppy.v** (`fpga/core/common/floppy.v`) — BSD-2
(c) Aleksander Osman 2014, (c) Alexey Melnikov 2020; the uPD765-class FDC,
from the MiSTer PCXT core. **simple_fifo.v** in the same directory is
Osman's BSD-2 as well.

**PicoRV32** (`fpga/core/picorv32.v`) — ISC, (c) Claire Xenia Wolf / YosysHQ.

**sync_fifo.v, data_loader.v, sound_i2s.v** — MIT, (c) Adam Gastineau
(openFPGA template lineage).

**audio filters** (`fpga/core/audio/filters/`) — GPL-3.0-or-later and MIT,
(c) OpenGateware / Marcus Andrade; SPDX headers per file.

**sprom.v** — GPL-3.0-or-later, (c) Markus Lavin.

**Analogue Pocket Framework** (`fpga/apf/`) — Analogue Enterprises'
APF Software License Agreement / EULA (<https://www.analogue.link/pocket-eula>);
header block in each file. `pll.v`, `audio_pll.v`, `pll_video_pc98.v` and
the `mf_*` blocks are Quartus-generated megafunctions (Intel FPGA IP).

## Code ported from Neko Project 21/W

**np21w** (NP21/W, <https://simk98.github.io/np21w/>) -- BSD-3-Clause,
Copyright (c) 1999-2025, NP2 developer team
(`LICENSES/BSD-3-Clause-NP2.txt`). Ported from it:

- `firmware/gdc_service.c`, `firmware/gdc_rt.h` -- `io/gdc_sub.c`, `io/gdc_pset.c`
- `fpga/core/pc98_upd4990.sv` -- `io/upd4990.c`
- `fpga/pc98_itf.asm` -- the power-on register values (`bios/bios.c`, `io/gdc.c`, `io/crtc.c`)
- `fpga/xrom.asm` -- the 1.44 MB format parameter table (`bios/fdfmt.h`)
- `sim/host/gdc_draw_host.cpp` (test bench only) -- `io/gdc_sub.c`, `io/gdc_pset.c`

np21w is also the behavioural reference for the rest of the machine; source
comments cite it as `np21w <path>`. **np2kai** is used only as a headless
harness (`tools/np2run/`) and is not distributed.

## Not distributed

The NEC PC-98 BIOS, IPLware/ITF and font ROM are copyrighted NEC data and
are NOT in this repository or the release zip. The Pocket loads them as
user-placed data slots (`bios.rom`, `itf.rom`, `font.rom` under
`Assets/pc98/MusiQ-DA.PC9801/`). The OSD font glyphs drawn for this core
(the settings frame, VKB symbols, arrows) are original work; the ANK bank
is staged at boot from the user's own `font.rom` — see the header comment
in `firmware/osd_font.c`.

The YM2608 rhythm samples are not distributed either: the rhythm voices are
silent unless the user supplies WAV files.

This project is not affiliated with or endorsed by NEC, Yamaha or Analogue.
