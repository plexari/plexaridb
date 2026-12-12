#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# runner-parity.sh -- the regress runner and the TCK runner give the same
# result for every test and scenario whether they run one at a time or
# several at once.
#
# The gate runs both in parallel (test/run_regress.sh --jobs, the TCK in
# shards, emptying a shard's graph only when a scenario wrote to it); a
# test whose result depends on what runs beside it, or on a graph a reset
# would have emptied, would pass or fail by chance there.  This runs each
# serially -- the TCK also resetting before every scenario, as its serial
# mode does -- and in parallel, and compares test by test (ok / not ok) and
# scenario by scenario (pass / fail / skip / error, keyed as tck-diff.sh
# keys them), and prints each mode's wall time.  It is the parallel
# modes' proof, run on demand and after a change to either runner or to
# the parallel lists in test/run_regress.sh (SHARED_TESTS, ALONE_TESTS,
# LONG_TESTS) -- not in every gate.
#
# Usage: scripts/ci/runner-parity.sh [--regress SCHEDULE | --no-regress]
#                                    [--tck | --no-tck] [--jobs N]
#   default: the regress schedule `all` and the whole TCK, 4 at a time.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

schedule=all
do_regress=1
do_tck=1
jobs=4
while [ $# -gt 0 ]; do
    case "$1" in
        --regress) schedule="$2"; do_regress=1; shift 2 ;;
        --no-regress) do_regress=0; shift ;;
        --tck) do_tck=1; shift ;;
        --no-tck) do_tck=0; shift ;;
        --jobs) jobs="$2"; shift 2 ;;
        *) echo "usage: $0 [--regress SCHEDULE | --no-regress] [--tck | --no-tck] [--jobs N]" >&2; exit 2 ;;
    esac
done

. scripts/pdb-env.sh
container="$PDB_CONTAINER"
py="${TCK_PYTHON:-bench/.venv-embed/bin/python}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
status=0

# The per-test results of the last regress run, by name, without timings.
regress_results() {
    docker exec "$container" cat /plexaridb/test/regression.out \
        | grep -E '^(not )?ok ' \
        | sed -E 's/^(not ok|ok) +[0-9]+ +- +([a-z0-9_]+).*/\2 \1/' | sort
}

if [ "$do_regress" -eq 1 ]; then
    for mode in serial parallel; do
        if [ "$mode" = serial ]; then flag=--serial; else flag="--jobs $jobs"; fi
        started=$SECONDS
        # shellcheck disable=SC2086
        ./test/run_regress.sh $flag "$schedule" > "$work/regress.$mode.log" 2>&1
        echo "runner-parity: regress ($schedule) $mode: $((SECONDS - started))s, $(grep -E '^# ' "$work/regress.$mode.log" | grep -E 'passed|failed' | tail -1)"
        regress_results > "$work/regress.$mode"
    done
    if [ ! -s "$work/regress.serial" ] || [ ! -s "$work/regress.parallel" ]; then
        echo "runner-parity: a regress run left no results" >&2
        status=1
    elif ! diff "$work/regress.serial" "$work/regress.parallel" > "$work/regress.diff"; then
        echo "runner-parity: FAIL -- regress results differ (serial < > parallel):"
        sed 's/^/  /' "$work/regress.diff"
        status=1
    else
        echo "runner-parity: regress: the same $(wc -l < "$work/regress.serial") results"
    fi
fi

if [ "$do_tck" -eq 1 ]; then
    for mode in serial parallel; do
        if [ "$mode" = serial ]; then j=1; reset=always; else j=$jobs; reset=when-written; fi
        started=$SECONDS
        PDB_CONTAINER="$container" "$py" tck/run_tck.py --jobs "$j" --reset "$reset" \
            --report "$work/tck.$mode.json" > "$work/tck.$mode.log" 2>&1
        echo "runner-parity: TCK $mode ($j at a time): $((SECONDS - started))s, $(grep -E '^TOTAL' "$work/tck.$mode.log")"
    done
    "$py" - "$work/tck.serial.json" "$work/tck.parallel.json" <<'PY' || status=1
import json, sys

def statuses(path):
    try:
        scenarios = json.load(open(path))["scenarios"]
    except Exception as e:
        print(f"runner-parity: no TCK report at {path}: {e}")
        sys.exit(1)
    out, seen = {}, {}
    for s in scenarios:
        k = f"{s['feature']} :: {s['name']}"
        seen[k] = seen.get(k, 0) + 1
        if seen[k] > 1:          # as tck-diff.sh keys a repeated name
            k += f" #{seen[k]}"
        out[k] = s["status"]
    return out

serial, parallel = statuses(sys.argv[1]), statuses(sys.argv[2])
differ = sorted(k for k in serial.keys() | parallel.keys()
                if serial.get(k) != parallel.get(k))
for k in differ:
    print(f"  {k}: serial {serial.get(k, 'missing')}, parallel {parallel.get(k, 'missing')}")
if differ:
    print(f"runner-parity: FAIL -- {len(differ)} TCK scenario(s) differ")
    sys.exit(1)
print(f"runner-parity: TCK: the same status for all {len(serial)} scenarios")
PY
fi

exit $status
