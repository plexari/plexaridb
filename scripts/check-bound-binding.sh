#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-bound-binding.sh — a pattern variable bound before the pattern
# constrains it on every tier, and bound to null matches nothing.
#
# THE CLASS
#
# A pattern names a variable an earlier clause, an import into a
# subquery, or an earlier element of the pattern bound: that node, that
# relationship, that relationship list.  An executor that tells "bound"
# from "free" by the row's slot -- a value constrains, null is free --
# matches a variable bound to null (an OPTIONAL MATCH that found nothing)
# as if free: a null end matches every neighbour, a null relationship
# every relationship, a null list every walk, and one null row of a batch
# frees every row of it.  A tier (one of the faster strategies an operator
# tries before the general executor) that ignores a binding holding a
# value answers for the free variable instead: a bound relationship on the
# store's neighbour tiers, the collapse or the sort-limit pushdown; a bound
# end on the sort-limit pushdown or the pair-sum tier; a bound list outside
# a named path, a map or a WHERE.  A node named again must keep its labels
# and map, and an ungrouped count over rows whose every source is null
# must still answer one row.
#
# THE RULE
#
#   1. One helper decides how a pattern variable stands in a row:
#      cypher_row_binding() in cypher_exec.h -- free, bound to null, bound
#      to a value -- from the planner's word that it was bound before.
#   2. The planner gates: a node named again carries its labels and map,
#      and standing alone its null test (plan_node_pattern ->
#      plan_bound_node); a hop's and a walk's input is filtered on a bound
#      relationship, list or end that may be null (plan_rel_and_target ->
#      plan_binding_gate over bound_var_not_null_pred).  A binding the plan
#      proves non-null keeps its plan, and anything the proof does not
#      know is nullable.  A relationship variable naming a value an earlier
#      clause computed is bound (rel_var_bound_before).  A label the
#      pattern restates is checked unless the node scan that bound the node
#      asked for it (plan_binding_has_labels; a hop's end keeps only the
#      first group of an OR label expression and proves nothing).
#   3. The hop's own executor tests its source, end and relationship
#      through the helper and drops the row a null binding names; the bound
#      list serves every row whose walk is a bound list (the planner flag,
#      not the data), whatever the pattern carries, through the helper.
#   4. The tiers that never apply a binding decline it: the store's
#      neighbour tiers and the collapse a bound relationship, the
#      sort-limit pushdown a bound end or relationship, the pair-sum tier a
#      bound end.  The legacy shortestPath() refuses a bound list.
#   5. The expressions the planner never sees -- EXISTS / COUNT over a
#      pattern, a pattern comprehension -- answer no match when a node or
#      relationship of the pattern among the outer names in scope is null
#      (pattern_binds_null), before any tier of theirs runs; the analyzer
#      records a comprehension's scope as it does a subquery's.
#   6. An ungrouped count whose sources were all null answers one row.
#   7. A name a comprehension or an EXISTS / COUNT body binds is local to
#      it: the analyzer puts it out of scope when the expression is done
#      (analyze_expr restores expr_locals to its mark, for every
#      expression), or a later expression would read it as bound (and
#      null) -- and a later subquery would import it.  A walk's
#      relationship list is marked bound, as a hop's relationship is.
#   8. A write over a bound element decides through the same helper, so
#      a null binding never becomes a new entity: the analyzer's scope
#      test (in the var table and not scope_hidden, the VariableAlreadyBound
#      test) is recorded on the CREATE / MERGE node pattern
#      (bound_before) and copied to every CreateNode plan; a bound one
#      creates nothing.  A relationship's ends go
#      through the helper and one node-identity function (write_node_id,
#      shared with MERGE): bound to null they raise 22004, a value that is
#      no node raises 42804, and no row is dropped between resolving them
#      and the insert.  The dispatch and the unrolled CREATE chain run only
#      the apply_create_*_to_rs functions, and no function of
#      cypher_exec_mutate.c reads a null flag itself outside the named
#      no-op targets.  The helper reads every form of null: the flag, a
#      zero Datum, a JSON null.
# test/sql/plexaridb_gql_cypher.sql ("A pattern variable bound to null
# matches nothing") checks 71 forms, five ways; plexaridb_create_endpoints
# ("A write over a node bound to null") the writes.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, sys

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
        out[m.group(1)] = text[m.end():i]
    return out

def load(path):
    return strip_comments(open(path, encoding="utf-8").read())

