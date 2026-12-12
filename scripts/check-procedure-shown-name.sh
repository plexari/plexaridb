#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-procedure-shown-name.sh -- a message about a CALL names the
# procedure as the query wrote it.
#
# THE CLASS
#
# The parser folds a CALL's dotted name to the function it looks up
# (gds.pageRank.stream to gds_pagerank_stream).  An error that names the
# folded form sends a developer moving from Neo4j to search their code for
# gds_pagerank_stream, which it does not contain, so messages name the
# procedure as written.
#
# THE RULE (src/query/cypher)
#
#  1. parse_call keeps the name as written (display_name), and plan_call
#     carries it into the plan.
#  2. No errmsg in cypher_exec.c formats a CALL's procedure_name: the
#     message takes call_shown_name(), or call_function_sql's `shown`.  A
#     hint or detail may name the SQL function.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, sys

def code(path):
    t = open(path, encoding="utf-8").read()
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)

def balanced(t, i):
    d = 0
    for j in range(i, len(t)):
        if t[j] == "(":
            d += 1
        elif t[j] == ")":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return ""

bad = []
P = "src/query/cypher/cypher_parser.c"
pa = code(P)
m = re.search(r"^parse_call\s*\(", pa, re.M)
body = pa[m.end():pa.find("\n}\n", m.end())] if m else ""
if not re.search(r"call->display_name\s*=\s*shown_buf\.data", body):
    bad.append(f"{P}: parse_call must keep the name as written (call->display_name)")
PL = "src/query/cypher/cypher_planner.c"
if not re.search(r"call->display_name\s*=\s*c->display_name", code(PL)):
    bad.append(f"{PL}: plan_call must carry display_name into the plan")

E = "src/query/cypher/cypher_exec.c"
ex = code(E)
for m in re.finditer(r"\berrmsg\s*\(", ex):
    args = balanced(ex, m.end() - 1)
    # a CALL's name (call->, a cast to CypherPlanCall, or call_function_sql's
    # parameter); CREATE and DROP PROCEDURE keep the dotted name as written
    if re.search(r"\bcall\s*->\s*procedure_name\b|CypherPlanCall\s*\*\s*\)\s*\w+\s*\)\s*->\s*procedure_name"
                 r"|(?<!->)(?<!\.)\bprocedure_name\b", args):
        line = ex.count("\n", 0, m.start()) + 1
        bad.append(f"{E}:{line}: an errmsg names a CALL's folded procedure_name; "
                   "use call_shown_name(call) (or `shown` in call_function_sql)")
m = re.search(r"^call_function_sql\s*\(", ex, re.M)
cf = ex[m.end():ex.find("\n}\n", m.end())] if m else ""
if cf.count("ProcedureNotFound") < 2 or not re.search(r"\bshown\b", cf):
    bad.append(f"{E}: call_function_sql's ProcedureNotFound reports must name `shown`")

if bad:
    print("check-procedure-shown-name: a CALL's message can name a procedure the query did not:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-procedure-shown-name: ok")
PY
