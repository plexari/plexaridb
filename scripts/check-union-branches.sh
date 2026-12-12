#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-union-branches.sh -- each UNION branch is planned with only its
# own bindings, and UNION compares rows by the columns they return.
#
# THE CLASS
#
# The planner plans a query's UNION branches one after another against one
# variable table, recording in var_bound which names a branch has already
# bound (a bound name is a constraint: (a)-->(b) with b bound tests the
# row's b).  A table not cleared before the next branch makes the second
# branch read the first branch's a and b as bound, so MATCH (a)-->(b)
# WHERE a.i = 2 matches nothing after MATCH (a)-->(b) WHERE a.i = 1.
# UNION (distinct) compares rows on their returned columns.  Taking the
# width from the left branch only when it is a Project goes wrong when it
# is not -- a nested set operation (a third branch), or a RETURN with
# ORDER BY, LIMIT or DISTINCT over its Project: comparing every slot, the
# branches' own variables included, keeps rows the branches share.  And
# a row whose 32-bit hash matches an earlier row's is not a duplicate
# until the rows are compared.
#
# THE RULE
#
# 1. (cypher_planner.c) In the loop over a query's parts, every branch
#    after the first clears var_bound -- unconditionally, in the block that
#    tests i > 0 -- and marks only the imported variables bound again,
#    before plan_single_query plans it.
# 2. (cypher_exec.c) exec_union takes the columns it compares from
#    set_op_branch_cols, which descends through a nested set operation
#    and what a RETURN adds over its projection (Sort, Skip, Limit,
#    Distinct) to the branch's Project or Aggregate; no test of the
#    left child being a Project picks the width.
# 3. (cypher_exec.c) A row is a duplicate only when it equals one: every
#    deduplication in exec_union goes through rowset_add, which compares
#    the rows of a matching hash with rows_equal_cols before it reports a
#    duplicate; no row hash is entered in a table there by itself; and
#    EXCEPT ALL and INTERSECT ALL compare the returned columns
#    (rows_equal_cols), not every slot (rows_equal).  The forced hash
#    collisions that plexaridb.debug_row_hash_bits sets up test it.
#
# KNOWN LIMITS: var_bound is the planner's one record of what a query has
# bound; a new per-query binding record would need adding here.  The
# regress test plexaridb_union_correctness and the fast-path
# differential's union pass (each union against its branches run alone)
# hold the behaviour.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import os
import re
import sys

root = sys.argv[1] if len(sys.argv) > 1 else "."
P = os.path.join(root, "src/query/cypher/cypher_planner.c")
X = os.path.join(root, "src/query/cypher/cypher_exec.c")
strip = lambda src: re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), src, flags=re.S)
t = strip(open(P).read())
xt = strip(open(X).read())


def block(text, i):
    """text[i] == '{'; the block's body, braces excluded."""
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i + 1:j]
    return ""


bad = []
loop = re.search(r"for\s*\(\s*i\s*=\s*0\s*;\s*i\s*<\s*query->parts\.count\s*;\s*i\+\+\s*\)\s*\{", t)
if loop is None:
    bad.append("  the loop over a query's parts was not found")
else:
    body = block(t, loop.end() - 1)
    plan_at = body.find("plan_single_query(")
    g = re.search(r"if\s*\(\s*i\s*>\s*0\s*&&\s*p\.var_bound\s*!=\s*NULL\s*\)\s*\{", body)
    if plan_at < 0:
        bad.append("  the loop over a query's parts does not plan a branch with plan_single_query")
    elif g is None or g.start() > plan_at:
        bad.append("  a branch after the first is planned without clearing var_bound first")
    else:
        inner = block(body, g.end() - 1)
        m = re.search(r"memset\s*\(\s*p\.var_bound\s*,\s*0\s*,", inner)
        if m is None or "{" in inner[:m.start()]:
            bad.append("  the branch's var_bound is cleared only under a further condition "
                       "(every branch after the first must start with no binding)")
        elif not re.search(r"p\.var_bound\s*\[\s*vi\s*\]\s*=\s*true\s*;", inner[m.end():]):
            bad.append("  the imported variables are not marked bound again after the clear")

# 2. the columns UNION compares
def fn_body(text, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", text, re.M)
    return block(text, m.end() - 1) if m else None


ub = fn_body(xt, "exec_union")
sb = fn_body(xt, "set_op_branch_cols")
if ub is None:
    bad.append("  exec_union was not found")
elif sb is None:
    bad.append("  exec_union has no set_op_branch_cols to take the compared columns from")
else:
    if not re.search(r"dedup_cols\s*=\s*set_op_branch_cols\s*\(\s*un->base\.child\s*\)", ub):
        bad.append("  exec_union does not take the compared columns from set_op_branch_cols")
    if re.search(r"un->base\.child->tag\s*==\s*CYP_PLAN_PROJECT", ub):
        bad.append("  exec_union picks the compared columns by testing for a Project child")
    for tag in ("CYP_PLAN_UNION", "CYP_PLAN_SORT", "CYP_PLAN_SKIP", "CYP_PLAN_LIMIT",
                "CYP_PLAN_DISTINCT", "CYP_PLAN_PROJECT", "CYP_PLAN_AGGREGATE"):
        if not re.search(r"case\s+" + tag + r"\s*:", sb):
            bad.append(f"  set_op_branch_cols does not handle {tag}")

# a duplicate only on equality
ra = fn_body(xt, "rowset_add")
if ra is None:
    bad.append("  rowset_add was not found")
else:
    eq = re.search(r"rows_equal_cols\s*\(", ra)
    ret = re.search(r"return\s+false\s*;", ra)
    if eq is None or ret is None or eq.start() > ret.start():
        bad.append("  rowset_add reports a duplicate without comparing the rows")
if ub is not None:
    if re.search(r"row_hash_cols\s*\(", ub):
        bad.append("  exec_union hashes a row itself instead of going through rowset_add")
    if re.search(r"\brows_equal\s*\(", ub):
        bad.append("  exec_union compares every slot (rows_equal) where it must compare the "
                   "returned columns")
    if len(re.findall(r"\browset_add\s*\(", ub)) < 5:
        bad.append("  exec_union deduplicates somewhere without rowset_add")

if bad:
    print("check-union-branches:")
    print("\n".join(bad))
    sys.exit(1)
print("check-union-branches: every UNION branch after the first starts with only the "
      "imported variables bound, and UNION compares the columns the branches return")
PY
