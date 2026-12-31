#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# version.sh [commit]
#
# Prints the version a build of <commit> carries. Nobody edits a number for an
# ordinary release: it is one patch above the newest vX.Y.Z tag of the public
# repository. For a bigger step, raise "version" in core.json: when that is
# above the newest tag, it is used as it stands. A commit that is already
# tagged keeps its own version, so packaging a release again changes nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="${VERSION_REPO:-https://github.com/MusiQ-DA/pc98-pocket}"
TAGS=$(git ls-remote --tags "$REPO" 'v*') || { echo "cannot read the tags of $REPO" >&2; exit 1; }
TAGS="$TAGS" python3 - "${1:-}" <<'PY'
import json, os, re, sys
commit = sys.argv[1]
base = json.load(open('core.json'))['core']['metadata']['version']
def key(v): return tuple(map(int, v.split('.')))
assert re.fullmatch(r'\d+\.\d+\.\d+', base), f'core.json version {base!r} is not X.Y.Z'
tags = []
for line in os.environ['TAGS'].splitlines():
    sha, ref = line.split()
    # an annotated tag has a second line, ending in ^{}, with the commit itself
    m = re.fullmatch(r'refs/tags/v(\d+\.\d+\.\d+)(\^\{\})?', ref)
    if m:
        tags.append((key(m[1]), sha))
own = [v for v, sha in tags if commit and sha == commit]
if own:
    v = max(own)
else:
    v = key(base)
    if tags and max(tags)[0] >= v:
        a, b, c = max(tags)[0]
        v = (a, b, c + 1)
print('.'.join(map(str, v)))
PY
