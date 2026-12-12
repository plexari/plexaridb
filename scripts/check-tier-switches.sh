#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-tier-switches.sh — every executor fast path has an off switch the
# fast-path differential compares it with.
#
# THE CLASS
#
# The differential runs each statement at the defaults and with every
# switch at its fallback, and a difference is a finding.  A tier (one of
# the strategies an operator tries, cheapest first) that no switch
# turns off runs on both sides, so whatever it answers -- right or wrong --
# agrees with itself: a count over one hop that skips its Filter in two
# such tiers has nothing to differ from.  So every tier, and every inline
# arm that reads the store in place of SQL (the one-hop reader, the
# shortest-path walks, the variable-length walk's neighbor reads, the
# EXISTS pair probe), carries a switch the differential sets to its
# fallback.
#
# WHAT IT FLAGS
#
#  1. a try_* function of the executor (cypher_exec*.c, cypher_expr.c)
#     that is not classified below, or a classified one that is gone;
#  2. a tier whose classified switch no longer gates it: at its call site
#     (the switch in the statement that calls it), in its body, through
#     the parent tier it is only called from, or through the planner's
#     column-pruning proof (dedup_dst_global); the count-scan tier's SQL
#     count carries its own switch beside the store tally's;
#  3. an inline arm of a reader (the store's one-hop reader, the shortest
#     walks, the walk's neighbor reads, the pair probe) no longer behind
#     its switch;
#  4. a switch named here that is not defined, or not classified
#     `fallback off` in test/fastpath/switches.txt.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(path, t):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\(([^;{]*?)\)\s*\{", t, re.M):
        depth, i = 0, m.end() - 1
        while i < len(t):
            if t[i] == "{":
                depth += 1
            elif t[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = (path, t[m.end():i])
    return out

FILES = sorted(glob.glob("src/query/cypher/cypher_exec*.c")) + ["src/query/cypher/cypher_expr.c"]
fns = {}
for p in FILES:
    fns.update(functions(p, strip(open(p, encoding="utf-8").read())))
PLN = strip(open("src/query/cypher/cypher_planner.c", encoding="utf-8").read())
GUC = open("src/runtime/guc/plexaridb_guc.c", encoding="utf-8").read()
SW = open("test/fastpath/switches.txt", encoding="utf-8").read()
bad = []

# C variable -> the setting's name
NAME = {"opt_column_pruning": "optimizer_column_pruning"}

# tier -> (how it is gated, the switches' C names, the parent for "parent")
CSP = ("body", ["count_store_paths"])
TIERS = {
    "try_aggregate_pushdown": ("call", ["aggregate_pushdown"]),
    "try_aggregate_tree_pushdown": ("call", ["aggregate_tree_pushdown"]),
    "try_anchored_expand_sql": ("call", ["anchored_expand_sql"]),
    "try_count_call_pushdown": CSP,
    "try_count_chained_pushdown": ("body", ["count_store_paths"], "try_count_match_pushdown"),
    "try_count_degree_pushdown": CSP,
    "try_count_degree_tuple_key": CSP,
    "try_count_degree_two_hop": CSP,
    "try_count_distinct_dst": ("body", ["count_distinct_dst_in_emitter"]),
    "try_count_edge_type_pushdown": ("body", ["count_store_paths"], "try_count_match_pushdown"),
    "try_count_frontier_pushdown": CSP,
    "try_count_match_pushdown": ("call", ["count_match_pushdown"]),
    "try_count_scan_pushdown": ("body", ["count_store_paths", "count_scan_sql"]),
    "try_dst_grouped_pushdown": ("call", ["dst_grouped_pushdown"]),
    "try_fof_anti_count": CSP,
    "try_fof_meet_pushdown": CSP,
    "try_frontier_cotag": CSP,
    "try_fused_level_anchored": ("planner", ["opt_column_pruning"]),
    "try_gai_hub_aggregate_pushdown": ("call", ["gai_hub_aggregate"]),
    "try_grouped_meet_pushdown": CSP,
    "try_multihop_collapse": ("body", ["opt_multihop_collapse"]),
    "try_native_chain": ("via", ["exec_native_chain"], "native_chain_eligible"),
    "try_pair_case_sums": CSP,
    "try_predicated_frontier": CSP,
    "try_scan_expand_fusion": ("call", ["scan_expand_fusion"]),
    "try_scan_grouped_pushdown": CSP,
    "try_sort_limit_pushdown": ("call", ["sort_limit_pushdown"]),
    "try_topn_degree_pushdown": ("call", ["topn_degree_pushdown"]),
    "try_trail_window_count": CSP,
    "try_twohop_pair_count": CSP,
    "try_varexpand_level_bfs": ("planner", ["opt_column_pruning"]),
}
# try_* functions that serve nothing themselves
NOT_TIERS = {
    "try_translate_filter_to_sql": "renders a Filter as SQL for the tier that calls it",
}

def callers(name):
    return [(f, p, b) for f, (p, b) in fns.items()
            if f != name and re.search(r"\b" + name + r"\s*\(", b)]

def call_guarded(body, name, var):
    """Every call of name in body sits in a statement (or the block whose
    header it is in) that reads plexaridb_<var>."""
    ok = True
    for m in re.finditer(r"\b" + name + r"\s*\(", body):
        pre = body[:m.start()]
        cuts = [i for i, c in enumerate(pre) if c in ";}"]
        start = cuts[-2] if len(cuts) >= 2 else 0
        # a block opened right before the call: its header is the guard
        window = pre[start:]
        if not re.search(r"\bplexaridb_" + var + r"\b", window):
            ok = False
    return ok

# 1, 2. every try_* tier classified and gated
seen = set()
for f, (p, b) in fns.items():
    if not f.startswith("try_"):
        continue
    if f in NOT_TIERS:
        continue
    seen.add(f)
    if f not in TIERS:
        bad.append(f"{p}: {f} is an executor tier with no classified off switch -- gate it "
                   f"with a plexaridb.* switch the differential compares, and classify it here")
        continue
    how, vars_ = TIERS[f][0], TIERS[f][1]
    if how == "call":
        cs = callers(f)
        if not cs:
            bad.append(f"{p}: {f} is no longer called")
        for v in vars_:
            for cf, cp, cb in cs:
                if not call_guarded(cb, f, v):
                    bad.append(f"{cp}: {cf} calls {f} without plexaridb_{v}")
    elif how == "body":
        for v in vars_:
            if not re.search(r"\bplexaridb_" + v + r"\b", b):
                bad.append(f"{p}: {f} no longer reads plexaridb_{v}")
        if len(TIERS[f]) > 2:
            parent = TIERS[f][2]
            for cf, cp, cb in callers(f):
                if cf != parent:
                    bad.append(f"{cp}: {cf} calls {f}, which is classified as reached only from {parent}")
    elif how == "via":
        helper = TIERS[f][2]
        hb = fns.get(helper, ("", ""))[1]
        for v in vars_:
            if not re.search(r"\bplexaridb_" + v + r"\b", hb):
                bad.append(f"{p}: {helper}, which gates {f}, no longer reads plexaridb_{v}")
        for cf, cp, cb in callers(f):
            i_call = re.search(r"\b" + f + r"\s*\(", cb).start()
            if not re.search(r"\b" + helper + r"\s*\(", cb[:i_call]):
                bad.append(f"{cp}: {cf} calls {f} without first asking {helper}")
    elif how == "planner":
        sites = [cb for _, _, cb in callers(f)]
        if "dedup_dst_global" not in b and not all(
                any(re.search(r"\bif\s*\([^;]*dedup_dst_global[^;]*\b" + f + r"\s*\(",
                              cb[max(0, m.start() - 2500):m.end()], re.S) or
                    re.search(r"\bif\s*\([^{;]*dedup_dst_global[^{;]*\)\s*\{.*?\b" + f + r"\s*\(",
                              cb[max(0, m.start() - 2500):m.end()], re.S)
                    for m in re.finditer(r"\b" + f + r"\s*\(", cb))
                for cb in sites):
            bad.append(f"{p}: {f} is no longer reached only under dedup_dst_global, the "
                       f"planner's proof its switch (optimizer_column_pruning) turns off")
for f in TIERS:
    if f not in seen:
        bad.append(f"check-tier-switches: {f} is classified but no longer exists (stale)")
# the planner's proof is set only by the column-pruning pass, behind its switch
sets = [m.start() for m in re.finditer(r"dedup_dst_global\s*=\s*true", PLN)]
pl = functions("src/query/cypher/cypher_planner.c", PLN)
setters = {f for f, (_, b) in pl.items() if re.search(r"dedup_dst_global\s*=\s*true", b)}
if setters != {"column_pruning_at"}:
    bad.append(f"src/query/cypher/cypher_planner.c: dedup_dst_global is set by {sorted(setters)}, "
               f"not only by column_pruning_at, the column-pruning pass's work on one node")
callers_cpa = {f for f, (_, b) in pl.items() if re.search(r"\bcolumn_pruning_at\s*\(", b)} - {"column_pruning_at"}
if callers_cpa != {"optimize_column_pruning"}:
    bad.append(f"src/query/cypher/cypher_planner.c: column_pruning_at is called from {sorted(callers_cpa)}, "
               f"not only from optimize_column_pruning")
if not re.search(r"if\s*\(\s*plexaridb_opt_column_pruning\s*\)[^;]*?optimize_column_pruning\s*\(", PLN, re.S):
    bad.append("src/query/cypher/cypher_planner.c: optimize_column_pruning no longer runs behind "
               "plexaridb_opt_column_pruning")

# 3. the inline arms
TRV = strip(open("src/query/cypher/cypher_exec_traverse.c", encoding="utf-8").read())
EXP = strip(open("src/query/cypher/cypher_expr.c", encoding="utf-8").read())
ARMS = [
    (TRV, r"can_use_gai\s*=\s*\(\s*plexaridb_expand_gai\s*&&", 1,
     "the store's one-hop reader (can_use_gai) is not behind plexaridb_expand_gai"),
    (TRV, r"if\s*\(\s*plexaridb_shortest_csr\s*&&\s*vexp->shortest_mode", 3,
     "the three shortest-path store walks are not each behind plexaridb_shortest_csr"),
    (TRV, r"dfs_use_spi_neighbors\s*=\s*\(\s*!plexaridb_varexpand_store_neighbors\s*\|\|", 1,
     "the walk's store neighbor reads are not behind plexaridb_varexpand_store_neighbors"),
    (EXP, r"if\s*\(\s*plexaridb_subq_pair_probe\s*&&\s*sub->inner_query\s*==\s*NULL", 1,
     "the EXISTS pair probe is not behind plexaridb_subq_pair_probe"),
]
for text, pat, n, what in ARMS:
    if len(re.findall(pat, text)) != n:
        bad.append(f"inline arm: {what}")
cs = fns.get("try_count_scan_pushdown", ("", ""))[1]
i_gate = cs.find("plexaridb_count_scan_sql")
i_sql = cs.find("SELECT COUNT(*) FROM pdb_nodes")
if i_gate < 0 or i_sql < 0 or i_gate > i_sql:
    bad.append("inline arm: the count-scan's SQL count is not behind plexaridb_count_scan_sql")

# 4. every switch named is defined and a classified fallback
named = {v for t in TIERS.values() for v in t[1]} | {
    "expand_gai", "shortest_csr", "varexpand_store_neighbors", "subq_pair_probe", "count_scan_sql"}
for v in sorted(named):
    n = NAME.get(v, v)
    if not re.search(r'DefineCustomBoolVariable\(\s*"plexaridb\.' + n + r'"(?:(?!DefineCustom).)*?&plexaridb_' + v + r"\b", GUC, re.S):
        bad.append(f"src/runtime/guc/plexaridb_guc.c: plexaridb.{n} (plexaridb_{v}) is not defined")
    if not re.search(r"^plexaridb\." + n + r"\s+fallback\s+off\b", SW, re.M):
        bad.append(f"test/fastpath/switches.txt: plexaridb.{n} is not a fallback the differential compares")

if bad:
    print("check-tier-switches: a fast path the differential cannot compare:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-tier-switches: OK -- {len(TIERS)} executor tiers and "
      f"{sum(a[2] for a in ARMS)} reader arms, each behind "
      f"a switch the differential compares")
PY
