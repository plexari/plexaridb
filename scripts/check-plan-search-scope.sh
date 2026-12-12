#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-plan-search-scope.sh — a search of the plan for a name's target
# stops where the name's scope ends.
#
# THE CLASS
#
# A WITH hands on only what it projects.  Above it, a name it dropped may
# be bound again by a later clause, and a name it renamed (`WITH b AS a`)
# is another value.  The variable table has one entry per name and plan
# nodes name their variables by text, so a search that walks down
# through the WITH's Project or Aggregate and matches a variable by name
# reaches the earlier binding.  In
#   MATCH (a {id: 1}) WITH a.k AS k MATCH (a) WHERE a.id = 2
# such a search would put `a.id = 2` on the first scan and strip it from
# the Filter (no rows), and the Filter pushdown through a Project would do
# the same.  The same mistake would strip `WHERE a:L` against the earlier
# binding's label, read for `n.k = x` an x bound before the WITH, send a
# USING INDEX hint or an aggregate WITH's dropped name to the earlier
# scan, and make ORDER BY ... LIMIT after `WITH b AS a, a AS b` (or a
# vector search after a renaming WITH) sort and prune by the old a.
#
# WHAT IT FLAGS (in cypher_planner.c, or the file given as $1)
#
# - a finder (find_<x>(CypherPlanNode *, const char *, ...)) that does not
#   take the predicate it places (`reads`) and stop at
#   plan_ends_scope_for(plan, var_name, reads) beside plan_bounds_rows,
#   or a call of one without the third argument;
# - a finder that searches a node's right child other than through
#   plan_search_right, or plan_search_right letting a search into an
#   Optional's right child: that is an OPTIONAL MATCH's pattern, whose own
#   WHERE is placed before the wrapper exists, and a later clause's
#   predicate placed there decides which optional binds occur, not which
#   rows survive (a null row would pass `MATCH ... WHERE a.id = 2`);
# - a search that starts inside an OPTIONAL MATCH's pattern going down
#   into the input that pattern shares with the Optional.  The pattern's
#   plan ends at the same node as the Optional's left child (the executor
#   runs it once and lends its rows to the pattern), so a predicate of the
#   OPTIONAL MATCH's WHERE placed there drops input rows that must survive
#   with the optional variables null.  Flagged: a finder that does not
#   stop at plan_push_floor; plan_match not setting the floor to the input
#   for an OPTIONAL MATCH's WHERE (and restoring it);
#   cypher_optimize_plan not setting it to an Optional's left child while
#   it rewrites the right; cypher_plan_query not clearing it; the triadic
#   closure's Expand chain not stopping at it;
# - a walk in cypher_optimize_plan that steps past CYP_PLAN_PROJECT with
#   no scope check (plan_chain_ends_scope, plan_ends_scope_for, or the
#   Filter pushdown's push_filter_conjuncts_to_target, which checks)
#   before the next such walk, unless it is listed below with the reason
#   it compares no name across the Projects it passes -- and a listed
#   walk that no longer exists;
# - push_filter_conjuncts_to_target not refusing a conjunct whose names
#   end between the Filter and its target, or its caller not handing it
#   the Filter's child;
# - with_where_push pushing a WITH's WHERE from the WITH's stack rather
#   than from below the WITH's own Project or Aggregate
#   (with_input_below), or with_input_below stepping past a SKIP/LIMIT;
# - plan_ends_scope letting an item-less Project end every name (it ends
#   only the names in clear_names), or a function that sets clear_slots
#   without clear_names;
# - a target search reachable after optimize_dead_variables in
#   cypher_plan_query: that pass removes identity Projects, so the scope
#   a search reads is gone.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# $1 is the planner file, or a tree's root (the rule-teeth runner passes
# its copy of the tree).
PLANNER="${1:-src/query/cypher/cypher_planner.c}"
[ -d "$PLANNER" ] && PLANNER="$PLANNER/src/query/cypher/cypher_planner.c"

python3 - "$PLANNER" <<'PY'
import re, sys

