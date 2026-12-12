#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-zero-row-shortcuts.sh -- a short-circuit that returns no row skips
# only a plan that reads; LIMIT bounds the rows returned, never the writes.
#
# THE CLASS
#
# A literal LIMIT 0 that returns before running its child skips any write
# before it: MATCH (c) DELETE c RETURN 42 LIMIT 0 would delete nothing,
# and SET, REMOVE, CREATE, MERGE and FOREACH likewise, under WITH ...
# LIMIT 0 too.  A dead-predicate elimination that replaces a clause and
# the plan it was given with EmptyResult for a WHERE known to be false
# makes CREATE (n) WITH n WHERE false RETURN n create nothing.  The same
# elimination must not answer no row for an OPTIONAL MATCH: MATCH (a)
# OPTIONAL MATCH (a)-->(b) WHERE 1 = 0 RETURN a, b keeps every a with a
# null b, and OPTIONAL MATCH (n) WHERE false RETURN n gives one null row.
#
# THE RULE (src/query/cypher/)
#
# 1. cypher_plan_reads_only is cypher_plan_first_denied(plan, 0) == NULL:
#    the classifier plexaridb.allowed_operations uses, every sub-plan
#    included, an unclassified node counting as a write.
# 2. Every EmptyResult the planner returns in place of a plan
#    (make_plan_node(CYP_PLAN_EMPTY, ...)) does so under a condition that
#    tests the plan it drops with cypher_plan_reads_only.
# 2b. An OPTIONAL MATCH whose WHERE is known false null-fills: plan_match
#    plans it as the Optional over an EmptyResult with the input as its
#    child, and its EmptyResult for a dead WHERE tests !m->optional.
# 3. exec_limit returns no row before running its child only under a
#    condition that tests the child with cypher_plan_reads_only; every
#    other return comes after the child ran or from a pushdown that needs
#    a limit above zero.
# 4. A walk that hands a LIMIT down to an operator below it (a limit_hint
#    set from a limit) steps through no operator that writes or holds a
#    plan that may (a write, FOREACH, a CALL subquery, WHEN/ELSE, a CALL):
#    a LIMIT n above a write never cuts the write short.
#
# KNOWN LIMITS: a write an expression makes (a side-effecting function in a
# RETURN item, a COLLECT body that writes) is not an operator; the rule,
# like the short-circuit, sees operators only.  The walks are read from the
# text.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
PLAN = os.path.join(root, "src/query/cypher/cypher_planner.c")
EXEC = os.path.join(root, "src/query/cypher/cypher_exec.c")
bad = []


def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


def body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None, -1
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1], i
    return None, -1


def condition_before(t, pos):
    """The condition of the nearest `if (` before pos: its parenthesised text."""
    i = t.rfind("if (", 0, pos)
    if i < 0:
        return ""
    o = t.index("(", i)
    d, j = 0, o
    while j < len(t):
        if t[j] == "(":
            d += 1
        elif t[j] == ")":
            d -= 1
            if d == 0:
                break
        j += 1
    return t[o:j + 1]


plan = strip(open(PLAN).read())
ex = strip(open(EXEC).read())

# 1. The read-only test.
b, _ = body(plan, "cypher_plan_reads_only")
if b is None or not re.search(r"return\s+cypher_plan_first_denied\s*\(\s*node\s*,\s*0\s*\)\s*==\s*NULL\s*;", b):
    bad.append("  cypher_plan_reads_only: not cypher_plan_first_denied(node, 0) == NULL")

# 2. The planner's EmptyResults.
empties = 0
for m in re.finditer(r"return\s+make_plan_node\s*\(\s*CYP_PLAN_EMPTY\b", plan):
    empties += 1
    cond = condition_before(plan, m.start())
    if "cypher_plan_reads_only(" not in cond:
        line = plan.count("\n", 0, m.start()) + 1
        bad.append(f"  cypher_planner.c:{line}: returns EmptyResult without testing the plan "
                   f"it drops with cypher_plan_reads_only")
if empties == 0:
    bad.append("  cypher_planner.c: no EmptyResult found (the rule reads the wrong text)")

# 2b. An OPTIONAL MATCH never answers no row for a WHERE known false: in
#     plan_match an EmptyResult returned for the clause tests !m->optional,
#     and the optional case is the Optional over an EmptyResult (its
#     null-fill), the input kept as its child.
pm, _ = body(plan, "plan_match")
if pm is None:
    bad.append("  plan_match: not found")
