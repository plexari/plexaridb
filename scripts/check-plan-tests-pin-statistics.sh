#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-plan-tests-pin-statistics.sh -- a test that asserts a plan plans
# from statistics it chose.
#
# THE CLASS
#
# The graph tables count their writes, so autovacuum analyzes them once
# enough of them changed -- at a moment no test chooses.  A test asserting a
# plan then asserts whatever that ANALYZE sampled.  In the isolation suite,
# whose specs share one database, pdb_nodes can be analyzed between one
# spec's teardown and the next spec's setup, when it holds no row of the
# next spec's label; a Parallel Append the next spec expects then becomes a
# Gather on each branch (one row a branch by estimate).  The answers stay
# right, but the spec no longer runs the plan it exists to run.
#
# THE RULE
#
#   1. test/run_regress.sh turns autovacuum off on every table of the graph
#      access method in the template each regress test is cloned from, so a
#      regress test plans from the statistics its own ANALYZE makes, or from
#      none.
#      It does the same on every other table the extensions own: a vacuum
#      or ANALYZE that changes a table's counts invalidates the plans that
#      read it, and a test counting planner runs counts them planned again.
#   2. An isolation spec that runs EXPLAIN analyzes a graph table itself
#      (autovacuum stays on there: its ANALYZE beside builds and scans is a
#      production condition the suite should meet).
#   3. A TAP test that runs EXPLAIN analyzes a graph table itself or turns
#      autovacuum off in its cluster, or is listed in EXEMPT with the reason
#      its EXPLAIN asserts no plan; a listed test that no longer runs
#      EXPLAIN is removed from the list.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PYEOF'
import glob
import re
import sys

# A TAP test whose EXPLAIN asserts no plan: path -> the reason.  Empty.
EXEMPT = set()

GRAPH_ANALYZE = re.compile(
    r"\bANALYZE\b[^;]*\b(?:plexaridb\.)?(?:pdb_nodes|pdb_edges_topology|pdb_edge_payload)\b",
    re.I)
EXPLAIN = re.compile(r"\bEXPLAIN\b", re.I)
AUTOVACUUM_OFF = re.compile(r"\bautovacuum\s*=\s*off\b", re.I)


def strip_comments(text, line_comment):
    out = []
    for line in text.splitlines():
        s = line.lstrip()
        if any(s.startswith(c) for c in line_comment):
            continue
        out.append(line)
    return "\n".join(out)


bad = []

runner = open("test/run_regress.sh", encoding="utf-8").read()
runner_code = strip_comments(runner, ("#",))
if not re.search(r"extname\s+LIKE\s+'plexaridb%'[^;]*autovacuum_enabled\s*=\s*off",
                 runner_code, re.S):
    bad.append("test/run_regress.sh: the template no longer turns autovacuum off on every "
               "table the extensions own, so a kept plan is invalidated mid-test and a "
               "planner-run count moves")
if not (re.search(r"autovacuum_enabled\s*=\s*off", runner_code)
        and "pdb_graph_am" in runner_code):
    bad.append("test/run_regress.sh: the template no longer turns autovacuum off on the "
               "pdb_graph_am tables, so a regress test's asserted plan follows whatever "
               "autovacuum sampled mid-test")

specs = sorted(glob.glob("test/isolation/specs/*.spec"))
n_specs = 0
for p in specs:
    t = strip_comments(open(p, encoding="utf-8").read(), ("#", "--"))
    n_specs += bool(EXPLAIN.search(t))
    if EXPLAIN.search(t) and not GRAPH_ANALYZE.search(t):
        bad.append(f"{p}: runs EXPLAIN and analyzes no graph table: its plans follow "
                   f"whatever autovacuum last sampled; ANALYZE the fixture in a setup block")

taps = sorted(glob.glob("test/tap/t/*.pl"))
explaining = set()
for p in taps:
    t = strip_comments(open(p, encoding="utf-8").read(), ("#",))
    if not EXPLAIN.search(t):
        continue
    explaining.add(p)
    if p in EXEMPT:
        continue
    if not (GRAPH_ANALYZE.search(t) or AUTOVACUUM_OFF.search(t)):
        bad.append(f"{p}: runs EXPLAIN, analyzes no graph table and leaves autovacuum on: "
                   f"its plans follow whatever autovacuum sampled; ANALYZE the fixture, or "
                   f"append autovacuum = off to the cluster's configuration")
for p in sorted(EXEMPT - explaining):
    bad.append(f"{p}: listed in EXEMPT and runs no EXPLAIN now: remove it")

if bad:
    print("check-plan-tests-pin-statistics: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-plan-tests-pin-statistics: ok (regress template pinned; {n_specs} isolation "
      f"specs and {len(explaining) - len(EXEMPT & explaining)} TAP tests that EXPLAIN choose "
      f"their statistics)")
PYEOF