bad = []
HDR = "src/query/cypher/cypher_exec.h"
PLN = "src/query/cypher/cypher_planner.c"
TRV = "src/query/cypher/cypher_exec_traverse.c"
EXE = "src/query/cypher/cypher_exec.c"
AGG = "src/query/cypher/cypher_exec_agg.c"
EXPR = "src/query/cypher/cypher_expr.c"
ANA = "src/query/cypher/cypher_analyze.c"

def need(path, funcs, name):
    if name not in funcs:
        bad.append(f"{path}: {name} is missing")
        return ""
    return funcs[name]

def has(body, pattern):
    return re.search(pattern, body, re.S) is not None

# 1. the helper
hdr = load(HDR)
m = re.search(r"cypher_row_binding\s*\([^)]*\)\s*\{(.*?)\n\}", hdr, re.S)
if m is None:
    bad.append(f"{HDR}: cypher_row_binding() is missing")
else:
    hb = m.group(1)
    if not (has(hb, r"!\s*bound_before[^;]*\)\s*return\s+CYPHER_BINDING_FREE") and
            has(hb, r"nulls\[slot\][^;]*\)\s*return\s+CYPHER_BINDING_NULL") and
            has(hb, r"return\s+CYPHER_BINDING_VALUE")):
        bad.append(f"{HDR}: cypher_row_binding() must answer FREE without "
                   f"bound_before, NULL on a null slot, VALUE otherwise")

# 2. the planner
pln = load(PLN)
pf = functions(pln)
pnp = need(PLN, pf, "plan_node_pattern")
if pnp and len(re.findall(r"return\s+plan_bound_node\s*\(", pnp)) < 2:
    bad.append(f"{PLN}: plan_node_pattern answers a node named again "
               f"(input, and the import anchor) through plan_bound_node")
if pnp and has(pnp, r"var_bound\[slot\]\s*\)\s*\{\s*if\s*\(\s*input\s*!=\s*NULL\s*\)\s*\{\s*return\s+input\s*;"):
    bad.append(f"{PLN}: plan_node_pattern returns its input for a node named "
               f"again, dropping its labels, map and null test")
pbn = need(PLN, pf, "plan_bound_node")
if pbn and not (has(pbn, r"bound_node_pattern_pred\s*\(") and
                has(pbn, r"make_not_null_node\s*\(") and
                has(pbn, r"plan_binding_gate\s*\(")):
    bad.append(f"{PLN}: plan_bound_node gates the node's labels, map and "
               f"null test (bound_node_pattern_pred, make_not_null_node, "
               f"plan_binding_gate)")
# The cases are in the stamped walks; the plain names are their entries.
nonnull = need(PLN, pf, "plan_binding_nonnull_walk")
if nonnull and not has(nonnull, r"default\s*:\s*return\s+false\s*;"):
    bad.append(f"{PLN}: plan_binding_nonnull must hold anything it does not "
               f"know nullable (default: return false)")
if nonnull and has(nonnull, r"case\s+CYP_PLAN_OPTIONAL\s*:[^;]*right_child"):
    bad.append(f"{PLN}: plan_binding_nonnull must not prove a binding an "
               f"OPTIONAL MATCH branch made")
prt = need(PLN, pf, "plan_rel_and_target")
if prt:
    for who in ("vexp", "exp"):
        if not has(prt, who + r"->edge_already_bound\s*=\s*rel_var_bound_before\s*\("):
            bad.append(f"{PLN}: plan_rel_and_target sets {who}->edge_already_bound "
                       f"through rel_var_bound_before")
        if not has(prt, r"bound_var_not_null_pred\s*\(\s*input\s*,\s*" + who +
                   r"->edge_var\s*,\s*" + who + r"->edge_already_bound\s*\)"):
            bad.append(f"{PLN}: plan_rel_and_target gates {who}'s bound "
                       f"relationship (bound_var_not_null_pred on edge_var)")
        if not has(prt, r"bound_var_not_null_pred\s*\(\s*input\s*,\s*" + who +
                   r"->dst_var\s*,"):
            bad.append(f"{PLN}: plan_rel_and_target gates {who}'s bound end "
                       f"(bound_var_not_null_pred on dst_var)")
        if not has(prt, r"if\s*\(\s*dgate\s*!=\s*NULL\s*\)\s*gate\s*=\s*gate\s*\?\s*"
                   r"make_and_node\s*\(\s*gate\s*,\s*dgate\s*\)\s*:\s*dgate\s*;\s*"
                   r"(?<![\w])" + who + r"->base\.child\s*=\s*plan_binding_gate\s*\(\s*p\s*,\s*input\s*,\s*gate\s*\)"):
            bad.append(f"{PLN}: plan_rel_and_target puts {who}'s input under "
                       f"plan_binding_gate, on the relationship's and the end's "
                       f"null tests together")
    if not has(prt, r"if\s*\(\s*vexp->edge_slot\s*>=\s*0\s*&&\s*p->var_bound\s*!=\s*NULL\s*\)\s*"
                    r"p->var_bound\[\s*vexp->edge_slot\s*\]\s*=\s*true"):
        bad.append(f"{PLN}: plan_rel_and_target marks a walk's relationship "
                   f"list bound, as a hop's relationship")
    if not has(prt, r"vexp->edge_already_bound\s*&&\s*vexp->shortest_legacy\s*\)\s*\{\s*planner_error"):
        bad.append(f"{PLN}: plan_rel_and_target refuses a bound list in "
                   f"shortestPath()")
