#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-bulk-load-optional-columns.sh — every source column the bulk
# loader documents as optional is optional, and a test leaves it out.
#
# pdb_graph_bulk_load reads its two source queries' columns by name.  Its
# COMMENT lists, for each query, the required columns and, in brackets,
# the optional ones.  This gate holds three lists to that one:
#
#   1. The loader's own column table for the query (the VALUES list that
#      builds its select list) names every documented column, and marks
#      as required exactly the columns the COMMENT puts outside the
#      brackets.  A column the COMMENT calls optional but the loader reads
#      unconditionally fails when a query leaves it out.
#   2. test/sql/plexaridb_graph_bulk_load.sql has a case that leaves each
#      optional column out on its own, and one that leaves them all out
#      (the gbl_opt_node_cases and gbl_opt_edge_cases tables).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re, sys

SQL = "sql/extension/008_extended_functions.sql"
TEST = "test/sql/plexaridb_graph_bulk_load.sql"
src = open(SQL, encoding="utf-8").read()
test = open(TEST, encoding="utf-8").read()
problems = []

m = re.search(r"COMMENT ON FUNCTION pdb_graph_bulk_load\(.*?\) IS\s*'(.*?)';\n", src, re.S)
if not m:
    print(f"FAIL: {SQL} has no COMMENT ON FUNCTION pdb_graph_bulk_load")
    sys.exit(1)
comment = m.group(1)


def documented(query):
    """(required, optional) column lists the COMMENT gives for a query."""
    q = re.search(r"%s:[^\n]*?SELECT ([^\[\n]*?)\s*\[,\s*([^\]]*)\] FROM" % query, comment)
    if not q:
        problems.append(f"the COMMENT gives no column list for {query}")
        return [], []
    split = lambda s: [c.strip() for c in s.split(",") if c.strip()]
    return split(q.group(1)), split(q.group(2))


body = src[src.index("CREATE OR REPLACE FUNCTION pdb_graph_bulk_load("):m.start()]


def loader_table(first, has_required):
    """The loader's column table that starts with the given column."""
    if has_required:
        pat = r"FROM \(VALUES (\(1, '%s'.*?)\)\s*AS c\(ord, name, typ, required\)" % first
        rows = re.findall(r"\(\d+, '(\w+)', '[\w\[\]]+', (true|false)\)",
                          (re.search(pat, body, re.S) or [None, ""])[1] + ")")
        return {n: r == "true" for n, r in rows}
    pat = r"FROM \(VALUES (\(1, '%s'.*?)\)\s*AS c\(ord, name, typ\)" % first
    rows = re.findall(r"\(\d+, '(\w+)', '[\w\[\]]+'\)",
                      (re.search(pat, body, re.S) or [None, ""])[1] + ")")
    return {n: n == first for n in rows}


def test_cases(table):
    mm = re.search(r"INSERT INTO %s VALUES(.*?);" % table, test, re.S)
    if not mm:
        problems.append(f"{TEST} has no {table} rows")
        return []
    return [re.findall(r"'(\w+)'", a) for a in re.findall(r"ARRAY\[([^\]]*)\]", mm.group(1))]


for query, first, has_required, table in (
        ("nodes_query", "node_id", False, "gbl_opt_node_cases"),
        ("edges_query", "from_node", True, "gbl_opt_edge_cases")):
    required, optional = documented(query)
    loader = loader_table(first, has_required)
    if not loader:
        problems.append(f"{SQL}: no column table for {query} in pdb_graph_bulk_load")
        continue
    for c in required + optional:
        if c not in loader:
            problems.append(f"{query}: the COMMENT documents {c}, which the loader does not read")
    for c, req in loader.items():
        if c not in required + optional:
            problems.append(f"{query}: the loader reads {c}, which the COMMENT does not document")
        elif req != (c in required):
            problems.append(f"{query}: the COMMENT calls {c} {'required' if c in required else 'optional'}, "
                            f"the loader treats it as {'required' if req else 'optional'}")
    cases = test_cases(table)
    for c in optional:
        if [c] not in cases:
            problems.append(f"{query}: no test case in {TEST} leaves {c} out on its own")
    if optional and not any(sorted(x) == sorted(optional) for x in cases):
        problems.append(f"{query}: no test case in {TEST} leaves every optional column out")

if problems:
    for p in problems:
        print("FAIL: pdb_graph_bulk_load " + p)
    print("      The COMMENT's bracketed columns are optional: the loader supplies a")
    print("      default for each, and a test leaves each out (alone and all together).")
    sys.exit(1)
print("OK: every optional bulk-load column is optional in the loader and left out by a test.")
PY
