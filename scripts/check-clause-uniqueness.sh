#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-clause-uniqueness.sh — one MATCH clause binds each relationship
# once, whichever of its paths binds it.
#
# THE CLASS
#
# Relationship uniqueness holds across a whole MATCH clause: across its
# comma-separated paths and across a variable-length walk and the hops
# beside it.  A check that asks only the hops chained directly below a hop
# misses relationships: it stops at the CartesianProduct a comma pattern
# joins its paths with, and at a variable-length walk, whose relationships
# an anonymous walk keeps in no slot unless the planner names it.  Then
# MATCH (a)-[r]->(b), (c)-[s]->(d) WHERE r = s answers every relationship,
# and a hop after a walk can bind one of the walk's.  A trail (the list of
# relationships a row has bound) cut at a fixed count lets a repeat past
# the count go unchecked.  So each reader of "the relationships the clause
# bound already" asks one function, clause_hops_below, which walks
# Filters, both sides of a CartesianProduct, and the clause's Expands and
# walks.
#
# WHAT IT FLAGS
#
#  1. a loop in src/query/cypher/*.c that steps down a plan's child links
#     and compares pattern_seq -- a hand-rolled clause walk -- anywhere but
#     clause_hops_below; or one that attaches walk siblings (the other
#     relationships of the walk's clause) as it steps: such a loop runs on
#     into an earlier clause's walks and replaces their lists, so a walk
#     can re-traverse a relationship its own clause bound once a second
#     MATCH follows;
#  2. clause_hops_below not walking Filters, both CartesianProduct sides,
#     and the clause's Expands and walks, or not counting past its cap;
#  3. a reader not asking it: the hop's trail (exec_expand_inner), the
#     fast paths' check before they decline (hops_below_may_share_edge),
#     the degree-count fast path's slot reuse (count_reuse_slots), the
#     planner's walk siblings (attach_clause_siblings);
#  4. a fixed-size trail or exclusion set, or one cut at a count;
#  5. expand_trail_dup not reading a walk's list element by element; or
#     the depth-first search's re-push memo, which the input rows share,
#     pruning a walk that excludes sibling relationships (each row
#     excludes its own);
#  5b. a fast path that skips the trail serving a hop the clause could
#     share: the semi-join probe and the DISTINCT pushdown must decline
#     when hops_below_may_share_edge says so; a walk whose list a hop
#     above reads must emit every trail, not one per end (list_read_above,
#     set where the siblings are attached); a walk over a bound list must
#     refuse a list holding a relationship of its clause
#     (bound_list_meets_siblings);
#  6. plan_match not naming a shared anonymous walk before planning its
#     pattern, or not attaching every relationship of the clause to its
#     walks after; a path's own wiring (plan_pattern_path) taking walks
#     other than its clause's, or a walk's list set anywhere but the merge
#     (walk_merge_siblings), which keeps what the list holds; a shortest
#     path is not part of the clause's uniqueness
#     (Neo4j: MATCH p = shortestPath(...), (c)-[s]->(d) may bind one
#     relationship twice), so the naming leaves selectors alone;
#  7. the analyzer typing a walk's variable other than a LIST;
#  8. the fast-path generator's clause_share draw (test/fastpath/gen.py),
#     its known answer, or the runner's check of every session against a
#     known answer going away;
#  9. the clause-uniqueness section of test/sql/plexaridb_gql_cypher.sql,
#     or the oracle that fills its expected answers, going away.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def close(t, i, o, c):
    depth = 0
    while i < len(t):
        if t[i] == o:
            depth += 1
        elif t[i] == c:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return len(t)

