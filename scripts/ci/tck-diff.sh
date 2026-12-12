#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# tck-diff.sh -- run the openCypher TCK against the dev container and compare
# each scenario with the committed pass list (tck/baseline_pass.txt).
#
# Fails when a listed scenario no longer passes.  A scenario that starts to
# pass is reported; --update rewrites the list from this run.  Comparing
# totals alone would hide a pass->fail flip behind an unrelated
# fail->pass, and a planner change can break a scenario no regress test
# covers.
#
# The runner renders named-zone offsets through the pip tzdata package,
# whose 2024b release changed pre-1970 history the fixtures expect; the
# Python used must carry tzdata older than 2024b (tck/requirements.txt).
# TCK_PYTHON names it; unset, the first of .venv-tck/bin/python and
# bench/.venv-embed/bin/python that exists.  --check-python tests that
# Python and stops: the gate asks before it builds, so a host without one
# learns the command that makes it at once.
#
# The scenarios run in shards at once (--jobs N, default TCK_JOBS or 4),
# each shard a process with a runner database of its own, emptied before
# each of its scenarios and dropped at the end; --serial runs them one
# after another in one.  A scenario's result does not depend on its shard:
# the report lists every scenario in the serial order either way, and
# scripts/ci/runner-parity.sh holds the two modes to the same pass list.
# --restart restarts the dev container afterwards (pg_ctl stop inside,
# then docker restart), which frees every delta slot the run's databases
# held.
#
# Every scenario runs twice: as it is, then beside a topology graph registered
# in a graph of its own in the runner database (--topology), both held to the list.
#
# Usage: scripts/ci/tck-diff.sh [--update] [--restart] [--serial | --jobs N]
#        scripts/ci/tck-diff.sh --check-python
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

update=0
restart=0
check_python=0
jobs="${TCK_JOBS:-4}"
while [ $# -gt 0 ]; do
    case "$1" in
        --update) update=1; shift ;;
        --check-python) check_python=1; shift ;;
        --restart) restart=1; shift ;;
        --serial) jobs=1; shift ;;
        --jobs) jobs="${2:-}"; shift 2 ;;
        --jobs=*) jobs="${1#--jobs=}"; shift ;;
        *) echo "usage: $0 [--update] [--restart] [--serial | --jobs N] | --check-python" >&2; exit 2 ;;
    esac
done
case "$jobs" in ''|*[!0-9]*|0) echo "tck-diff: --jobs takes a positive number" >&2; exit 2 ;; esac

py="${TCK_PYTHON:-}"
if [ -z "$py" ]; then
    py=.venv-tck/bin/python
    [ -x "$py" ] || [ ! -x bench/.venv-embed/bin/python ] || py=bench/.venv-embed/bin/python
fi
if ! "$py" -c 'import sys, tzdata; sys.exit(0 if tzdata.IANA_VERSION < "2024b" else 1)' 2>/dev/null; then
    echo "tck-diff: the TCK's Python, $py, is missing or lacks tzdata older than 2024b." >&2
    echo "Make one (or name another with TCK_PYTHON):" >&2
    echo "  python3 -m venv .venv-tck && .venv-tck/bin/python -m pip install -r tck/requirements.txt" >&2
    exit 1
fi
[ "$check_python" = 0 ] || exit 0

. scripts/pdb-env.sh
container="$PDB_CONTAINER"
baseline=tck/baseline_pass.txt

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Each shard's runner database takes one of the server's delta slots
# (plexaridb.delta_max_dbs in all), and a database that has used the
# store keeps its slot until it is dropped or the server restarts.  A shard that finds none
# answers every scenario with "delta slot pool exhausted", which reads as
# hundreds of scenarios lost.  So count the free slots first -- a runner
# database this run drops and re-creates gives its slot back, so it counts
# as free -- and run as many shards as there are, saying so; with none,
# stop and say which databases hold them.
if [ "$jobs" -eq 1 ]; then
    runner_dbs="'tck_runner'"
else
    runner_dbs=$(seq 0 $((jobs - 1)) | sed "s/^/'tck_runner_/; s/$/'/" | paste -sd, -)
