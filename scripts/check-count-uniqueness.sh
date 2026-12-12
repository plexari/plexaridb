#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-count-uniqueness.sh — every aggregate tier keeps relationship
# uniqueness, or declines where it cannot.
#
# THE CLASS
#
# One MATCH binds each relationship once: (a)-[:K]->(b)<-[:K]-(c) never
# uses the hop a->b again as its second hop.  The general executor checks
# it per row (expand_trail_dup).  An aggregate tier (a fast path for an
# Aggregate; see the glossary's "tier") counts without building the rows:
# it adds a node's degree, joins the hop's edges in SQL, or walks the
# store's runs.  A degree tier that runs the first hop and adds the middle
# node's degree counts the reuse: over pairs whose middle nodes have one
# incoming relationship each, it answers one match per middle node where
# none exists.  The same holds for any tier that does not exclude the
# reuse.  A tier that excludes it must do so only within one MATCH clause,
# since across clauses a relationship may be bound again.
#
# THE RULE
#
# Every tier of cypher_exec_agg.c (a try_* function taking the aggregate)
# is classified below:
#   EXACT    -- it excludes a relationship bound twice in one clause: per
#               row (count_reuse_slots, then a subtraction or a join
#               exclusion), or per pair, only between hops of one clause
#               (pattern_seq);
#   DECLINES -- it stands down when two hops of one clause could bind one
#               relationship (hops_below_may_share_edge, or a type overlap
#               between hops of one pattern_seq);
#   SINGLE   -- it counts one hop over a scan; a chain below it is another
#               tier's.
# Each classification names the code that proves it; a new tier fails
# until classified, and a listed one that no longer exists fails as stale.
# test/sql/plexaridb_gql_cypher.sql ("A count over a chain keeps
# relationship uniqueness") checks the counts against a join of the
# relationship table, four ways.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

AG = "src/query/cypher/cypher_exec_agg.c"

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

code = strip_comments(open(AG, encoding="utf-8").read())

def bodies(text):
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
        out[m.group(1)] = (m.group(2), text[m.end():i])
    return out

fns = bodies(code)
tiers = {name for name, (params, _) in fns.items()
         if name.startswith("try_") and re.search(r"CypherPlanAggregate\s*\*\s*agg\b", params)}

SAME_SEQ_OVERLAP = r"pattern_seq\s*==\s*[\w\[\]>-]+->pattern_seq\s*&&\s*count_types_overlap\s*\("
CLASS = {
    # -- exact ------------------------------------------------------------
    "try_count_degree_pushdown": ("EXACT", [
        r"count_reuse_slots\s*\(\s*exp\s*,", r"count_reuse_of_row\s*\(",
        r"deg\s*=\s*deg\s*\*\s*se->n\s*-\s*se->reuse"]),
    "try_dst_grouped_pushdown": ("EXACT", [
        r"count_reuse_slots\s*\(\s*exp\s*,", r"count_row_reuse_ids\s*\(",
        r"e\.edge_id\s*<>\s*ALL\s*\(sm\.excl\)"]),
    "try_twohop_pair_count": ("EXACT", [
        r"r1_matches_h2\s*=\s*\(\s*exp_x->pattern_seq\s*==\s*exp_y->pattern_seq\s*\)",
        r"total\s*\+=\s*deg\s*-\s*\(\s*r1_matches_h2"]),
    "try_grouped_meet_pushdown": ("EXACT", [
        r"e2\[k2\]\s*==\s*e1\[k1\]\s*&&\s*exp_o->pattern_seq\s*==\s*exp_t->pattern_seq"]),
    "try_fof_meet_pushdown": ("EXACT", [
        r"cidx\s*==\s*p_idx\s*&&\s*fe->cnt\s*<\s*2",
        r"ce->idx\s*==\s*p_idx\s*&&\s*exp_close->pattern_seq\s*==\s*exp_tag->pattern_seq"]),
    "try_fof_anti_count": ("EXACT", [r"cidx\s*==\s*p_idx\s*&&\s*fe->cnt\s*<\s*2"]),
    "try_trail_window_count": ("EXACT", [r"trail_prior_counts_at\s*\("]),
    "try_predicated_frontier": ("EXACT", [r"w127_closed_trail\s*\("]),
    "try_count_distinct_dst": ("EXACT", [r"cypher_exec_plan\s*\("]),        # the walk's own emitter
    "try_count_frontier_pushdown": ("EXACT", [r"native_frontier_count\s*\("]),  # sibling slots decline
    # -- declines ---------------------------------------------------------
    "try_count_degree_two_hop": ("DECLINES", [
        r"hops_below_may_share_edge\s*\(\s*exp->base\.child",
        r"hops_below_may_share_edge\s*\(\s*mid->base\.child"]),
    "try_count_degree_tuple_key": ("DECLINES", [r"hops_below_may_share_edge\s*\(\s*exp->base\.child"]),
    "try_count_chained_pushdown": ("DECLINES", [r"hops_below_may_share_edge\s*\(\s*exp->base\.child"]),
    "try_aggregate_pushdown": ("DECLINES", [
        r"inner->tag\s*==\s*CYP_PLAN_EXPAND\s*\)\s*return\s+NULL",
        r"hops_below_may_share_edge\s*\(\s*exp->base\.child"]),
    "try_pair_case_sums": ("DECLINES", [
        r"if\s*\(\s*t1\s*==\s*t2\s*\)",
        r"hops_below_may_share_edge\s*\(\s*e1->base\.child\s*,\s*e1->pattern_seq",
        r"hops_below_may_share_edge\s*\(\s*e1->base\.child\s*,\s*e2->pattern_seq"]),
    "try_frontier_cotag": ("DECLINES", [
        r"t_creator\s*==\s*t_tag\s*&&\s*exp_cre->pattern_seq\s*==\s*exp_tag->pattern_seq"]),
    "try_aggregate_tree_pushdown": ("DECLINES", [
        r"siblings\[i\]->pattern_seq\s*==\s*siblings\[j\]->pattern_seq\s*&&\s*count_types_overlap",
        r"siblings\[i\]->pattern_seq\s*==\s*chain\[j\]->pattern_seq\s*&&\s*count_types_overlap"]),
    "try_gai_hub_aggregate_pushdown": ("DECLINES", [SAME_SEQ_OVERLAP]),
    # -- one hop ----------------------------------------------------------
    "try_count_match_pushdown": ("SINGLE", [r"try_count_chained_pushdown\s*\("]),  # chains: the chained count
    "try_count_edge_type_pushdown": ("SINGLE", []),     # reached only over a ScanNodes source
    "try_scan_grouped_pushdown": ("SINGLE", [r"CYP_PLAN_SCAN_NODES"]),
    "try_count_scan_pushdown": ("SINGLE", [r"CYP_PLAN_SCAN_NODES"]),
    "try_topn_degree_pushdown": ("SINGLE", [r"CYP_PLAN_SCAN_NODES"]),
}

