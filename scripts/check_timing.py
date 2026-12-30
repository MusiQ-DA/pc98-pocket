#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""check_timing.py <ap_core.sta.summary> -- fail on any negative slack.

quartus_sh --flow compile succeeds with violated timing; this is the gate. An
empty or unparsable summary fails too: no numbers is not a pass.
"""
import re
import sys

rows, kind = [], None
for line in open(sys.argv[1], errors='ignore'):
    if m := re.match(r'Type\s*:\s*(.*)', line):
        kind = m[1].strip()
    elif m := re.match(r'Slack\s*:\s*(-?[\d.]+)', line):
        rows.append((float(m[1]), kind))
if not rows:
    sys.exit(f'::error::{sys.argv[1]}: no slack figures')
rows.sort()
bad = [r for r in rows if r[0] < 0]
for slack, kind in bad or rows[:5]:
    print(f'{slack:8.3f}  {kind}')
if bad:
    sys.exit(f'::error::timing not met: {len(bad)} of {len(rows)} checks, worst {bad[0][0]} ({bad[0][1]})')
print(f'timing met: {len(rows)} checks, worst slack {rows[0][0]}')