else:
    for m in re.finditer(r"return\s+make_plan_node\s*\(\s*CYP_PLAN_EMPTY\b", pm):
        if not re.search(r"!\s*m->optional", condition_before(pm, m.start())):
            bad.append("  plan_match: an EmptyResult for a known-false WHERE that an OPTIONAL "
                       "MATCH reaches (it must null-fill)")
    nf = re.search(r"if\s*\(\s*m->optional\s*&&\s*m->where\s*&&\s*is_trivially_false\s*\(\s*m->where\s*\)\s*\)"
                   r"\s*\{(.*?)return\s+opt\s*;", pm, re.S)
    if nf is None or not re.search(r"make_plan_node\s*\(\s*CYP_PLAN_OPTIONAL", nf.group(1)) \
            or not re.search(r"opt->child\s*=\s*input\s*;", nf.group(1)) \
            or not re.search(r"opt->right_child\s*=\s*make_plan_node\s*\(\s*CYP_PLAN_EMPTY", nf.group(1)):
        bad.append("  plan_match: an OPTIONAL MATCH with a known-false WHERE does not null-fill "
                   "(Optional over EmptyResult, the input its child)")

# 3. exec_limit.
lb, _ = body(ex, "exec_limit")
if lb is None:
    bad.append("  exec_limit: not found")
else:
    run = lb.find("cypher_exec_plan(lim->base.child")
    if run < 0:
        bad.append("  exec_limit: does not run its child")
    for m in re.finditer(r"\breturn\b[^;]*;", lb[:run if run >= 0 else len(lb)]):
        stmt = m.group(0)
        if re.match(r"return\s+pushdown_rs\s*;", stmt):
            cond = condition_before(lb, lb.rfind("try_sort_limit_pushdown(", 0, m.start()))
            if not re.search(r"limit_count\s*>\s*0", cond):
                bad.append("  exec_limit: the sort-limit pushdown is tried for a limit of zero")
            continue
        cond = condition_before(lb, m.start())
        if "cypher_plan_reads_only(lim->base.child)" not in cond:
            bad.append(f"  exec_limit: '{stmt.strip()}' before the child runs, without testing it "
                       f"with cypher_plan_reads_only")

# 4. The walks that hand a LIMIT down.
op = body(plan, "cypher_plan_operation")[0] or ""
writes = set()
for m in re.finditer(r"((?:case\s+CYP_PLAN_\w+\s*:\s*)+)return\s+([^;]+);", op):
    if m.group(2).strip() != "0":
        writes |= set(re.findall(r"CYP_PLAN_\w+", m.group(1)))
holders = {"CYP_PLAN_FOREACH", "CYP_PLAN_CALL_SUBQUERY", "CYP_PLAN_WHEN_ELSE", "CYP_PLAN_CALL"}
forbidden = writes | holders
if len(writes) < 8:
    bad.append(f"  cypher_plan_operation: the writing tags were not found ({sorted(writes)})")
walks = 0
for m in re.finditer(r"->limit_hint\s*=\s*(?!-1\b|0\b)[^;]+;", plan):
    loop = max(plan.rfind("while (walk", 0, m.start()), plan.rfind("while (node", 0, m.start()))
    if loop < 0 or m.start() - loop > 8000:
        continue
    walks += 1
    region = plan[loop:m.start()]
    for tag in sorted(forbidden):
        if re.search(r"\b" + tag + r"\b", region):
            line = plan.count("\n", 0, m.start()) + 1
            bad.append(f"  cypher_planner.c:{line}: the walk that hands this LIMIT down names {tag}, "
                       f"an operator that writes or holds a plan that may")
fb, _ = body(plan, "find_bottom_scan")
for tag in sorted(forbidden):
    if fb and re.search(r"\b" + tag + r"\b", fb):
        bad.append(f"  find_bottom_scan: steps through {tag}")
if walks < 3:
    bad.append(f"  cypher_planner.c: expected the LIMIT hint walks, found {walks}")

if bad:
    print("check-zero-row-shortcuts:")
    print("\n".join(bad))
    sys.exit(1)
print(f"check-zero-row-shortcuts: {empties} EmptyResult(s) and LIMIT 0 skip only a plan that "
      f"reads; {walks} LIMIT hint walk(s) pass no write")
PY
