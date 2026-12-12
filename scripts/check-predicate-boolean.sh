#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-predicate-boolean.sh -- a predicate is a boolean or null, on every
# path; anything else is Cypher's type error.
#
# THE CLASS
#
# A value that stands as a predicate can be read three ways, and they
# disagree for anything but a boolean or null:
# - in C, by truthiness (cypher_jsonb_to_bool), the string "true", the
#   number 1, a list and a map read as true and 0 as false.  The Filter,
#   CASE WHEN, list quantifiers and comprehensions, EXISTS / COUNT bodies,
#   and the shortest-path and walk filters all evaluate predicates in C;
# - in SQL pushed into a scan, a test such as
#   `(properties->'b')::text = 'true'` for a bare `WHERE m.b` (and its
#   negation for `NOT m.b`) reads such a value as false, and once the
#   predicate leaves the Filter, `WHERE NOT m.b` returns the rows holding
#   "true" or 1;
# - NOT, AND, OR and XOR raise Cypher's type error (SQLSTATE 42804).
# Neo4j raises the type error on every path, so this rule makes every
# path read a predicate the same way.
#
# THE RULE
#
# 1. cypher_predicate_bool (cypher_expr.c) reads a boolean as itself and
#    null as not true, and raises ERRCODE_DATATYPE_MISMATCH for anything
#    else; cypher_eval_expr_bool returns it.
# 2. cypher_jsonb_to_bool is called only on a value already checked by
#    cypher_require_boolean_operand, or on an internal comparison's result
#    (eval_binop(CYP_OP_EQ, ...), cypher_list_eq) -- never on a predicate's
#    value -- and only in cypher_expr.c.
# 3. No SQL under src/query renders a property's text against 'true' as a
#    predicate; the bare and NOT-bare arms of append_pushed_where_sql's
#    leaf renderer (append_pushed_where_leaf) go through
#    append_bare_predicate_prefilter, which keeps every non-boolean row.
# 4. is_scalar_pred_pushed (cypher_planner.c) never counts a bare
#    property, or NOT over one, as pushed: the Filter keeps it.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

bad = []


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def functions(t):
    out = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out.append((m.group(1), m.start(), i))
    return out


line = lambda t, pos: t.count("\n", 0, pos) + 1
X = "src/query/cypher/cypher_expr.c"
xt = strip(open(X).read())
xf = functions(xt)
body = lambda name: next((xt[s:e] for n, s, e in xf if n == name), None)

# 1. the strict helper
pb = body("cypher_predicate_bool")
if pb is None:
    bad.append(f"{X}: cypher_predicate_bool not found")
else:
    if "ERRCODE_DATATYPE_MISMATCH" not in pb or "jbvBool" not in pb or "jbvNull" not in pb:
        bad.append(f"{X}: cypher_predicate_bool does not read a boolean, read null as not "
                   "true, and raise 42804 for anything else")
    if re.search(r"jbvNumeric|jbvString|!=\s*0\.0", pb):
        bad.append(f"{X}: cypher_predicate_bool reads a number or a string as a truth value")
eb = body("cypher_eval_expr_bool") or ""
if not re.search(r"return\s+cypher_predicate_bool\s*\(", eb):
    bad.append(f"{X}: cypher_eval_expr_bool does not answer through cypher_predicate_bool")

# 2. truthiness only on a checked operand or a comparison's result
files = [f for f in subprocess.run(["git", "ls-files", "src/query"], capture_output=True,
                                   text=True, check=True).stdout.split() if f.endswith(".c")]
for f in files:
    t = xt if f == X else strip(open(f).read())
    fs = xf if f == X else functions(t)
    for m in re.finditer(r"\bcypher_jsonb_to_bool\s*\(\s*(\w+)\s*\)", t):
        name, s, e = next(((n, s, e) for n, s, e in fs if s <= m.start() < e), (None, 0, 0))
        if name in ("cypher_jsonb_to_bool", "cypher_predicate_bool"):
            continue
        where = f"{f}:{line(t, m.start())} ({name})"
        if f != X:
            bad.append(f"{where}: reads a value's truthiness; a predicate reads it through "
                       "cypher_predicate_bool")
            continue
        v = m.group(1)
        before = t[s:m.start()]
        if re.search(r"cypher_require_boolean_operand\s*\(\s*" + v + r"\b", before):
            continue
        if re.search(r"\b" + v + r"\s*=\s*(eval_binop\s*\(\s*CYP_OP_EQ|cypher_list_eq\s*\()", before):
            continue
        bad.append(f"{where}: cypher_jsonb_to_bool({v}) on a value neither type-checked nor "
                   "a comparison's result: a predicate reads it through cypher_predicate_bool")

# 3. no property text compared with 'true' as a predicate
for f in files:
    t = strip(open(f).read())
    joined = re.sub(r'"\s*\n\s*"', "", t)
    for m in re.finditer(r"properties->%s\)::text\s*(=|<>)\s*'true'", joined):
        bad.append(f"{f}: a property's text compared with 'true' as a predicate "
                   f"(`{joined[m.start():m.start() + 40]}`): it reads every non-boolean as false")
H = "src/query/cypher/cypher_exec_helpers.c"
ht = strip(open(H).read())
hf = functions(ht)
pre = next((ht[s:e] for n, s, e in hf if n == "append_bare_predicate_prefilter"), "")
if "NOT IN ('boolean', 'null')" not in re.sub(r'"\s*\n\s*"', "", pre):
    bad.append(f"{H}: append_bare_predicate_prefilter no longer keeps every non-boolean row "
               "for the Filter to refuse")
pw = next((ht[s:e] for n, s, e in hf if n == "append_pushed_where_leaf"), "")
if pw.count("append_bare_predicate_prefilter(") < 2:
    bad.append(f"{H}: append_pushed_where_leaf renders a bare or NOT-bare property other than "
               "through append_bare_predicate_prefilter")

# 4. the Filter keeps a bare predicate
P = "src/query/cypher/cypher_planner.c"
pt = strip(open(P).read())
sp = next((pt[s:e] for n, s, e in functions(pt) if n == "is_scalar_pred_pushed"), None)
if sp is None:
    bad.append(f"{P}: is_scalar_pred_pushed not found")
else:
    if not re.search(r"if\s*\(\s*expr->tag\s*==\s*CYP_AST_PROP_ACCESS\s*\)\s*return\s+false\s*;", sp):
        bad.append(f"{P}: is_scalar_pred_pushed counts a bare property as pushed (the Filter "
                   "would drop it and never refuse a non-boolean)")
    if re.search(r"CYP_UNARY_NOT\s*\)\s*&&\s*\n?\s*uop->operand\s*&&\s*uop->operand->tag\s*==\s*CYP_AST_PROP_ACCESS", sp) \
            or re.search(r"uop->op\s*==\s*CYP_UNARY_NOT\s*\)\s*&&", sp):
        bad.append(f"{P}: is_scalar_pred_pushed counts NOT over a property as pushed")

if bad:
    print("check-predicate-boolean: a predicate reads a non-boolean other than as a type error:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-predicate-boolean: OK (predicates read through cypher_predicate_bool; "
      "bare properties pre-filtered and kept in the Filter)")
PY