PL = sys.argv[1]
raw = open(PL, encoding="utf-8").read()
# Comments blanked (newlines kept, so positions and line numbers hold).
code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
              raw, flags=re.S)
bad = []

def line(pos):
    return code.count("\n", 0, pos) + 1

def match_close(pos, open_c, close_c):
    depth = 0
    for j in range(pos, len(code)):
        if code[j] == open_c:
            depth += 1
        elif code[j] == close_c:
            depth -= 1
            if depth == 0:
                return j
    return None

def func(name):
    """(start, end) of a function body, braces included, or None."""
    m = re.search(r"^" + re.escape(name) + r"\(", code, re.M)
    if not m:
        return None
    i = code.index("{", m.end())
    return (i, match_close(i, "{", "}"))

def body(name):
    span = func(name)
    return None if span is None else code[span[0]:span[1] + 1]

# Function name -> body, for the call graph.
funcs = {}
for m in re.finditer(r"^([a-z_][a-z_0-9]*)\([^;{]*?\)\s*\{", code, re.M | re.S):
    s = code.index("{", m.start())
    e = match_close(s, "{", "}")
    if e is not None:
        funcs.setdefault(m.group(1), code[s:e + 1])

# ---- finders --------------------------------------------------------
finders = re.findall(r"^(find_[a-z_0-9]+)\(CypherPlanNode \*[a-z_]+,\s*const char \*",
                     code, re.M)
if len(finders) < 6:
    bad.append(f"{PL}: expected the six target finders, found {len(finders)}")
for f in finders:
    sig = re.search(r"^" + f + r"\((.*?)\)\s*\{", code, re.M | re.S)
    if not sig or not re.search(r"const CypherAstNode \*reads\s*$", sig.group(1)):
        bad.append(f"{PL}: {f} does not take the predicate it places "
                   f"(const CypherAstNode *reads)")
        continue
    b = funcs.get(f, "")
    head = b[:b.find("return NULL;")] if "return NULL;" in b else ""
    if not (re.search(r"plan_bounds_rows\(plan\)", head) and
            re.search(r"plan_ends_scope_for\(plan,\s*var_name,\s*reads\)", head)):
        bad.append(f"{PL}: {f} does not stop where the name's scope ends "
                   f"(plan_ends_scope_for(plan, var_name, reads) beside "
                   f"plan_bounds_rows)")
    if not re.search(r"if \(plan == NULL \|\| plan == plan_push_floor\b", head):
        bad.append(f"{PL}: {f} does not stop at plan_push_floor (it would "
                   f"place an OPTIONAL MATCH's predicate on the input it "
                   f"shares with the Optional)")
    if "right_child" in b or not re.search(r"\b" + f + r"\(plan_search_right\(plan\),", b):
        bad.append(f"{PL}: {f} searches a right child other than through "
                   f"plan_search_right (it would reach into an OPTIONAL "
                   f"MATCH's pattern)")
sr = funcs.get("plan_search_right", "")
if not re.search(r"CYP_PLAN_OPTIONAL\s*\?\s*NULL\s*:\s*plan->right_child", sr):
    bad.append(f"{PL}: plan_search_right does not stop at an Optional's "
               f"right child (an OPTIONAL MATCH's pattern)")
# ---- the floor: where a search from an OPTIONAL MATCH's pattern stops --
pm = funcs.get("plan_match", "")
fl = re.search(r"if \(m->optional && input != NULL\)\s*plan_push_floor = input;", pm)
pw = re.search(r"push_where_to_expands\(m->where, result\)", pm)
if fl is None or pw is None or fl.start() > pw.start():
    bad.append(f"{PL}: plan_match does not set plan_push_floor to the input "
               f"before it places an OPTIONAL MATCH's WHERE")
if not re.search(r"saved_floor = plan_push_floor;", pm) or \
        not re.search(r"plan_push_floor = saved_floor;", pm):
    bad.append(f"{PL}: plan_match does not restore plan_push_floor after "
               f"it places the WHERE")