hl = need(PLN, pf, "plan_binding_has_labels_walk")
for case in ("CYP_PLAN_EXPAND", "CYP_PLAN_VAR_EXPAND"):
    m = re.search(r"case\s+" + case + r"\s*:\s*\{(.*?)\bbreak\s*;\s*\}", hl, re.S) if hl else None
    if m is None or has(m.group(1), r"return\s+true"):
        bad.append(f"{PLN}: plan_binding_has_labels proves labels from a "
                   f"{case.split('_', 2)[2].lower()}'s end, which keeps the first "
                   f"group of an OR label expression only; the node scan proves them")
if hl and not has(hl, r"default\s*:\s*return\s+false\s*;"):
    bad.append(f"{PLN}: plan_binding_has_labels must prove nothing it does not know")
rvb = need(PLN, pf, "rel_var_bound_before")
if rvb and not has(rvb, r"kind\s*==\s*CYP_VAR_SCALAR"):
    bad.append(f"{PLN}: rel_var_bound_before counts a value an earlier clause "
               f"computed as bound")

# 3. the hop's own executor and the bound list
trv = load(TRV)
tf = functions(trv)
inner = need(TRV, tf, "exec_expand_inner")
if inner:
    for what, slot in (("source", r"src_slot"), ("end", r"exp->dst_slot"),
                       ("relationship", r"exp->edge_slot")):
        if not has(inner, r"cypher_row_binding\s*\([^;]*" + slot):
            bad.append(f"{TRV}: exec_expand_inner tests the hop's {what} "
                       f"through cypher_row_binding")
    if has(inner, r"nulls\[\s*exp->(dst|edge)_slot\s*\](?!\s*=(?!=))"):
        bad.append(f"{TRV}: exec_expand_inner reads a bound end or "
                   f"relationship's null flag itself; cypher_row_binding "
                   f"decides")
    if has(re.sub(r"bool\s+dst_bound\s*=\s*false", "", inner),
           r"dst_bound\s*=\s*false"):
        bad.append(f"{TRV}: exec_expand_inner turns its bound end off for the "
                   f"batch; a row whose end is null is dropped alone")
    if not has(inner, r"gai_dst_tid\s*<\s*0\s*&&[^;{]*!\s*dst_bound\s*&&\s*exp->skip_dst_props"):
        bad.append(f"{TRV}: the graph-reader route declines a bound end (it "
                   f"never checks one)")
    for gate in ("can_use_gai", "can_use_gai_overlay"):
        g = re.search(r"bool\s+" + gate + r"\s*=\s*\((.*?)\);", inner, re.S)
        if g is None or not has(g.group(1), r"!\s*exp->edge_already_bound"):
            bad.append(f"{TRV}: {gate} declines a bound relationship")
vin = need(TRV, tf, "exec_var_expand_input")
if vin and not has(vin, r"if\s*\(\s*vexp->edge_already_bound\s*&&\s*vexp->edge_slot\s*>=\s*0\s*\)\s*return\s+exec_var_expand_bound_list"):
    bad.append(f"{TRV}: exec_var_expand_input routes every walk over a bound "
               f"list (the planner flag, nothing else) to exec_var_expand_bound_list")
sel = need(TRV, tf, "exec_var_expand_select")
if sel and not has(sel, r"if\s*\(\s*vexp->edge_already_bound\s*\)\s*return\s+exec_var_expand_bound_list\s*\(\s*vexp\s*,\s*ctx\s*,\s*child_rs\s*,"):
    bad.append(f"{TRV}: the selection driver hands a selector over a bound "
               f"list to the list (exec_var_expand_bound_list), the one walk there is")
