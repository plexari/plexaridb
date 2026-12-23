#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-pushed-casts.sh -- a function predicate pushed into a scan's SQL
# cannot raise on a property's value, and never passes a row alone.
#
# THE CLASS
#
# The planner copies `func(n.prop) OP literal` into the SQL of the scan,
# as a SQL function over `properties->>'prop'`, to narrow the rows.  A
# form that casts that text to a number raises on text that is no number,
# and the message holds the text.  Cypher answers null there.  Worse, the
# scan's WHERE also holds the terms that hide rows from the session (a
# tenant, allowed labels, an access predicate), and PostgreSQL may test
# the cast before them: the message can hold a value of a row the session
# may not read.
#
# A SQL function is also not Cypher's: it reads a number through its
# text, strips less white space, compares another type differently.  If
# the predicate left the Filter, each such difference would be a wrong
# answer, and a shape the writer has no form for would be a predicate
# dropped: every row would pass.
#
# THE RULE
#
#  1. is_pushable_func() in cypher_planner.c names none of toInteger,
#     toFloat, abs, ceil, ceiling, floor, round, sign, size, length: the
#     Filter evaluates them, on the rows the scan returns.
#  2. The code that writes a pushed function's SQL, from the comment
#     "Map Cypher function" to the comparison it emits, in
#     cypher_exec_helpers.c, writes no cast of a property to a number,
#     a date or a boolean, and wraps what it wrote in a CASE that tests
#     the value's type first.  The comparison it emits is wrapped so
#     that a null, which is what a value of another type gives, passes
#     the row on.
#  3. Only pushable_func_shape() asks is_pushable_func(), and
#     is_scalar_pred_pushed(), which says which predicates leave the
#     Filter, asks neither: the Filter keeps every function predicate.
#     This covers a row the SQL passes and Cypher rejects.  It does not
#     cover the other direction: a row the SQL refuses never reaches the
#     Filter, so a function whose SQL form answers false for a string
#     where Cypher answers true must stay out of is_pushable_func().  No
#     rule here can see that; the three-way table in
#     test/sql/plexaridb_cypher_hardening.sql is what compares the two.
#  4. Elsewhere in src/query/cypher, SQL text that casts a property's
#     text to bigint tests it first, in the three lines before, against a
#     pattern of at most 18 digits: a longer number is past the type and
#     the cast would raise on it.
#
# Pass a repository root to check another tree (check-rule-teeth.sh does,
# on a mutated copy).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, sys

root = sys.argv[1]
bad = []
NUMERIC = ("toInteger", "toFloat", "abs", "ceil", "ceiling", "floor", "round", "sign", "size", "length")


def read(rel):
    return open(os.path.join(root, rel), encoding="utf-8", errors="replace").read()


def code(text):
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)


P = "src/query/cypher/cypher_planner.c"
p = code(read(P))
m = re.search(r"^is_pushable_func\(.*?^\}", p, re.M | re.S)
if not m:
    bad.append(f"{P}: is_pushable_func not found: this rule reads nothing")
else:
    for fn in NUMERIC:
        if re.search(r'"' + fn + r'"', m.group(0), re.I):
            bad.append(f"{P}: is_pushable_func names {fn}: its SQL form casts the property's text "
                       "and raises on a value that is no number")

calls = [c for c in re.finditer(r"is_pushable_func\s*\(", p)]
shape = re.search(r"^pushable_func_shape\(.*?^\}", p, re.M | re.S)
inside = [c for c in calls if shape and shape.start() <= c.start() < shape.end()]
# One definition, one call, and the call inside pushable_func_shape.
if not shape or len(inside) != 1 or len(calls) != 2:
    bad.append(f"{P}: is_pushable_func is asked outside pushable_func_shape: a predicate may "
               "leave the Filter in a shape the SQL writer does not render")
pushed = re.search(r"^is_scalar_pred_pushed\(.*?^\}", p, re.M | re.S)
if not pushed:
    bad.append(f"{P}: is_scalar_pred_pushed not found: this rule reads nothing")
elif re.search(r"pushable_func_shape|is_pushable_func", pushed.group(0)):
    bad.append(f"{P}: is_scalar_pred_pushed counts a function predicate as pushed: it would "
               "leave the Filter, and the scan's SQL only narrows rows for it")

H = "src/query/cypher/cypher_exec_helpers.c"
raw = read(H)
start = raw.find("Map Cypher function")
end = raw.find("If a SQL function expression was generated", start)
if start < 0 or end < 0:
    bad.append(f"{H}: the pushed function's SQL writer was not found: this rule reads nothing")
else:
    block = raw[start:end]
    for c in re.finditer(r"properties->>%s\)?::(numeric|float8|float4|int|int4|int8|bigint|integer|"
                         r"double precision|date|timestamp|timestamptz|boolean|bool)\b", block):
        line = raw.count("\n", 0, start + c.start()) + 1
        bad.append(f"{H}:{line}: a pushed function casts a property to {c.group(1)}: the cast "
                   "raises on a value of another type, with the value in the message")

    if "CASE WHEN jsonb_typeof(" not in block or "func_guard = NULL;" not in block:
        bad.append(f"{H}: the pushed function's SQL is not wrapped in a CASE that tests the "
                   "value's type first")

    tail = raw[end:raw.find("id(n) IN pdb_sql", end)]
    if "COALESCE((%s), true)" not in tail:
        bad.append(f"{H}: a pushed function's comparison is not wrapped to pass a null on: a "
                   "value of another type would be refused before the Filter reads it")

cdir = os.path.join(root, "src/query/cypher")
casts = 0
for name in sorted(os.listdir(cdir)):
    if not name.endswith(".c"):
        continue
    src = code(read("src/query/cypher/" + name)).split("\n")
    for i, line in enumerate(src):
        if not re.search(r"properties\s*->>\s*%s\s*\)\s*::\s*(bigint|int8)\b", line, re.I):
            continue
        casts += 1
        if not any("[0-9]{1,18}$" in prev for prev in src[max(0, i - 3):i + 1]):
            bad.append(f"src/query/cypher/{name}:{i + 1}: a property's text is cast to bigint "
                       "without a test of at most 18 digits first")
if casts == 0:
    bad.append("src/query/cypher: no cast of a property's text to bigint was found: this rule "
               "reads nothing")

if bad:
    print("check-pushed-casts: a pushed function predicate can raise on a property's value:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-pushed-casts: OK (no numeric function is pushed; the Filter keeps every function "
      "predicate; the pushed forms cast no property, test its type first and pass a null on)")
PY