fi
free=$(docker exec "$container" psql -U postgres -d plexaridb -tAc "
    SELECT current_setting('plexaridb.delta_max_dbs')::int
           - count(*) FILTER (WHERE db_name NOT IN ($runner_dbs))
    FROM plexaridb.pdb_graph_store_pool_info()" 2>/dev/null | tr -d '[:space:]')
case "$free" in
    ''|*[!0-9-]*)
        echo "tck-diff: could not count the free delta slots in $container; running $jobs shard(s)" >&2 ;;
    *)
        if [ "$free" -lt 1 ]; then
            echo "tck-diff: FAIL -- no delta slot is free in $container (plexaridb.delta_max_dbs, all held); the runner database would get none" >&2
            docker exec "$container" psql -U postgres -d plexaridb -tAc \
                "SELECT '  held by ' || db_name FROM plexaridb.pdb_graph_store_pool_info() ORDER BY 1" >&2 2>/dev/null
            echo "  Restart the container, or drop scratch databases, and run again." >&2
            exit 1
        fi
        if [ "$free" -lt "$jobs" ]; then
            echo "tck-diff: only $free delta slot(s) free in $container; running $free shard(s), not $jobs" >&2
            jobs=$free
        fi ;;
esac

# One run against the list: $1 the run's name in its heading, $2 the runner's
# further options, $3 whether this run may rewrite the list.
run_pass() {
    label="$1"; extra="$2"; pass_update="$3"; pass_status=0
    rm -f "$work/report.json" "$work/run.log"
    echo "=== openCypher TCK against $baseline ($jobs at a time)$label ==="
    started=$SECONDS
    PDB_CONTAINER="$container" "$py" tck/run_tck.py --jobs "$jobs" $extra --report "$work/report.json" > "$work/run.log" 2>&1
    rc=$?
    grep -E "^TOTAL|^Time:" "$work/run.log" || tail -5 "$work/run.log"
    echo "tck-diff: ran in $((SECONDS - started))s"

    if [ $rc -ne 0 ] || [ ! -s "$work/report.json" ]; then
        echo "tck-diff: the TCK runner failed (exit $rc)" >&2
        tail -20 "$work/run.log" >&2
        pass_status=1
    else
        "$py" - "$work/report.json" "$baseline" "$pass_update" <<'PY'
import json, sys
report, baseline, update = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
now, seen = {}, {}
for s in json.load(open(report))["scenarios"]:
    k = f"{s['feature']}\t{s['name']}"
    seen[k] = seen.get(k, 0) + 1
    if seen[k] > 1:            # an outline whose rows render the same name
        k += f" #{seen[k]}"
    now[k] = (s["status"], s.get("detail", ""))
header, listed = [], []
for line in open(baseline):
    line = line.rstrip("\n")
    (header if line.startswith("#") else listed).append(line)
listed_set = set(listed)
lost = [k for k in listed if now.get(k, ("missing", ""))[0] != "pass"]
gained = sorted(k for k, (st, _) in now.items() if st == "pass" and k not in listed_set)
for k in lost:
    st, detail = now.get(k, ("missing", ""))
    print(f"  LOST  {k.replace(chr(9), ' :: ')}  [{st}] {detail[:200]}")
for k in gained:
    print(f"  GAINED {k.replace(chr(9), ' :: ')}")
passing = sum(1 for st, _ in now.values() if st == "pass")
print(f"tck-diff: {passing}/{len(now)} pass; {len(lost)} lost, {len(gained)} gained against the list")
if update:
    rows = sorted(k for k, (st, _) in now.items() if st == "pass")
    with open(baseline, "w") as f:
        f.write("\n".join(header) + "\n" + "\n".join(rows) + "\n")
    print(f"tck-diff: {baseline} rewritten ({len(rows)} scenarios)")
    sys.exit(0)
if gained:
    print("tck-diff: scenarios that now pass are not in the list -- run with --update and commit it")
sys.exit(1 if lost else 0)
PY
        pass_status=$?
    fi
    return $pass_status
}

status=0
run_pass "" "" "$update" || status=1
# The same scenarios beside a topology graph registered in a graph of its own:
# the mode ships without a switch, so the paths a database with one takes are
# held to the same list (tck/run_tck.py --topology).
if [ "$update" -eq 0 ]; then
    run_pass ", a topology graph registered" "--topology" 0 || status=1
fi

if [ $restart -eq 1 ]; then
    echo "tck-diff: restarting $container"
    docker exec -u postgres "$container" pg_ctl stop -m fast -D /var/lib/postgresql/data >/dev/null 2>&1
    docker restart -t 5 "$container" >/dev/null
    for _ in $(seq 1 60); do
        docker exec "$container" pg_isready -U postgres >/dev/null 2>&1 && break
        sleep 2
    done
fi
exit $status
