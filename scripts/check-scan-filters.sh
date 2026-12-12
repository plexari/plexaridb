#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-scan-filters.sh — a tier (one of the strategies an operator tries,
# cheapest first) that serves a node scan, or a hop, keeps the pattern
# predicates the planner pushed into it.
#
# THE CLASS
#
# The planner moves NOT (n)-[:R]->() out of the WHERE and into the scan or
# the Expand whose node it constrains, as an anti-join, and the Filter is
# gone.  Every tier that serves that scan or hop without running it must
# then render the anti-join or decline (return no result, so the next
# tier runs).  One that reads the scan's other filters and not this one
# counts every node: count(*) over a label gives the label's size, the
# grouped and degree counts count the hops of nodes the pattern keeps
# out, a PointGet by id returns the node anyway, and a multi-hop collapse
# that renders the outermost hop's anti-joins alone misses the others.
# Two renderings are easy to get wrong: an undirected Expand that names
# its far end by the whole source set, not per row, makes the anti-join
# test the start of a row read the other way round; and an undirected
# pattern with an end label must not test the label on the bound node
# when the edge points at it.
#
# THE RULE
#
#   1. cypher_scan_keeps_label (whether a scan returns every node of its
#      labels) tests every row filter of CypherPlanScanNodes, and every
#      field of the struct is classified below as a row filter, a label
#      field, part of a filter, or not a filter.  A new field fails until
#      it is classified.
#   2. Every function in the executors that reads a scan's labels or
#      filters and does not run the scan accounts for its anti-joins: it
#      asks cypher_scan_keeps_label, reads anti_join_count, or renders them
#      (append_scan_anti_joins).  The exceptions are listed with a reason.
#      And each of these tiers still does: the count
#      tier's store tally and the degree tier ask the helper, the top
#      degree tier declines a scan that does not keep its label, the count
#      and grouped SQL render the anti-joins, the tree tier declines them.
#   3. exec_scan_nodes leaves before rendering its anti-joins only under a
#      gate that requires none.
#   4. The multi-hop collapse renders every hop's anti-joins in its per-hop
#      loop, and the tier that walks a chain of hops in the store without
#      SQL (native_chain_eligible) declines an anti-join on any hop.
#   5. append_anti_join_sql renders an undirected pattern with an end label
#      as the outgoing and the incoming one, each with its own far end.
#   6. The planner pushes no anti-join into an undirected Expand.
#   7. The fast-path differential's generator draws pattern predicates
#      under count and grouped counts in its regular stream
#      (QueryGen.pattern_count).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
                 src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(text):
    """name -> (start offset, params, body) for each top-level function."""
    out = {}
    for m in re.finditer(r"^(\w+)\s*\(([^;{]*?)\)\s*\{", text, re.M):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = (m.start(), m.group(2), text[m.end():i])
    return out

def line_of(text, pos):
    return text.count("\n", 0, pos) + 1

bad = []
PLAN_H = "src/query/cypher/cypher_plan.h"
HELP = "src/query/cypher/cypher_exec_helpers.c"
EXEC = "src/query/cypher/cypher_exec.c"
AGG = "src/query/cypher/cypher_exec_agg.c"
TR = "src/query/cypher/cypher_exec_traverse.c"
PL = "src/query/cypher/cypher_planner.c"
GEN = "test/fastpath/gen.py"

# 1. the helper and the struct's fields
FILTERS = {"inline_props", "scan_where_expr", "node_id_filter",
           "node_id_param_name", "id_list_filter", "id_subquery_sql",
           "id_subquery_sql_param_name", "spatial_box",
           "anti_join_count", "limit_hint", "skip_hint"}
LABELS = {"label", "labels", "label_count", "label_or_group_count",
          "label_or_groups", "label_or_group_sizes"}
PARTS = {"id_list_count", "id_subquery_sql_negated", "anti_join_edge_types",
         "anti_join_edge_type_counts", "anti_join_directions",
         "anti_join_dst_labels", "anti_join_dst_label_counts"}
OTHER = {
    "base": "the plan node header",
    "variable": "the variable bound", "var_slot": "the variable's slot",
    "path_slot": "a one-node path's slot",
    "label_rows": "the label's size, an estimate",
    "sort_hints": "an order", "sort_hint_count": "an order",
    "skip_node_props": "which columns are fetched",
    "index_hint_property": "an access hint", "index_hint_label": "an access hint",
    "scan_hint": "an access hint",
}
ph = strip_comments(open(PLAN_H, encoding="utf-8").read())
sm = re.search(r"typedef struct CypherPlanScanNodes\s*\{(?P<body>.*?)\}\s*CypherPlanScanNodes\s*;",
               ph, re.S)