bad = []
for t in sorted(tiers - set(CLASS)):
    bad.append(f"{AG}: {t} is an aggregate tier that is not classified "
               f"(EXACT, DECLINES or SINGLE) in scripts/check-count-uniqueness.sh")
for t in sorted(set(CLASS) - tiers):
    bad.append(f"scripts/check-count-uniqueness.sh: {t} is classified but is no "
               f"longer an aggregate tier of {AG} (stale)")
for t, (cls, proofs) in sorted(CLASS.items()):
    if t not in fns:
        continue
    body = fns[t][1]
    for p in proofs:
        if not re.search(p, body, re.S):
            bad.append(f"{AG}: {t} ({cls}) no longer holds: {p}")

# the helpers the EXACT tiers lean on
h = fns.get("count_reuse_slots", ("", ""))[1]
if not (re.search(r"clause_hops_below\s*\(\s*exp->base\.child\s*,\s*exp->pattern_seq", h) and
        re.search(r"if\s*\(\s*nh\s*>\s*\d+\s*\)\s*return\s+false", h) and
        re.search(r"CypherPlanVarExpand\s*\*\s*v\b.*?if\s*\(\s*count_types_overlap\s*\(\s*v->edge_types"
                  r"[^;]*\)\s*\)\s*return\s+false\s*;", h, re.S) and
        re.search(r"edge_slot\s*<\s*0\s*\|\|\s*\*n\s*>=\s*cap\s*\)\s*return\s+false", h)):
    bad.append(f"{AG}: count_reuse_slots collects the hops of the clause below "
               f"(clause_hops_below: the chain and its comma siblings) and declines "
               f"a walk of it, a hop it cannot read, or more hops than it holds")
r = fns.get("count_reuse_of_row", ("", ""))[1]
if not (re.search(r"want_dir\s*==\s*0", r) and re.search(r"want_dir\s*==\s*1", r) and
        re.search(r"dst_check", r) and re.search(r"return\s+-1", r)):
    bad.append(f"{AG}: count_reuse_of_row mirrors degree_of_run (direction, end "
               f"label) and answers -1 for an unreadable relationship")

if bad:
    print("check-count-uniqueness: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-count-uniqueness: OK ({len(tiers)} aggregate tiers classified: "
      f"exact, declining or one hop)")
PY
