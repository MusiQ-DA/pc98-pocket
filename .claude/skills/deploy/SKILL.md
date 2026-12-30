---
name: deploy
description: Wait for the current CI build, fetch the bitstream, convert it to the Pocket's rbf_r format, wait for the SD card to be mounted, copy, verify and eject. Use when a build has been pushed and the result needs to reach the hardware — including when the card is not plugged in yet, since it waits. Also use to re-flash a specific run number or to target a named core directory.
---

# Deploying a build to the Pocket

`scripts/deploy.sh` does the whole loop for THIS repository's core. Run it
in the background and report what it says; do not re-implement the steps by hand.

```
scripts/deploy.sh             # newest release run of main -> MusiQ-DA.PC9801
scripts/deploy.sh --run 87    # a specific run
scripts/deploy.sh --roms DIR  # a ROM set other than ~/.pc98roms
```

There is no second deploy script any more: the PC/XT one, which wrote
`MusiQ-DA.PCXTDEV` with a `data.json` that had no font slot and an Assets folder
with none of the PC-98 ROMs, went with the PC/XT core itself (2026-09-22).

`deploy.sh` builds the whole `MusiQ-DA.PC9801` core directory: the bitstream,
the PC-98 `data.json` (BIOS=1, ITF=2, Font=3, Firmware=4, Settings=7), and
`bios.rom` / `itf.rom` / `font.rom` / `firmware.bin` into
`Assets/pc98/MusiQ-DA.PC9801/`. **`firmware.bin` is a data slot loaded off the
card, so a new bitstream alone does not replace it** -- which is why a partial
deploy can leave a stale firmware running under a fresh bitstream.

Always launch it with `run_in_background: true`. It polls CI every 45 s and the
card every 15 s, for up to 90 minutes, so it will happily sit waiting while the
user is asleep or the Pocket is unplugged. Tell the user it is running and that
they can plug the card in whenever.

## What it guards against

Each check exists because its absence cost a hardware round trip:

- **A bitstream is enough.** A red sim job or a red timing gate after a good
  compile still leaves a usable one; the script names the red jobs as warnings
  and goes on. Pass those warnings on to the user.
- **Debug runs are refused** (`scripts/tools/ci_run.py`): they carry the JTAG
  probe and no sound, and go over JTAG with `scripts/deploy_jtag.sh`.
- **The converted image's header is verified** before anything touches the card.
  The conversion is a bit-order reversal within each byte, *not* xor 0xFF — the
  wrong one produces a Load error on the Pocket and looks like a core bug.
- **The copy is compared back** off the card, and the card is ejected. macOS
  caches writes; without the eject the Pocket can read the previous image, which
  looks exactly like "the fix did nothing".
