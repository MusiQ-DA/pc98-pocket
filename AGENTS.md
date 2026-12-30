# PC-98 Pocket — agent notes

## Implementation reference

The behavioral reference for PC-98 hardware is **np21w** (NP21/W
`0.86 rev106`), NOT np2kai. np21w is the more accurate, still-maintained NP2
source; np2kai remains only as the runnable headless harness
(`tools/np2run/`, `np2kai_libretro.dylib`) since np21w ships Windows
binaries only.

- np21w source is extracted locally at
  `~/repo/np21w/np21w-src-rev106/` (from the `np21w-src-rev106.zip`
  bundled inside the `np21w-0.86-rev106beta1` binary distribution).
- Comments cite it as `np21w <path>` (e.g. `np21w io/fdc.c (fdc_intwait)`,
  `np21w cbus/board86.c`). The file layout matches the old np2kai citations
  (`io/`, `cbus/`, `mem/`, `vram/`, `sound/`, `diskimage/`, `font/`).
- When a doc/comment claims behavior derived from np2kai and it disagrees with
  np21w, trust np21w and re-verify.

## Verification

- RTL: `bash scripts/lint_core.sh` — elaborates `core_top` with Verilator and
  fails on implicit nets / undeclared identifiers / unconnected input pins.
- `python3 scripts/check_unconnected.py` — dangling softcpu/core inputs.
- Firmware: build with Homebrew LLVM (Apple clang lacks rv32):
  `cd firmware && PATH="/opt/homebrew/opt/llvm/bin:$PATH" make`
  regenerates `firmware.vh` + `firmware.bin` — the Quartus build consumes the
  COMMITTED `firmware.vh`, so rebuild and commit it (with `firmware.bin` and
  `firmware.stamp`) after ANY source edit; CI fails on a stale one. CI also runs `nodiv-verify`: compiles, links and disassembles to prove the
  image has no div/rem (the softcore is mul-only: `-march=rv32i_zmmul`,
  so a stray `/` is a link error, not a silent trap).
- Full bitstream: GitHub Actions `build.yml` (`quartus` job — Quartus Lite
  in the `raetro/quartus:pocket` docker image, no license, no Windows
  runner) on push to `main` or `workflow_dispatch`. Two profiles:
  `release` (the default, and what a push builds: OPNA on, no JTAG probe;
  artifacts `bitstream-release` and the packaged `MusiQ-DA.PC9801`) and `debug`
  (JTAG probe on, OPNA off; artifact `bitstream`). Everything in
  `scripts/jtag_*` that reads the probe needs a debug run:
  `gh workflow run build.yml --ref <branch> -f profile=debug`. Both artifacts
  carry `.sof` and `.rbf`. Negative slack fails the run.
- Pull requests run the sims and firmware checks only.

### Development notes: `docs/` is local

`docs/` is gitignored and not published. If the folder is there, start at
`docs/README.md` (machine spec, I/O map, differences from the real UX, speed
measurements, np2kai harness). Tracked files must not depend on it: put the
rationale a reader needs in the comment itself.

### Test disks: `testdisk/` is local

`testdisk/` (test-disk sources, build scripts, third-party archives) is
gitignored, like `docs/`. CI does not need it. The scripts that do
(`sim_scsi_boot.sh`, `sim_dhry.sh`, `jtag_bench.sh`, `jtag_scsiboot.sh`,
`sd_stage2_check.sh`) run only where it is present.

### Never commit

Disassembly listings or byte dumps of NEC ROMs (say what a ROM does in your
own words; a short quoted instruction is fine), captures or excerpts of
other people's software, session logs, and build logs.

### Benchmarks: local only, after CI is green

CPUBENCH and VRAMBEN are third-party programs. Their archives
(`testdisk/cpubench.lzh`, `testdisk/vramben.zip`) are gitignored: never commit
them, or code cut out of them, and never add them to CI. After a CI build of a
CPU, memory or VRAM change finishes, run what applies:

- `bash scripts/sim_dhry.sh` -- CPUBENCH's Dhrystone kernel in simulation
  against the Unicorn reference. Needs `testdisk/cpubench.lzh`, placed by hand
  (Vector refuses scripted downloads), and 7z. No hardware.
