#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-with-where-scope.sh — a WITH's WHERE is attached in one place,
# which reads each alias as the WITH projected it and every variable the
# WITH drops from a copy the Project carries.
#
# THE CLASS
#
# The WHERE of a WITH filters the WITH's output rows.  A planner that
# rewrites each alias in it to the alias's defining expression and puts
# the Filter above the Project, which overwrites its low slots with the
# items, makes `WITH a.name AS name WHERE name STARTS WITH $p` read the
# name where it expects the node a (a TypeError), and the same for any
# WHERE reading a variable the WITH drops.  Such a rewrite also evaluates
# the defining expression a second time: `WITH rand() AS r WHERE r < 0.5`
# keeps rows whose r is 0.9.  A WITH with DISTINCT or an aggregate whose
# WHERE reads a dropped variable must refuse rather than answer from a
# slot holding something else, and RETURN * must not list variables a
# WITH dropped.
#
# WHAT IT FLAGS
#
# - plan_with (cypher_planner.c) building a Filter itself, or attaching
#   the WHERE other than through plan_with_where;
# - a rewrite of the WITH's WHERE in place (substitute_aliases_in_expr
#   on w->where): the residual reads the aliases as projected, only a
#   pushdown copy is rewritten (with_alias_rewrite);
# - plan_with_where not carrying dropped variables on the Project, or
#   with_alias_rewrite rewriting an alias whose expression may vary
#   (expr_may_vary) or is an aggregate;
# - the analyzer's WITH not refusing, under DISTINCT or an aggregate, a
#   WHERE that reads what it does not project (where_hidden), or not
#   reading an expression it does project through the item's alias
#   (cypher_where_projected_to_aliases) -- into a copy: a subquery's
#   inner query is analyzed again per evaluation in memory that does not
#   outlive it, so a node stored into the statement's tree dangles;
# - the RETURN * column list not skipping the slots out of scope there
#   (star_hidden_slots).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

def body(path, name):
    src = open(path, encoding="utf-8").read()
    m = re.search(r"^" + name + r"\(", src, re.M)
    if not m:
        return None
    i = src.index("{", m.end())
    depth = 0
    for j in range(i, len(src)):
        if src[j] == "{":
            depth += 1
        elif src[j] == "}":
            depth -= 1
            if depth == 0:
                return re.sub(r"/\*.*?\*/", "", src[i:j + 1], flags=re.S)
    return None

PL = "src/query/cypher/cypher_planner.c"
AN = "src/query/cypher/cypher_analyze.c"
QU = "src/query/cypher/cypher_query.c"
bad = []

pw = body(PL, "plan_with")
if pw is None:
    bad.append(f"{PL}: plan_with not found")
else:
    if "CypherPlanFilter" in pw or "CYP_PLAN_FILTER" in pw.replace(
            "walk->tag == CYP_PLAN_FILTER", ""):
        bad.append(f"{PL}: plan_with builds a Filter itself; the WHERE goes "
                   f"through plan_with_where")
    if len(re.findall(r"\bplan_with_where\(", pw)) != 1:
        bad.append(f"{PL}: plan_with does not attach its WHERE through "
                   f"exactly one plan_with_where call")

src = open(PL, encoding="utf-8").read()
if re.search(r"substitute_aliases_in_expr\(\s*w->where", src):
    bad.append(f"{PL}: the WITH's WHERE is rewritten in place "
               f"(substitute_aliases_in_expr on w->where); rewrite a "
               f"pushdown copy (with_alias_rewrite)")

pww = body(PL, "plan_with_where") or ""
if not re.search(r"proj->item_count\s*\+=\s*carried_n", pww) or \
   "clear_slots = carried" not in pww:
    bad.append(f"{PL}: plan_with_where does not carry the dropped variables "
               f"the WHERE reads on the Project and clear them above the "
               f"Filter")

war = body(PL, "with_alias_rewrite") or ""
if not re.search(r"expr_is_aggregate\(ri->expr\)\s*\|\|\s*expr_may_vary\(ri->expr\)",
                 war):
    bad.append(f"{PL}: with_alias_rewrite may rewrite an alias defined by "
               f"an aggregate or by an expression that varies between "
               f"evaluations")

aw = body(AN, "analyze_with") or ""
if not re.search(r"w->distinct\s*\|\|\s*with_has_aggregate\(w\)", aw) or \
   "where_hidden" not in aw or \
   "cypher_where_projected_to_aliases(w->where, w)" not in aw or \
   re.search(r"w->where\s*=\s*cypher_where_projected_to_aliases", aw):
    bad.append(f"{AN}: analyze_with does not refuse, under DISTINCT or an "
               f"aggregate, a WHERE that reads what the WITH does not "
               f"project, or does not read a projected expression through "
               f"its alias")

q = open(QU, encoding="utf-8").read()
if "star_hidden_slots" not in q:
    bad.append(f"{QU}: the RETURN * column list does not skip the slots out "
               f"of scope there (star_hidden_slots)")

if bad:
    print("check-with-where-scope: a WITH's WHERE or RETURN * scope rule "
          "is broken:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-with-where-scope: OK")
PY
