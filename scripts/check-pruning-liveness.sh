#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-pruning-liveness.sh -- a pass that walks down across a WITH asks
# every reader of the binding it prunes or matches, the WITH included.
#
# THE CLASS
#
# Several optimizer passes, and the tiers in cypher_exec_agg.c that
# answer several plan operators in one step, start at one node, walk down
# its child spine through WITH Projects, and decide about a variable bound
# below: strip its properties, take it for a source, resolve an alias,
# stand a search in for its scan, or match it by name.  The plan above the
# starting node is not all that reads the variable: the WITH between can
# read m.k, rename m (`WITH m AS z`), alias a name again, or swap two
# names.  A pass that asks only the plan above answers n null in
#   MATCH (s)-->(m) WITH m, m.k AS n MATCH (m)-->(t) RETURN n
# because it prunes the destination's properties, and the same for
# `WITH x AS a, a.k AS s` when it matches the source scan by name across
# the rename.  The same mistake makes a latest-per-group selection resolve
# a re-aliased key to the first alias, a vector search drop a threshold
# Filter it cannot apply, and a tier take `WITH DISTINCT f AS post`, or a
# WITH that swaps two names, for the names it expects.
#
# WHAT IT CHECKS (src/query/cypher/cypher_planner.c, cypher_exec_agg.c)
#
#   1. Every loop outside cypher_optimize_plan (check-plan-search-scope.sh
#      holds that one) that steps past CYP_PLAN_PROJECT asks the shared
#      liveness helper -- binding_read_across, or prune_dst_props, which
#      asks it -- and calls no plan_references_var*_above itself; or it is
#      listed below with the reason it needs none.  A new walk fails until
#      it is classified; a listed one that is gone fails too.
#   2. prune_dst_props asks binding_read_across and nothing above alone;
#      binding_read_across reads the Projects it crosses (carrying a bare
#      item under its alias, ending an item-less Project's clear_names),
#      counts any node kind it does not know as a read, and asks the
#      starting Expand's own predicates.
#   3. keep_bound_var_props follows a renamed binding through a Project or
#      an Aggregate rather than matching the name below it.
#   4. lt_resolve takes the latest alias of a name; lt_shape adds a
#      Project's aliases after its items are resolved and declines (answers
#      nothing, so the next tier runs) an alias that names a chain
#      relationship.
#   5. The vector-search rewrite removes no Filter, and asks
#      ann_filter_keeps_prefix before it stands in under one.
#   6. Every tier in cypher_exec_agg.c that steps onto a WITH's
#      Project checks that the items it relies on are the bare variables
#      under their own names (agg_item_passes, w207_ident_is).
#
# Exit 0 when clean, 1 with the findings otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PLANNER="${1:-src/query/cypher/cypher_planner.c}"
AGG="${2:-src/query/cypher/cypher_exec_agg.c}"

python3 - "$PLANNER" "$AGG" <<'PY'
import re, sys

PL, AG = sys.argv[1], sys.argv[2]
bad = []

def load(path):
    raw = open(path, encoding="utf-8").read()
    # Comments blanked (newlines kept, so line numbers hold).
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  raw, flags=re.S)

def match_close(code, pos, open_c, close_c):
    depth = 0
    for j in range(pos, len(code)):
        if code[j] == open_c:
            depth += 1
        elif code[j] == close_c:
            depth -= 1
            if depth == 0:
                return j
    return None

