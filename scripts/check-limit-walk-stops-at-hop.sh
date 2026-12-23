#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-limit-walk-stops-at-hop.sh -- a LIMIT is handed to the first hop
# below it and to nothing under that hop.
#
# THE CLASS
#
# The planner walks down from a Limit and tells the operators it passes
# that they may stop after that many rows.  A hop may stop at K rows of
# its own; its input may not, because a row of the input can have no
# relationship to follow.  A walk that continues through a chain of hops
# makes the first hop of `MATCH (a)-->(b)-->(c) RETURN c LIMIT 3` stop as
# well, and when its first rows are dead ends the statement returns fewer
# rows than exist, or none.
#
# THE RULE
#
# In the walk that sets limit_hint from a Limit (cypher_planner.c), the
# Expand case and the VarExpand case each end the walk (walk = NULL) and
# neither steps to its child.  A hop whose rows a folded closing pattern
# (triadic_pred) is tested on afterwards takes no limit there, and no
# top-K or key prune from a Sort above it: the test removes rows as a
# Filter would.  The differential's limit_chain family
# (test/fastpath/gen.py) holds the behaviour: it counts a chain of mostly
# dead ends whole and under a LIMIT, and is drawn on every seed.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 - src/query/cypher/cypher_planner.c test/fastpath/fastpath_diff.py <<'PY'
import re, sys

path, diff = sys.argv[1], sys.argv[2]
src = re.sub(r"/\*.*?\*/", "", open(path, encoding="utf-8").read(), flags=re.S)
bad = []
cases = {}
for tag, typ in (("CYP_PLAN_EXPAND", "CypherPlanExpand"), ("CYP_PLAN_VAR_EXPAND", "CypherPlanVarExpand")):
    found = [m for m in re.finditer(r"case %s:\s*\{(.*?)\bbreak;\s*\}" % tag, src, re.S)
             if re.search(r"->limit_hint = plan_limit_as_int\(adjusted\);", m.group(1))]
    if len(found) != 1:
        bad.append(f"{path}: expected one {tag} case that takes the limit in the walk below a Limit, "
                   f"found {len(found)}")
        continue
    body = re.sub(r"\s+", " ", found[0].group(1))
    if "walk = NULL;" not in body or "walk = walk->child" in body:
        bad.append(f"{path}: the {tag} case of the limit walk goes on below the hop; "
                   "the hop's input must be whole")
    if tag == "CYP_PLAN_EXPAND" and \
       "if (exp->triadic_pred == NULL) exp->limit_hint = plan_limit_as_int(adjusted);" not in body:
        bad.append(f"{path}: a hop with a folded closing pattern takes the limit; "
                   "the pattern is tested on the hop's rows afterwards")
flat = re.sub(r"\s+", " ", src)
if "exp_target = (CypherPlanExpand *) walk; if (exp_target->triadic_pred != NULL) prune_ok = false;" not in flat:
    bad.append(f"{path}: the top-K walk prunes a hop with a folded closing pattern")
r = open(diff, encoding="utf-8").read()
if not re.search(r"qg\.limit_chain\(\)\s*for\s*_\s*in\s*range\(a\.limit_chain_reads\)", r) or \
   not re.search(r'"--limit-chain-reads", type=int, default=[1-9]', r):
    bad.append(f"{diff}: the limit_chain family is not drawn by default")
if bad:
    print("check-limit-walk-stops-at-hop: FAILED")
    print("\n".join(bad))
    sys.exit(1)
print("check-limit-walk-stops-at-hop: a LIMIT stops at the first hop below it")
PY
