#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-varexpand-end.sh — a variable-length walk applies its end pattern
# through one place.
#
# THE CLASS
#
# The variable-length expansion has several tiers (strategies tried in
# order, cheapest first), and each must apply the whole end pattern: the
# bound end, its labels, its inline property map, its WHERE.  Each tier
# applying it its own way misses a part somewhere: a zero-length row that
# skips the map, a depth-first search (DFS) that stops at a bound end's
# first path, an end fetch that tests several labels as any one of them
# (or a negated or wildcard label as a name), a tier that ignores a bound
# end, the relationship map, or the end's map and WHERE, or a legacy
# allShortestPaths() that loses the zero-length path to the start.  So the
# end pattern is applied in one place.
#
# THE RULE
#
#   1. In cypher_exec_traverse.c a walk's end fields (dst_label,
#      dst_labels, dst_inline_props, dst_where_expr of a
#      CypherPlanVarExpand) are applied -- rendered into SQL
#      (append_label_*, append_inline_props_sql*, append_composite_where_sql)
#      or tested on a row (csv_contains_label, cypher_eval_expr*) -- only by
#      the end helpers: append_varexpand_end_labels_sql,
#      append_varexpand_end_sql, varexpand_end_labels_admit,
#      varexpand_end_map, varexpand_end_admits.
#   2. Every function under src/query/cypher that reads a walk's end fields
#      is a helper or is classified below with how it treats the end
#      (applies it through the helpers, or declines what it cannot apply).
#      A new one fails until it is classified; a listed one that no longer
#      reads them fails as stale.
#   3. The zero-length row asks varexpand_end_admits, and so does the
#      emission of the breadth-first search (BFS) that reads through SPI.
#   4. Only a shortest search stops at a target: arriving at a bound end
#      is a row of a plain match, not the end of its walk (a DFS or BFS
#      that stopped there would miss the longer paths through it).
#   5. The friends tier declines a bound end, a planner target and a
#      relationship map.
#   6. The store's shortest searches with a target (the ALL SHORTEST
#      predecessor DAGs, the ANY one-parent search) leave a zero-length
#      path to the start to the search by length or the zero-length row
#      (zero_to_self): each answers paths of one hop or more.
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

HELPERS = {"append_varexpand_end_labels_sql", "append_varexpand_end_sql",
           "varexpand_end_labels_admit", "varexpand_end_map",
           "varexpand_end_admits"}

# every other reader of a walk's end fields, with how it treats the end
CLASSIFIED = {
    "cypher_exec_traverse.c:var_expand_fetch_nodes":
        "renders the end through the helpers; reads the map and WHERE to choose the kept-plan form",
    "cypher_exec_traverse.c:exec_var_expand_input":
        "the expansion: reads the end for its tiers' gates; applies it through the helpers (rule 1)",
    "cypher_exec_traverse.c:shortest_resolve_targets":
        "resolves the end pattern's members: labels through the helper, the map from varexpand_end_map",
    "cypher_exec_traverse.c:exec_var_expand_select":
        "the selection driver: reads the end for its routing; each walk it runs applies it",
    "cypher_exec_traverse.c:select_probe_ends":
        "clears the end on a probe copy (the closing-edge probe has no end pattern)",
    "cypher_exec_traverse.c:select_source_cycle":
        "asks whether the source passes the end pattern by a length-0 walk, which applies it",
    "cypher_exec_traverse.c:native_frontier_count":
        "store: one label checked against the store's label types; declines more, a map; a WHERE only as compiled hot predicates",
    "cypher_exec_traverse.c:native_frontier_fusable":
        "store: one label checked against the store's label types; declines more, a map; a WHERE only as compiled hot predicates",
    "cypher_exec_traverse.c:try_fused_level_anchored":
        "store: one label; declines a map, a WHERE and a target",
    "cypher_exec_traverse.c:varexpand_level_collect":
        "store: one label checked against the store's label types (its gate declines a map and a WHERE)",
    "cypher_exec_traverse.c:try_varexpand_level_bfs":
        "store: one label; its caller declines a map, a WHERE and a bound end",
    "cypher_exec_agg.c:try_trail_window_count":
        "declines an end label, map or WHERE",
    "cypher_exec_agg.c:try_predicated_frontier":
        "declines an end label, map or WHERE",
    "cypher_exec_agg.c:try_frontier_cotag":
        "one store-clean label; declines a map; a WHERE only as prop <> literal, applied to every member",
}

FIELD = r"(?:dst_label_count|dst_labels|dst_label|dst_inline_props|dst_where_expr)"
APPLY = re.compile(r"\b(append_label_\w+|append_inline_props_sql\w*|"
                   r"append_inline_props_containment|append_composite_where_sql|"
                   r"csv_contains_label|cypher_eval_expr\w*|jsonb_contains)\s*\(")

bad = []
seen = set()
TR = "src/query/cypher/cypher_exec_traverse.c"
FILES = [TR, "src/query/cypher/cypher_exec_agg.c", "src/query/cypher/cypher_exec.c",
         "src/query/cypher/cypher_exec_helpers.c", "src/query/cypher/cypher_expr.c"]
