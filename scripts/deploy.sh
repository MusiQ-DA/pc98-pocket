#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# deploy.sh [--run N]
#
# Like deploy.sh, but for the PC-98 core: it has to create the whole core
# directory (MusiQ-DA.PC9801) rather than drop a bitstream into an existing one,
# and it has to place two ROMs the core cannot boot without.
#
# The ROMs are the user's own dumps and are not in this repository. Point
# PC98_ROMS at a directory holding the coherent PC-9801UX set: bios.rom,
# itf.rom and font.rom (README.md, Required ROMs). The set that ran
# P1-P4 turned out to be mixed-generation -- a VM-family BIOS under a UX
# ITF, a "Franken-ROM" -- and it passes the vector checks below, so the
# deploy also pins the UX trio by md5. Anything else is refused unless
# PC98_ANY_ROMS=1 is set deliberately.
set -uo pipefail

# Apple's clang cannot assemble start.S -- it rejects the cc1as flag its own
# driver passes for -march=rv32im -- so prefer Homebrew's LLVM when installed.
# The firmware rebuild failed on exactly this after a fifteen-minute Quartus run
# had already succeeded.
for _d in /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin; do
    [ -x "$_d/clang" ] && { PATH="$_d:$PATH"; break; }
done
cd "$(dirname "$0")/.."

RUN=""
VOL="/Volumes/ANALOGUE"
# ~/.pc98roms is the default so a deploy does not depend on an environment
# variable set in some other shell -- that has cost a run more than once.
ROMS="${PC98_ROMS:-$HOME/.pc98roms}"
SD_POLL=15; MAX_WAIT=5400

while [ $# -gt 0 ]; do
    case "$1" in
        --run)  RUN="$2"; shift 2 ;;
        --roms) ROMS="$2"; shift 2 ;;
        --vol)  VOL="$2";  shift 2 ;;
        *) echo "unknown option: $1"; exit 2 ;;
    esac
done

say() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
# The script waits on two things only a person can supply -- the CI run and
# the physical card -- so the points where a human has to act (or where the
# whole thing is finished) also go to the macOS notification centre and the
# speaker. Nobody should have to watch the log to know it is their turn.
note() {
    osascript -e "display notification \"$*\" with title \"pc98 deploy\"" 2>/dev/null
    command say "$*" 2>/dev/null &
}

[ -n "$ROMS" ] || { say "set PC98_ROMS (or --roms) to a dir with bios.rom and itf.rom"; exit 2; }
for f in bios.rom itf.rom font.rom; do
    [ -f "$ROMS/$f" ] || { say "missing $ROMS/$f"; exit 2; }
done

# Refuse the patched dumps outright rather than spending a hardware run on them.
# A real system BIOS has EA 00 00 80 FD at FFFF0 and a real ITF has
# EA 00 00 00 F8; the circulating patch puts CD 19 over the first two bytes.
check_vec() {
    python3 - "$1" "$2" "$3" <<'PY'
import sys
p, off, want = sys.argv[1], int(sys.argv[2], 16), bytes.fromhex(sys.argv[3])
d = open(p, 'rb').read()
got = d[off:off+len(want)]
print("ok" if got == want else got.hex(' '))
PY
}
v=$(check_vec "$ROMS/bios.rom" 0x17FF0 "ea000080fd")
[ "$v" = "ok" ] || { say "bios.rom reset vector is '$v', want ea 00 00 80 fd -- this is a patched dump"; exit 1; }
v=$(check_vec "$ROMS/itf.rom" 0x7FF0 "ea000000f8")
[ "$v" = "ok" ] || { say "itf.rom reset vector is '$v', want ea 00 00 00 f8 -- this is not an ITF"; exit 1; }

