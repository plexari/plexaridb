#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-parity.sh -- every whole-graph function with a store path has
# a parity case.
#
# THE CLASS
#
# A whole-graph function with a store path and an SQL path can disagree
# between them: a score normalised on one path and on the Neo4j Graph Data
# Science scale on the other, a graph read undirected on one and directed
# on the other, parallel relationships and self-relationships counted
# differently.  Which path answers depends on whether a store was built
# and on whether anything was written since (check-store-snapshot-gate.sh),
# so a disagreement makes the same call on the same graph change value
# after an unrelated write.
#
# THE RULE
#
# A SQL function (sql/extension) whose C function in
# src/engine/storage/graph_analytics.c or src/engine/csr/graph_store.c
# chooses between the store and SQL -- it calls
# graph_store_answers_snapshot() or graphview_default() itself -- is named
# in the parity view of test/sql/plexaridb_algorithms.sql (the "Store and
# SQL paths agree (parity)" section, parity_rows), which runs it on both
# paths on two graphs and requires the same rows.  So is every function in
# ALSO_REQUIRED, with its reason.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import os, re, subprocess, sys

root = sys.argv[1]
bad = []


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()


def strip_c(s):
    return re.sub(r"/\*.*?\*/|//[^\n]*", " ", s, flags=re.S)


def body(t, name):
    m = re.search(r"^" + name + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if not m:
        return None
    i, depth = m.end(), 1
    while i < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[i], 0)
        i += 1
    return t[m.end():i]


ALSO_REQUIRED = {
    "pdb_graph_store_pagerank": "answers as pdb_pagerank does, on either path",
    "pdb_hyperedge_detect": "src/engine/storage/hypergraph.c: hyper_load_graph chooses between the store and SQL",
    "pdb_hypergraph_degree": "src/engine/storage/hypergraph.c: hyper_load_graph chooses between the store and SQL",
}
SOURCES = ["src/engine/storage/graph_analytics.c", "src/engine/csr/graph_store.c"]
TEST = "test/sql/plexaridb_algorithms.sql"

# SQL name -> C symbol
sql_files = sorted(f for f in os.listdir(os.path.join(root, "sql/extension")) if f.endswith(".sql"))
c_of = {}
for f in sql_files:
    t = re.sub(r"--[^\n]*", " ", read("sql/extension/" + f))
    for m in re.finditer(r"CREATE OR REPLACE FUNCTION (\w+)\s*\([^;]*?AS\s+'MODULE_PATHNAME'\s*,\s*'(\w+)'", t, re.S):
        c_of.setdefault(m.group(1), m.group(2))

c_text = {rel: strip_c(read(rel)) for rel in SOURCES}
required = dict(ALSO_REQUIRED)
for sql_name, csym in c_of.items():
    for rel, t in c_text.items():
        b = body(t, csym)
        if b is None:
            continue
        if "graph_store_answers_snapshot()" in b or "graphview_default()" in b:
            required[sql_name] = f"{rel}: {csym} chooses between the store and SQL"
if len(required) < 9:
    bad.append(f"found {len(required)} functions with a store path; expected at least 9 "
               "(a rename? update this check)")

t = read(TEST)
start = t.find("-- Store and SQL paths agree (parity)")
end = t.find("DROP VIEW parity_rows;", start)
section = t[start:end] if start >= 0 and end > start else ""
if not section:
    bad.append(f"{TEST}: no parity section (\"Store and SQL paths agree (parity)\" .. DROP VIEW parity_rows)")
view = re.search(r"CREATE TEMP VIEW parity_rows AS(.*?);\n", section, re.S)
view_text = view.group(1) if view else ""
for name, why in sorted(required.items()):
    if not re.search(r"\b" + name + r"\s*\(", view_text):
        bad.append(f"{TEST}: {name} has no parity case in parity_rows ({why})")
for g in ("graph 1", "graph 2"):
    if f"'{g}'" not in section or not re.search(r"same_on_both_paths\s+FROM parity_cases WHERE graph = '"
                                                + g + "'", section):
        bad.append(f"{TEST}: the parity section must compare both paths on {g}")
if section.count("pdb_tam_node_scans() - :p413_n0 AS store_path_node_scans") < 2:
    bad.append(f"{TEST}: the parity section must show the store path scanned no table, on each graph")

if bad:
    print("check-store-parity: a whole-graph function's store path is not held to its SQL path:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-store-parity: OK ({len(required)} functions with a store path, each with a parity case)")
PY