bl = need(TRV, tf, "exec_var_expand_bound_list")
if bl:
    for slot in ("edge_slot", "src_slot", "dst_slot"):
        if not has(bl, r"cypher_row_binding\s*\(\s*in\s*,\s*vexp->" + slot):
            bad.append(f"{TRV}: exec_var_expand_bound_list tests the "
                       f"{slot.split('_')[0]} through cypher_row_binding")
    for what, pat in (("the end pattern", r"varexpand_end_admits\s*\("),
                      ("the relationship predicates", r"bound_list_edges_admit\s*\("),
                      ("a named path", r"bound_list_path\s*\(")):
        if not has(bl, pat):
            bad.append(f"{TRV}: exec_var_expand_bound_list applies {what}")
col = need(TRV, tf, "try_multihop_collapse")
if col and not has(col, r"chain\[i\]->edge_already_bound\s*\)\s*return\s+NULL"):
    bad.append(f"{TRV}: try_multihop_collapse declines a bound relationship")

# 4. the sort-limit pushdown and the pair-sum tier
exe = load(EXE)
ef = functions(exe)
sl = need(EXE, ef, "try_sort_limit_pushdown")
if sl and not has(sl, r"if\s*\(\s*exp->dst_already_bound\s*\|\|\s*exp->edge_already_bound\s*\)\s*return\s+NULL"):
    bad.append(f"{EXE}: try_sort_limit_pushdown declines a bound end or relationship")
agg = load(AGG)
af = functions(agg)
w = need(AGG, af, "w207_plain_hop")
if w and not has(w, r"e->dst_already_bound"):
    bad.append(f"{AGG}: w207_plain_hop declines a bound end")
ap = need(AGG, af, "try_aggregate_pushdown")
if ap and not has(ap, r"in_list\.len\s*==\s*0\s*\)\s*\{[^}]*agg->group_count\s*==\s*0\s*\)\s*return\s+count_result_row"):
    bad.append(f"{AGG}: try_aggregate_pushdown answers an ungrouped count with "
               f"one row when no source was reached")

# 5. the expressions the planner never sees
ex = load(EXPR)
xf = functions(ex)
if "pattern_binds_null" not in xf or "pattern_path_binds_null" not in xf:
    bad.append(f"{EXPR}: pattern_binds_null / pattern_path_binds_null are missing")
else:
    pb = xf["pattern_path_binds_null"]
    if not has(pb, r"cypher_row_binding\s*\([^;]*CYPHER_BINDING_NULL"):
        bad.append(f"{EXPR}: pattern_path_binds_null decides through cypher_row_binding")
se = need(EXPR, xf, "subq_evaluate")
if se:
    i_null = se.find("pattern_binds_null")
    i_tier = se.find("plexaridb_subq_degree_probe")
    if i_null < 0 or (i_tier >= 0 and i_null > i_tier):
        bad.append(f"{EXPR}: subq_evaluate answers no match for a null outer "
                   f"binding before its first tier")
    if not has(se, r"if\s*\(\s*binds_null\s*\)\s*return\s+is_count\s*\?\s*cypher_make_jsonb_int\s*\(\s*0\s*\)"):
        bad.append(f"{EXPR}: subq_evaluate answers 0 / false when a null outer "
                   f"binding is found")
    if not has(se, r"!\s*m->optional\s*\)\s*binds_null\s*=\s*pattern_binds_null"):
        bad.append(f"{EXPR}: subq_evaluate tests every non-optional MATCH of the body")
if not has(ex, r"case\s+CYP_AST_PATTERN_COMP\s*:.*?if\s*\(\s*pattern_binds_null\s*\(\s*pc->pattern[^;]*\)\s*\)\s*return\s+make_jsonb_list\s*\(\s*NULL\s*,\s*0\s*\)"):
    bad.append(f"{EXPR}: a pattern comprehension answers [] for a null outer binding")
ana = load(ANA)
if not has(ana, r"record_subquery_scope\s*\(\s*a\s*,\s*expr\s*,\s*(NULL|pc->inner_query)\s*,\s*&pc->scope_names"):
    bad.append(f"{ANA}: the analyzer records a pattern comprehension's scope")
