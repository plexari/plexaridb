#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-subquery-feed.sh — every subquery body is planned from the row
# its caller feeds it, whatever its first clause.
#
# THE CLASS
#
# A COLLECT, EXISTS or COUNT body, or a correlated CALL, imports the outer
# variables: the planner seeds its variable table with them and the caller
# runs the plan with the imported row in foreach_feed_rs.  A body that
# reads that row only through a MATCH whose start node was imported (a
# ForeachInput leaf the pattern planner makes) starts from nothing when it
# opens with UNWIND, WITH ... UNWIND, CALL, or a MATCH from an unimported
# node, so the imports are null: COLLECT { UNWIND range(1, x) AS y
# RETURN y } is [] on every row, and a CALL opening a body reads the outer
# row in the CALL's own layout.  So every body starts from the fed row.
#
# WHAT IT FLAGS
#
#   1. plan_single_query not starting its clauses from plan_body_input(p).
#   2. plan_body_input not answering a ForeachInput anchor whenever the
#      planner has imports (p->import_count > 0).
#   3. A query part planned other than through plan_single_query (a second
#      caller would plan a body without the anchor).
#   4. A caller that plans under an import context
#      (cypher_plan_set_import_context or the evaluator's subq_set_imports,
#      or g_import_context in the planner) without feeding the row
#      (ctx->foreach_feed_rs = ...) before it runs the plan
#      (cypher_exec_plan on the inner plan).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
                 src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(text):
    out = {}
    for m in re.finditer(r"^(\w+)\s*\([^;{]*?\)\s*\{", text, re.M):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = (m.start(), text[m.end():i])
    return out

bad = []
PL = "src/query/cypher/cypher_planner.c"
pl = strip_comments(open(PL, encoding="utf-8").read())
fns = functions(pl)

# 1. the body's clauses start from the anchor
sq = fns.get("plan_single_query")
if sq is None or not re.search(r"\bcurrent\s*=\s*plan_body_input\s*\(\s*p\s*\)", sq[1]):
    bad.append(f"{PL}: plan_single_query does not start from plan_body_input(p)")

# 2. the anchor exists whenever there are imports
anchor = fns.get("plan_body_input")
if anchor is None:
    bad.append(f"{PL}: plan_body_input is missing")
else:
    body = anchor[1]
    if not re.search(r"if\s*\(\s*p->import_count\s*<=\s*0\s*\)\s*return\s+NULL\s*;", body) \
       or not re.search(r"make_plan_node\s*\(\s*CYP_PLAN_FOREACH_INPUT", body) \
       or re.search(r"return\s+NULL\s*;", body.split("make_plan_node", 1)[-1]):
        bad.append(f"{PL}: plan_body_input does not answer a ForeachInput "
                   f"anchor whenever p->import_count > 0")

# 3. one way to plan a query part
calls = [m.start() for m in re.finditer(r"\bplan_single_query\s*\(", pl)]
defs = [m.start() for m in re.finditer(r"^plan_single_query\s*\(|^static CypherPlanNode \*plan_single_query\s*\(",
                                       pl, re.M)]
callers = [c for c in calls if not any(abs(c - d) < 40 for d in defs)]
if len(callers) != 1 or "cypher_plan_query" not in fns or \
   not re.search(r"\bplan_single_query\s*\(", fns["cypher_plan_query"][1]):
    bad.append(f"{PL}: plan_single_query must have exactly one caller, "
               f"cypher_plan_query (found {len(callers)})")

# 4. whoever plans under imports feeds the row before running the plan
def check_feeder(path, name, body, set_pat, run_pat):
    for m in re.finditer(set_pat, body):
        rest = body[m.end():]
        run = re.search(run_pat, rest)
        feed = re.search(r"ctx->foreach_feed_rs\s*=\s*&?\w+", rest)
        if run is None:
            continue
        if feed is None or feed.start() > run.start():
            bad.append(f"{path}: {name} plans under an import context and "
                       f"runs the plan without feeding the imported row "
                       f"(ctx->foreach_feed_rs) first")

EX = "src/query/cypher/cypher_expr.c"
ex = strip_comments(open(EX, encoding="utf-8").read())
IMPORT_SET = r"\b(?:cypher_plan_set_import_context|subq_set_imports)\s*\("
INNER_RUN = r"cypher_exec_plan\s*\(\s*inner_plan\b"
n_sites = 0
for name, (start, body) in functions(ex).items():
    check_feeder(EX, name, body, IMPORT_SET, INNER_RUN)
    for m in re.finditer(IMPORT_SET, body):
        if re.search(INNER_RUN, body[m.end():]):
            n_sites += 1
if n_sites < 2:
    bad.append(f"{EX}: expected the EXISTS/COUNT and COLLECT evaluators to "
               f"plan under an import context ({n_sites} found)")

# the CALL executor: a correlated body runs under its own fed row
EC = "src/query/cypher/cypher_exec.c"
ec = strip_comments(open(EC, encoding="utf-8").read())
csq = [b for n, (s, b) in functions(ec).items()
       if "csq->inner_plan" in b and "import_inner_slots" in b]
if not csq:
    bad.append(f"{EC}: the CALL subquery executor (csq->inner_plan with an "
               f"import mapping) is missing")
else:
    for body in csq:
        m = re.search(r"if\s*\(\s*csq->import_count\s*>\s*0\s*\)", body)
        if m is None or not re.search(
                r"ctx->foreach_feed_rs\s*=\s*&?feed_rs\s*;[^}]*?cypher_exec_plan\s*\(\s*csq->inner_plan",
                body[m.start():], re.S):
            bad.append(f"{EC}: the CALL subquery executor does not run a "
                       f"correlated body under its own fed row")

if bad:
    print("check-subquery-feed: a subquery body could start from nothing and "
          "read its imports as null:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-subquery-feed: OK")
PY
