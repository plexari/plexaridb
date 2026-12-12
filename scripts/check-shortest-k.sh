#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-shortest-k.sh — a path selector over one variable-length
# relationship is answered by its driver: by a node-visited search only
# where that search is exact, by length otherwise.
#
# THE CLASS
#
# A selector (ANY SHORTEST, ALL SHORTEST, SHORTEST k, SHORTEST 1 GROUPS,
# shortestPath(), allShortestPaths()) keeps per input row and end node
# the k shortest paths, or every path of the least length.  The
# variable-length engines are node-visited searches (one parent per node)
# or searches toward a target that stop at its first path.  Asked to
# select, such a search answers one path per pair: SHORTEST k would give k
# rows in total instead of k per end, ALL SHORTEST would drop tied paths
# wherever no predecessor DAG (directed acyclic graph of shortest
# arrivals) serves it, a lower bound above 1 would go wrong (each node's
# shortest arrival is not the shortest path of at least k hops), and a
# predicate that applies before the selection would run after it.  The
# driver (exec_var_expand_select) hands a search the selection only where
# it is exact; otherwise it runs the engines one exact length at a time
# with no selector and no target, and keeps the paths per end itself
# (select_by_length_row; shortest_all_row for an ALL row no DAG serves).
#
# WHAT IT FLAGS
#
#   1. exec_var_expand not handing every selector to the driver first.
#   2. Code under src/ outside the driver and its helpers (and the parser,
#      the planner and the plan fingerprint) reading shortest_k, or
#      reading shortest_mode other than as `!= 0` or as `==` against NONE,
#      ANY or ALL (0, 1, 2): a range test (>= 2), a `!=` that a K mode
#      passes, a switch, an argument -- an engine below the driver that
#      could answer SHORTEST k itself.
#   3. A level that keeps the selector, a target, a cycle, a bound end, a
#      LIMIT, destination dedup or a decided edge quantifier
#      (shortest_k_level), or writes its end anywhere but the hidden slot
#      or an end variable the row leaves unbound.
#   4. An ALL SHORTEST row reaching the one-parent search: the expansion's
#      fall-through from the predecessor DAGs must hand an ALL row to
#      shortest_all_row first.
#   5. The driver handing a selection to a node-visited search with a
#      predicate left for the selection (select_filter) or a lower bound
#      above 1; a GQL selector's search without the source's own partition
#      (select_source_cycle: a path back to the start, which a node-visited
#      search never sees) for a row whose ends are not known, or with a
#      row whose known end can be its source; or refusing a lower bound
#      for a GQL selector (the refusal is shortestPath()'s alone).
#   6. The planner not giving every selecting expansion its hidden end
#      slot, not refusing SHORTEST 0, or pushing a WHERE's all() over the
#      relationships or over nodes(p) into a GQL selector's walk when it
#      is not a relationship's inline WHERE (from_pattern): the MATCH's own
#      WHERE filters the selected paths.  Under PathSelect the same: the
#      WHERE is split by the pattern's inline WHEREs (pattern_where), the
#      rest filters the selected paths above it, and no predicate's search
#      passes down through it (plan_bounds_rows).
#   7. shortestPath() and allShortestPaths() (the legacy selectors)
#      searching from a node to itself, which Neo4j refuses (and a
#      node-visited search answers with a zero-length path, or with
#      nothing): the driver running its input before refusing one variable
#      at both ends (same_src_dst); handing a legacy selection to any
#      search before every input row's start is
#      checked against its ends under a lower bound of 1
#      (shortest_legacy_meets_start), or letting the expansion run the
#      input itself (exec_var_expand_input with no rows); the check not
#      reading the bound end, the end's pattern (varexpand_end_admits) and
#      the WHERE that filters the row (select_row_filter); or the planner
#      not giving a legacy walk that WHERE, the conjuncts that read neither
#      its relationships nor its path (walk_row_where).
#   8. A legacy selector that does not reach the driver: the analyzer not
#      refusing shortestPath() / allShortestPaths() over anything but one
#      relationship, or the planner not planning one fixed relationship
#      under them as a walk of exactly one hop (legacy_single_hop: the
#      VarExpand branch, bounds 1..1) -- a plain Expand keeps every
#      parallel relationship and searches from a node to itself.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
                 src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(text):
    """name -> (start offset, body) for each top-level function."""
    out = {}
    for m in re.finditer(r"^(\w+)\s*\([^;{]*?\)\s*\{", text, re.M):
        depth, i = 0, m.end() - 1
        while i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = (m.start(), text[m.end():i])
    return out