- On the Pocket, with the CI `.sof` of a JTAG (debug) build flashed:
  `testdisk/build_cpubench.sh`, then
  `scripts/jtag_bench.sh testdisk/cpubench.hdm <speed 0-3>`; and
  `testdisk/build_vramben.sh`, then
  `scripts/jtag_bench.sh testdisk/vramben.hdm <speed 0-3> DONE`. This resets
  the guest, so ask before using the hardware.

If an archive is missing, say the benchmark was skipped; do not report a pass.

## File names

One module per file, file name = module name, lower_snake_case. The prefix
says what the file belongs to:

- `pc98_` -- a part of the PC-98 machine (and its option ROM sources)
- `softcpu_` -- the management CPU and its bus
- `pocket_` -- the Analogue Pocket side
- no prefix -- generic blocks with no machine knowledge (`sdram_*`,
  `sync_fifo`, `pulse_cdc`, `hid_to_ps2`)

Keyboard parts are `pc98_kbd_*`. A bench is `tb_<module>` or
`tb_<what it checks>`; a data file carries its module's name. Files taken
from other projects keep their upstream names (`chipset/`, `common/`,
`apf/`, `audio/`, `jt12/`, `z86/`, `picorv32.v`, `sprom.v`).

## Forbidden: local full-project Quartus builds

NEVER run `quartus_sh --flow compile`, `quartus_fit`, `quartus_asm` or any
full-project Quartus stage against `fpga/ap_core` locally — directly, via
`docker run`, or via `docker exec` into a container that has this repo
mounted. Reasons: emulated x86 Quartus takes hours, the incremental db
(`fpga/db`, `fpga/incremental_db`, `fpga/output_files`) is shared state a
second compile corrupts, and the result is throwaway anyway since CI is
the shipping bitstream. Fit/resource questions go through a CI run; if a
number is needed before pushing, use `scripts/measure_core.sh <top>
<files>` — it synthesises ONE module in a scratch dir under /tmp, never
touches `fpga/db`, and is the only sanctioned local Quartus invocation.

## Deploying to hardware

- Prefer `scripts/jtag_flash.sh <path/to/ap_core.sof>` — it programs the
  Cyclone V directly over JTAG and does NOT touch the SD card. Pass the CI
  artifact `.sof` (from the `bitstream` or `bitstream-release` artifact of a `build`
  run; the artifact carries `output_files/ap_core.sof`). Docker converts
  .sof→.svf, openocd plays it. A core must be RUNNING on the Pocket for
  the bitstream to take (the menu leaves the fabric unconfigured).
- `scripts/deploy.sh` (the deploy skill's path) builds the full
  `MusiQ-DA.PC9801` core directory onto the SD card — use it only when the
  SD card route is explicitly wanted, e.g. when data-slot assets changed.
  Do not deploy via the card by default.

### Local sim toolchain caveat

CI's sim job is pinned to `ubuntu-24.04` so its Verilator stays 5.020
(ubuntu-latest drifted to 5.032, which mis-schedules `--timing` benches —
`tb_sdram_mp` fails its write/read-back with all-zero data on RTL that
passes 5.020 and 5.052 alike). Homebrew's newer Verilator (5.052 observed)
also mis-schedules `while(cond) @(posedge clk)` wait loops under
`--timing` — `tb_pc98_font_stress` reports false "wedged" fills locally while
the identical files pass in CI. For an authoritative local run of a
`--timing` bench, use the `pc98-sim` docker image (`docker build -t pc98-sim
sim/`, then the CI invocation from `.github/workflows/build.yml`). Lint and
non-`--timing` benches are unaffected.

### Removed: the EGC golden differential bench (2026-11-15)

`scripts/sim_egc_golden.sh`, `sim/tb_pc98_egc_golden.sv` and the np21w
golden model under `sim/golden/` (`np21w/`, `np21w_inc/`, `golden_egc.c`)
are DELETED — do not recreate them. Running it cost a fresh Verilator build
per invocation and hung indefinitely on half the streams (Verilator 5.020
scheduling), and no active task line touches the EGC RTL, so it gated
nothing. The EGC coverage that remains, and all that is ever needed, is
CI's own `tb_pc98_egc` + `scripts/sim_egc_iow.sh` (both fast, both green).
`sim/golden/streams/` STAYS: CI converts `out_then_read.ops` into a CPU test
program via `tools/ops2prog.py` (build.yml). Streams captured from other
people's software are not kept there: synthetic or our own programs only. If EGC RTL work ever
returns and a differential reference is wanted, re-derive it from
np21w `io/egc.c` deliberately — not by resurrecting this harness.

