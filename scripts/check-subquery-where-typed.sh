#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-subquery-where-typed.sh -- a one-hop EXISTS / COUNT body's WHERE
# compares as MATCH does.
#
# THE CLASS
#
# SQL that renders an inner property as ->> text and a literal as quoted
# text, then joins them with the bare operator, compares text: m.n > 10 is
# true for 9 ('9' > '10'), 10.0 is not 10, a number equals a string with
# the same text, and a property read as a boolean is SQL text in a
# boolean context (SQLSTATE 42804).  What the translator does not render
# goes to a residual evaluator in C, which must read relationship
# variables as well as nodes, and must run even when the body names
# nothing to materialize, or the residual predicate is ignored.
#
# THE RULE
#
# 1. In cypher_expr.c, subq_where_sql hands every condition that is not
#    AND, OR or NOT to subq_leaf_sql, which routes every comparison
#    operator (=, <>, <, >, <=, >=) to subq_cmp_sql, IN to subq_in_sql and
#    the string predicates to subq_string_pred_sql; a property compared
#    with a scalar goes through subq_prop_cmp_sql, which calls the typed
#    comparator (append_exact_prop_cmp_sql).
# 2. No subq_* function in cypher_expr.c compares ->> text with an operator
#    (`->>%s =`, `->>%s) <`, ...): ->> text appears only under IS [NOT]
#    NULL and LIKE.
# 3. The residual path materializes relationship bindings
#    (cypher_build_edge_jsonb) beside nodes, and every way out of it to the
#    SQL-only count first evaluates the residual (no goto sql_only_path
#    without cypher_eval_expr_bool over residual_wheres in its block).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys

bad = []
X = "src/query/cypher/cypher_expr.c"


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


def block_bounds(t, pos):
    depth, i = 0, pos
    while i > 0:
        i -= 1
        if t[i] == "}":
            depth += 1
        elif t[i] == "{":
            if depth == 0:
                break
            depth -= 1
    j, depth = i + 1, 1
    while j < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        j += 1
    return i, j


t = strip(open(X).read())
fs = functions(t)
body = lambda name: next((t[s:e] for n, s, e in fs if n == name), None)

# 1. the routing
ww = body("subq_where_sql")
ws = body("subq_leaf_sql")
if ww is None:
    bad.append(f"{X}: subq_where_sql not found")
elif not re.search(r"return\s+subq_leaf_sql\s*\(", ww):
    bad.append(f"{X}: subq_where_sql does not hand its conditions to subq_leaf_sql")
if ws is None:
    bad.append(f"{X}: subq_leaf_sql not found")
else:
    m = re.search(r"case\s+CYP_OP_EQ:\s*case\s+CYP_OP_NEQ:\s*case\s+CYP_OP_LT:\s*case\s+CYP_OP_GT:"
                  r"\s*case\s+CYP_OP_LTE:\s*case\s+CYP_OP_GTE:\s*return\s+subq_cmp_sql\s*\(", ws)
    if not m:
        bad.append(f"{X}: subq_leaf_sql does not send every comparison to subq_cmp_sql")
    if not re.search(r"case\s+CYP_OP_IN:\s*return\s+subq_in_sql\s*\(", ws):
        bad.append(f"{X}: subq_leaf_sql does not send IN to subq_in_sql")
    if not re.search(r"case\s+CYP_OP_CONTAINS:\s*return\s+subq_string_pred_sql\s*\(", ws):
        bad.append(f"{X}: subq_leaf_sql does not send the string predicates to "
                   "subq_string_pred_sql")
pc = body("subq_prop_cmp_sql") or ""
if "append_exact_prop_cmp_sql(" not in pc:
    bad.append(f"{X}: subq_prop_cmp_sql does not render through append_exact_prop_cmp_sql")
for fn in ("subq_cmp_sql", "subq_in_sql"):
    b = body(fn) or ""
    if "subq_prop_cmp_sql(" not in b:
        bad.append(f"{X}: {fn} compares a property other than through subq_prop_cmp_sql")

# 2. no ->> text compared with an operator in the subquery translator
for n, s, e in fs:
    if not n.startswith("subq_"):
        continue
    seg = re.sub(r'"\s*\n\s*"', "", t[s:e])
    for m in re.finditer(r"->>\s*%s\)?\s*(::\w+\s*)?(=|<>|<=|>=|<|>|%s)", seg):
        bad.append(f"{X} ({n}): ->> text compared with an operator "
                   f"(`{seg[m.start():m.start() + 30]}`): render it typed or decline")

# 3. the residual path
ev = body("subq_evaluate") or ""
r0 = ev.find("if (residual_count > 0)")
if r0 < 0:
    bad.append(f"{X}: subq_evaluate's residual path not found")
else:
    rs, re_ = block_bounds(ev, ev.find("{", r0) + 1)
    blk = ev[rs:re_]
    if "cypher_build_edge_jsonb(" not in blk or not re.search(r"CYP_VAR_EDGE", blk):
        bad.append(f"{X}: the residual path does not materialize relationship bindings")
    for m in re.finditer(r"goto\s+sql_only_path\s*;", blk):
        bs, be = block_bounds(blk, m.start())
        if not re.search(r"cypher_eval_expr_bool\s*\(\s*residual_wheres", blk[bs:m.start()]):
            bad.append(f"{X}: the residual path leaves for the SQL-only count without "
                       "evaluating the residual (its predicate would be dropped)")

if bad:
    print("check-subquery-where-typed: a subquery WHERE compares other than as MATCH does:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-subquery-where-typed: OK (comparisons typed or declined; the residual reads "
      "every binding and is never dropped)")
PY