def line_of(text, pos):
    return text.count("\n", 0, pos) + 1

bad = []
TR = "src/query/cypher/cypher_exec_traverse.c"
tr = strip_comments(open(TR, encoding="utf-8").read())
fns = functions(tr)
DRIVER_FN = "exec_var_expand_select"

# 1. the entry hands every selector to the driver before anything else
DISPATCH_ONLY = re.compile(
    r"\s*if\s*\(\s*vexp->shortest_mode\s*!=\s*CYP_SHORTEST_NONE\s*\)\s*"
    r"return\s+" + DRIVER_FN + r"\s*\(\s*vexp\s*,\s*ctx\s*\)\s*;\s*"
    r"return\s+exec_var_expand_input\s*\(\s*vexp\s*,\s*ctx\s*,\s*NULL\s*\)\s*;\s*")
entry = fns.get("exec_var_expand")
if entry is None or not DISPATCH_ONLY.fullmatch(entry[1]):
    bad.append(f"{TR}: exec_var_expand does not hand every selector to "
               f"{DRIVER_FN} first, and nothing else")
if DRIVER_FN not in fns:
    bad.append(f"{TR}: the selection driver {DRIVER_FN} is missing")

# 2. nothing below the driver answers SHORTEST k
DRIVER = {DRIVER_FN, "exec_var_expand", "select_by_length_row",
          "shortest_all_row", "select_filter_passes", "select_by_search",
          "select_source_cycle", "select_probe_ends"}
# what code below the driver may do with shortest_mode: decline every
# shortest search, or serve ANY / ALL by name
MODE_OK = re.compile(
    r"shortest_mode\s*(?:!=\s*(?:0\b|CYP_SHORTEST_NONE\b)"
    r"|==\s*(?:[012]\b|CYP_SHORTEST_(?:NONE|ANY|ALL)\b)"
    r"|=(?!=))")
MODE_OK_REV = re.compile(
    r"(?:\b[012]\b|CYP_SHORTEST_(?:NONE|ANY|ALL)\b)\s*==\s*[\w>.\-]*shortest_mode$")
PLANNING = {"src/query/cypher/cypher_parser.c", "src/query/cypher/cypher_planner.c",
            "src/query/cypher/cypher_query.c"}
for path in sorted(glob.glob("src/**/*.c", recursive=True)):
    if path in PLANNING:
        continue
    text = strip_comments(open(path, encoding="utf-8").read())
    if "shortest_mode" not in text and "shortest_k" not in text:
        continue
    owners = functions(text)
    spans = sorted((start, start + len(body) + 64, name)
                   for name, (start, body) in owners.items())
    def owner(pos):
        for s, e, n in spans:
            if s <= pos < e:
                return n
        return None
    hits = []
    for m in re.finditer(r"\bshortest_k\b", text):
        hits.append((m.start(), "shortest_k"))
    for m in re.finditer(r"\bshortest_mode\b", text):
        if MODE_OK.match(text, m.start()):
            continue
        if MODE_OK_REV.search(text[max(0, m.start() - 40):m.end()]):
            continue
        hits.append((m.start(), text[m.start():m.start() + 30].split("\n")[0].strip()))
    for pos, what in hits:
        n = owner(pos)
        if path == TR and (n in DRIVER or (n or "").startswith("shortest_k_")):
            continue
        bad.append(f"{path}:{line_of(text, pos)}: {n or 'file scope'} reads "
                   f"SHORTEST k ({what}); only the driver may ({DRIVER_FN})")

