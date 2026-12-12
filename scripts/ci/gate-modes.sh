#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# gate-modes.sh -- whether two gate runs reached the same verdicts.
#
# ./docker-dev.sh check runs the steps after the build side by side;
# ./docker-dev.sh check --serial runs them one at a time through the same
# code.  Each run writes its verdicts to verdicts.txt in a directory of its
# own, <PDB_GATE_ROOT>/<container>/<UTC time>-<mode>-<process id>/ (the root
# defaulting to /tmp/pdb_gate), a line a step after the build ("step <id> pass|fail|timeout") and a line
# a rule ("rule <name> pass|fail"), and any notes a rule left ("note
# <rule> <text>": a check it could not run, a count of advisory findings).
# This compares two such files:
#
#   - each holds every rule (scripts/check-*.sh, but the ones docker-dev.sh
#     exempts in GATE_EXEMPT_CHECKS) exactly once, and every step after the
#     build (GATE_POST_STEPS, GATE_ALONE_SERVER_STEPS, GATE_LAST_STEPS) exactly once;
#   - the two hold the same lines, notes included.
#
# Its teeth: after a pass it compares the first file with one rule's line
# taken out, and that comparison has to fail.
#
# Usage: scripts/ci/gate-modes.sh [<verdicts-a> <verdicts-b>]
#        (default: the newest parallel and the newest --serial run's files
#        for the container PDB_CONTAINER names, as scripts/pdb-env.sh sets it)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
. scripts/pdb-env.sh

# The verdicts of the newest run of a mode: the directory names begin with
# the run's UTC time, so they sort by it.
newest() {
    local d
    d=$(ls -d "${PDB_GATE_ROOT:-/tmp/pdb_gate}/$PDB_CONTAINER"/*-"$1"-*/ 2>/dev/null |
        sort | tail -1)
    if [ -n "$d" ]; then echo "${d%/}/verdicts.txt"
    else echo "${PDB_GATE_ROOT:-/tmp/pdb_gate}/$PDB_CONTAINER/<no $1 run>/verdicts.txt"; fi
}
a="${1:-$(newest parallel)}"
b="${2:-$(newest serial)}"
for f in "$a" "$b"; do
    [ -s "$f" ] || { echo "gate-modes: FAIL -- no verdicts in $f (run the gate in that mode first)"; exit 1; }
done

compare() {
    python3 - "$1" "$2" <<'PY'
import collections
import glob
import os
import re
import sys

dd = open("docker-dev.sh", encoding="utf-8").read()

def array(name):
    m = re.search(r"^%s=\(\n(.*?)^\)" % name, dd, re.M | re.S)
    if not m:
        sys.exit(f"gate-modes: FAIL -- docker-dev.sh has no {name}")
    return re.findall(r'^\s*"([^"]*)"', m.group(1), re.M)

exempt = {e.split(":", 1)[0] for e in array("GATE_EXEMPT_CHECKS")}
rules = {os.path.basename(f)[len("check-"):-len(".sh")] for f in glob.glob("scripts/check-*.sh")} - exempt
steps = {e.split(";", 1)[0] for e in array("GATE_POST_STEPS") + array("GATE_ALONE_SERVER_STEPS") + array("GATE_LAST_STEPS")}
if not rules or not steps:
    sys.exit("gate-modes: FAIL -- found no rules or no steps to expect; has docker-dev.sh's layout drifted?")

bad = []
seen = {}
for path in sys.argv[1:3]:
    raw = [l.rstrip("\n") for l in open(path, encoding="utf-8") if l.strip()]
    # A note ("note <rule> <text>", lint's skipped checks and finding counts)
    # is compared whole between the runs but is no verdict.
    notes = sorted(l for l in raw if l.startswith("note "))
    lines = [l.split() for l in raw if not l.startswith("note ")]
    malformed = [" ".join(l) for l in lines
                 if len(l) != 3 or l[0] not in ("rule", "step") or l[2] not in ("pass", "fail", "timeout")]
    bad += [f"{path}: a line that is not a verdict: {m}" for m in malformed]
    count = collections.Counter((l[0], l[1]) for l in lines if len(l) == 3)
    for kind, want in (("rule", rules), ("step", steps)):
        got = {n for (k, n) in count if k == kind}
        bad += [f"{path}: {kind} {n} has no verdict" for n in sorted(want - got)]
        bad += [f"{path}: {kind} {n} is not one the gate has" for n in sorted(got - want)]
        bad += [f"{path}: {kind} {n} has {c} verdicts, not one" for (k, n), c in sorted(count.items())
                if k == kind and c > 1]
    seen[path] = sorted(" ".join(l) for l in lines) + notes
pa, pb = sys.argv[1:3]
only_a = sorted(set(seen[pa]) - set(seen[pb]))
only_b = sorted(set(seen[pb]) - set(seen[pa]))
bad += [f"only in {pa}: {l}" for l in only_a] + [f"only in {pb}: {l}" for l in only_b]
if bad:
    print("gate-modes: FAIL -- the two runs differ, or one is missing a verdict:")
    for x in bad[:60]:
        print("  " + x)
    sys.exit(1)
fails = [l for l in seen[pa] if not l.endswith(" pass")]
print(f"gate-modes: the two runs agree on {len(rules)} rules and {len(steps)} steps"
      + (f" ({len(fails)} not passing in both: {', '.join(fails)})" if fails else ", every one passing"))
PY
}

compare "$a" "$b"

# The teeth: the first file with one rule's verdict taken out must fail.
dropped=$(mktemp)
trap 'rm -f "$dropped"' EXIT
grep -m1 '^rule ' "$a" | cut -d' ' -f2 > "$dropped.name"
awk -v n="$(cat "$dropped.name")" '!($1 == "rule" && $2 == n)' "$a" > "$dropped"
if compare "$dropped" "$b" > /dev/null 2>&1; then
    echo "gate-modes: FAIL -- with rule $(cat "$dropped.name")'s verdict taken out the comparison still passed: it has no teeth"
    rm -f "$dropped.name"
    exit 1
fi
echo "gate-modes: and with rule $(cat "$dropped.name")'s verdict taken out it fails, as it should"
rm -f "$dropped.name"
