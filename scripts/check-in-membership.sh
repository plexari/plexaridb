#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-in-membership.sh — `x IN list` answers as `=` against each element,
# and a literal reaches SQL as the value `=` compares.
#
# THE CLASS
#
# `x IN list` must compare each element with `=`, and anything else answers
# wrong.  Comparing the elements' serialized text (as a bisection over a
# sorted list of 16 or more elements would) never matches 1 with 1.0,
# matches the string '1' with the number 1, compares maps and lists as text
# with their nulls taken as certain, and matches NaN with itself; `value IN
# n.list` has the same hazard at any length.  A planner simplifier that
# takes 1 and 1.0 for different literals turns n.x IN [1, 2] AND n.x IN
# [1.0] into false.  A float literal must reach SQL as the decimal its
# stored value holds: %g keeps six digits (IN [1.2345678] would match
# 1.23457), and %.17g writes 0.1 as 0.10000000000000001, which misses every
# stored 0.1 in the scan's probe; the literal normalizer's parameters carry
# the same hazard.  A predicate pushed into SQL that the Filter no longer
# checks loses the row.
#
# WHAT IT FLAGS
#
#  1. eval_binop's IN case consulting the memo without its switch
#     (plexaridb_in_list_memo), without a key for the left side
#     (in_datum_key) or for a list whose elements have none
#     (memo->scalars), or comparing elements other than through
#     eval_binop(CYP_OP_EQ, ...);
#  2. in_list_memo_get filing an element other than by in_scalar_key, or
#     taking its same-pointer shortcut inside a body planned per outer row
#     (whose memory, and so a list's address, is reused between rows);
#  3. in_scalar_key keying a number other than by numeric_normalize,
#     keying NaN, or a type without its own letter;
#  4. CYP_OP_ARRAY_CONTAINS answered other than as IN with its operands
#     swapped, or held back by eval_binop's null pre-dispatch;
#  5. a %g-family conversion in src/query outside the functions named
#     below, each with its reason -- SQL renders a float literal through
#     cypher_append_sql_float / cypher_float_sql_text;
#  6. those two not printing through float_print, the text
#     cypher_float_numeric writes for every stored float
#     (cypher_make_jsonb_float included), or the literal normalizer writing
#     a float other than through cypher_float_numeric;
#  7. literals_equal not equating an integer with a float that holds it,
#     or the `_id IN [...]` renderer dropping an integral float.
# test/sql/plexaridb_in_operator.sql (IN at 15, 16 and 100 elements) and
# test/sql/plexaridb_cypher_filter_pushdown.sql (float literals) run the
# forms; test/fastpath draws them (gen.membership).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    src = re.sub(r"//[^\n]*", "", src)
    return src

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
HELP = "src/query/cypher/cypher_exec_helpers.c"
PLAN = "src/query/cypher/cypher_planner.c"
QUERY = "src/query/cypher/cypher_query.c"
bad = []
fn = {p: functions(strip(open(p, encoding="utf-8").read()))
      for p in sorted(glob.glob("src/query/**/*.c", recursive=True))}

def body(path, name):
    b = fn.get(path, {}).get(name)
    if b is None:
        bad.append(f"{path}: {name} is gone")
        return ""
    return b

def need(path, name, pat, what, text=None):
    b = body(path, name) if text is None else text
    if b and not re.search(pat, b, re.S):
        bad.append(f"{path}: {name}: {what}")

# 1. the IN case
ev = body(EXPR, "eval_binop")
case = re.search(r"case\s+CYP_OP_IN\s*:(.*?)case\s+CYP_OP_ARRAY_CONTAINS\s*:", ev, re.S)
if not case:
    bad.append(f"{EXPR}: eval_binop has no CYP_OP_IN case before CYP_OP_ARRAY_CONTAINS")
    c = ""
else:
    c = case.group(1)
need(EXPR, "eval_binop", r"if\s*\(\s*plexaridb_in_list_memo\s*&&\s*elem_count\s*>=\s*16\s*\)\s*\{"
     r"[^}]*?if\s*\(\s*in_datum_key\s*\(\s*left\s*,\s*&lkey\s*\)\s*\)\s*\{\s*memo\s*=\s*in_list_memo_get\s*\(\s*arr\s*,\s*in_list_in_per_row_body\s*\)\s*;"
     r"\s*if\s*\(\s*!\s*memo->scalars\s*\)\s*memo\s*=\s*NULL\s*;",
     "the IN memo is consulted without its switch, a key for the left side or a list of scalars",
     text=c)
