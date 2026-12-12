#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-entity-equality.sh — `=` compares nodes and relationships by
# identity.
#
# THE CLASS
#
# A node or a relationship is a JSON object to the evaluator, and `=`
# between two objects compares them member by member with null
# propagation.  A property stored as JSON null (by a raw insert or an
# import) is a member whose comparison is null, so a member-wise `n = n`
# answers null for such a node, and so do `n IN [n]`, `[n] = [n]`,
# `p = p`, `CASE n WHEN n`, `startNode(r) = n` and every `WHERE a = b`
# over it (which drops the row).  Cypher compares entities by identity:
# the same kind of entity with the same id, whatever the members.
#
# WHAT IT FLAGS
#
#  1. eval_binop's CYP_OP_EQ / CYP_OP_NEQ case not asking eq_entities
#     about two objects before the member-wise comparison, or not
#     answering from it when either side is an entity.
#  2. eq_entity_kind not recognizing a node (`_id`, `_labels`) and a
#     relationship (`_id`, `_type`, `_start`, `_end`) by the shape the
#     entity builders write, the same shape write_value_holds_entity
#     reads.
#  3. eq_entities not requiring the same kind, or not comparing the ids.
#  4. A member-wise comparison of two objects (a member of the right side
#     looked up by the left's key and compared with eval_binop) anywhere
#     in the Cypher sources other than that one case.
# test/sql/plexaridb_list_null_eq.sql (section 7) runs each form, before
# and after a store build.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(t):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\(([^;{]*?)\)\s*\{", t, re.M):
        depth, i = 0, m.end() - 1
        while i < len(t):
            if t[i] == "{":
                depth += 1
            elif t[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        out[m.group(1)] = t[m.end():i]
    return out

EXPR = "src/query/cypher/cypher_expr.c"
MUT = "src/query/cypher/cypher_exec_mutate.c"
bad = []
ef = functions(strip(open(EXPR, encoding="utf-8").read()))
mf = functions(strip(open(MUT, encoding="utf-8").read()))
MEMBERWISE = re.compile(r"cypher_jsonb_get_field\s*\(\s*\w+\s*,\s*key\s*\)\s*;"
                        r".{0,600}?eval_binop\s*\(\s*CYP_OP_EQ", re.S)

# 1. the EQ / NEQ case asks eq_entities first
b = ef.get("eval_binop", "")
case = re.search(r"case\s+CYP_OP_EQ\s*:\s*case\s+CYP_OP_NEQ\s*:(.*?)case\s+CYP_OP_LT\s*:", b, re.S)
if not case:
    bad.append(f"{EXPR}: eval_binop has no CYP_OP_EQ / CYP_OP_NEQ case before CYP_OP_LT")
else:
    c = case.group(1)
    ask = re.search(r"(\w+)\s*=\s*eq_entities\s*\(\s*lj\s*,\s*rj\s*\)\s*;"
                    r"\s*if\s*\(\s*\1\s*>=\s*0\s*\)\s*return\s+cypher_make_jsonb_bool", c, re.S)
    walk = MEMBERWISE.search(c)
    if not ask:
        bad.append(f"{EXPR}: eval_binop's = / <> no longer answers two objects from "
                   f"eq_entities when either is a node or a relationship")
    elif not walk or ask.start() > walk.start():
        bad.append(f"{EXPR}: eval_binop's = / <> compares two objects member by member "
                   f"before asking eq_entities")
    elif not re.search(r"JsonContainerIsObject\s*\(\s*&lj->root\s*\).*?JsonContainerIsObject\s*\(\s*&rj->root\s*\)",
                       c[:ask.start()][-400:], re.S):
        bad.append(f"{EXPR}: eval_binop asks eq_entities about values it has not checked are objects")

# 2. the builders' shape
k = ef.get("eq_entity_kind", "")
if not k:
    bad.append(f"{EXPR}: eq_entity_kind is gone")
else:
    if not re.search(r"PDB_KEY_SYS_ID.*?jbvNumeric.*?PDB_KEY_SYS_LABELS[^;]*\)\s*return\s+1\s*;", k, re.S):
        bad.append(f"{EXPR}: eq_entity_kind no longer knows a node by `_id` and `_labels`")
    if not re.search(r"PDB_KEY_SYS_TYPE.*?PDB_KEY_SYS_START.*?PDB_KEY_SYS_END[^;]*\)\s*return\s+2\s*;", k, re.S):
        bad.append(f"{EXPR}: eq_entity_kind no longer knows a relationship by `_id`, `_type`, "
                   f"`_start` and `_end`")
w = mf.get("write_value_holds_entity", "")
if not re.search(r"\(\s*has_id\s*&&\s*has_labels\s*\)\s*\|\|\s*\(\s*has_id\s*&&\s*has_type\s*&&"
                 r"\s*has_start\s*&&\s*has_end\s*\)", w):
    bad.append(f"{MUT}: write_value_holds_entity no longer reads the shape eq_entity_kind "
               f"reads -- the two must agree on what a node and a relationship are")

# 3. same kind, same id
e = ef.get("eq_entities", "")
if not e:
    bad.append(f"{EXPR}: eq_entities is gone")
else:
    if not re.search(r"if\s*\(\s*lk\s*!=\s*rk\s*\)\s*return\s+0\s*;", e):
        bad.append(f"{EXPR}: eq_entities no longer answers false for a node against a "
                   f"relationship or a map")
    if not re.search(r"numeric_cmp\s*,.*?lid->val\.numeric.*?rid->val\.numeric.*?==\s*0", e, re.S):
        bad.append(f"{EXPR}: eq_entities no longer compares the two ids")

# 4. one member-wise comparison, in the case that asks eq_entities first
for path in sorted(glob.glob("src/query/cypher/*.c")):
    for name, fb in functions(strip(open(path, encoding="utf-8").read())).items():
        if path == EXPR and name == "eval_binop":
            fb = fb.replace(case.group(1), "") if case else fb
        if MEMBERWISE.search(fb):
            bad.append(f"{path}: {name} compares two objects member by member; nodes and "
                       f"relationships compare by identity (eq_entities)")

if bad:
    print("check-entity-equality: an entity compared by its members, not its identity:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print("check-entity-equality: OK (= and <> compare nodes and relationships by identity, "
      "maps member by member, in one place)")
PY