co = funcs.get("cypher_optimize_plan", "")
if not re.search(r"node->tag == CYP_PLAN_OPTIONAL && node->child != NULL\)\s*"
                 r"plan_push_floor = node->child;\s*cypher_optimize_plan\(node->right_child\);\s*"
                 r"plan_push_floor = saved_floor;", co):
    bad.append(f"{PL}: cypher_optimize_plan does not hold plan_push_floor at "
               f"an Optional's input while it rewrites the Optional's pattern")
if not re.search(r"plan_push_floor = NULL;", funcs.get("cypher_plan_query", "")):
    bad.append(f"{PL}: cypher_plan_query does not clear plan_push_floor")
if not re.search(r"while \(walk && walk != plan_push_floor &&",
                 funcs.get("is_triadic_exists", "")):
    bad.append(f"{PL}: the triadic closure's Expand chain does not stop at "
               f"plan_push_floor")

call_re = re.compile(r"\b(" + "|".join(map(re.escape, finders)) + r")\(")
for m in call_re.finditer(code):
    ls = code.rfind("\n", 0, m.start()) + 1
    if ls == m.start():
        continue                        # the definition
    close = match_close(m.end() - 1, "(", ")")
    args, depth = code[m.end():close], 0
    commas = 0
    for c in args:
        if c in "([":
            depth += 1
        elif c in ")]":
            depth -= 1
        elif c == "," and depth == 0:
            commas += 1
    if commas != 2:
        bad.append(f"{PL}:{line(m.start())}: {m.group(1)} called without the "
                   f"predicate it places (third argument)")

# ---- walks past a Project in cypher_optimize_plan ---------------------
# Each exemption: a pattern the walk's own loop matches, and why the walk
# compares no name across the Projects it passes.
EXEMPT = [
    ("limit pushdown", r"->limit_hint\s*=",
     "carries a row count down to a target, compares no name"),
    ("top-K", r"past_distinct",
     "sets the Sort's cut and bound, compares no name"),
    ("distinct pushdown", r"projs\[proj_count\+\+\]",
     "every item of every Project it passes is the destination's variable "
     "or a property of it (expr_is_var_or_prop_chain), so no name is "
     "rebound across them"),
    ("ANN to its Sort", r"\"cosinesimilarity\"",
     "walks from the Limit to its own clause's Sort; the key is read at the "
     "Sort, and the walk below the Sort checks its Projects"),
    ("sort-predicate preservation", r"sort_with_predicates\s*=\s*true",
     "re-reads flags on the target the Sort pushdown chose, compares no name"),
]
SCOPE_CALL = re.compile(r"\bplan_chain_ends_scope\(|\bplan_ends_scope_for\("
                        r"|\bpush_filter_conjuncts_to_target\(")
span = func("cypher_optimize_plan")
if span is None:
    bad.append(f"{PL}: cypher_optimize_plan not found")
else:
    s0, e0 = span
    walks = []
    for lm in re.finditer(r"\b(while|for)\s*\(", code[s0:e0]):
        ls = s0 + lm.start()
        cp = match_close(code.index("(", ls), "(", ")")
        k = cp + 1
        while code[k] in " \t\n":
            k += 1
        le = match_close(k, "{", "}") if code[k] == "{" else code.index(";", k)
        if "CYP_PLAN_PROJECT" in code[ls:le + 1]:
            walks.append((ls, le))
    used = set()
    for n, (ls, le) in enumerate(walks):
        nxt = walks[n + 1][0] if n + 1 < len(walks) else e0
        if SCOPE_CALL.search(code[le:nxt]):
            continue
        loop = code[ls:le + 1]
        hit = [x for x in EXEMPT if re.search(x[1], loop)]
        if hit:
            used.add(hit[0][0])
            continue
        bad.append(f"{PL}:{line(ls)}: a walk in cypher_optimize_plan steps "
                   f"past CYP_PLAN_PROJECT with no scope check before the "
                   f"next: check what it matches by name with "
                   f"plan_chain_ends_scope, or list it here with the reason "
                   f"it compares no name")
    for name, _, _ in EXEMPT:
        if name not in used:
            bad.append(f"{PL}: the exempt walk '{name}' is gone from "
                       f"cypher_optimize_plan; drop it from the list")