fields = set(re.findall(r"(\w+)\s*(?:\[[^\]]*\])?\s*;", sm.group("body"))) if sm else set()
for f in sorted(fields - FILTERS - LABELS - PARTS - set(OTHER)):
    bad.append(f"{PLAN_H}: CypherPlanScanNodes.{f} is not classified as a row "
               f"filter, a label field, part of a filter or not a filter")
for f in sorted((FILTERS | LABELS | PARTS | set(OTHER)) - fields):
    bad.append(f"{PLAN_H}: CypherPlanScanNodes.{f} is classified here but is "
               f"not a field (stale)")
hp = strip_comments(open(HELP, encoding="utf-8").read())
hf = functions(hp)
keeps = hf.get("cypher_scan_keeps_label")
if keeps is None:
    bad.append(f"{HELP}: cypher_scan_keeps_label is missing")
else:
    for f in sorted(FILTERS):
        if not re.search(rf"scan->{f}\b", keeps[2]):
            bad.append(f"{HELP}:{line_of(hp, keeps[0])}: cypher_scan_keeps_label "
                       f"does not test {f}")

# 2. every reader of a scan's labels or filters accounts for its anti-joins
READS = re.compile(r"->(?:" + "|".join(sorted(LABELS | FILTERS - {"anti_join_count"})) + r")\b")
EXEMPT = {
    f"{EXEC}:exec_scan_nodes": "the scan itself (rule 3)",
    f"{AGG}:scan_names_a_label": "a label test; serves nothing",
    f"{HELP}:scan_inline_id_node": "resolves an inline id map to a node; its callers account",
    f"{HELP}:cypher_scan_keeps_label": "the helper",
    f"{HELP}:append_scan_id_subquery": "renders one filter into its caller's SQL; the caller accounts",
}
for path in (EXEC, AGG, TR, HELP):
    text = strip_comments(open(path, encoding="utf-8").read())
    for name, (start, params, body) in functions(text).items():
        if f"{path}:{name}" in EXEMPT:
            continue
        for v in sorted(set(re.findall(r"CypherPlanScanNodes\s*\*\s*(\w+)", params + body))):
            if not re.search(rf"\b{v}" + READS.pattern, body):
                continue
            runs = re.search(rf"cypher_exec_plan\s*\(\s*(?:\(\s*CypherPlanNode\s*\*\s*\)\s*)?&?{v}\b", body)
            acct = re.search(rf"cypher_scan_keeps_label\s*\(\s*{v}\s*\)|\b{v}->anti_join_count\b|"
                             rf"append_scan_anti_joins\s*\([^;]*\b{v}\b", body)
            if not runs and not acct:
                bad.append(f"{path}:{line_of(text, start)}: {name} reads the labels "
                           f"or filters of a scan ({v}) without running it and "
                           f"without its anti-joins (cypher_scan_keeps_label, "
                           f"anti_join_count or append_scan_anti_joins)")
for key in EXEMPT:
    path, name = key.split(":")
    if name not in functions(strip_comments(open(path, encoding="utf-8").read())):
        bad.append(f"{path}: exempt function {name} no longer exists (stale)")
ag = strip_comments(open(AGG, encoding="utf-8").read())
af = functions(ag)
TIERS = [
    ("try_count_scan_pushdown",
     r"plexaridb_count_store_paths\s*&&\s*cypher_scan_keeps_label\s*\(\s*scan\s*\)",
     "its store tally asks cypher_scan_keeps_label"),
    ("try_count_scan_pushdown", r"append_scan_anti_joins\s*\(\s*&sql\s*,\s*scan\b",
     "its SQL renders the anti-joins"),
    ("try_scan_grouped_pushdown", r"append_scan_anti_joins\s*\(\s*&sql\s*,\s*scan\b",
     "its SQL renders the anti-joins"),
    ("try_count_degree_pushdown",
     r"scan_shape\s*=\s*\(\s*scan\s*!=\s*NULL\s*&&\s*cypher_scan_keeps_label\s*\(\s*scan\s*\)",
     "its source scan asks cypher_scan_keeps_label"),
    ("try_topn_degree_pushdown",
     r"if\s*\(\s*!\s*cypher_scan_keeps_label\s*\(\s*scan\s*\)\s*\|\|\s*scan->label_or_group_count\s*>\s*0\s*\)\s*return\s+NULL\s*;",
     "it declines a scan that does not keep its label"),
    ("try_aggregate_tree_pushdown",
     r"if\s*\(\s*scan->anti_join_count\s*>\s*0\s*\)\s*return\s+NULL\s*;",
     "it declines a source with anti-joins"),
]
for fn, pat, what in TIERS:
    f = af.get(fn)
    if f is None or not re.search(pat, f[2]):
        bad.append(f"{AGG}: {fn} no longer keeps the pattern predicates: {what}")

