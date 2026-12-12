#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-simple-case.sh -- a simple CASE compares its operand with each
# WHEN value by equality.
#
# THE CLASS
#
# When any WHEN of a simple CASE carries several values (WHEN 3, 4), the
# parser rewrites every WHEN to a predicate.  Telling a multi-value WHEN
# by the shape of its expression is wrong: a WHEN written as one list
# literal (WHEN [1, 2]) would become `operand IN [1, 2]`, so CASE 1 WHEN
# [1, 2] ... would answer that WHEN, and CASE [1, 2] WHEN [1, 2] ... would
# never match it.  The parser records how each WHEN was written instead.
#
# WHAT IT FLAGS (parse_case_expr, src/query/cypher/cypher_parser.c)
#
#  1. a WHEN told multi-value by its expression's tag (when_expr->tag
#     compared with CYP_AST_LITERAL_LIST) instead of by how it was
#     written;
#  2. the multi-value flag not recorded per WHEN from the comma-separated
#     values the parser collected (multi[...] = (items != NULL)), or the
#     rewrite not reading it (if (multi[wi]));
#  3. the rewrite not giving a multi-value WHEN `operand IN [its values]`
#     and every other WHEN `operand = value`.
#
# test/sql/plexaridb_cypher_case_lazy.sql (Test 9) runs list operands,
# list, nested-list, map and null WHEN values, mixed with multi-value
# WHENs, as literals and from node properties.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re

def strip(t):
    t = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)

def body(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return None

P = "src/query/cypher/cypher_parser.c"
b = body(strip(open(P).read()), "parse_case_expr")
bad = []
if b is None:
    bad.append(f"{P}: parse_case_expr not found")
else:
    if re.search(r"when_expr\s*->\s*tag\s*==\s*CYP_AST_LITERAL_LIST", b):
        bad.append(f"{P}: parse_case_expr tells a multi-value WHEN by its expression's shape")
    if not re.search(r"multi\s*\[\s*cas->whens\.count\s*\]\s*=\s*\(\s*items\s*!=\s*NULL\s*\)", b):
        bad.append(f"{P}: parse_case_expr does not record per WHEN whether it was written "
                   "with several values")
    rw = re.search(r"if\s*\(\s*multi\s*\[\s*wi\s*\]\s*\)\s*\{(.*?)\}\s*else\s*\{(.*?)\}", b, re.S)
    if rw is None:
        bad.append(f"{P}: parse_case_expr's rewrite does not read the per-WHEN flag")
    else:
        if "CYP_OP_IN" not in rw.group(1) or "CYP_OP_EQ" not in rw.group(2):
            bad.append(f"{P}: a multi-value WHEN must become IN its values, any other WHEN "
                       "an equality")

if bad:
    print("check-simple-case: a simple CASE WHEN not compared by equality:")
    for x in bad:
        print("  " + x)
    raise SystemExit(1)
print("OK -- a simple CASE compares its operand with each WHEN value by equality")
PY
