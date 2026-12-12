#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-varexpand-trails.sh — a variable-length match without a shortest
# selector returns every path, on every tier.
#
# THE CLASS
#
# Two engines walk a variable-length pattern: the per-path depth-first
# search (DFS), whose stack entries carry their own path (so every path is
# a row), and the level breadth-first search (BFS), which keeps one path
# per node (a node-visited set, one parent per node).  A BFS that serves a
# walk the DFS declines -- a WHERE over nodes(p), a relationship map where
# the store cannot serve, several end labels, a statement outside the
# default graph, a DFS past its SPI budget -- answers one path where
# several are right.  The DFS itself must keep every path: a visited set
# shared by every path keeps one path per node under ACYCLIC and a named
# WALK, a relationship map tested on the last relationship only misses
# the others, and a walk cut at a fixed length loses its longer paths
# without a word.  And an empty relationship list an earlier clause bound
# must match under a lower bound of 0.
#
# THE RULE
#
#   1. The level BFS is reached only past its guard, which refuses every
#      walk without a shortest selector, with no exception (an audited
#      scope's walk is audited at its entry, check-acl-audit.sh); no label
#      or goto leads into the BFS.
#   2. The DFS gate admits every walk without a shortest selector, and
#      sends what the store cannot serve to SPI neighbours: the
#      store unloaded or stale, pending edge segments, a statement outside
#      the default graph, a scope, a relationship map or WHERE on a walk
#      that names no path, an edge type the store does not know.  One
#      exception: a restricted caller's walk reads the store under the
#      statement's visibility object (dfs_vis), which comes only from
#      native_filter, only for a walk with no relationship predicate or
#      one naming its path (whose relationships the fetch filters), and is
#      dropped where the walk goes to SPI for a type the store does not
#      know.
#   3. The DFS keeps each path's own edges and nodes: TRAIL tests an edge,
#      ACYCLIC/SIMPLE a node, against that path alone (no visited set in
#      the DFS); every path mode builds its named paths from the path's own
#      edges.  It refuses, never truncates: past the SPI budget, and at a
#      path longer than its entries hold with a longer bound asked for.
#   4. An empty bound relationship list matches the zero-length path.
#   5. Every function of the executors that takes or reads a
#      CypherPlanVarExpand is classified below: the expansion, a tier that
#      keeps every path, a tier serving distinct ends (licensed by
#      dedup_dst_global or a DISTINCT count, in its body or through the gate
#      it calls), the shortest selection, or a helper that emits nothing.
#      A new one fails until classified; a listed one that no longer
#      exists fails as stale.
# test/sql/plexaridb_gql_cypher.sql ("Every path, on every tier") checks
# each form against the paths a recursive query enumerates.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(text):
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

bad = []
TR = "src/query/cypher/cypher_exec_traverse.c"
tr = strip_comments(open(TR, encoding="utf-8").read())
tf = functions(tr)
inp = tf.get("exec_var_expand_input")
if inp is None:
    print(f"check-varexpand-trails: {TR}: exec_var_expand_input is missing")
    sys.exit(1)
body = inp[2]

# 1. the BFS guard, and nothing that jumps past it
guard = re.search(r"if\s*\(\s*vexp->shortest_mode\s*==\s*CYP_SHORTEST_NONE\s*\)\s*"
                  r"ereport\s*\(\s*ERROR", body)
if guard is None:
    bad.append(f"{TR}: the level BFS has no guard refusing a walk without a "
               f"shortest selector (shortest_mode == CYP_SHORTEST_NONE), with no "
               f"exception")
if re.search(r"\bcypher_spi_path\b", tr):
    bad.append(f"{TR}: a label or goto (cypher_spi_path) leads into the level "
               f"BFS past its guard")