# 3. exec_scan_nodes' early exits
ex = strip_comments(open(EXEC, encoding="utf-8").read())
esn = functions(ex).get("exec_scan_nodes")
if esn is None:
    bad.append(f"{EXEC}: exec_scan_nodes is missing")
else:
    body = esn[2]
    render = re.search(r"append_scan_anti_joins\s*\(", body)
    if render is None:
        bad.append(f"{EXEC}: exec_scan_nodes does not render its anti-joins")
    else:
        for g in re.finditer(r"goto\s+scan_process_results\s*;", body[:render.start()]):
            gate = body.rfind("\n    if (", 0, g.start())
            cond = body[gate:body.find("\n    {", gate)] if gate >= 0 else ""
            if not re.search(r"anti_join_count\s*==\s*0", cond):
                bad.append(f"{EXEC}:{line_of(ex, esn[0] + g.start())}: exec_scan_nodes "
                           f"leaves before rendering its anti-joins under a gate "
                           f"that does not require none")

# 4. the multi-hop collapse and the native chain
tr = strip_comments(open(TR, encoding="utf-8").read())
tf = functions(tr)
col = tf.get("try_multihop_collapse")
if col is None or not re.search(
        r"if\s*\(\s*e->anti_join_count\s*>\s*0\s*\)\s*\{[^}]*append_expand_anti_joins\s*\(\s*&sql\s*,\s*e\s*,",
        col[2]) or re.search(r"append_expand_anti_joins\s*\(\s*&sql\s*,\s*outermost\b", col[2]):
    bad.append(f"{TR}: try_multihop_collapse does not render every hop's "
               f"anti-joins in its per-hop loop")
nce = tf.get("native_chain_eligible")
if nce is None or not re.search(
        r"for\s*\(\s*h\s*=\s*1\s*;[^{]*\{[^}]*?if\s*\(\s*e->anti_join_count\s*>\s*0\s*\)\s*return\s+false\s*;",
        nce[2], re.S):
    bad.append(f"{TR}: native_chain_eligible does not decline an anti-join on "
               f"every hop")

# 5. an undirected pattern with an end label
aj = hf.get("append_anti_join_sql")
if aj is None or not re.search(
        r"if\s*\(\s*direction\s*==\s*CYP_REL_BOTH\s*&&\s*dst_label_count\s*>\s*0\s*\)\s*\{\s*"
        r"append_anti_join_sql\s*\([^;]*CYP_REL_RIGHT[^;]*\)\s*;\s*"
        r"append_anti_join_sql\s*\([^;]*CYP_REL_LEFT[^;]*\)\s*;\s*return\s*;", aj[2]):
    bad.append(f"{HELP}: append_anti_join_sql does not render an undirected "
               f"pattern with an end label as the outgoing and the incoming one")

# 6. no anti-join into an undirected Expand
pl = strip_comments(open(PL, encoding="utf-8").read())
pj = functions(pl).get("try_push_anti_join")
if pj is None or not re.search(
        r"if\s*\(\s*exp\s*&&\s*exp->direction\s*!=\s*CYP_REL_BOTH\s*\)\s*\{\s*add_anti_join_to_expand\s*\(",
        pj[2]):
    bad.append(f"{PL}: try_push_anti_join pushes an anti-join into an "
               f"undirected Expand")

# 7. the generator's regular stream
gen = open(GEN, encoding="utf-8").read()
w = re.search(r"\(self\.pattern_count,\s*(\d+)\)", gen)
if w is None or int(w.group(1)) < 1 or "def pattern_count(self)" not in gen:
    bad.append(f"{GEN}: QueryGen.pattern_count is not in the regular read "
               f"stream (pattern predicates under count and grouped counts)")

if bad:
    print("check-scan-filters: a tier could drop a pattern predicate pushed "
          "into a scan or a hop:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-scan-filters: OK ({len(fields)} scan fields classified; every "
      f"reader of a scan's filters keeps its anti-joins; the collapse, the "
      f"native chain, the undirected renderings and the generator hold)")
PY