# 3. a level enumerates every trail of one length, the end fresh
lvl = fns.get("shortest_k_level")
REQUIRED = [
    (r"->shortest_mode\s*=\s*CYP_SHORTEST_NONE", "the selector"),
    (r"->min_hops\s*=\s*len\b", "an exact length"),
    (r"->max_hops\s*=\s*len\b", "an exact length"),
    (r"->limit_hint\s*=\s*-1", "a LIMIT"),
    (r"->dedup_dst_global\s*=\s*false", "destination dedup"),
    (r"->edge_quant\s*=\s*0", "a decided edge quantifier"),
    (r"->target_node_id\s*=\s*-1", "a target"),
    (r"->same_src_dst\s*=\s*false", "a cycle"),
    (r"->dst_already_bound\s*=\s*false", "a bound end"),
]
WRITES = [
    (r"int\s+end\s*=\s*vexp->shortest_end_slot\s*;",
     "take the hidden end slot by default"),
    (r"if\s*\([^;{]*in->nulls\[vexp->dst_slot\][^;{]*\)\s*end\s*=\s*vexp->dst_slot\s*;",
     "give the end variable the end only when the row leaves it unbound"),
    (r"->dst_slot\s*=\s*end\s*;", "write its end to the slot it chose"),
]
if lvl is None:
    bad.append(f"{TR}: shortest_k_level is missing")
else:
    for pat, what in REQUIRED:
        if not re.search(pat, lvl[1]):
            bad.append(f"{TR}:{line_of(tr, lvl[0])}: shortest_k_level keeps "
                       f"{what} ({pat})")
    for pat, what in WRITES:
        if not re.search(pat, lvl[1]):
            bad.append(f"{TR}:{line_of(tr, lvl[0])}: shortest_k_level does not "
                       f"{what} ({pat})")

# 4. an ALL row the predecessor DAGs did not serve is selected by length
m = re.search(r"\bshortest_csr_fallthrough\s*:\s*"
              r"if\s*\(\s*vexp->shortest_mode\s*==\s*CYP_SHORTEST_ALL\s*\)\s*\{"
              r"(?P<body>[^{}]*)\}", tr)
if m is None or not re.search(r"\bshortest_all_row\s*\(", m.group("body")) \
        or not re.search(r"\bcontinue\s*;", m.group("body")):
    bad.append(f"{TR}: the expansion's fall-through from the predecessor DAGs "
               f"does not hand an ALL SHORTEST row to shortest_all_row first "
               f"(the one-parent search beneath keeps one path per end)")

# 5. the driver's node-visited route is exact; the source's own partition
#    is added; the refusal is legacy's
drv = fns.get(DRIVER_FN)
if drv is not None:
    body = drv[1]
    if not re.search(r"\baccel\s*=\s*vexp->select_filter\s*==\s*NULL\s*&&\s*"
                     r"min_len\s*<=\s*1\b", body):
        bad.append(f"{TR}: {DRIVER_FN}'s node-visited route (accel) does not "
                   f"require no select_filter and a lower bound of 0 or 1")
    BRANCH = re.compile(r"if\s*\((?P<cond>(?:[^{;()]|\([^{;()]*(?:\([^{;()]*\))?[^{;()]*\))*)\)"
                        r"\s*(?P<then>\{|return)")
    routes = 0
    for bm in BRANCH.finditer(body):
        tail = body[bm.end():bm.end() + 600]
        if bm.group("then") == "return":
            then = "return" + tail.split(";")[0]
        else:
            then = tail.split("\n    }")[0]
        if "exec_var_expand_input" not in then and "select_by_search" not in then:
            continue
        routes += 1
        if not re.search(r"\baccel\b", bm.group("cond")):
            bad.append(f"{TR}:{line_of(tr, drv[0] + bm.start())}: {DRIVER_FN} "
                       f"hands a selection to a node-visited search outside "
                       f"its node-visited route (accel)")
    if routes < 2 or not re.search(r"if\s*\(\s*accel\s*\)\s*return\s+select_by_search\s*\(", body):
        bad.append(f"{TR}: {DRIVER_FN} does not serve a GQL selector's "
                   f"node-visited route through select_by_search")
    for rm in re.finditer(r"shortest_refuse_min_length\s*\(", body):
        guard = body[max(0, rm.start() - 120):rm.start()]
        if not re.search(r"if\s*\([^;{]*vexp->shortest_legacy[^;{]*\)\s*$", guard):
            bad.append(f"{TR}:{line_of(tr, drv[0] + rm.start())}: {DRIVER_FN} "
                       f"refuses a lower bound without asking whether the "
                       f"selection is shortestPath()'s (shortest_legacy)")