def functions(t):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\(([^)]*)\)\s*\{", t, re.M):
        out[m.group(1)] = t[m.end():close(t, m.end() - 1, "{", "}")]
    return out

bad = []
CY = "src/query/cypher"
src = {p: strip(open(p, encoding="utf-8", errors="replace").read())
       for p in sorted(glob.glob(f"{CY}/*.c"))}
fns = {}
for p, t in src.items():
    for name, body in functions(t).items():
        fns[name] = (p, body)

def body(name):
    return fns.get(name, ("", ""))[1]

def need(name, pat, what, flags=re.S):
    if not re.search(pat, body(name), flags):
        bad.append(f"{fns.get(name, (CY,))[0]}: {name}: {what}")

# 1. no hand-rolled clause walk
STEP = re.compile(r"\w+\s*=\s*(\([^)]*\)\s*)?\(?\w+\)?\s*->\s*(base\.)?child\b")
for name, (p, b) in fns.items():
    if name == "clause_hops_below":
        continue
    for m in re.finditer(r"\b(for|while)\s*\(", b):
        h_end = close(b, m.end() - 1, "(", ")")
        header = b[m.end():h_end]
        j = h_end + 1
        while j < len(b) and b[j].isspace():
            j += 1
        loop = b[j:close(b, j, "{", "}") + 1] if j < len(b) and b[j] == "{" \
            else b[j:b.find(";", j) + 1]
        if (STEP.search(header) or STEP.search(loop)) and re.search(r"pattern_seq\s*==", header + loop):
            bad.append(f"{p}: {name} walks a plan's child links comparing pattern_seq: "
                       f"ask clause_hops_below (a comma pattern's paths and a walk are "
                       f"the clause's too)")
            break
        if (STEP.search(header) or STEP.search(loop)) and re.search(r"sibling_rel_slot", loop):
            bad.append(f"{p}: {name} walks a plan's child links attaching walk siblings: "
                       f"take the walks from clause_hops_below (the chain runs on into "
                       f"an earlier clause's walks)")
            break

# 2. the one walk
if "clause_hops_below" not in fns:
    bad.append(f"{CY}: clause_hops_below is gone")
else:
    need("clause_hops_below", r"CYP_PLAN_FILTER", "it no longer walks through Filters")
    need("clause_hops_below", r"CYP_PLAN_CARTESIAN.*?clause_hops_below\s*\(\s*below->right_child",
         "it no longer searches a CartesianProduct's right side (a comma pattern's other path)")
    need("clause_hops_below", r"CYP_PLAN_CARTESIAN.*?below\s*=\s*below->child",
         "it no longer continues down a CartesianProduct's left side")
    need("clause_hops_below", r"CYP_PLAN_EXPAND\s*&&[^;]*pattern_seq\s*==\s*pattern_seq",
         "it no longer takes the clause's Expands")
    need("clause_hops_below", r"CYP_PLAN_VAR_EXPAND\s*&&[^;]*pattern_seq\s*==\s*pattern_seq",
         "it no longer takes the clause's walks")
    need("clause_hops_below", r"n\+\+", "it no longer counts past its cap (a caller must see an overflow)")

# 3. every reader asks it
need("exec_expand_inner", r"clause_hops_below\s*\(\s*exp->base\.child\s*,\s*exp->pattern_seq",
     "the hop's trail does not come from clause_hops_below")
need("exec_expand_inner", r"CYP_PLAN_EXPAND\s*\)\s*\?\s*\(\(CypherPlanExpand \*\)[^;]*edge_slot"
     r"\s*:\s*\(\(CypherPlanVarExpand \*\)[^;]*edge_slot",
     "the hop's trail does not hold a walk's relationship slot")
need("hops_below_may_share_edge", r"clause_hops_below\s*\(\s*below\s*,\s*pattern_seq",
     "the fast paths' decline does not come from clause_hops_below")
need("hops_below_may_share_edge", r"if\s*\(\s*n\s*>\s*\d+\s*\)\s*return\s+true",
     "the fast paths' decline does not decline on more hops than it reads")
need("count_reuse_slots", r"clause_hops_below\s*\(\s*exp->base\.child\s*,\s*exp->pattern_seq",
     "the degree tier's reuse does not come from clause_hops_below")
need("attach_clause_siblings", r"clause_hops_below\s*\(\s*plan\s*,\s*pattern_seq\s*,\s*NULL\s*,\s*0\s*\)",
     "the walks' siblings are not sized from clause_hops_below's count")
need("attach_clause_siblings", r"walk_merge_siblings\s*\(",
     "the walks do not receive the clause's relationships")

# 4. no fixed-size or cut trail
tr = src.get(f"{CY}/cypher_exec_traverse.c", "")
for pat, what in [
        (r"\bint\s+trail_slots\s*\[", "a fixed-size trail_slots array"),
        (r"\bint64\s+trail_excl_ids\s*\[", "a fixed-size trail_excl_ids array"),
        (r"trail_excl_count\s*<\s*\d+", "an exclusion set cut at a count"),
        (r"trail_slot_count\s*<\s*\d+", "a trail cut at a count")]:
    if re.search(pat, tr):
        bad.append(f"{CY}/cypher_exec_traverse.c: {what} (an id left out is bound twice)")
# the walk's cross-row memo: a row excluding its siblings reaches less, so
# a memo another row set must not cut a walk that has siblings
if not re.search(r"global_emitted_dst\s*!=\s*NULL\s*&&\s*new_depth\s*<\s*max_hops\s*&&\s*"
                 r"min_hops\s*<=\s*1\s*&&\s*vexp->sibling_rel_slot_count\s*==\s*0", tr):
    bad.append(f"{CY}/cypher_exec_traverse.c: the DFS's shared re-push memo prunes a walk that "
               f"excludes sibling relationships (a row's walk reaches less than another's)")
if not re.search(r"#define\s+TRAIL_EXCL_ADD.*?repalloc\s*\(\s*trail_excl_buf", tr, re.S):
    bad.append(f"{CY}/cypher_exec_traverse.c: the walk's exclusion set no longer grows (TRAIL_EXCL_ADD)")
for name in ("attach_clause_siblings", "name_shared_walks"):
    if re.search(r"\b(CypherPlanNode|CypherAstRelPattern)\s*\*\s*\w+\s*\[\s*\d+\s*\]|\bint\s+slots\s*\[\s*\d+",
                 body(name)):
        bad.append(f"{fns.get(name, (CY,))[0]}: {name} holds the clause in a fixed-size array")

# 5. a walk's list in the trail
need("expand_trail_dup", r"JB_ROOT_IS_ARRAY\s*\(\s*pj\s*\).*?JsonbIteratorNext.*?prev_eid\s*==\s*edge_id",
     "a walk's list is not checked element by element")

# 5b. the tiers that skip the trail stand down when the clause could share
need("semi_expand_at", r"if\s*\(\s*ok\s*&&\s*hops_below_may_share_edge\s*\(\s*exp->base\.child\s*,\s*exp->pattern_seq"
     r".*?ok\s*=\s*false\s*;\s*if\s*\(\s*ok\s*\)\s*exp->exists_only\s*=\s*true",
     "the semi-join probe (it asks for any relationship, with no trail) no longer declines "
     "when a hop of the clause below could have bound it")
# the function that sets the DISTINCT pushdown's hint, whatever its name
need(next((n for n, (_, b) in fns.items() if re.search(r"target->dedup_hint\s*=\s*true", b)),
          "the DISTINCT pushdown"),
     r"all_dst_only\s*&&\s*!\s*hops_below_may_share_edge\s*\(\s*target->base\.child\s*,\s*"
     r"target->pattern_seq[^;]*\)\s*\)\s*target->dedup_hint\s*=\s*true",
     "the DISTINCT pushdown (one relationship per destination before the trail) no longer "
     "declines when a hop of the clause below could have bound the one it keeps")
need("column_pruning_at", r"if\s*\(\s*vexp->list_read_above\s*\)\s*dst_safe_for_dedup\s*=\s*false"
     r".*?if\s*\(\s*dst_safe_for_dedup\s*\)\s*vexp->dedup_dst_global\s*=\s*true",
     "a walk whose list a hop of its clause above reads may emit each end once (one trail "
     "answers for the others)")
need("attach_clause_siblings", r"clause_hops_below\s*\(\s*hops\[h\]->child.*?w->list_read_above\s*=\s*true",
     "the walks a hop of the clause above reads are no longer marked list_read_above")
need("exec_var_expand_bound_list", r"bound_list_meets_siblings\s*\(\s*vexp\s*,\s*in\s*,\s*ids\s*,\s*n\s*\)\s*\)\s*bad\s*=\s*true",
     "a walk over a bound list no longer refuses a list holding a relationship of its clause")
need("bound_list_meets_siblings", r"sibling_rel_slots\[s\].*?JB_ROOT_IS_ARRAY.*?ids\[k\]\s*==\s*eid",
     "it no longer reads every sibling slot, a walk's list included")

# 6. the planner
pm = body("plan_match")
i_name = pm.find("name_shared_walks(")
i_plan = pm.find("plan_pattern(")
i_att = pm.find("attach_clause_siblings(")
if not (0 <= i_name < i_plan < i_att):
    bad.append(f"{CY}/cypher_planner.c: plan_match does not name the shared walks before "
               f"planning its pattern and attach the clause's relationships after")
need("name_shared_walks", r"var_length\s*\|\|\s*rels\[i\]->variable\s*!=\s*NULL\s*\)\s*continue",
     "it no longer names exactly the anonymous walks")
need("name_shared_walks", r"rel_types_overlap\s*\(", "it no longer names a walk that shares a type")
need("name_shared_walks", r"shortest_mode\s*!=\s*CYP_SHORTEST_NONE.*?shortest_wrapper\s*!=\s*CYP_SHORTEST_NONE",
     "it no longer leaves shortest-path selectors alone")
need("name_shared_walks", r"planner_generated_name\s*\(.*?planner_var_add\s*\(",
     "it no longer names the walk with a generated, table-registered name")
need("plan_pattern_path", r"clause_hops_below\s*\(\s*current\s*,\s*p->match_seq\s*,"
     r".*?walk_merge_siblings\s*\(",
     "a path's relationships are not merged into its clause's walks (clause_hops_below "
     "and walk_merge_siblings): a later clause reaches an earlier one's walks")
need("walk_merge_siblings", r"for\s*\(\s*k\s*=\s*0\s*;\s*k\s*<\s*v->sibling_rel_slot_count\s*;"
     r"\s*k\+\+\s*\)\s*sl\[cnt\+\+\]\s*=\s*v->sibling_rel_slots\[k\]",
     "the merge does not keep the relationships the walk holds")
for name, (p, b) in fns.items():
    if name != "walk_merge_siblings" and re.search(r"sibling_rel_slots\s*=\s*(?!NULL\b)\w", b):
        bad.append(f"{p}: {name} sets a walk's sibling list: merge through "
                   f"walk_merge_siblings, which keeps what another path or clause attached")

# 7. the analyzer
an = src.get(f"{CY}/cypher_analyze.c", "")
if not re.search(r"rp->var_length\s*&&[^;]*\)\s*a->vars\.entries\[rslot\]\.edge_is_list\s*=\s*true", an):
    bad.append(f"{CY}/cypher_analyze.c: a walk's variable is no longer marked a list")
if not re.search(r"case\s+CYP_VAR_EDGE\s*:\s*expr->inferred_type\s*=\s*a->vars\.entries\[slot\]\.edge_is_list"
                 r"\s*\?\s*CYP_TYPE_LIST\s*:\s*CYP_TYPE_EDGE", an):
    bad.append(f"{CY}/cypher_analyze.c: a walk's variable is no longer typed LIST")

# 8. the generator and the runner
g = open("test/fastpath/gen.py", encoding="utf-8").read()
r = open("test/fastpath/fastpath_diff.py", encoding="utf-8").read()
m = re.search(r"def clause_share\(self\).*?(?=\n    def )", g, re.S)
if not m:
    bad.append("test/fastpath/gen.py: the clause_share draw is gone")
else:
    cs = m.group(0)
    for pat, what in [(r'"comma"', "comma patterns"), (r'"walk_hop"', "a walk then a hop"),
                      (r'"walks"', "a walk on each side"), (r'"walk_beside"', "a walk beside a pattern"),
                      (r"s IN r", "s IN r"), (r"r = s", "r = s"),
                      (r"q\.expect\s*=", "its known answer")]:
        if not re.search(pat, cs):
            bad.append(f"test/fastpath/gen.py: clause_share no longer draws {what}")
if not re.search(r"qg\.clause_share\(\)\s*for\s*_\s*in\s*range\(a\.share_reads\)", r):
    bad.append("test/fastpath/fastpath_diff.py: the runner no longer draws clause_share")
if not re.search(r'getattr\(q,\s*"expect",\s*None\).*?for name, o in \[\("defaults", d\), \("fallback", f\), \("parameters", p\)\]',
                 r, re.S):
    bad.append("test/fastpath/fastpath_diff.py: the runner no longer checks every session "
               "against a known answer (a wrong answer both paths share passes)")

# 9. the regress section
t = open("test/sql/plexaridb_gql_cypher.sql", encoding="utf-8").read()
if "One MATCH clause never binds one relationship twice" not in t or \
   not re.search(r"UPDATE v389_form SET expected = v389_oracle\(oracle\)", t):
    bad.append("test/sql/plexaridb_gql_cypher.sql: the clause-uniqueness section or its oracle is gone")

if bad:
    print("check-clause-uniqueness: a MATCH clause could bind one relationship twice:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-clause-uniqueness: OK -- every reader of a clause's relationships asks "
      "clause_hops_below (comma paths, walks), uncapped; walks named, listed and typed")
PY
