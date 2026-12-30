#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# ci_profile.sh release|debug -- set the two profile switches in fpga/config.tcl.
#
#   release: ENABLE_OPNA on,  PC98_JTAG off (the committed state; what ships)
#   debug:   ENABLE_OPNA off, PC98_JTAG on  (scripts/jtag_*; both do not fit)
#
# The firmware follows ENABLE_OPNA: rebuild it (make -C firmware clean all)
# after switching, and do not commit the debug state.
set -euo pipefail
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "${1:-}" in
    release) opna=on;  jtag=off ;;
    debug)   opna=off; jtag=on ;;
    *) echo "usage: ci_profile.sh release|debug" >&2; exit 2 ;;
esac
python3 - ENABLE_OPNA=$opna PC98_JTAG=$jtag <<'PY'
import re, sys
p = 'fpga/config.tcl'
s = open(p, encoding='utf-8').read()
for arg in sys.argv[1:]:
    name, state = arg.split('=')
    line = f'set_global_assignment -name VERILOG_MACRO "{name}=1"'
    s, n = re.subn(rf'(?m)^(#\s*)?{re.escape(line)}$', line if state == 'on' else '# ' + line, s)
    if n != 1:
        sys.exit(f'{p}: expected one {name} line, found {n}')
open(p, 'w', encoding='utf-8').write(s)
PY
echo "profile: $1"
grep -n 'VERILOG_MACRO "' fpga/config.tcl
