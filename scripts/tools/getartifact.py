#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""getartifact.py — download a workflow run's artifact and unpack it.

Supersedes getart2.py, which had a single artifact id baked into the source and
had to be edited for every build.

    python3 scripts/tools/getartifact.py [run_number] [dest_dir] [--allow-failed]

With no run_number the newest successful run is used. --allow-failed unpacks a
run whose overall conclusion is failure -- use it only when you have READ the
job list and know the compile itself succeeded (e.g. only a post-compile
report/gate step went red). Shipping a bitstream from a genuinely failed
compile is what the default guard exists to prevent. Everything goes through
ghlib.http, which pins hosts to dig-resolved addresses because the machine's
system DNS is broken.
"""
import os
import sys
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ghlib

REPO = "MusiQ-DA/pc98-pocket"


def pick_run(run_number):
    runs = ghlib.gh(f"/repos/{REPO}/actions/runs?per_page=30")["workflow_runs"]
    if run_number is None:
        # One workflow now: 'build' carries the quartus bitstream
        # artifact alongside the sim/firmware gates.
        for r in runs:
            if r["conclusion"] == "success" and r["name"] == "build":
                return r
        for r in runs:
            if r["conclusion"] == "success":
                return r
        sys.exit("no successful run found")
    for r in runs:
        if r["run_number"] == run_number:
            return r
    sys.exit(f"run #{run_number} not in the last 30 runs")


def main():
    argv = [a for a in sys.argv[1:] if a != "--allow-failed"]
    allow_failed = "--allow-failed" in sys.argv[1:]
    run_number = int(argv[0]) if len(argv) > 0 else None
    dest = argv[1] if len(argv) > 1 else "build/artifact"

    run = pick_run(run_number)
    print(f"run#{run['run_number']} {run['status']}/{run['conclusion']} "
          f"sha={run['head_sha'][:10]}")
    if run["conclusion"] != "success":
        if not allow_failed:
            sys.exit("that run did not succeed; refusing to unpack its artifact "
                     "(pass --allow-failed if you have checked that the COMPILE "
                     "succeeded and only a later step went red)")
        print("  !! run conclusion is not success -- unpacking anyway "
              "(--allow-failed)")

    arts = ghlib.gh(f"/repos/{REPO}/actions/runs/{run['id']}/artifacts")["artifacts"]
    if not arts:
        sys.exit("run has no artifacts (they expire after 90 days)")

    os.makedirs(dest, exist_ok=True)
    for a in arts:
        if not a["name"].startswith("bitstream"):
            continue            # the packaged core; deploy.sh builds its own
        zpath = os.path.join(dest, a["name"] + ".zip")
        code, _ = ghlib.http("GET", a["archive_download_url"], out=zpath)
        if code != 200:
            sys.exit(f"download failed for {a['name']}: HTTP {code}")
        with zipfile.ZipFile(zpath) as z:
            z.extractall(dest)
            names = z.namelist()
        os.remove(zpath)
        print(f"  {a['name']}: {', '.join(names)}")
    print(f"[done] {dest}")


if __name__ == "__main__":
    main()
