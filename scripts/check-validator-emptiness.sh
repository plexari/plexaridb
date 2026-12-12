#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-validator-emptiness.sh — the accuracy validator cannot report two
# empty result sets as agreement.
#
# WHY THIS EXISTS
#
# A benchmark query that returns 0 rows from PlexariDB and 0 rows from
# Neo4j compares as a "match": _compare_rows compares two normalized lists,
# and two empty lists are equal.  Neither the match nor the timings mean
# anything then: the engines agree because there is nothing to disagree
# about, and the timings measure how fast each engine finds a result set
# empty.  An accuracy run can score a clean sheet with such a query in
# it, validating nothing.
#
# The bug class is "a benchmark or test that passes because it exercises
# nothing". This gate pins the distinction that makes it visible.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v python3 >/dev/null 2>&1; then
    echo "check-validator-emptiness: python3 not available -- SKIPPED"
    exit 0
fi

python3 - <<'PY'
import sys, types, importlib.util, os

# psycopg2/neo4j are not installed on every dev host and are not needed to
# exercise the pure comparison functions.
for name in ("psycopg2", "neo4j"):
    sys.modules.setdefault(name, types.ModuleType(name))
sys.modules["neo4j"].GraphDatabase = object

sys.path.insert(0, os.path.abspath("bench/comparisons"))
spec = importlib.util.spec_from_file_location(
    "vldbc", "bench/comparisons/validate_ldbc.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

GREEN, RED, OFF = "\033[0;32m", "\033[0;31m", "\033[0m"
bad = 0

def check(desc, got, want):
    global bad
    if got == want:
        print(f"  {GREEN}ok{OFF}    {desc}")
    else:
        print(f"  {RED}FAIL{OFF}  {desc}: got {got!r}, expected {want!r}")
        bad += 1

# Two empty results compared with each other: the case this check exists for.
st, _ = m._compare_rows([], [])
check("two empty result sets are NOT reported as a match", st, "unvalidated")

# ...and the distinctions that must survive it.
check("identical rows still match",
      m._compare_rows([(1, 'a')], [(1, 'a')])[0], "match")
check("differing rows still mismatch",
      m._compare_rows([(1, 'a')], [(2, 'b')])[0], "mismatch")

one_sided = m._compare_rows([(1, 'a')], [])[0]
if one_sided == "unvalidated":
    print(f"  {RED}FAIL{OFF}  one empty side must NOT be 'unvalidated' — "
          f"only BOTH empty validates nothing")
    bad += 1
else:
    print(f"  {GREEN}ok{OFF}    one empty side is still a real finding ({one_sided!r})")

# Shortest path keeps its LEGITIMATE empty case: for a reachability query
# "no path exists" is a real answer both engines can agree on. Collapsing
# these two cases into one rule would be the opposite error.
st_sp, detail_sp = m._compare_shortest_path([], [])
check("shortest-path 'no path exists' is still a match", st_sp, "match")
if "no path" not in detail_sp:
    print(f"  {RED}FAIL{OFF}  shortest-path empty detail lost its explanation")
    bad += 1
else:
    print(f"  {GREEN}ok{OFF}    ...and still says why ({detail_sp!r})")

# The summary must be able to count the new status, or a KeyError at the
# end of a long benchmark run loses the whole report.
for icon_status in ("unvalidated",):
    src = open("bench/comparisons/validate_ldbc.py").read()
    if src.count(f'"{icon_status}"') < 3:
        print(f"  {RED}FAIL{OFF}  '{icon_status}' is not wired into the "
              f"summary counters and icon maps")
        bad += 1
    else:
        print(f"  {GREEN}ok{OFF}    '{icon_status}' is wired into summaries and icons")

sys.exit(1 if bad else 0)
PY
rc=$?

echo ""
if [ "$rc" -eq 0 ]; then
    echo "OK — emptiness is reported as unvalidated, not as agreement."
    exit 0
fi
echo "FAILED — the validator can report a vacuous comparison as a match."
exit 1