sbs = fns.get("select_by_search")
if sbs is None:
    bad.append(f"{TR}: select_by_search is missing")
else:
    if not re.search(r"if\s*\(\s*end_count\s*<\s*0\s*&&\s*min_len\s*>=\s*1\s*\)\s*"
                     r"cycle_rows\[", sbs[1]) or \
       not re.search(r"\bselect_source_cycle\s*\(", sbs[1]):
        bad.append(f"{TR}: select_by_search does not add the source's own "
                   f"partition (select_source_cycle) for a row whose ends are "
                   f"not known under a lower bound of 1: a node-visited search "
                   f"never sees a path back to the start")
    if not re.search(r"if\s*\(\s*!\s*apart\s*\)\s*\{[^}]*length_rows\[", sbs[1]):
        bad.append(f"{TR}: select_by_search hands a row whose known end can be "
                   f"its source to the node-visited search")
ssc = fns.get("select_source_cycle")
if ssc is None or not re.search(
        r"select_by_length_row\s*\([^;]*&src_id\s*,\s*1\s*,", ssc[1]):
    bad.append(f"{TR}: select_source_cycle does not select the source's "
               f"partition by length with the source as its one end")

# 6. the planner's part
PL = "src/query/cypher/cypher_planner.c"
pl = strip_comments(open(PL, encoding="utf-8").read())
if not re.search(r"if\s*\(\s*p->shortest_mode\s*!=\s*CYP_SHORTEST_NONE\s*\)\s*\{[^}]*?"
                 r"vexp->shortest_end_slot\s*=\s*planner_var_add\(", pl, re.S):
    bad.append(f"{PL}: a selecting expansion is not given its hidden end slot "
               f"(vexp->shortest_end_slot = planner_var_add(...))")
if not re.search(r"m->shortest_mode\s*==\s*CYP_SHORTEST_K\s*&&\s*m->shortest_k\s*<\s*1", pl):
    bad.append(f"{PL}: SHORTEST 0 is not refused")
plf = functions(pl)
push = plf.get("try_push_walk_edge_filter")
if push is None or not re.search(
        r"!\s*\(\s*qe->from_pattern\s*\|\|\s*vexp->shortest_legacy\s*\)", push[1]):
    bad.append(f"{PL}: try_push_walk_edge_filter pushes an all() into a GQL "
               f"selector's walk without asking whether it is a relationship's "
               f"inline WHERE (qe->from_pattern) or the selection shortestPath()'s")
node = plf.get("try_push_path_node_filter")
if node is None or not re.search(
        r"if\s*\(\s*vexp->shortest_mode\s*!=\s*CYP_SHORTEST_NONE\s*&&\s*"
        r"!\s*vexp->shortest_legacy\s*\)\s*return\s+false\s*;", node[1]):
    bad.append(f"{PL}: try_push_path_node_filter prunes a GQL selector's walk "
               f"by its MATCH WHERE (all(x IN nodes(p) ...) filters the "
               f"selected paths)")
# PathSelect: the pattern's inline WHEREs before it, the MATCH's own
# WHERE on the path after it, and nothing pushed down through it
if not re.search(r"return\s+plan->tag\s*==\s*CYP_PLAN_LIMIT\s*\|\|\s*plan->tag\s*==\s*"
                 r"CYP_PLAN_SKIP\s*\|\|\s*plan->tag\s*==\s*CYP_PLAN_PATH_SELECT\s*;",
                 plf.get("plan_bounds_rows", (0, ""))[1]):
    bad.append(f"{PL}: plan_bounds_rows does not stop a predicate's search at "
               f"a PathSelect (a WHERE above it would filter the paths it "
               f"chooses from)")
