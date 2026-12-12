#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-merge-pattern.sh -- MERGE plans every part of its pattern, or refuses
# it.
#
# THE CLASS
#
# A MERGE planner that reads the parts of a pattern it knows and drops the
# rest without a word (a second comma pattern, the hops after the first, a
# node's label alternatives and inline WHERE, an unbound endpoint's labels
# and properties) matches or creates something other than what was
# written, and where it has to create, may write nothing.
#
# THE RULE
#
# Every field of the pattern AST a MERGE receives (CypherAstPattern,
# CypherAstPatternPath, CypherAstNodePattern, CypherAstRelPattern in
# src/query/cypher/cypher_ast.h) is read, through a variable of that
# struct, by the MERGE planner (plan_merge, merge_pattern_supported,
# merge_node_pattern_supported in cypher_planner.c) -- to plan it or to
# refuse it -- or is named below with the reason it needs neither.  And
# plan_merge refuses through merge_pattern_supported before it plans.
# A field added to one of the structs fails here until MERGE decides what
# to do with it.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

AST = "src/query/cypher/cypher_ast.h"
PLANNER = "src/query/cypher/cypher_planner.c"
STRUCTS = ("CypherAstPattern", "CypherAstPatternPath", "CypherAstNodePattern",
           "CypherAstRelPattern")
FUNCS = ("plan_merge", "merge_pattern_supported", "merge_node_pattern_supported")

# Fields MERGE needs neither to plan nor to refuse, and why.
EXEMPT = {
    "CypherAstRelPattern.min_hops": "set only with var_length, which is refused",
    "CypherAstRelPattern.max_hops": "set only with var_length, which is refused",
    "CypherAstRelPattern.has_dotdot": "set only with var_length, which is refused",
    "CypherAstRelPattern.use_dfs": "set only with var_length, which is refused",
    "CypherAstRelPattern.inline_where": "the parser hoists it into the owning clause's "
                                        "WHERE; MERGE has none, and the analyzer refuses "
                                        "one nothing took",
    "CypherAstNodePattern.inline_where": "the parser hoists it into the owning clause's "
                                         "WHERE and the analyzer refuses one in a MERGE; "
                                         "the planner may not read it "
                                         "(check-pattern-where-hoisted.sh)",
    "CypherAstPatternPath.selector_k": "set only with a selector, which is refused",
}


def strip(code):
    code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), code, flags=re.S)
    return re.sub(r"//[^\n]*", "", code)


ast = strip(open(AST).read())
fields = {}
for name in STRUCTS:
    m = re.search(r"typedef struct %s\s*\{(.*?)\}\s*%s;" % (name, name), ast, re.S)
    if not m:
        print(f"check-merge-pattern: struct {name} not found in {AST}")
        sys.exit(1)
    fields[name] = [f for f in re.findall(r"([A-Za-z_]\w*)\s*(?:\[[^\]]*\])?\s*;", m.group(1))
                    if f != "base"]

src = strip(open(PLANNER).read())
bodies = {}
for fn in FUNCS:
    m = re.search(r"^%s\s*\(([^)]*)\)\s*\n\{" % fn, src, re.M)
    if not m:
        if fn == "plan_merge":
            print(f"check-merge-pattern: {fn} not found in {PLANNER}")
            sys.exit(1)
        continue
    i, depth = m.end(), 1
    while i < len(src) and depth:
        depth += {"{": 1, "}": -1}.get(src[i], 0)
        i += 1
    bodies[fn] = m.group(1) + "\n" + src[m.end():i]

bad = []
read = {name: set() for name in STRUCTS}
for fn, body in bodies.items():
    # each variable's struct, from its declaration (a parameter or a local)
    var_struct = {}
    for m in re.finditer(r"\b(CypherAst\w+)\s*\*\s*([A-Za-z_]\w*)", body):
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
        bad.append(f"{key}: MERGE neither plans nor refuses it (read it in {', '.join(FUNCS)}, "
                   "or exempt it here with the reason)")
for key in EXEMPT:
    st, f = key.split(".")
    if f not in fields.get(st, []):
        bad.append(f"{key}: exempted, but {st} has no such field")

# a relationship MERGE's ends are bound by the analyzer's scope test, the
# one CREATE uses: a list subscript, CASE or LET alias is bound
mps = bodies["merge_pattern_supported"]
if not (re.search(r"start_np->bound_before", mps) and re.search(r"end_np->bound_before", mps)) or \
        re.search(r"planner_var_is_bound", mps):
    bad.append("merge_pattern_supported does not decide its bound ends by the analyzer's "
               "bound_before (the planner's own test misses an alias)")

pm = bodies["plan_merge"]
call = pm.find("merge_pattern_supported(")
first_make = pm.find("MAKE_PLAN(")
if call < 0 or (first_make >= 0 and call > first_make):
    bad.append("plan_merge does not refuse through merge_pattern_supported before it plans")

if bad:
    print("check-merge-pattern: a part of a MERGE pattern may be dropped:")
    print("\n".join("  " + b for b in bad))
    sys.exit(1)
n = sum(len(v) for v in fields.values())
print(f"check-merge-pattern: all {n} pattern fields are planned, refused or exempt "
      f"({len(EXEMPT)} exempt)")
PY