# one mechanism: every expression's names leave scope when it is done
m = re.search(r"^analyze_expr\s*\(CypherAnalyzer \*a, CypherAstNode \*expr\)\s*\{(.*?)^\}", ana, re.S | re.M)
if m is None or not has(m.group(1), r"locals_mark\s*=\s*a->expr_locals\.count") or \
        not has(m.group(1), r"a->expr_locals\.count\s*=\s*locals_mark\s*;"):
    bad.append(f"{ANA}: analyze_expr does not put an expression's own names out of scope when "
               f"it is done (expr_locals back to its mark), so a comprehension's or an EXISTS / "
               f"COUNT body's names would read as bound later")
if len(re.findall(r"analyze_expr_node\s*\(\s*a\s*,", ana)) != 1:
    bad.append(f"{ANA}: analyze_expr_node is called other than through analyze_expr, which "
               f"closes the expression's scope")
for case in ("CYP_AST_COUNT_SUBQUERY", "CYP_AST_PATTERN_COMP"):
    mm = re.search(r"case\s+" + case + r"\s*:\s*\{(.*?)\bbreak\s*;\s*\}", ana, re.S)
    if mm is not None and has(mm.group(1), r"expr_locals\.count\s*="):
        bad.append(f"{ANA}: {case} closes its scope itself; analyze_expr does, for every "
                   f"expression (one mechanism)")

# 8. writes: a null binding never becomes a new entity
MUT = "src/query/cypher/cypher_exec_mutate.c"
if m is not None and not has(hb, r"cypher_jsonb_is_null_value\s*\(\s*row->values\[slot\]\s*\)[^;]*\)\s*return\s+CYPHER_BINDING_NULL"):
    bad.append(f"{HDR}: cypher_row_binding() does not read a JSON null as null (an UNWIND or "
               f"FOREACH element, an aggregate's null key)")
if not has(ana, r"np->bound_before\s*=\s*\(\s*a->in_create_pattern\s*&&\s*np->variable\s*!=\s*NULL\s*&&\s*"
                r"cypher_var_table_lookup\s*\(\s*&a->vars\s*,\s*np->variable\s*\)\s*>=\s*0\s*&&\s*"
                r"!\s*name_list_has\s*\(\s*&a->scope_hidden\s*,\s*np->variable\s*\)\s*\)"):
    bad.append(f"{ANA}: analyze_node_pattern does not record the VariableAlreadyBound scope test "
               f"on the node pattern (bound_before)")
pc = need(PLN, pf, "plan_create")
if pc and not has(pc, r"cn->var_bound_before\s*=\s*np->bound_before"):
    bad.append(f"{PLN}: plan_create does not take the analyzer's bound_before (the planner's own "
               f"test misses a list subscript, CASE or LET alias)")
mps = need(PLN, pf, "merge_pattern_supported")
if mps and (not has(mps, r"start_np->bound_before") or not has(mps, r"end_np->bound_before")
            or has(mps, r"planner_var_is_bound")):
    bad.append(f"{PLN}: merge_pattern_supported does not decide its bound ends by the "
               f"analyzer's bound_before")
for path in (PLN, EXE, TRV, AGG, MUT):
    for name, fb in functions(load(path)).items():
        for mk in re.finditer(r"(\w+)\s*=\s*MAKE_PLAN\s*\(\s*CypherPlanCreateNode\b", fb):
            if not has(fb, re.escape(mk.group(1)) + r"->var_bound_before\s*="):
                bad.append(f"{path}: {name} makes a CreateNode plan without setting "
                           f"var_bound_before")
mf = functions(load(MUT))
acn = need(MUT, mf, "apply_create_node_to_rs")
ace = need(MUT, mf, "apply_create_edge_to_rs")
cei = need(MUT, mf, "create_endpoint_id")
wni = need(MUT, mf, "write_node_id")
mbn = need(MUT, mf, "merge_bound_node")
def reads_null_flag(fb):
    return any(not re.match(r"\s*=[^=]", fb[rd.end():])
               for rd in re.finditer(r"nulls\s*\[[^\]]*\]", fb))
for nm, fb in (("apply_create_node_to_rs", acn), ("apply_create_edge_to_rs", ace)):
    if fb and reads_null_flag(fb):
        bad.append(f"{MUT}: {nm} reads a null flag itself; it decides through cypher_row_binding")
if acn and not has(acn, r"cypher_row_binding\s*\(\s*input_row\s*,\s*var_slot\s*,\s*cn->var_bound_before\s*\)\s*!=\s*CYPHER_BINDING_FREE"):
    bad.append(f"{MUT}: apply_create_node_to_rs does not create only a free variable "
               f"(cypher_row_binding with var_bound_before)")