texts = {}
for path in FILES:
    text = strip_comments(open(path, encoding="utf-8").read())
    texts[path] = text
    short = path.split("/")[-1]
    for name, (start, params, body) in functions(text).items():
        vars_ = set(re.findall(r"CypherPlanVarExpand\s*\*\s*(\w+)", params + ";" + body))
        if not vars_:
            continue
        reads = [m for v in vars_ for m in re.finditer(
            r"\b%s\s*->\s*%s\b" % (re.escape(v), FIELD), body)]
        if not reads:
            continue
        key = f"{short}:{name}"
        seen.add(key)
        if name in HELPERS:
            continue
        if key not in CLASSIFIED:
            bad.append(f"{path}:{line_of(text, start)}: {name} reads a walk's end "
                       f"pattern and is not classified in scripts/check-varexpand-end.sh")
            continue
        # rule 1: in the expansion's file, no application outside the helpers
        if path == TR:
            for call in APPLY.finditer(body):
                depth, j = 0, call.end() - 1
                while j < len(body):
                    if body[j] == "(":
                        depth += 1
                    elif body[j] == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    j += 1
                args = body[call.end():j]
                if any(re.search(r"\b%s\s*->\s*%s\b" % (re.escape(v), FIELD), args)
                       for v in vars_):
                    bad.append(f"{path}:{line_of(text, start + len(name) + call.start())}: "
                               f"{name} applies a walk's end pattern itself "
                               f"({call.group(1)}); go through the end helpers")
for key in sorted(set(CLASSIFIED) - seen):
    bad.append(f"{key}: classified but reads no end pattern (stale entry)")

tr = texts[TR]
fns = functions(tr)

# rule 3: the zero-length row and the SPI BFS's emission ask the helper
m = re.search(r"if\s*\(\s*min_hops\s*==\s*0\s*\)\s*\{(?P<body>.*?)/\*\s*If max_hops == 0",
              open(TR, encoding="utf-8").read(), re.S)
if m is None or "varexpand_end_admits(" not in m.group("body"):
    bad.append(f"{TR}: the zero-length row does not ask varexpand_end_admits")
# the BFS begins at its guard (check-varexpand-trails.sh holds it there)
spi = re.search(r"if\s*\(\s*vexp->shortest_mode\s*==\s*CYP_SHORTEST_NONE\s*\)(?P<body>.*)", tr, re.S)
if spi is None or "varexpand_end_admits(" not in spi.group("body"):
    bad.append(f"{TR}: the SPI BFS's emission does not ask varexpand_end_admits")

# rule 4: an early stop at a target is a shortest search's alone
evi = fns.get("exec_var_expand_input")
if evi is not None:
    body = evi[2]
    for st in re.finditer(r"\btarget_found\s*=\s*true\b", body):
        # the nearest enclosing condition before the stop
        before = body[max(0, st.start() - 1500):st.start()]
        conds = list(re.finditer(r"if\s*\((?P<c>[^{;]*)\)", before))
        reads_target = [c for c in conds if re.search(r"\b(?:has_target|target_id)\b", c.group("c"))]
        if not reads_target:
            continue                # a LIMIT's stop, not a target's
        if not re.search(r"shortest_mode", reads_target[-1].group("c")):
            bad.append(f"{TR}:{line_of(tr, evi[0] + st.start())}: the walk stops at a "
                       f"target outside a shortest search: a plain match returns "
                       f"every path to a bound end")

# rule 5: the friends tier
if evi is not None:
    fr = re.search(r"plexaridb_varexpand_csr_friends\s*&&(?P<gate>.*?)\)\s*\{(?P<body>.*?)skip_csr_fastpath\s*:",
                   evi[2], re.S)
    if fr is None or "edge_inline_props == NULL" not in fr.group("gate") or \
       not re.search(r"vexp->target_node_id\s*>=\s*0\s*\|\|\s*vexp->dst_already_bound", fr.group("body")):
        bad.append(f"{TR}: the friends tier does not decline a bound end, a "
                   f"planner target and a relationship map")

# rule 6: a zero-length path to the start is no store search's
if evi is not None:
    gates = [m.end() for m in re.finditer(
        r"if\s*\(\s*(?:plexaridb_\w+\s*&&\s*)?vexp->shortest_mode\s*==\s*[12]\s*&&\s*"
        r"row_target_count\s*>\s*0\b",
        evi[2])]
    ungated = [g for g in gates
               if not re.search(r"!\s*zero_to_self\b", evi[2][g:evi[2].find("{", g)])]
    if len(gates) < 3 or ungated:
        bad.append(f"{TR}: a store shortest search with a target (an ALL "
                   f"SHORTEST predecessor DAG, the ANY one-parent search) "
                   f"serves a zero-length path to the start (zero_to_self)")

if bad:
    print("check-varexpand-end: a variable-length walk could emit an end its "
          "pattern excludes:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-varexpand-end: OK ({len(seen)} readers of a walk's end pattern, "
      f"each a helper or classified; the zero-length row, the bound end and "
      f"the fused tiers go through the end helpers)")
PY
