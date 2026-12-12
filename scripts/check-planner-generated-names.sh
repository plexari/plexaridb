#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-planner-generated-names.sh — a name the planner makes for an
# anonymous node or relationship never lands on a variable already in
# scope, and an outer one never reaches a subquery body under its own name.
#
# THE CLASS
#
# The planner names each anonymous pattern element itself ("_anon_0",
# "_anon_e_1", ...) from a counter that starts again in every planning, and
# writes the name into the statement's tree.  A subquery body (EXISTS,
# COUNT, COLLECT, a correlated CALL) is planned with the outer variables
# imported into its table, so without a check the body's anonymous
# elements take the outer ones' names and resolve to them, already bound:
# MATCH (n)-->(m) WHERE EXISTS { MATCH (m)-->(x) WITH x RETURN x } would
# answer no rows, and an anonymous node in a COUNT body would count only
# the outer node's relationships.
#
# WHAT IT FLAGS
#
#   1. A string literal starting "_anon_" anywhere in the tracked C
#      sources other than the format in planner_generated_name and the
#      prefix comparisons (strncmp / strcmp): a name built past the one
#      function that checks the table.
#   2. planner_generated_name not looping until cypher_var_table_lookup
#      finds the name free, or the planner's counter (anon_counter)
#      advanced anywhere but through it.
#   3. cypher_plan_query seeding an imported variable with a generated
#      name (cypher_planner_name_is_generated: "_anon_", an optional "e_" or
#      "import_", digits) under its own name: it must take a name from
#      planner_generated_name instead, in the same slot.  A user's own
#      variable keeps its name whatever it starts with, so the predicate
#      must recognize exactly the generated forms.
#   4. A subquery body fed its imports by name (cypher_var_table_lookup of
#      an outer name in the body's table) instead of by position: the
#      body's table starts with the imports in the outer order, and a name
#      could find a body variable of the same name -- a generated one,
#      since the outer one is imported under a name of its own.  The
#      shared feed (subq_feed_row) counts the imported names in the outer
#      order: the j-th is the body's slot j.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

def blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", blank, src, flags=re.S)
    return re.sub(r"//[^\n]*", blank, src)

def function_span(src, name):
    fm = re.search(r"^%s\s*\(" % re.escape(name), src, re.M)
    if fm is None:
        return None
    o = src.index("{", fm.end())
    depth, k = 0, o
    while k < len(src):
        depth += src[k] == "{"
        depth -= src[k] == "}"
        if depth == 0:
            break
        k += 1
    return (fm.start(), o, k)

def line(src, pos):
    return src.count("\n", 0, pos) + 1

bad = []
PL = "src/query/cypher/cypher_planner.c"
files = subprocess.run(["git", "ls-files", "src/*.c", "src/*.h"], capture_output=True,
                       text=True, check=True).stdout.split()
pl = strip_comments(open(PL, encoding="utf-8").read())
gen = function_span(pl, "planner_generated_name")

# 1. "_anon_" names are built in one place
for f in files:
    try:
        src = strip_comments(open(f, encoding="utf-8").read())
    except OSError:
        continue
    for m in re.finditer(r'"_anon_', src):
        p = m.start()
        if f == PL and gen is not None and gen[1] < p < gen[2]:
            continue
        # The parser names an anonymous quantified relationship that carries
        # an inline WHERE "_anon_w_<n>" from one counter per statement: a
        # prefix the planner never draws, which cypher_planner_name_is_generated
        # does not match, so it cannot land on a planner or imported name.
        if f.endswith("cypher_parser.c") and src.startswith('"_anon_w_', p):
            continue
        call = src.rfind("(", 0, p)
        head = src[max(0, call - 20):call]
        if re.search(r"\b(?:strncmp|strcmp|pg_strncasecmp|strncasecmp)\s*$", head):
            continue
        bad.append(f"{f}:{line(src, p)}: a name starting \"_anon_\" is built "
                   f"here; planner names come only from planner_generated_name, "
                   f"which skips the names the table holds")

# 2. the generator checks the table, and owns the counter
if gen is None:
    bad.append(f"{PL}: planner_generated_name is missing")
else:
    gbody = pl[gen[1]:gen[2]]
    if not re.search(r"do\b.*?snprintf\s*\([^;]*\"_anon_%s%d\"[^;]*;\s*while\s*\(\s*"
                     r"cypher_var_table_lookup\s*\([^)]*\)\s*>=\s*0\s*\)", gbody, re.S):
        bad.append(f"{PL}:{line(pl, gen[0])}: planner_generated_name does not "
                   f"draw names until cypher_var_table_lookup finds one free")
