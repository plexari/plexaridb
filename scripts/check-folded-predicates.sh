#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-folded-predicates.sh -- a WHERE conjunct the planner folds into a
# hop holds on every path that serves the hop.
#
# THE CLASS
#
# The planner takes some conjuncts out of a MATCH's WHERE and stores them
# on the Expand they constrain: the closing pattern of a chain (WHERE
# (a)-->(c) on (a)-->(b)-->(c), triadic_*), a NOT EXISTS pattern on the
# destination (anti_join_*), id(b) IN pdb_sql(...) in its literal or
# parameter form (dst_id_subquery_*).  A similarity test is recorded on the
# Expand (sim_*) but stays in the Filter (check-embedding-copy-reads.sh).
# The Filter no longer tests a folded conjunct, so a path serving the hop
# that neither renders it nor declines on it drops it.  For example, if
# only the multi-hop collapse renders the closing pattern, a chain sent
# elsewhere (by an untyped hop, or by any scope) answers
# MATCH (a)-->(b)-->(c) WHERE (a)-->(c) with rows that have no a-c
# relationship; a chain the collapse cuts short below an untyped hop tests
# the closure from the wrong node.  Every other server of the hop (the
# existence probe, the VarExpand fusion, the prepared single-source plan's
# SQL, the tier gates) must handle the closure, the anti-join, the
# similarity test and both the literal and the parameter form of
# id(b) IN pdb_sql(...).
#
# THE RULE
#
# 1. Every strip pass the planner runs over a MATCH's WHERE is listed in
#    STRIPS with the fields it fills, or with the rule that holds what it
#    strips instead.  A new strip pass fails until it is listed.
# 2. Every function that serves an Expand (or gates the path that does),
#    listed in SERVERS, names each folded field it is asked for -- to
#    render it or to decline -- in its body or in a same-file function it
#    calls.  The tier gates inside exec_expand_inner (GATES) each name
#    theirs in their own expression.
# 3. The closing pattern:
#    a. is_triadic_exists stores the WHERE's EXISTS as triadic_pred
#       whenever it sets triadic_src_var;
#    b. exec_expand passes the rows of whatever path served the hop through
#       expand_closure_filter, which tests triadic_pred, unless that path
#       was the collapse and it rendered the closure (closure_tested);
#    c. exec_expand_inner takes closure_tested from try_multihop_collapse
#       alone, and only when the collapse served;
#    d. try_multihop_collapse sets it only where it renders the closure,
#       inside the test that its chain starts at the closure's source, and
#       its chain stops at a hop below the top carrying a closure of its
#       own.
# 4. The aggregate tiers that consume an Expand are held to the same
#    fields by check-count-tier-constraints.sh.
#
# KNOWN LIMITS: a field counts as "named" when its name appears; whether
# the use renders or declines is left to review, and held by the regress
# test plexaridb_cypher_where_clause and the fast-path differential (its
# closing_pred queries, under the switch plexaridb.opt_multihop_collapse).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
CYP = os.path.join(root, "src/query/cypher")
PLANNER = os.path.join(CYP, "cypher_planner.c")
TRAV = os.path.join(CYP, "cypher_exec_traverse.c")
EXEC = os.path.join(CYP, "cypher_exec.c")

FOLDED = ["triadic_src_var", "anti_join_count",
          "dst_id_subquery_sql", "dst_id_subquery_sql_param_name"]
NOT_TRIADIC = [f for f in FOLDED if f != "triadic_src_var"]

# strip pass -> the folded fields it fills, or the rule that holds it
STRIPS = {
    "strip_triadic_exists": ["triadic_src_var"],
    "strip_anti_join_exists": ["anti_join_count"],
    "strip_consumed_id_sql_preds": ["dst_id_subquery_sql", "dst_id_subquery_sql_param_name"],
    "strip_varexpand_edge_preds": "VarExpand's own predicates: check-varexpand-end.sh",
    "strip_label_preds": "labels: check-scan-filters.sh, and every hop's label test",
    "strip_pushed_scalar_preds": "scalar conjuncts on a node or a relationship: "
                                 "check-dst-where-paired.sh and the fast-path differential",
}

# file, function -> the folded fields it must name (itself or a callee)
SERVERS = {
    (PLANNER, "semi_expand_at"): FOLDED,          # the existence probe's gate
    (TRAV, "try_fused_level_anchored"): FOLDED,
    (TRAV, "try_multihop_collapse"): FOLDED,
    (TRAV, "native_chain_eligible"): FOLDED,
    (TRAV, "native_hop_static_ok"): FOLDED,
    (TRAV, "try_scan_expand_fusion"): FOLDED,
    # the anchored SQL's rows reach exec_expand's closure filter
    (TRAV, "anchored_expand_shape_ok"): NOT_TRIADIC,
    (EXEC, "try_sort_limit_pushdown"): FOLDED,
}
# tier gates inside exec_expand_inner: their rows reach exec_expand's
# closure filter
GATE_FIELDS = ["anti_join_count", "dst_id_subquery_sql", "dst_id_subquery_sql_param_name"]
GATES = ["can_use_gai", "csr_topo_shape_ok", "can_use_gai_overlay", "can_use_prepared"]


def strip(src):
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), src, flags=re.S)


def functions(t):
    out = {}
    for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                depth += 1
            elif t[j] == "}":
                depth -= 1
                if depth == 0:
                    out[m.group(1)] = t[i:j + 1]
                    break
    return out


src = {p: strip(open(p).read()) for p in (PLANNER, TRAV, EXEC)}
funcs = {p: functions(t) for p, t in src.items()}
bad = []