# The vector checks pass for ANY genuine dump -- including the mixed-generation
# set that ran P1-P4 (a VM BIOS assembled from per-chip dumps under a UX ITF).
# That one was only unmasked by a sim run, so do not spend a hardware run on a
# set nobody has identified: pin the coherent PC-9801UX trio. The mixed set is
# parked in ~/.pc98roms/franken-vm-mix-20260913/ if it is ever wanted again.
md5of() { md5 -q "$1"; }
rombad=0
for spec in "bios.rom 3af0ae018c5710eec6e2891064814138" \
            "itf.rom  1d295699ffeab0f0e24e09381299259d" \
            "font.rom 4133b0be0d470920da60b9ed28d2614f"; do
    f=${spec%% *}; want=${spec##* }
    got=$(md5of "$ROMS/$f")
    [ "$got" = "$want" ] && continue
    say "$f md5 is $got, want $want (PC-9801UX set)"
    rombad=1
done
if [ $rombad -ne 0 ]; then
    if [ "${PC98_ANY_ROMS:-}" = "1" ]; then
        say "PC98_ANY_ROMS=1: deploying this unidentified set anyway"
    else
        say "not the pinned PC-9801UX set -- refusing (PC98_ANY_ROMS=1 to override)"
        exit 1
    fi
else
    say "ROMs look genuine; set is the pinned PC-9801UX trio"
fi

# A ROM-pairing gate lived here for one commit and was WRONG: it would have
# refused the correct PC-9801UX set. Its premise -- that the ITF's bank-switch
# routine must have its continuation at the same address in the BIOS image --
# is false, because that routine is COPIED INTO LOW RAM and run from there.

# ---- 1. wait for the run ---------------------------------------------------
CI="python3 scripts/tools/ci_run.py"
if [ -z "$RUN" ]; then
    # A push takes a moment to show up as a run, so "none" is worth waiting on.
    waited=0
    while :; do
        RUN=$($CI find) || { say "could not ask GitHub for the runs"; exit 1; }
        [[ "$RUN" =~ ^[0-9]+$ ]] && break
        [ $waited -ge 600 ] && { say "no release run appeared"; note "deploy failed: no CI run appeared"; exit 1; }
        sleep 20; waited=$((waited + 20))
    done
    say "newest release run is #$RUN"
fi
[[ "$RUN" =~ ^[0-9]+$ ]] || { say "--run wants a number, not '$RUN'"; exit 2; }

# A red job does not stop the deploy as long as there is a bitstream -- a missed
# timing gate or a red sim still leaves something worth trying -- but it is said.
$CI wait "$RUN" | while IFS= read -r l; do say "$l"; done
[ "${PIPESTATUS[0]}" -eq 0 ] || { note "deploy gave up waiting on run $RUN"; exit 1; }

# ---- 2. fetch and package --------------------------------------------------
got=$($CI fetch "$RUN" build) || { say "nothing to deploy from run#$RUN"; exit 1; }
RBF=${got% *}; SHA=${got##* }
say "have $(stat -f%z "$RBF") bytes of bitstream, commit ${SHA:0:10}"
# The firmware below is built from THIS tree, the bitstream from that commit.
git diff --quiet "$SHA" -- firmware fpga 2>/dev/null \
    || say "NOTE: firmware/ or fpga/ here differs from the run's commit ${SHA:0:10}"

SOURCE_COMMIT="$SHA" bash scripts/package.sh "$(dirname "$RBF")" || exit 1
cp "$ROMS/bios.rom" "$ROMS/font.rom" dist/pc98/Assets/pc98/MusiQ-DA.PC9801/
# PC98_FREE_ITF=1 leaves NEC's ITF off the card, so the core's own starts it.
[ "${PC98_FREE_ITF:-}" = 1 ] || cp "$ROMS/itf.rom" dist/pc98/Assets/pc98/MusiQ-DA.PC9801/
# The softcore's firmware rides along as a slot, so a change to an on-screen
# readout is a file copy rather than a Quartus compile. Built here rather than
# assumed current.
make -C firmware >/dev/null || { say "firmware build failed"; exit 1; }

# What that build actually contains: this tree is shared, and it can hold
# another session's work in progress. That is fine to flash when it is
# deliberate -- but it has to be stated, because a diagnostic firmware (polls
# commented out, say) boots to a black screen and that looks like a broken
# bitstream from the couch. This has happened once.
DIRTY=$(cd firmware && git status --porcelain -- . 2>/dev/null | awk '{print $2}' | tr '\n' ' ')
[ -n "$DIRTY" ] && say "NOTE: firmware built from uncommitted sources: $DIRTY"

# The softcore has no divider (ENABLE_DIV(0)), so any div/rem instruction in
# the image is an illegal instruction on hardware -- and a compiler is free to
# invent one for code that never wrote a '/'. clang 23 does exactly that to a
# "% and /=" pair. The Makefile's gate disassembles the built image; run it
# here too, because this tree can be mid-edit in ways CI never saw.
make -C firmware nodiv-verify >/dev/null \
    || { say "the firmware image contains a division instruction -- make nodiv-verify"; exit 1; }

# And check that what came out is actually current.
#
# The first PC-98 deploy shipped a STALE firmware.bin: make had nothing to do
# by its own dependency rules, but the binary on disk predated changes that had
# since been compiled into firmware.vh. The core came up showing a mixture of
# fields that no single build produces -- PC/AT-only rows next to PC-98-only
# ones -- and that took a photograph and twenty minutes to work out.
#
# firmware.vh is committed and CI verifies it against its sources, so it is the
# trustworthy copy: if the binary disagrees with it, the binary is stale.
python3 - <<'PY' || { say "firmware.bin is stale against firmware.vh -- run make"; exit 1; }
import sys
b = open('firmware/firmware.bin', 'rb').read()
v = open('firmware/firmware.vh').read().split()
vb = bytearray()
for w in v:
    vb += int(w, 16).to_bytes(4, 'little')
sys.exit(0 if b == bytes(vb[:len(b)]) else 1)
PY
say "firmware.bin matches firmware.vh"

cp firmware/firmware.bin dist/pc98/Assets/pc98/MusiQ-DA.PC9801/
say "packaged with ROMs"

# ---- 3. write --------------------------------------------------------------
say "waiting for $VOL -- put the Pocket into USB access mode"
note "ready to write -- connect the Pocket's SD card"
# `-d "$VOL"` is not enough. macOS creates the mount point as a plain root-owned
# directory on the boot volume before the filesystem lands on it, so a deploy
# that starts on the first sight of the path writes into that stub and gets
# "Permission denied" on mkdir and "Not a directory" on cp -- twice now. Wait
# for a real mount: an entry in `mount` AND the Cores directory every Pocket
# card has.
waited=0
while ! { mount | grep -q " on $VOL "; } || [ ! -d "$VOL/Cores" ]; do
    [ $waited -ge $MAX_WAIT ] && { say "card never appeared"; note "deploy timed out waiting for the SD card"; exit 1; }
    sleep $SD_POLL; waited=$((waited + SD_POLL))
done
say "card is here"
note "card detected -- writing"

fail=0
mkdir -p "$VOL/Cores/MusiQ-DA.PC9801" "$VOL/Assets/pc98/MusiQ-DA.PC9801" "$VOL/Platforms"
cp -R dist/pc98/Cores/MusiQ-DA.PC9801/* "$VOL/Cores/MusiQ-DA.PC9801/"
cp dist/pc98/Assets/pc98/MusiQ-DA.PC9801/* "$VOL/Assets/pc98/MusiQ-DA.PC9801/"
A="$VOL/Assets/pc98/MusiQ-DA.PC9801"
if [ "${PC98_FREE_ITF:-}" = 1 ] && [ -f "$A/itf.rom" ]; then
    mv "$A/itf.rom" "$A/itf.rom.off"
    say "itf.rom on the card set aside as itf.rom.off"
fi
cp -R dist/pc98/Platforms/* "$VOL/Platforms/"
# The file picker browses Assets/pc98/common/ (where the user's own disks live),
# not the core's private assets dir -- the test image goes there so it can be
# picked like any other disk. A pinned `filename` in data.json does NOT
# auto-bind for deferload slots, it just makes same-name picks no-ops.
mkdir -p "$VOL/Assets/pc98/common"
[ -f testdisk/draw_test.hdm ] && cp -f testdisk/draw_test.hdm "$VOL/Assets/pc98/common/"
# The SCSI self-test disks (testdisk/hdd_test.*) are NOT shipped: the Pocket
# remembers the last Hard Disk pick, so a test image on the card ended up
# booting by default ("SCSI HDD IPL OK" and a halt). Copies left by older
# deploys are removed; scripts/jtag_scsiboot.sh documents copying them by hand.
for f in hdd_test.hdd hdd_test.hdn hdd_test.nhd hdd_test.hdi; do
    rm -f "$VOL/Assets/pc98/common/$f"
done
# Rhythm voices come two ways: put the six source WAVs here under their
# canonical names (2608_bd.wav etc. -- the data.json slots pin those exact
# filenames, no picking) and firmware encodes them at boot -- easiest --
# or put a pre-packed rhythm.bin here for the "Rhythm PCM" slot
# (scripts/rhythm_pack.py <dir of 2608_*.wav> -o assets/rhythm.bin).
# Any bound WAV slot switches the loader to WAV mode and the bin is ignored.
if [ -f assets/rhythm.bin ]; then
    cp -f assets/rhythm.bin "$VOL/Assets/pc98/common/"
    cmp -s assets/rhythm.bin "$VOL/Assets/pc98/common/rhythm.bin" || { say "  BAD rhythm.bin"; fail=1; }
fi
# per-voice WAVs are only copied when the caller put them in assets/wavs/
# -- nothing ships them by default.
for w in assets/wavs/*.wav; do
    [ -f "$w" ] || continue
    cp -f "$w" "$VOL/Assets/pc98/common/"
    cmp -s "$w" "$VOL/Assets/pc98/common/$(basename "$w")" || { say "  BAD $(basename "$w")"; fail=1; }
done
sync

# Verify everything that was written, not just the bitstream. The first run of
# this script reported "written and verified" while the ROMs sat in a directory
# nothing reads: core.json's platform_ids did not match the asset dir, and the
# Pocket looks for assets under Assets/<platform_id>/<core>/. A core with no BIOS comes up
# with no complaint, so the check has to cover the assets and the path.
PLAT=$(python3 -c "
import json
d=json.load(open('dist/pc98/Cores/MusiQ-DA.PC9801/core.json'.strip()))
print(d['core']['metadata']['platform_ids'][0])")
if [ "$PLAT" != "pc98" ]; then
    say "core.json says platform '$PLAT' but the assets went to pc98 -- stopping"
    exit 1
fi

ITF_FILE=Assets/pc98/MusiQ-DA.PC9801/itf.rom
[ "${PC98_FREE_ITF:-}" = 1 ] && ITF_FILE=""
for f in Cores/MusiQ-DA.PC9801/bitstream.rbf_r Cores/MusiQ-DA.PC9801/core.json \
         Cores/MusiQ-DA.PC9801/data.json Assets/pc98/MusiQ-DA.PC9801/bios.rom \
         Assets/pc98/MusiQ-DA.PC9801/font.rom \
         Assets/pc98/MusiQ-DA.PC9801/pc98_itf.rom $ITF_FILE \
         Assets/pc98/MusiQ-DA.PC9801/firmware.bin Platforms/pc98.json \
         Platforms/_images/pc98.bin Cores/MusiQ-DA.PC9801/icon.bin; do
    if cmp -s "dist/pc98/$f" "$VOL/$f"; then
        say "  ok  $f"
    else
        say "  BAD $f"; fail=1
    fi
done
if [ -f testdisk/draw_test.hdm ]; then
    if cmp -s testdisk/draw_test.hdm "$VOL/Assets/pc98/common/draw_test.hdm"; then
        say "  ok  Assets/pc98/common/draw_test.hdm"
    else
        say "  BAD Assets/pc98/common/draw_test.hdm"; fail=1
    fi
fi
[ $fail -eq 0 ] || { say "VERIFY FAILED"; note "deploy VERIFY FAILED"; exit 1; }
say "written and verified to MusiQ-DA.PC9801"

if diskutil eject "$VOL" >/dev/null 2>&1; then
    say "ejected -- ready to test"
    note "deploy done -- card ejected, ready to test"
else
    say "written; eject by hand"
    note "written and verified -- eject the card by hand"
fi