pm = plf.get("plan_match", (0, ""))[1]
if not re.search(r"m->where\s*=\s*split_selection_where\s*\(\s*m->where\s*,\s*"
                 r"m->pattern_where\s*,\s*select_path\s*,\s*&select_post\s*\)", pm):
    bad.append(f"{PL}: plan_match does not split a PathSelect MATCH's WHERE by "
               f"the pattern's inline WHEREs (split_selection_where)")
if not re.search(r"plan_path_select\s*\([^;]*\)\s*;\s*if\s*\(\s*select_post\s*!=\s*NULL\s*\)"
                 r"[^}]*make_expr_plan\s*\(\s*p\s*,\s*select_post\s*\)", pm, re.S):
    bad.append(f"{PL}: plan_match does not filter a PathSelect's selected "
               f"paths by the MATCH's own WHERE on the path (select_post)")
ssw = plf.get("split_selection_where")
if ssw is None or not re.search(
        r"if\s*\(\s*and_tree_holds\s*\(\s*inline_part\s*,\s*expr\s*\)\s*\|\|\s*"
        r"!\s*reads_path_inside\s*\(\s*expr\s*,\s*pp\s*\)\s*\)\s*return\s+expr\s*;",
        ssw[1]):
    bad.append(f"{PL}: split_selection_where keeps a conjunct on the path "
               f"before the selection without its being the pattern's inline "
               f"WHERE")
pre = plf.get("walk_pre_selection_where")
if pre is None or not re.search(
        r"!\s*vexp->shortest_legacy\s*&&\s*\(\s*qe\s*==\s*NULL\s*\|\|\s*!\s*qe->from_pattern\s*\)",
        pre[1]):
    bad.append(f"{PL}: walk_pre_selection_where hands the walk a conjunct of a "
               f"GQL selector's WHERE that is not a relationship's inline WHERE")

# 7. shortestPath() from a node to itself is refused before any search
if drv is not None:
    body = drv[1]
    same = re.search(r"if\s*\(\s*vexp->shortest_legacy\s*&&\s*vexp->same_src_dst\s*\)\s*"
                     r"shortest_refuse_common_end\s*\(\s*\)\s*;", body)
    child = re.search(r"\bcypher_exec_plan\s*\(", body)
    if same is None or child is None or same.start() > child.start():
        bad.append(f"{TR}: {DRIVER_FN} runs its input before refusing "
                   f"shortestPath() with one variable at both ends "
                   f"(vexp->shortest_legacy && vexp->same_src_dst)")
    rows = re.search(r"if\s*\(\s*vexp->shortest_legacy\s*&&\s*min_len\s*>=\s*1\s*\)\s*\{\s*"
                     r"for\s*\([^){]*\)\s*if\s*\(\s*shortest_legacy_meets_start\s*\([^;]*?\)\s*\)\s*"
                     r"shortest_refuse_common_end\s*\(\s*\)\s*;\s*\}", body)
    searches = [m.start() for m in re.finditer(
        r"\b(?:exec_var_expand_input|select_by_search|select_by_length_row)\s*\(", body)]
    if rows is None or (searches and rows.start() > min(searches)):
        bad.append(f"{TR}: {DRIVER_FN} hands a shortestPath() selection to a "
                   f"search before every input row whose start is one of its "
                   f"ends is refused (shortest_legacy_meets_start, lower bound 1)")
    if re.search(r"\bexec_var_expand_input\s*\(\s*vexp\s*,\s*ctx\s*,\s*NULL\s*\)", body):
        bad.append(f"{TR}: {DRIVER_FN} lets the expansion run its input itself "
                   f"(exec_var_expand_input(..., NULL)): those rows are never "
                   f"checked")
