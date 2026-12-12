#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-column-names.sh -- a statement answers under its own column names,
# also when it runs another statement's cached plan.
#
# THE CLASS
#
# Two statements that differ only in their variable names share one cached
# plan, whose items carry the first statement's column names.  Renaming
# them on a cache hit by string matching against the first statement's
# variables goes wrong: an explicit alias equal to one is renamed
# (`RETURN q.k AS p` after `RETURN p.k AS p` answers column q), a name
# holding one anywhere but the front is not (`count(q)` answers count(p)),
# and an aggregating RETURN or RETURN * keeps the first statement's names
# outright.  So the names come from the new statement's own tree.
#
# WHAT IT CHECKS
#
#   1. cypher_planner.c: a RETURN's Project items and its Aggregate's
#      grouping and aggregate items are named only by
#      cypher_return_item_column, which cypher_statement_columns also uses.
#   2. cypher_query.c: a structural hit names its columns from the new
#      statement's tree (cypher_build_column_overrides gets the AST and
#      calls cypher_statement_columns for a Project and an Aggregate, the
#      variable remap for RETURN *), and compares no name with a cached one.
#   3. The override builder and the row writer find the naming node the
#      same way (result_column_node), and the writer applies an override in
#      each of its branches: a Project's items, an Aggregate's, RETURN *.
#
# The regress test plexaridb_plan_cache runs statement pairs in one
# session, in both orders, and compares each with the statement run alone.
# Exit 0 when clean, 1 otherwise.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

PL="${1:-src/query/cypher/cypher_planner.c}"
QU="${2:-src/query/cypher/cypher_query.c}"

python3 - "$PL" "$QU" <<'PY'
import re, sys

PL, QU = sys.argv[1:3]
bad = []

def load(path):
    raw = open(path, encoding="utf-8").read()
    return re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)),
                  raw, flags=re.S)

def body(code, name):
    for m in re.finditer(r"^" + re.escape(name) + r"\(", code, re.M):
        brace = code.find("{", m.end())
        semi = code.find(";", m.end())
        if brace >= 0 and (semi < 0 or brace < semi):
            break
    else:
        return ""
    i = code.index("{", m.end())
    depth = 0
    for j in range(i, len(code)):
        if code[j] == "{":
            depth += 1
        elif code[j] == "}":
            depth -= 1
            if depth == 0:
                return code[i:j + 1]
    return ""

pl, qu = load(PL), load(QU)

# ---- 1. the planner names a RETURN one way --------------------------------
for pat, what in [
        (r"proj->items\[i\]\.alias\s*=\s*cypher_return_item_column\(ri,\s*false\)",
         "a RETURN's Project items"),
        (r"agg->agg_items\[agg->agg_count\]\.alias\s*=\s*\n?\s*cypher_return_item_column\(ri,\s*true\)",
         "an aggregating RETURN's aggregate items"),
        (r"agg->group_keys\[agg->group_count\]\.alias\s*=\s*\n?\s*cypher_return_item_column\(ri,\s*true\)",
         "an aggregating RETURN's grouping items")]:
    if not re.search(pat, pl):
        bad.append(f"{PL}: {what} are not named by cypher_return_item_column")
sc = body(pl, "cypher_statement_columns")
if not sc:
    bad.append(f"{PL}: cypher_statement_columns not found")
elif "cypher_return_item_column(" not in sc or "expr_is_aggregate(" not in sc:
    bad.append(f"{PL}: cypher_statement_columns does not name as the planner "
               f"does (cypher_return_item_column, grouping items before aggregates)")

# ---- 2. a hit names its columns from the new statement --------------------
ov = body(qu, "cypher_build_column_overrides")
if not ov:
    bad.append(f"{QU}: cypher_build_column_overrides not found")
else:
    if len(re.findall(r"cypher_statement_columns\(ast,", ov)) < 2:
        bad.append(f"{QU}: a hit's Project or Aggregate columns are not named "
                   f"from the new statement (cypher_statement_columns)")
    if "cypher_remap_var_table(" not in ov:
        bad.append(f"{QU}: a hit's RETURN * columns are not the new statement's variables")
    if re.search(r"\bstr(n)?cmp\s*\(", ov):
        bad.append(f"{QU}: cypher_build_column_overrides compares names -- a "
                   f"column is named from the statement, not by renaming")
if not re.search(r"cypher_build_column_overrides\(\s*plan,\s*cached,\s*ast,", qu):
    bad.append(f"{QU}: the structural hit does not hand the new statement's tree "
               f"to cypher_build_column_overrides")

# ---- 3. one walk, and the writer applies every override --------------------
if "result_column_node(plan)" not in ov:
    bad.append(f"{QU}: cypher_build_column_overrides does not find its node "
               f"through result_column_node")
rc = body(qu, "row_collect_columns")
if "result_column_node(plan)" not in rc:
    bad.append(f"{QU}: row_collect_columns does not find its node through "
               f"result_column_node")
if not re.search(r"col_overrides\[i\]\s*!=\s*NULL\)\s*\n?\s*\?\s*col_overrides\[i\]", rc):
    bad.append(f"{QU}: row_collect_columns ignores an override for RETURN *")
if len(re.findall(r"col_overrides\[n\]\s*!=\s*NULL\)\s*\n\s*cols\[n\]\.name\s*=\s*col_overrides\[n\]", rc)) < 2:
    bad.append(f"{QU}: row_collect_columns ignores an override for an "
               f"Aggregate's grouping or aggregate items")
if not re.search(r"col_overrides\[i\]\s*!=\s*NULL\)\s*\n\s*cols\[n\]\.name\s*=\s*col_overrides\[i\]", rc):
    bad.append(f"{QU}: row_collect_columns ignores an override for a Project's items")

if bad:
    print("check-column-names: a statement can answer under another statement's column names:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-column-names: every column is named from its own statement, cached plan or not")
PY