for m in re.finditer(r"\banon_counter\b", pl):
    p = m.start()
    ctx = pl[max(0, p - 12):p + 20]
    if re.search(r"&\s*p->anon_counter", ctx) or re.search(r"p\.anon_counter\s*=\s*0\s*;", pl[p - 2:p + 20]) \
       or re.search(r"int\s+anon_counter\s*;", pl[p - 20:p + 14]):
        continue
    bad.append(f"{PL}:{line(pl, p)}: the anonymous-name counter is used outside "
               f"planner_generated_name")
n_gen = len(re.findall(r"\bplanner_generated_name\s*\(\s*p->vars\s*,\s*&\s*p->anon_counter", pl))
if n_gen < 2:
    bad.append(f"{PL}: the anonymous node and relationship names are not both "
               f"drawn through planner_generated_name ({n_gen} found)")

# 3. an outer generated name is imported under a name of the planner's own
cq = function_span(pl, "cypher_plan_query")
if cq is None:
    bad.append(f"{PL}: cypher_plan_query is missing")
else:
    body = pl[cq[1]:cq[2]]
    # The function takes the imports into a local before anything can
    # raise and seeds the table from that local.
    take = re.search(r"CypherVarTable\s*\*\s*(\w+)\s*=\s*g_import_context\s*;", body)
    seed = None
    if take is not None:
        v = take.group(1)
        seed = re.search(r"if\s*\(\s*" + v + r"\s*!=\s*NULL\s*\)\s*\{", body)
    ok = False
    if seed is not None:
        depth, end = 1, len(body)
        for j in range(seed.end(), len(body)):
            depth += {"{": 1, "}": -1}.get(body[j], 0)
            if depth == 0:
                end = j
                break
        blk = body[seed.end():end]
        ok = (re.search(r"if\s*\(\s*cypher_planner_name_is_generated\s*\(\s*name\s*\)\s*\)", blk) and
              re.search(r"planner_generated_name\s*\(\s*&\s*g_plan_vars", blk) and
              re.search(r"cypher_var_table_add\s*\(\s*&\s*g_plan_vars\s*,\s*name\s*,", blk) and
              not re.search(r"cypher_var_table_add\s*\(\s*&\s*g_plan_vars\s*,\s*" + v + r"->entries", blk))
    if not ok:
        bad.append(f"{PL}:{line(pl, cq[0])}: cypher_plan_query imports an outer "
                   f"generated name under its own name: a subquery body's "
                   f"anonymous element could resolve to it")
ig = function_span(pl, "cypher_planner_name_is_generated")
if ig is None or not re.search(r"'0'.*'9'", pl[ig[1]:ig[2]], re.S) or \
   not re.search(r"return\s+false", pl[ig[1]:ig[2]]):
    bad.append(f"{PL}: cypher_planner_name_is_generated does not recognize exactly "
               f"the generated forms (_anon_, an optional e_ or import_, digits): "
               f"a user's own _anon_ variable would be renamed on import")

# 4. a body is fed its imports by position
EX = "src/query/cypher/cypher_expr.c"
ex = strip_comments(open(EX, encoding="utf-8").read())
for m in re.finditer(r"cypher_var_table_lookup\s*\(\s*inner_vars\s*,\s*(?:vname|ctx->vars->entries)", ex):
    bad.append(f"{EX}:{line(ex, m.start())}: a subquery body is fed an outer "
               f"variable by name; feed slot k from outer slot k (the imports "
               f"seed the body's table first, in order)")
n_pos = len(re.findall(r"\bint\s+inner_slot\s*=\s*k\s*;", ex))
# or through the one feed both evaluators share (subq_feed_row): the j-th
# imported name is the body's slot j, counted in the outer order
feed = function_span(ex, "subq_feed_row")
if feed is not None:
    fbody = ex[feed[1]:feed[2]]
    if re.search(r"\bint\s+inner_slot\s*=\s*0\s*;", fbody) and \
       re.search(r"\binner_slot\+\+\s*;", fbody) and \
       "cypher_var_table_lookup" not in fbody:
        n_pos += len(re.findall(r"\bsubq_feed_row\s*\(\s*ctx\s*,", ex))
if n_pos < 2:
    bad.append(f"{EX}: the EXISTS/COUNT and COLLECT feeds are not both "
               f"positional ({n_pos} found)")

if bad:
    print("check-planner-generated-names: a planner-made name could land on a "
          "variable in scope:")
    for b in sorted(set(bad)):
        print("  " + b)
    sys.exit(1)
print("check-planner-generated-names: OK")
PY