def names(path, fn, field, seen=None):
    """fn, or a same-file function it calls (transitively), names field."""
    seen = seen if seen is not None else set()
    if fn in seen or fn not in funcs[path]:
        return False
    seen.add(fn)
    b = funcs[path][fn]
    if re.search(r"->\s*" + field + r"\b", b):
        return True
    for c in set(re.findall(r"\b(\w+)\s*\(", b)):
        if c in funcs[path] and names(path, c, field, seen):
            return True
    return False


# 1. the strip passes
pt = src[PLANNER]
called = set()
for m in re.finditer(r"=\s*(strip_\w+)\s*\(", pt):
    called.add(m.group(1))
for s in sorted(called - set(STRIPS)):
    bad.append(f"  {os.path.relpath(PLANNER, root)}: {s} strips WHERE conjuncts and is not "
               "listed in STRIPS")
for s in sorted(set(STRIPS) - called):
    bad.append(f"  STRIPS lists {s}, which the planner no longer calls")

# 2. the servers and the gates
for (path, fn), fields in SERVERS.items():
    rel = os.path.relpath(path, root)
    if fn not in funcs[path]:
        bad.append(f"  {rel}: {fn}: not found")
        continue
    for f in fields:
        if not names(path, fn, f):
            bad.append(f"  {rel}: {fn} serves a hop and does not name {f} (render it or decline)")
inner = funcs[TRAV].get("exec_expand_inner", "")
for g in GATES:
    m = re.search(r"\bbool\s+" + g + r"\s*=", inner)
    if m is None:
        bad.append(f"  exec_expand_inner: the gate {g} was not found")
        continue
    end = inner.find(";", m.end())
    expr = inner[m.end():end]
    for f in GATE_FIELDS:
        if not re.search(r"->\s*" + f + r"\b", expr):
            bad.append(f"  exec_expand_inner: the gate {g} does not test {f}")

# 3. the closing pattern
ite = funcs[PLANNER].get("is_triadic_exists", "")
if "triadic_src_var =" in ite and not re.search(r"triadic_pred\s*=\s*make_expr_plan\s*\(", ite):
    bad.append("  is_triadic_exists: sets triadic_src_var without storing the WHERE's EXISTS "
               "as triadic_pred")
ee = funcs[TRAV].get("exec_expand", "")
m = re.search(r"exec_expand_under_limit\s*\(\s*exp\s*,\s*ctx\s*,\s*&closure_tested\s*\)", ee)
# the runs under a limit hand the caller's closure_tested to the row path
for wrapper in ("exec_expand_under_limit", "exec_expand_bounded"):
    wb = funcs[TRAV].get(wrapper, "")
    if not re.search(r"exec_expand_inner\s*\(\s*exp\s*,\s*ctx\s*,\s*closure_tested\s*,", wb):
        bad.append(f"  {wrapper}: does not hand closure_tested to exec_expand_inner")
f = re.search(r"if\s*\(\s*rs\s*!=\s*NULL\s*&&\s*exp->triadic_pred\s*!=\s*NULL\s*&&\s*"
              r"!closure_tested\s*\)\s*rs\s*=\s*expand_closure_filter\s*\(", ee)
if m is None or f is None or f.start() < m.start():
    bad.append("  exec_expand: does not pass every path's rows through expand_closure_filter "
               "unless the collapse rendered the closure")
cf = funcs[TRAV].get("expand_closure_filter", "")
if not re.search(r"cypher_eval_expr_bool\s*\(\s*exp->triadic_pred->ast_expr", cf):
    bad.append("  expand_closure_filter: does not test triadic_pred")
sets = re.findall(r"\*closure_tested\s*=\s*(\w+)\s*;", inner)
if sorted(set(sets)) != ["false", "tested"]:
    bad.append(f"  exec_expand_inner: sets closure_tested from {sorted(set(sets))}; only false and "
               "the collapse's own answer")
if not re.search(r"try_multihop_collapse\s*\(\s*exp\s*,\s*ctx\s*,\s*&tested\s*\)", inner):
    bad.append("  exec_expand_inner: does not take closure_tested from try_multihop_collapse")
col = funcs[TRAV].get("try_multihop_collapse", "")
trues = [x.start() for x in re.finditer(r"\*closure_tested\s*=\s*true\s*;", col)]
guard = re.search(r"if\s*\(\s*outermost->triadic_src_var\s*!=\s*NULL\s*&&\s*e0->src_var\s*!=\s*NULL\s*&&"
                  r"\s*strcmp\s*\(\s*e0->src_var\s*,\s*outermost->triadic_src_var\s*\)\s*==\s*0\s*\)", col)
if len(trues) != 1 or guard is None or not guard.start() < trues[0]:
    bad.append("  try_multihop_collapse: marks the closure tested outside the test that its chain "
               "starts at the closure's source")
elif col.count("{", guard.end(), trues[0]) - col.count("}", guard.end(), trues[0]) < 1:
    bad.append("  try_multihop_collapse: marks the closure tested after the source test's block")
if not re.search(r"chain_len\s*>\s*0\s*&&\s*\(?\s*e->triadic_src_var\s*!=\s*NULL", col):
    bad.append("  try_multihop_collapse: its chain does not stop at a hop below the top that "
               "carries a closure of its own")

if bad:
    print("check-folded-predicates:")
    print("\n".join(bad))
    sys.exit(1)
print("check-folded-predicates: every WHERE conjunct folded into a hop is rendered or declined "
      "on each path that serves it; the closing pattern is tested on the rows the collapse "
      "did not test")
PY
