#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-pushed-pattern.sh -- a pattern in an expression is answered with
# every part of it, wherever it is read.
#
# THE CLASS
#
# A reader of a pattern predicate, an EXISTS or COUNT body or a pattern
# comprehension that takes the parts it knows and drops the rest answers
# a different pattern.  The anti-join pushdown (NOT (a)-[:T]->(:L {i: 9}))
# and the triadic closure ((a)-[:T {w: 9}]->(c) over a chain) render the
# types, the direction and the end's labels; one that loses a map, or a
# label written on a bound node, and then takes the predicate out of the
# Filter, tests nothing in its place.  An evaluator that pins an edge to a
# bound node's id without reading the node skips the labels or map
# written on it there (EXISTS { (a:L)-->() } with a bound): the one-hop
# SQL, the comprehension's join and its count read from the store each
# have to test them.
#
# THE RULE
#  1. Every field of the pattern AST a pushdown receives
#     (CypherAstExistsSubquery, CypherAstPattern, CypherAstPatternPath,
#     CypherAstNodePattern, CypherAstRelPattern in cypher_ast.h) is read by
#     the shared shape test (pushable_hop_pattern, hop_name_imported in
#     cypher_planner.c) -- to render it or to decline (leave the pattern
#     to the Filter) -- or is named below
#     with the reason it needs neither.  A field added to a struct fails
#     here until the pushdowns decide what to do with it.
#  2. Every function that adds an anti-join hint or marks a triadic
#     closure takes its pattern through pushable_hop_pattern first.
#  3. The evaluators hold a bound node to what is written on it:
#     append_bound_node_restated tests a node's labels and map against the
#     id; the one-hop SQL calls it at the outer-bound source's pin and the
#     comprehension at its anchor's pin; a source an earlier path of the
#     body bound takes its labels and map on its alias; the comprehension's
#     count from the store declines (leaves the count to SQL) labels on
#     the anchor and on a bound end, and a map or a label expression on
#     any node.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

AST = "src/query/cypher/cypher_ast.h"
PLANNER = "src/query/cypher/cypher_planner.c"
EXPR = "src/query/cypher/cypher_expr.c"
STRUCTS = ("CypherAstExistsSubquery", "CypherAstPattern", "CypherAstPatternPath",
           "CypherAstNodePattern", "CypherAstRelPattern")
# the shape test, and the two pushdowns that render what it lets through
# (the types, the direction, an anonymous end's labels)
FUNCS = ("pushable_hop_pattern", "hop_name_imported", "try_push_anti_join", "is_triadic_exists")

# Fields the shape test needs neither to render nor to decline, and why.
EXEMPT = {
    "CypherAstExistsSubquery.is_pattern_predicate": "a bare pattern predicate and "
                                                    "EXISTS { pattern } mean the same",
    "CypherAstPatternPath.selector_k": "set only with a selector, which declines",
    "CypherAstNodePattern.bound_before": "set only for CREATE and MERGE patterns",
    "CypherAstNodePattern.inline_where": "the parser hoists it into the body's WHERE, "
                                         "which declines; the planner may not read it "
                                         "(check-pattern-where-hoisted.sh)",
    "CypherAstRelPattern.inline_where": "the parser hoists it into the body's WHERE, "
                                        "which declines; the planner may not read it "
                                        "(check-pattern-where-hoisted.sh)",
    "CypherAstRelPattern.min_hops": "set only with var_length, which declines",
    "CypherAstRelPattern.max_hops": "set only with var_length, which declines",
    "CypherAstRelPattern.has_dotdot": "set only with var_length, which declines",
    "CypherAstRelPattern.use_dfs": "set only with var_length, which declines",
}


def strip(code):
    code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), code, flags=re.S)
    return re.sub(r"//[^\n]*", "", code)