need(EXPR, "eval_binop", r"strcmp\s*\(\s*lkey\.data\s*,\s*memo->elems\s*\[\s*mid\s*\]\s*\)",
     "the memo is not bisected by the left side's key", text=c)
need(EXPR, "eval_binop", r"else\s*\{.*?eval_binop\s*\(\s*CYP_OP_EQ\s*,\s*left\s*,\s*elem_datum\s*\)",
     "an element outside the memo is not compared through eval_binop(CYP_OP_EQ, ...)", text=c)
if c and re.search(r"cypher_jsonb_to_cstring\s*\(", c):
    bad.append(f"{EXPR}: eval_binop's IN case serializes a value: membership compares as `=` does")
if c and len(re.findall(r"strcmp\s*\(", c)) != 1:
    bad.append(f"{EXPR}: eval_binop's IN case compares text other than the memo's keys")

# 2. the memo files keys
mg = body(EXPR, "in_list_memo_get")
need(EXPR, "in_list_memo_get", r"if\s*\(\s*!\s*in_scalar_key\s*\(\s*&v\s*,\s*&key\s*\)\s*\)\s*\{[^}]*scalars\s*=\s*false",
     "an element without a key does not mark the list for element-by-element comparison")
# the same-pointer shortcut only outside a body planned per outer row, whose
# memory -- and so a list's address -- is reused between outer rows; the
# flag is set from the context where the operator is evaluated
need(EXPR, "in_list_memo_get", r"in_list_memo\.key_src\s*==\s*arr\s*&&\s*!\s*per_row_body",
     "the same-pointer shortcut is taken inside a body planned per outer row")
need(EXPR, "cypher_eval_expr", r"in_list_in_per_row_body\s*=\s*ctx->foreach_feed_rs\s*!=\s*NULL\s*;\s*return\s+eval_binop\s*\(",
     "the per-row-body flag is not set from the context before the operator is evaluated")
if mg and re.search(r"cypher_jsonb_to_cstring\s*\(", mg):
    bad.append(f"{EXPR}: in_list_memo_get files an element's serialized text")

# 3. the key
k = body(EXPR, "in_scalar_key")
need(EXPR, "in_scalar_key", r"case\s+jbvNumeric\s*:\s*if\s*\(\s*numeric_is_nan\s*\([^)]*\)\s*\)\s*return\s+false\s*;"
     r"\s*appendStringInfoChar\s*\(\s*key\s*,\s*'n'\s*\)\s*;\s*appendStringInfoString\s*\(\s*key\s*,\s*numeric_normalize\s*\(",
     "a number is not keyed by numeric_normalize behind its letter, or NaN is keyed")
need(EXPR, "in_scalar_key", r"case\s+jbvString\s*:\s*appendStringInfoChar\s*\(\s*key\s*,\s*'s'\s*\)",
     "a string is not keyed behind its own letter")
need(EXPR, "in_scalar_key", r"case\s+jbvBool\s*:\s*appendStringInfoString\s*\(\s*key\s*,[^;]*\"bt\"\s*:\s*\"bf\"",
     "a boolean is not keyed behind its own letter")
need(EXPR, "in_scalar_key", r"default\s*:\s*return\s+false\s*;",
     "a null, a map, a list or an entity is given a key")

# 4. ARRAY_CONTAINS is IN, swapped
need(EXPR, "eval_binop", r"case\s+CYP_OP_ARRAY_CONTAINS\s*:\s*return\s+eval_binop\s*\(\s*CYP_OP_IN\s*,\s*right\s*,\s*left\s*\)\s*;",
     "`value IN list` (CYP_OP_ARRAY_CONTAINS) is not answered as IN with its operands swapped")
need(EXPR, "eval_binop", r"if\s*\(\s*op\s*==\s*CYP_OP_IN\s*\|\|\s*op\s*==\s*CYP_OP_ARRAY_CONTAINS\s*\)\s*goto\s+eval_switch\s*;",
     "the null pre-dispatch answers CYP_OP_ARRAY_CONTAINS before IN's three-valued logic")