if cei and not (has(cei, r"cypher_row_binding\s*\(\s*row\s*,\s*slot\s*,\s*true\s*\)\s*!=\s*CYPHER_BINDING_VALUE\s*\)\s*ereport\s*\(\s*ERROR[^;]*ERRCODE_NULL_VALUE_NOT_ALLOWED")
                and has(cei, r"!\s*write_node_id\s*\([^)]*\)\s*\)\s*ereport\s*\(\s*ERROR[^;]*ERRCODE_DATATYPE_MISMATCH")
                and has(cei, r"if\s*\(\s*slot\s*<\s*0\s*\)\s*ereport\s*\(\s*ERROR")):
    bad.append(f"{MUT}: create_endpoint_id does not raise 22004 for a null end, 42804 for one "
               f"that is no node, and an error for an end it cannot name")
if wni and not (has(wni, r"PDB_KEY_SYS_ID") and has(wni, r"PDB_KEY_SYS_TYPE[^;]*\)\s*!=\s*NULL\s*\)\s*return\s+false")):
    bad.append(f"{MUT}: write_node_id no longer takes a node as an id with no type")
if mbn and not (has(mbn, r"cypher_row_binding\s*\(") and has(mbn, r"write_node_id\s*\(")):
    bad.append(f"{MUT}: merge_bound_node does not decide through the helper and write_node_id")
def ends_then_insert(fn, b, row, insert):
    i_src = b.find(f"create_endpoint_id(ce, ctx, {row}, ce->src_var")
    i_dst = b.find(f"create_endpoint_id(ce, ctx, {row}, ce->dst_var")
    m_ins = re.search(insert, b)
    if min(i_src, i_dst) < 0:
        bad.append(f"{MUT}: {fn} does not resolve both ends through create_endpoint_id")
    elif m_ins is None or re.search(r"\bcontinue\s*;", b[min(i_src, i_dst):m_ins.start()]):
        bad.append(f"{MUT}: {fn} drops a row (continue) between resolving its ends and "
                   f"the insert")


if ace:
    ends_then_insert("apply_create_edge_to_rs", ace, "input_row", r"\bcypher_edge_insert\s*\(")
aceb = need(MUT, mf, "apply_create_edge_batch")
if aceb:
    ends_then_insert("apply_create_edge_batch", aceb, "row", r"\bcreate_edge_batch_insert\s*\(")
for nm, call in (("exec_create_node", "apply_create_node_to_rs"),
                 ("exec_create_edge", "apply_create_edge_to_rs")):
    fb = need(MUT, mf, nm)
    if fb and not has(fb, r"return\s+" + call + r"\s*\("):
        bad.append(f"{MUT}: {nm} does not run {call}")
exe_text = load(EXE)
unroll = re.search(r"if\s*\(\s*chain_len\s*>=\s*\d+\s*\)\s*\{(.*?)cypher_exec_scope_seal", exe_text, re.S)
if unroll is None or not (has(unroll.group(1), r"apply_create_node_to_rs\s*\(") and
                          has(unroll.group(1), r"apply_create_edge_to_rs\s*\(")):
    bad.append(f"{EXE}: the unrolled CREATE chain does not run the apply_create_*_to_rs functions")
# the null flag, read in a write only where a null target is a no-op
NULL_NOOP = {
    # none: every write decides a null target through cypher_row_binding
    # (write_target, write_node_id); name a function here, with the reason,
    # only if it must read the flag itself
    "merge_native_row_matches": "the null flags of a node row's label array elements, not a binding's: MERGE's match on a stored row",
    "merge_native_row_value": "the null flags of a node row's label array elements, not a binding's: the labels of the node value it builds",
}
for name, fb in mf.items():
    if reads_null_flag(fb) and name not in NULL_NOOP:
        bad.append(f"{MUT}: {name} reads a null flag itself; decide through "
                   f"cypher_row_binding, or name it a null no-op here with the reason")
for name in NULL_NOOP:
    if name not in mf:
        bad.append(f"{MUT}: {name} is named a null no-op but no longer exists (stale)")

if bad:
    print("check-bound-binding: FAIL")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-bound-binding: OK (one helper decides a binding; the planner gates "
      "a null one; the hop, the bound list, the declining tiers and the "
      "unplanned expressions hold a bound one; a write over a null binding "
      "raises and creates nothing)")
PY