meets = fns.get("shortest_legacy_meets_start")
MEETS = [
    (r"\bend_id\s*!=\s*src_id\b", "the bound end"),
    (r"\bvarexpand_end_admits\s*\(", "the end's pattern"),
    (r"cypher_eval_expr_bool\s*\(\s*vexp->select_row_filter->ast_expr", "the WHERE that filters the row"),
]
if meets is None:
    bad.append(f"{TR}: shortest_legacy_meets_start is missing")
else:
    for pat, what in MEETS:
        if not re.search(pat, meets[1]):
            bad.append(f"{TR}:{line_of(tr, meets[0])}: shortest_legacy_meets_start "
                       f"does not read {what} ({pat})")
mws = plf.get("mark_walk_select_filter")
if mws is None or not re.search(
        r"if\s*\(\s*vexp->shortest_legacy\s*\)\s*\{[^}]*walk_row_where\s*\(\s*residual\s*,\s*vexp\s*\)"
        r"[^}]*vexp->select_row_filter\s*=\s*make_expr_plan\s*\(", mws[1]):
    bad.append(f"{PL}: mark_walk_select_filter does not give a shortestPath() "
               f"walk the WHERE that filters its rows (select_row_filter)")
wrw = plf.get("walk_row_where")
if wrw is None or not re.search(
        r"ast_expr_references_var\s*\(\s*expr\s*,\s*vexp->edge_var\s*\)[^;]*"
        r"ast_expr_references_var\s*\(\s*expr\s*,\s*vexp->path_var\s*\)[^;]*\)\s*return\s+NULL\s*;",
        wrw[1]):
    bad.append(f"{PL}: walk_row_where keeps a conjunct that reads the walk's "
               f"relationships or its path")

# 8. every legacy selector reaches the driver, whatever its length
AN = "src/query/cypher/cypher_analyze.c"
an = strip_comments(open(AN, encoding="utf-8").read())
anp = functions(an).get("analyze_pattern")
if anp is None or not re.search(
        r"if\s*\(\s*path->shortest_wrapper\s*!=\s*CYP_SHORTEST_NONE\s*\)\s*\{[^}]*?"
        r"if\s*\(\s*rels\s*!=\s*1\s*\)\s*\{[^}]*requires a pattern containing a \"\s*\"single relationship",
        anp[1], re.S):
    bad.append(f"{AN}: analyze_pattern does not refuse shortestPath() / "
               f"allShortestPaths() over anything but one relationship")
prt = plf.get("plan_rel_and_target")
if prt is None or not re.search(
        r"if\s*\(\s*rp->var_length\s*\|\|\s*p->legacy_single_hop\s*\)\s*\{[^}]*?"
        r"int\s+max_hops\s*=\s*rp->var_length\s*\?\s*-1\s*:\s*1\s*;", prt[1], re.S):
    bad.append(f"{PL}: plan_rel_and_target does not plan a legacy selector's "
               f"one fixed relationship as a walk of exactly one hop")
ppp = plf.get("plan_pattern_path")
if ppp is None or not re.search(
        r"p->legacy_single_hop\s*=\s*!\s*rp->var_length\s*&&\s*"
        r"path->shortest_wrapper\s*!=\s*CYP_SHORTEST_NONE\s*&&[^;]*;\s*"
        r"current\s*=\s*plan_rel_and_target\s*\([^;]*\)\s*;\s*"
        r"p->legacy_single_hop\s*=\s*false\s*;", ppp[1]):
    bad.append(f"{PL}: plan_pattern_path does not mark a legacy selector's "
               f"one fixed relationship (legacy_single_hop) around its hop")

if bad:
    print("check-shortest-k: a path selection could be answered by an engine "
          "that cannot see every path it keeps:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-shortest-k: OK (the driver answers every selection; ALL rows "
      "no DAG serves select by length; a lower bound is refused for "
      "shortestPath() alone; a GQL selector's WHERE stays out of its walk; "
      "shortestPath() never searches from a node to itself; every legacy "
      "selector reaches the driver)")
PY
