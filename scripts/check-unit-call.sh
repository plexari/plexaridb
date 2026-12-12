#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-unit-call.sh -- a unit CALL subquery passes every outer row through.
#
# THE CLASS
#
# A CALL subquery whose body ends without RETURN runs for its effects, and
# every outer row continues unchanged.  Output formed from the body's rows,
# as for a returning subquery, is wrong here: a body that matches nothing
# drops the outer row (UNWIND [1,2,3] AS x CALL { WITH x MATCH
# (n:Missing {k: x}) SET n.y = 1 } RETURN x answers no rows), and one that
# matches several repeats it.
#
# THE RULE
#
# 1. CypherPlanCallSubquery carries `unit`, which the planner sets from the
#    body's last clause: no RETURN, or FINISH.
# 2. exec_call_subquery answers a unit subquery from the outer row, before
#    it reads the body's rows: once per input row (call_add_outer_row), and
#    one row when the CALL has no input.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

bad = []


def strip(s):
    s = re.sub(r"/\*.*?\*/", " ", s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def body_of(text, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", text, re.M)
    if not m:
        return None
    i, depth = m.end(), 1
    while i < len(text) and depth:
        depth += {"{": 1, "}": -1}.get(text[i], 0)
        i += 1
    return text[m.end():i]


plan = strip(open("src/query/cypher/cypher_plan.h").read())
m = re.search(r"typedef struct CypherPlanCallSubquery\s*\{(.*?)\}\s*CypherPlanCallSubquery;", plan, re.S)
if not m or not re.search(r"\bbool\s+unit\s*;", m.group(1)):
    bad.append("src/query/cypher/cypher_plan.h: CypherPlanCallSubquery has no `unit` flag")

planner = strip(open("src/query/cypher/cypher_planner.c").read())
sets = re.search(r"plan_csq->unit\s*=\s*last\s*==\s*NULL\s*\|\|[^;]*CYP_AST_RETURN[^;]*is_finish[^;]*;", planner, re.S)
if not sets:
    bad.append("src/query/cypher/cypher_planner.c: plan_csq->unit is not set from the body's last "
               "clause (no RETURN, or FINISH)")

ex = strip(open("src/query/cypher/cypher_exec.c").read())
body = body_of(ex, "exec_call_subquery")
if body is None:
    bad.append("src/query/cypher/cypher_exec.c: exec_call_subquery not found")
else:
    # the CALL with no input: the unit answer before the body's rows are mapped
    standalone = body.find("if (child_rs == NULL)")
    unit_sa = body.find("if (csq->unit)", standalone)
    first_map = body.find("for (j = 0; j < inner_rs->row_count", standalone)
    if standalone < 0 or unit_sa < 0 or first_map < 0 or unit_sa > first_map:
        bad.append("src/query/cypher/cypher_exec.c: exec_call_subquery's no-input path does not "
                   "answer a unit subquery before mapping the body's rows")
    # each input row: the outer row, before the body's rows are read
    per_row = re.search(r"if\s*\(\s*csq->unit\s*\)\s*call_add_outer_row\s*\(\s*rs\s*,\s*(?:&child_rs->rows\[i\]|orow)\b",
                        body)
    reads = re.search(r"else\s+if\s*\(\s*inner_rs\s*!=\s*NULL\s*&&\s*inner_rs->row_count\s*>\s*0\s*\)", body)
    if not per_row or not reads or per_row.start() > reads.start():
        bad.append("src/query/cypher/cypher_exec.c: exec_call_subquery's per-row path does not pass "
                   "a unit subquery's outer row through before reading the body's rows")

if bad:
    print("check-unit-call: a unit CALL subquery can change the outer row count:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-unit-call: OK")
PY