# ---- the Filter pushdown through a Project ----------------------------
pf = funcs.get("push_filter_conjuncts_to_target")
if pf is None or not re.search(r"plan_chain_ends_scope\(from,\s*target,\s*pred\)", pf):
    bad.append(f"{PL}: push_filter_conjuncts_to_target does not refuse a "
               f"conjunct whose names end between the Filter and the target")
if span is not None and not re.search(
        r"push_filter_conjuncts_to_target\(pred_ast,\s*walk,\s*node->child\)",
        code[span[0]:span[1]]):
    bad.append(f"{PL}: the Filter pushdown does not hand "
               f"push_filter_conjuncts_to_target the Filter's child")

# ---- a WITH's own WHERE -----------------------------------------------
ww = funcs.get("with_where_push")
if ww is None:
    bad.append(f"{PL}: with_where_push not found")
else:
    if not re.search(r"=\s*with_input_below\(stack\)", ww):
        bad.append(f"{PL}: with_where_push does not push from below the "
                   f"WITH's own Project (with_input_below)")
    for fn in ("push_where_to_expands", "strip_pushed_scalar_preds",
               "strip_consumed_id_sql_preds"):
        for m in re.finditer(fn + r"\(([^;]*?)\)\s*;", ww):
            if re.search(r"\bstack\b", m.group(1)):
                bad.append(f"{PL}: with_where_push calls {fn} on the WITH's "
                           f"stack; the rewritten copy is read below the WITH")
wib = funcs.get("with_input_below")
if wib is None or not re.search(r"plan_bounds_rows\(walk\)\)\s*return NULL", wib):
    bad.append(f"{PL}: with_input_below does not refuse at a SKIP or LIMIT")

# ---- plan_ends_scope and clear_names ----------------------------------
pe = funcs.get("plan_ends_scope")
if pe is None or "clear_names" not in pe or \
        not re.search(r"item_count\s*>\s*0", pe) or "CYP_PLAN_AGGREGATE" not in pe:
    bad.append(f"{PL}: plan_ends_scope does not end a name at a Project with "
               f"items that does not hand it on, an item-less Project only "
               f"for its clear_names, and an Aggregate's dropped names")
for name, b in funcs.items():
    if re.search(r"->clear_slots\s*=", b) and not re.search(r"->clear_names\s*=", b):
        bad.append(f"{PL}: {name} sets clear_slots without clear_names")

# ---- no target search after optimize_dead_variables -------------------
SEARCH = set(finders) | {"plan_ends_scope_for", "plan_chain_ends_scope",
                         "push_where_to_expands",
                         "push_filter_conjuncts_to_target",
                         "cypher_optimize_plan"}
reach = set(SEARCH)
changed = True
while changed:
    changed = False
    for name, b in funcs.items():
        if name in reach:
            continue
        if any(re.search(r"\b" + re.escape(t) + r"\(", b) for t in reach):
            reach.add(name)
            changed = True
cq = funcs.get("cypher_plan_query")
if cq is None:
    bad.append(f"{PL}: cypher_plan_query not found")
else:
    dv = re.search(r"\boptimize_dead_variables\(", cq)
    op = re.search(r"\bcypher_optimize_plan\(", cq)
    if dv is None or op is None or op.start() > dv.start():
        bad.append(f"{PL}: cypher_plan_query does not run cypher_optimize_plan "
                   f"before optimize_dead_variables")
    if dv is not None:
        after = cq[dv.end():]
        for m in re.finditer(r"\b([a-z_][a-z_0-9]*)\(", after):
            if m.group(1) in reach:
                bad.append(f"{PL}: cypher_plan_query calls {m.group(1)} after "
                           f"optimize_dead_variables, which removes the "
                           f"identity Projects a target search reads scope "
                           f"from")

if bad:
    print("check-plan-search-scope: a search for a name's target can reach "
          "a binding out of scope")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-plan-search-scope: OK ({len(finders)} finders, "
      f"walks past a Project checked or exempt)")
PY