# 2. the DFS gate and its SPI-neighbour route
gate = re.search(r"if\s*\(\s*vexp->shortest_mode\s*==\s*0\s*&&\s*"
                 r"\(\s*!\s*cypher_exec_scope_active\s*\(\s*ctx\s*\)\s*\|\|\s*"
                 r"dfs_use_spi_neighbors\s*\|\|\s*dfs_vis\s*!=\s*NULL\s*\)\s*\)\s*\{",
                 body)
if gate is None:
    bad.append(f"{TR}: the DFS gate is not exactly 'no shortest selector, and no "
               f"scope the SPI neighbours cannot serve': another condition sends "
               f"a plain walk to the one-path-per-node BFS")
spi = re.search(r"bool\s+dfs_use_spi_neighbors\s*=\s*\((?P<d>[^;]*)\)\s*;", body)
NEED = [
    (r"!\s*graph_store_is_loaded\s*\(\s*\)", "the store unloaded"),
    (r"!\s*vx_edges_ok", "the store stale"),
    (r"graph_store_segments_edge_pending\s*\(\s*\)\s*!=\s*0", "pending edge segments"),
    (r"!\s*pdb_ctx_default_graph\s*\(\s*ctx\s*\)", "a statement outside the default graph"),
    (r"cypher_exec_scope_active\s*\(\s*ctx\s*\)", "a scope"),
    (r"\(\s*dfs_edge_pred\s*&&\s*!\s*track_path\s*\)", "a relationship map or WHERE on a walk naming no path"),
]
if spi is None:
    bad.append(f"{TR}: dfs_use_spi_neighbors is not one disjunction")
else:
    for pat, what in NEED:
        if not re.search(pat, spi.group("d")):
            bad.append(f"{TR}: the SPI neighbours do not serve {what} ({pat})")
if not re.search(r"struct\s+GsVisibility\s*\*\s*dfs_vis\s*=\s*\(\s*plexaridb_varexpand_store_neighbors\s*&&\s*"
                 r"\(\s*!\s*dfs_edge_pred\s*\|\|\s*track_path\s*\)\s*&&\s*"
                 r"vexp->shortest_mode\s*==\s*0\s*\)\s*\?\s*native_filter\s*\(\s*ctx\s*\)\s*:\s*NULL\s*;", body):
    bad.append(f"{TR}: the DFS's visibility object is not native_filter's, for a "
               f"walk with no relationship predicate, or one naming its path")
if len(re.findall(r"\bdfs_vis\s*=[^=]", body)) != 2:
    bad.append(f"{TR}: the DFS's visibility object is set somewhere besides its "
               f"declaration and the unknown-type route to SPI")
if not re.search(r"if\s*\(\s*dfs_vis\s*!=\s*NULL\s*\)\s*dfs_use_spi_neighbors\s*=\s*false\s*;", body) \
        or len(re.findall(r"\bdfs_use_spi_neighbors\s*=\s*false\b", body)) != 1:
    bad.append(f"{TR}: the SPI route is switched off somewhere other than under "
               f"the visibility object")
if not re.search(r"if\s*\(\s*!\s*gs_types_valid\s*\)\s*\{\s*dfs_use_spi_neighbors\s*=\s*true\s*;\s*"
                 r"dfs_vis\s*=\s*NULL\s*;\s*\}", body):
    bad.append(f"{TR}: an edge type the store does not know does not go to the "
               f"SPI neighbours")

