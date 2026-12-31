#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""ci_run.py -- which CI run to put on the card.

    ci_run.py find            newest release run of main (number, or "none")
    ci_run.py wait N          block until run N is over; then report it
    ci_run.py fetch N DIR     download its release bitstream, print
                              "<rbf path> <head sha>"

A run is a release run when it carries (or, while it runs, will carry) the
`bitstream-release` artifact. Pull-request runs build no bitstream, and debug
runs carry `bitstream`, which has the JTAG probe and no OPNA:
scripts/deploy_jtag.sh is their way to the hardware, and `fetch` refuses them.
"""
import os
import sys
import time
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ghlib

# CI_REPO: take the run from another repository, such as a development copy.
R = '/repos/' + os.environ.get('CI_REPO', 'MusiQ-DA/pc98-pocket')
POLL, MAX_WAIT = 45, 5400


def gh(path):
    """ghlib.gh, but an API outage is a retry, not a traceback."""
    for left in range(4, -1, -1):
        try:
            return ghlib.gh(path)
        except (Exception, SystemExit) as e:
            if not left:
                sys.exit(f'GitHub API: {e}')
            time.sleep(15)


def runs(query=''):
    for page in range(1, 11):
        got = gh(f'{R}/actions/workflows/build.yml/runs?per_page=100&page={page}{query}')['workflow_runs']
        yield from got
        if len(got) < 100:
            return


def by_number(n):
    for r in runs():
        if r['run_number'] == n:
            return r
    sys.exit(f'run#{n} not found')


def artifacts(r):
    return {a['name']: a for a in gh(f"{R}/actions/runs/{r['id']}/artifacts?per_page=100")['artifacts']
            if not a.get('expired')}


def find():
    head = gh(f'{R}/commits/main')['sha']
    looked = 0
    for r in runs('&branch=main'):
        if r['event'] == 'pull_request' or '(debug)' in r['display_title']:
            continue
        # A run still going counts for the head only: that is the one to wait
        # for. Anything older has to have a bitstream to show. (A docs-only push
        # starts no run, so the newest bitstream can belong to an older commit.)
        if r['status'] != 'completed':
            if r['head_sha'] == head:
                return r
        elif 'bitstream-release' in artifacts(r):
            return r
        elif (looked := looked + 1) == 20:
            break
    return None


def wait(n):
    r = by_number(n)
    waited = 0
    while r['status'] != 'completed':
        if waited >= MAX_WAIT:
            sys.exit(f'gave up on run#{n}')
        time.sleep(POLL)
        waited += POLL
        r = gh(f"{R}/actions/runs/{r['id']}")
    print(f"run#{n} {r['conclusion']}, commit {r['head_sha'][:10]}: {r['display_title']}")
    if r['conclusion'] != 'success':
        for j in gh(f"{R}/actions/runs/{r['id']}/jobs?per_page=100")['jobs']:
            if j['conclusion'] not in ('success', 'skipped'):
                bad = [s['name'] for s in j['steps'] if s['conclusion'] == 'failure']
                print(f"  WARNING: job {j['name']} is {j['conclusion']}: {'; '.join(bad)}")


def fetch(n, base):
    r = by_number(n)
    arts = artifacts(r)
    if 'bitstream-release' not in arts:
        if 'bitstream' in arts:
            sys.exit(f'run#{n} is a debug build (JTAG probe, no sound) -- flash it with scripts/deploy_jtag.sh')
        sys.exit(f'run#{n} has no bitstream: the compile failed, or the artifact expired')
    a = arts['bitstream-release']
    # keyed by the artifact, not the run: a re-run keeps its number
    dest = os.path.join(base, f"artifact_{n}_{a['id']}")
    rbf = os.path.join(dest, 'ap_core.rbf')
    if not os.path.exists(rbf):
        os.makedirs(dest, exist_ok=True)
        z = os.path.join(dest, 'a.zip')
        code, _ = ghlib.http('GET', a['archive_download_url'], out=z)
        if code != 200:
            sys.exit(f'download failed: HTTP {code}')
        with zipfile.ZipFile(z) as f:
            f.extractall(dest)
            # upload-artifact strips the paths' common prefix, so the depth varies
            inner = [m for m in f.namelist() if os.path.basename(m) == 'ap_core.rbf']
        os.remove(z)
        if len(inner) != 1:
            sys.exit('no ap_core.rbf in the artifact')
        if inner[0] != 'ap_core.rbf':
            os.link(os.path.join(dest, inner[0]), rbf)
    print(rbf, r['head_sha'])


def main():
    a = sys.argv[1:]
    if a == ['find']:
        r = find()
        print(r['run_number'] if r else 'none')
    elif len(a) == 2 and a[0] == 'wait':
        wait(int(a[1]))
    elif len(a) == 3 and a[0] == 'fetch':
        fetch(int(a[1]), a[2])
    else:
        sys.exit(__doc__)


if __name__ == '__main__':
    main()