def functions(code):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z_0-9]*)\([^;{]*?\)\s*\{", code, re.M | re.S):
        s = code.index("{", m.start())
        e = match_close(code, s, "{", "}")
        if e is not None and m.group(1) not in out:
            out[m.group(1)] = (s, e)
    return out

def loops(code, s, e):
    """(start, end) of each while/for loop in code[s:e], body included."""
    res = []
    for lm in re.finditer(r"\b(while|for)\s*\(", code[s:e]):
        ls = s + lm.start()
        cp = match_close(code, code.index("(", ls), "(", ")")
        k = cp + 1
        while code[k] in " \t\n":
            k += 1
        le = match_close(code, k, "{", "}") if code[k] == "{" else code.index(";", k)
        res.append((ls, le))
    return res

code = load(PL)
line = lambda pos: code.count("\n", 0, pos) + 1
funcs = functions(code)
body = lambda f: code[funcs[f][0]:funcs[f][1] + 1] if f in funcs else ""

# ---- 1. walks past a Project --------------------------------------------
# Functions whose walks need no liveness helper, and why.
EXEMPT_FUNCS = {
    "with_input_below": "plans a WITH's own WHERE; stops at the WITH's own Project",
    "with_scope_reset": "finds the WITH's own top while the WITH is planned",
    "with_scope_seal": "marks the WITH's own stack while the WITH is planned",
    "check_scope_seals": "finds a seal's node and its Project; compares no name",
    "plan_single_query": "marks the RETURN's Project final; compares no name",
    "plan_standalone_yield": "marks a standalone CALL's RETURN Project final; stops at the first Project; compares no name",
    "find_bottom_scan": "carries a LIMIT to a scan; compares no name",
    "lv_mark_aggregate": "reads every node above the Aggregate, Projects included, and declines on an alias of the name",
    "lm_segment": "a bottom-up liveness over every node of its segment (lm_item: a Project's items, an alias of a candidate ends it)",
    "lt_shape": "resolves aliases through its Projects (check 4)",
    "keep_bound_var_props": "follows the binding's name through each Project and Aggregate (check 3)",
    "binding_read_across": "is the liveness helper itself: it reads every Project it crosses (check 2)",
    "plan_binding_nonnull_walk": "follows the binding's name through each Project and Aggregate (a bare alias carries it; any other item, or none, answers nullable)",
    "plan_binding_has_labels_walk": "follows the binding's name through each Project (a bare alias carries it; any other item, or none, proves nothing)",
}
# Walks inside a function that also has a helper walk: the function and a
# pattern in the loop name each one.
EXEMPT_WALKS = [
    ("dedup scope", "column_pruning_at", r"dst_safe_for_dedup\s*=\s*true",
     "finds a Distinct or Aggregate above a var-expand; compares no name"),
    ("dedup bindings", "column_pruning_at", r"mid\[midn\+\+\]",
     "collects every name bound between, Project aliases included, and holds each to the dedup rule"),
]
HELPER = re.compile(r"\bbinding_read_across\(|\bprune_dst_props\(")
DIRECT = re.compile(r"\bplan_references_var(_props)?_above\(")
used = set()
seen_funcs = set()
for f, (s, e) in funcs.items():
    if f == "cypher_optimize_plan":
        continue
    for ls, le in loops(code, s, e):
        loop = code[ls:le + 1]
        if "CYP_PLAN_PROJECT" not in loop:
            continue
        if f in EXEMPT_FUNCS:
            seen_funcs.add(f)
            continue
        hit = [x for x in EXEMPT_WALKS if x[1] == f and re.search(x[2], loop)]
        if hit:
            used.add(hit[0][0])
            continue
        if not HELPER.search(loop):
            bad.append(f"{PL}:{line(ls)}: {f}: a walk steps past CYP_PLAN_PROJECT "
                       f"without the liveness helper (binding_read_across or "
                       f"prune_dst_props) -- or list it with the reason it needs none")
        elif DIRECT.search(loop):
            bad.append(f"{PL}:{line(ls)}: {f}: a walk past CYP_PLAN_PROJECT asks "
                       f"plan_references_var*_above itself -- that sees only the "
                       f"plan above where it started")
for f in EXEMPT_FUNCS:
    if f not in seen_funcs:
        bad.append(f"{PL}: the exempt function '{f}' no longer walks past a Project; drop it from the list")
for name, _, _, _ in EXEMPT_WALKS:
    if name not in used:
        bad.append(f"{PL}: the exempt walk '{name}' is gone; drop it from the list")

# ---- 2. the helper and its caller ----------------------------------------
pd = body("prune_dst_props")
if not re.search(r"binding_read_across\(root,\s*above,\s*op,", pd):
    bad.append(f"{PL}: prune_dst_props does not ask binding_read_across")
if DIRECT.search(pd):
    bad.append(f"{PL}: prune_dst_props asks plan_references_var*_above itself")
bra = body("binding_read_across")
for pat, what in [
        (r"case CYP_PLAN_PROJECT:", "reads the Projects it crosses"),
        (r"carried\s*=\s*lappend\(", "carries a bare item under its alias"),
        (r"clear_names\[i\]", "ends an item-less Project's clear_names"),
        (r"case CYP_PLAN_FILTER:", "reads the Filters it crosses"),
        (r"case CYP_PLAN_EXPAND:", "reads the Expands it crosses"),
        (r"default:\s*return true;", "counts an unknown node kind as a read"),
        (r"from->tag\s*==\s*CYP_PLAN_EXPAND", "asks the starting Expand's own predicates")]:
    if not re.search(pat, bra):
        bad.append(f"{PL}: binding_read_across no longer {what}")

# ---- 3. keep_bound_var_props ---------------------------------------------
kb = body("keep_bound_var_props")
if not (re.search(r"CYP_PLAN_PROJECT", kb) and re.search(r"CYP_PLAN_AGGREGATE", kb)
        and re.search(r"\bvar\s*=\s*src\s*;", kb)):
    bad.append(f"{PL}: keep_bound_var_props does not follow a renamed binding "
               f"through a Project or an Aggregate")

# ---- 4. the latest-per-group aliases --------------------------------------
if not re.search(r"for\s*\(\s*i\s*=\s*c->nalias\s*-\s*1;\s*i\s*>=\s*0;\s*i--\)",
                 body("lt_resolve")):
    bad.append(f"{PL}: lt_resolve does not take the latest alias of a name")
lt = body("lt_shape")
if not re.search(r"c->nalias\s*\+=\s*added", lt):
    bad.append(f"{PL}: lt_shape adds an alias before the rest of its Project's items are resolved")
if not re.search(r"lt_edge_pos\(c,\s*a\)", lt):
    bad.append(f"{PL}: lt_shape takes an alias that names a chain relationship")

# ---- 5. the vector search -------------------------------------------------
op = body("cypher_optimize_plan")
if re.search(r"->child\s*=\s*filter_node->base\.child", op):
    bad.append(f"{PL}: cypher_optimize_plan removes a Filter for the vector search, which has no threshold")
if not re.search(r"ann_filter_keeps_prefix\(", op):
    bad.append(f"{PL}: the vector-search rewrite stands in under a Filter without ann_filter_keeps_prefix")

# ---- 6. the fused tiers ---------------------------------------------------
acode = load(AG)
afuncs = functions(acode)
tiers = 0
for f, (s, e) in afuncs.items():
    b = acode[s:e + 1]
    if not f.startswith("try_") or not re.search(r"tag\s*!=\s*CYP_PLAN_PROJECT", b):
        continue
    tiers += 1
    if not re.search(r"\bagg_item_passes\(|\bw207_ident_is\(", b):
        bad.append(f"{AG}: {f} steps onto a WITH's Project without checking its "
                   f"items are the bare variables under their own names "
                   f"(agg_item_passes)")
if tiers == 0:
    bad.append(f"{AG}: no fused tier steps onto a Project any more; update this check")

if bad:
    print("check-pruning-liveness: a pass reads a binding across a WITH without asking the WITH:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-pruning-liveness: every pass across a WITH asks every reader of what it prunes or matches")
PY