# 3. per-path modes, refusals
dfs_lo = gate.end() if gate else 0
dfs_hi = guard.start() if guard else len(body)
dfs = body[dfs_lo:dfs_hi]
CHECKS = [
    (r"bool\s+trail_paths\s*=\s*\(\s*track_path\s*&&\s*vexp->shortest_mode\s*==\s*0\s*\)\s*;",
     "every path mode builds its named paths from the path's own edges (trail_paths)"),
    (r"bool\s+trail_edge_unique\s*=\s*\(\s*vexp->path_semantics\s*==\s*CYP_PATH_TRAIL\s*\)",
     "TRAIL tests an edge against its own path"),
    (r"bool\s+trail_node_unique\s*=\s*\(\s*vexp->path_semantics\s*==\s*CYP_PATH_ACYCLIC\s*\|\|\s*"
     r"vexp->path_semantics\s*==\s*CYP_PATH_SIMPLE\s*\)",
     "ACYCLIC/SIMPLE test a node against its own path"),
    (r"node_dup\s*=\s*\(\s*cur\.path_nodes\[\s*t\s*\]\s*==\s*nbr_id\s*\)",
     "the node test reads the path's own nodes"),
    (r"stack\[stack_top\]\.path_nodes\[cur\.depth_val\]\s*=\s*cur\.node_id\s*;",
     "each pushed entry carries its path's nodes"),
    (r"dfs_spi_calls\s*>=\s*plexaridb_cypher_dfs_spi_max_calls\s*\)\s*ereport\s*\(\s*ERROR",
     "the SPI budget refuses (never falls back)"),
    (r"bool\s+hop_cap_clamped\s*=\s*\(\s*max_hops\s*>\s*MAX_VAREXPAND_TRAIL\s*\)",
     "a bound past the entries' capacity is noted"),
    (r"if\s*\(\s*new_depth\s*>\s*max_hops\s*\)\s*ereport\s*\(\s*ERROR",
     "a path longer than the entries hold is refused"),
    (r"if\s*\(\s*cur\.depth_val\s*>=\s*max_hops\s*&&\s*!\s*hop_cap_clamped\s*\)\s*continue\s*;",
     "an entry at a clamped capacity looks one hop further"),
    (r"new_depth\s*<\s*max_hops\s*\|\|\s*\(\s*hop_cap_clamped\s*&&\s*new_depth\s*==\s*max_hops\s*\)",
     "an entry at a clamped capacity is pushed"),
]
for pat, what in CHECKS:
    if not re.search(pat, dfs):
        bad.append(f"{TR}: the DFS no longer holds: {what}")
if re.search(r"\bvisited_htab\b", dfs):
    bad.append(f"{TR}: the DFS reads a visited set shared by every path "
               f"(visited_htab): one path per node")

# 4. the empty bound list
bl = tf.get("exec_var_expand_bound_list")
if bl is None or re.search(r"if\s*\(\s*!\s*bad\s*&&\s*n\s*==\s*0\s*\)\s*bad\s*=\s*true", bl[2]) or \
   not re.search(r"if\s*\(\s*n\s*==\s*0\s*\)\s*\{[^}]*cand\[n_cand\+\+\]\s*=\s*sid", bl[2], re.S):
    bad.append(f"{TR}: exec_var_expand_bound_list does not match an empty list "
               f"as the zero-length path from the row's start")

# 5. every function on a VarExpand, classified
EXPANSION = {"exec_var_expand", "exec_var_expand_input", "cypher_exec_plan_inner"}
EVERY = {"exec_var_expand_bound_list", "try_trail_window_count"}
# distinct-ends tier -> the function whose body proves the licence (None: its own)
DISTINCT = {
    "try_count_distinct_dst": None, "try_count_frontier_pushdown": None,
    "try_predicated_frontier": None, "try_frontier_cotag": None,
    "try_count_chained_pushdown": None, "native_frontier_count": None,
    "native_frontier_fusable": None,
    "try_fused_level_anchored": None, "friends_walk_admits": None,
    "try_multihop_collapse": ("native_frontier_fusable",),
    "try_sort_limit_pushdown": ("native_frontier_fusable_chain", "native_frontier_fusable"),
    "try_varexpand_level_bfs": "exec_var_expand_input",
    # reached only from distinct-ends tiers
    "varexpand_level_collect": "callers",
    "native_frontier_collect": "callers",
    "frontier_count_by_record": "callers",
}
SHORTEST = {"exec_var_expand_select", "select_by_search", "select_by_length_row",
            "select_source_cycle", "select_probe_ends", "select_filter_passes",
            "shortest_all_row", "shortest_k_level", "shortest_k_trail_exists",
            "shortest_k_keep", "shortest_k_row_end", "shortest_legacy_meets_start",
            "shortest_resolve_targets", "shortest_csr_emit_row",
            "spi_allsp_append_arm", "spi_allsp_dag_search"}