def functions(src):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(([^;{]*?)\)\s*\n?\{", src, re.M):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out[m.group(1)] = m.group(2) + "\n" + src[m.end():i]
    return out


bad = []
ast = strip(open(AST).read())
fields = {}
for name in STRUCTS:
    m = re.search(r"typedef struct %s\s*\{(.*?)\}\s*%s;" % (name, name), ast, re.S)
    if not m:
        print(f"check-pushed-pattern: struct {name} not found in {AST}")
        sys.exit(1)
    fields[name] = [f for f in re.findall(r"([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*;", m.group(1))
                    if f != "base"]

plan = functions(strip(open(PLANNER).read()))
expr = functions(strip(open(EXPR).read()))

# 1. every field read by the shape test, or exempt
read = {name: set() for name in STRUCTS}
for fn in FUNCS:
    body = plan.get(fn)
    if body is None:
        bad.append(f"{PLANNER}: {fn} is gone")
        continue
    var_struct = {}
    for m in re.finditer(r"\b(CypherAst\w+)\s*\*\s*([A-Za-z_]\w*)", body):
        if m.group(1) in STRUCTS:
            var_struct[m.group(2)] = m.group(1)
    # declarations like "CypherAstNodePattern *start,\n *end;"
    for m in re.finditer(r"\b(CypherAst\w+)\s*\*\s*\w+\s*,\s*\*\s*(\w+)", body):
        if m.group(1) in STRUCTS:
            var_struct[m.group(2)] = m.group(1)
    for m in re.finditer(r"\b([A-Za-z_]\w*)\s*->\s*([A-Za-z_]\w*)", body):
        st = var_struct.get(m.group(1))
        if st:
            read[st].add(m.group(2))
for st, fs in fields.items():
    for f in fs:
        key = f"{st}.{f}"
        if f in read[st] or key in EXEMPT:
            continue
        bad.append(f"{key}: the pushed pattern neither renders nor declines it (read it in "
                   f"pushable_hop_pattern, or exempt it here with the reason)")
for key in EXEMPT:
    st, f = key.split(".")
    if f not in fields.get(st, []):
        bad.append(f"{key}: exempted, but {st} has no such field")

# each part's fields, by role: a field read for one node does not stand
# for the other
ROLES = {
    "exists": ("pattern", "where", "match_clauses", "inner_query"),
    "path": ("variable", "elements", "shortest_wrapper", "selector"),
    "start": ("variable", "labels", "label_or_groups", "properties"),
    "rel": ("variable", "var_length", "properties", "sample_limit", "path_semantics"),
    "end": ("variable", "labels", "label_or_groups", "properties"),
}
hp = plan.get("pushable_hop_pattern", "")
for var, fs in ROLES.items():
    for f in fs:
        if not re.search(r"\b%s\s*->\s*%s\b" % (var, f), hp):
            bad.append(f"{PLANNER}: pushable_hop_pattern no longer decides {var}->{f}")

# 2. every pushdown of a hop pattern takes it through the shape test
for fn, body in plan.items():
    if fn in ("add_anti_join_to_scan", "add_anti_join_to_expand"):
        continue
    pushes = re.search(r"\badd_anti_join_to_(?:scan|expand)\s*\(|->\s*triadic_src_var\s*=(?!=)", body)
    if not pushes:
        continue
    call = re.search(r"\bpushable_hop_pattern\s*\(\s*exists\s*,\s*HOP_(?:ANTI_JOIN|CLOSURE)\s*,", body)
    if not call:
        bad.append(f"{PLANNER}: {fn} pushes a hop pattern without pushable_hop_pattern")
        continue
    early = re.search(r"\b(?:np_start|np_end|rp)\s*->", body)
    if early and early.start() < call.start():
        bad.append(f"{PLANNER}: {fn} reads the pattern before pushable_hop_pattern declines it")

# 3. the evaluators test what is written on a bound node
rb = expr.get("append_bound_node_restated", "")
if not rb:
    bad.append(f"{EXPR}: append_bound_node_restated is gone")
else:
    if not re.search(r"append_node_pattern_labels_sql\s*\(\s*sql\s*,\s*\"nb\"\s*,\s*np\s*\)", rb):
        bad.append(f"{EXPR}: append_bound_node_restated no longer tests the labels")
    if not re.search(r"append_inline_props_sql_row\s*\(\s*sql\s*,\s*\"nb\"\s*,\s*np->properties", rb):
        bad.append(f"{EXPR}: append_bound_node_restated no longer tests the map")
    if not re.search(r"nb\.node_id\s*=\s*\"\s*INT64_FORMAT\s*,\s*id", rb):
        bad.append(f"{EXPR}: append_bound_node_restated no longer tests the node the id names")
sp = expr.get("subq_process_pattern_path", "")
if not re.search(r"append_bound_node_restated\s*\(\s*where_sql\s*,\s*src_np\s*,\s*id\s*,", sp):
    bad.append(f"{EXPR}: subq_process_pattern_path pins an outer-bound source without "
               f"testing what is written on it (append_bound_node_restated)")
if not re.search(r"else\s+if\s*\(\s*src_nidx\s*>=\s*0\s*\)\s*\{.*?"
                 r"append_node_pattern_labels_sql\s*\(\s*from_sql\s*,\s*al\s*,\s*src_np\s*\)"
                 r".*?subq_append_props_containment\s*\(\s*from_sql\s*,\s*'n'\s*,\s*src_nidx\s*,\s*"
                 r"src_np->properties", sp, re.S):
    bad.append(f"{EXPR}: subq_process_pattern_path joins a source an earlier path bound "
               f"without its labels and map")
ev = expr.get("cypher_eval_expr", "")
if not re.search(r"append_bound_node_restated\s*\(\s*&where_clause\s*,\s*start_np\s*,\s*start_id\s*,", ev):
    bad.append(f"{EXPR}: the comprehension pins its anchor without testing what is "
               f"written on it (append_bound_node_restated)")
nc = expr.get("pattern_comp_native_count", "")
if not re.search(r"for\s*\(\s*i\s*=\s*0\s*;\s*i\s*<\s*path->elements\.count\s*;\s*i\s*\+=\s*2\s*\)"
                 r".*?if\s*\(\s*np->properties\s*!=\s*NULL\s*\|\|\s*np->label_or_groups\.count\s*>\s*0\s*\)"
                 r"\s*return\s+false\s*;.*?if\s*\(\s*anchor\s*\|\|\s*bound_end\s*\)\s*\{\s*"
                 r"if\s*\(\s*np->labels\.count\s*>\s*0\s*\)\s*return\s+false\s*;", nc, re.S):
    bad.append(f"{EXPR}: pattern_comp_native_count no longer declines a map or a label "
               f"expression on every node, or labels on the anchor and a bound end")

if bad:
    print("check-pushed-pattern: a part of an expression's pattern may be dropped:")
    print("\n".join("  " + b for b in bad))
    sys.exit(1)
n = sum(len(v) for v in fields.values())
print(f"check-pushed-pattern: all {n} pattern fields are rendered, declined or exempt "
      f"({len(EXEMPT)} exempt); the evaluators test what is written on a bound node")
PY
