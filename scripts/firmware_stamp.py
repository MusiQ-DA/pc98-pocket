#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""firmware_stamp.py [--check] -- tie firmware.vh to the sources it came from.

make writes firmware/firmware.stamp with this after building firmware.vh: one
hash over the sources and the config.tcl macros the build reads, one each over
firmware.vh and firmware.bin. --check (CI) recomputes them. Comparing hashes
instead of rebuilding keeps the check independent of the compiler version.
"""
import hashlib
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
FW = ROOT / 'firmware'
STAMP = FW / 'firmware.stamp'


def stamp():
    h = hashlib.sha256()
    names = [p for g in ('*.c', '*.h', '*.S', '*.ld', 'Makefile') for p in FW.glob(g)]
    for p in sorted(names, key=lambda p: p.name):
        h.update(p.name.encode() + b'\0' + p.read_bytes() + b'\0')
    cfg = (ROOT / 'fpga/config.tcl').read_text(encoding='utf-8')
    for m in re.findall(r'(?m)^\s*set_global_assignment.*VERILOG_MACRO "(.*)"', cfg):
        h.update(m.encode() + b'\0')
    out = [f'sources {h.hexdigest()}']
    out += [f'{n} {hashlib.sha256((FW / n).read_bytes()).hexdigest()}'
            for n in ('firmware.vh', 'firmware.bin')]
    return '\n'.join(out) + '\n'


if sys.argv[1:] == ['--check']:
    if not STAMP.exists() or STAMP.read_text() != stamp():
        sys.exit('::error::firmware.vh does not match its sources: run make in firmware/ '
                 'and commit firmware.vh, firmware.bin and firmware.stamp')
    print('firmware.vh matches its sources')
else:
    STAMP.write_text(stamp())