HELPER = {"exec_filter", "hops_below_may_share_edge", "native_frontier_fusable_chain",
          "varexpand_edge_needed", "dfs_append_edge_preds",
          "dfs_fetch_neighbors_spi", "trail_closed_walk_from",
          "append_varexpand_end_labels_sql", "append_varexpand_end_sql",
          "varexpand_end_labels_admit", "varexpand_end_map", "varexpand_end_admits",
          "var_expand_fetch_nodes", "bound_list_edges_admit", "bound_list_path",
          "var_expand_acl_audit", "count_reuse_slots",
          # read a walk's relationships to keep a hop of its clause off them
          "clause_hops_below", "exec_expand_inner", "bound_list_meets_siblings"}
CLASSIFIED = EXPANSION | EVERY | set(DISTINCT) | SHORTEST | HELPER
seen = {}
for path in sorted(glob.glob("src/query/cypher/cypher_exec*.c")):
    text = strip_comments(open(path, encoding="utf-8").read())
    for name, (start, params, fbody) in functions(text).items():
        if re.search(r"CypherPlanVarExpand\s*\*", params + fbody) or "CYP_PLAN_VAR_EXPAND" in fbody:
            seen[name] = (path, fbody)
            if name not in CLASSIFIED:
                bad.append(f"{path}: {name} takes or reads a CypherPlanVarExpand and is "
                           f"not classified (expansion, every path, distinct ends, "
                           f"shortest, or helper)")
for name in sorted(CLASSIFIED - set(seen)):
    bad.append(f"check-varexpand-trails: {name} is classified but no longer reads a "
               f"CypherPlanVarExpand (stale)")
LICENCE = re.compile(r"dedup_dst_global|\bdistinct\b", re.I)
for name, proof in DISTINCT.items():
    if name not in seen:
        continue
    fbody = seen[name][1]
    if proof is None:
        if not LICENCE.search(fbody):
            bad.append(f"{seen[name][0]}: {name} serves distinct ends without a "
                       f"dedup_dst_global or DISTINCT licence in its gate")
    elif proof == "exec_var_expand_input":
        # served only behind the expansion's dedup_dst_global gate
        calls = [m.start() for m in re.finditer(r"\b" + name + r"\s*\(", body)]
        if not calls or not all(re.search(r"dedup_dst_global", body[max(0, c - 1500):c])
                                for c in calls):
            bad.append(f"{TR}: {name} is reached without the dedup_dst_global gate")
    elif proof == "callers":
        callers = [n for n, (p, b) in seen.items()
                   if n != name and re.search(r"\b" + name + r"\s*\(", b)]
        if not callers or any(c not in DISTINCT for c in callers):
            bad.append(f"{seen[name][0]}: {name} is reached from "
                       f"{', '.join(c for c in callers if c not in DISTINCT) or 'nothing'}, "
                       f"not a distinct-ends tier")
    else:
        # the tier calls proof[0], each calls the next, the last holds the licence
        prev, ok = fbody, True
        for step in proof:
            if not re.search(r"\b" + step + r"\s*\(", prev) or step not in seen:
                ok = False
                break
            prev = seen[step][1]
        if not ok or not LICENCE.search(prev):
            bad.append(f"{seen[name][0]}: {name} serves distinct ends without its "
                       f"licence ({' -> '.join(proof)})")

if bad:
    print("check-varexpand-trails: a variable-length match could return fewer "
          "paths than it matches:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-varexpand-trails: OK ({len(seen)} functions on a VarExpand classified; "
      f"the BFS is reached only past its guard; the DFS takes every walk without a "
      f"selector, per path, and refuses rather than cut)")
PY