# 5. %g-family conversions: SQL renders floats through the helpers
ALLOWED = {
    ("src/query/cypher/cypher_parser.c", "cypher_ast_print"): "a debug print of the tree",
    ("src/query/cypher/cypher_query.c", "fp_node"): "the plan cache's fingerprint, a key",
    ("src/query/cypher/cypher_expr.c", "float_print_reparse"): "the stored text itself",
    ("src/query/cypher/cypher_expr.c", "cypher_numeric_to_float8"): "a verification message",
    ("src/query/cypher/cypher_exec.c", "exec_ann_search"): "a vector literal, every double printed exactly before its float4 cast",
    ("src/query/cypher/cypher_func.c", "func_tostring"): "a point's text for toString",
    ("src/query/cypher/cypher_func.c", "cypher_agg_set_percentile"): "an error message",
    ("src/query/cypher/cypher_func.c", "cypher_agg_finalize"): "a percentile's key name",
}
GCONV = re.compile(r'"(?:[^"\\]|\\.)*%[-+ #0]*(?:\d+|\*)?(?:\.(?:\d+|\*))?[gG](?:[^"\\]|\\.)*"')
seen = set()
for path, funcs in fn.items():
    for name, b in funcs.items():
        if GCONV.search(re.sub(r"LIKE\s*'%[^']*'", "", b)):
            if (path, name) in ALLOWED:
                seen.add((path, name))
            else:
                bad.append(f"{path}: {name} prints a float with a %g conversion -- SQL renders "
                           f"a float literal through cypher_append_sql_float (the text its "
                           f"value holds); anything else is named in this script's ALLOWED")
for key in ALLOWED:
    if key not in seen and key[1] in fn.get(key[0], {}):
        bad.append(f"{key[0]}: {key[1]} is allowed a %g conversion it no longer has -- "
                   f"take it out of ALLOWED")

# 6. the helpers print the stored text; the normalizer uses it
need(EXPR, "cypher_float_sql_text", r"else\s+float_print\s*\(\s*val\s*,\s*buf\s*,\s*size\s*\)\s*;",
     "a finite float is not printed as cypher_make_jsonb_float stores it (float_print)")
need(EXPR, "cypher_float_numeric", r"float_print\s*\(\s*val\s*,\s*buf\s*,",
     "the stored text is no longer float_print's -- cypher_float_sql_text must print the same")
need(EXPR, "cypher_make_jsonb_float", r"cypher_float_numeric\s*\(\s*val\s*\)",
     "a stored float is not made by cypher_float_numeric, the one writer of float text")
need(HELP, "cypher_append_sql_float", r"cypher_float_sql_text\s*\(\s*v\s*,\s*buf\s*,\s*sizeof\s*\(\s*buf\s*\)\s*\)\s*;"
     r"\s*appendStringInfo\s*\(\s*sql\s*,\s*\"%s::numeric\"\s*,\s*quote_literal_cstr\s*\(\s*buf\s*\)\s*\)",
     "a float literal is not rendered as '<the stored text>'::numeric")
need(QUERY, "push_scalar_literal_value", r"case\s+CYP_AST_LITERAL_FLOAT\s*:.*?cypher_float_numeric\s*\(\s*v\s*\)",
     "the literal normalizer writes a float other than as cypher_make_jsonb_float stores it")

# 7. literal equality across integer and float; _id IN keeps 2.0
need(PLAN, "literals_equal", r"cypher_literal_exact_int64\s*\(\s*a\s*,\s*&ia\s*\)\s*&&\s*"
     r"cypher_literal_exact_int64\s*\(\s*b\s*,\s*&ib\s*\)\s*&&\s*ia\s*==\s*ib",
     "an integer and a float holding it (1, 1.0) are not equal literals")
need(HELP, "cypher_literal_exact_int64", r"f\s*==\s*floor\s*\(\s*f\s*\).*?9223372036854775808\.0",
     "an integral float in int64's range is not read as its integer")
hit = [n for n, b in fn.get(HELP, {}).items()
       if re.search(r"\bANY\(ARRAY\[", b) and re.search(r"id_col", b)]
for n in hit:
    b = fn[HELP][n]
    # both passes (the count, the emitted elements) keep exactly what
    # cypher_literal_exact_int64 keeps, no narrower test beside it
    if len(re.findall(r"if\s*\(\s*cypher_literal_exact_int64\s*\(\s*list->elements\.items\[i\]\s*,"
                      r"\s*&idv\s*\)\s*\)", b)) != 2:
        bad.append(f"{HELP}: {n}: the `_id IN [...]` renderer keeps other elements than the "
                   f"integers `=` finds equal to an id (2.0 equals the id 2)")
if not hit:
    bad.append(f"{HELP}: the `_id IN [...]` renderer (id_col = ANY(ARRAY[...])) is gone")

if bad:
    print("check-in-membership: membership or a literal compared other than as `=` compares:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-in-membership: OK (IN, value IN list and the planner's literals compare as `=`; "
      f"{len(ALLOWED)} named %g conversions, none into SQL)")
PY
