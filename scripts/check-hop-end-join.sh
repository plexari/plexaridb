#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-hop-end-join.sh -- a counting shape judges a relationship by its
# ends whenever a row can be outside the graph.
#
# THE CLASS
#
# A relationship is in a graph only when both its ends are.  Its own
# membership bit (pdb_edges.in_default for the default graph) is a stored
# copy of that rule which every supported writer keeps true, but a trusted
# session can take a node out of the default graph with a raw UPDATE of
# the node's bit and leave its relationships' bits set; the departure
# marker (pdb_default_graph_partial) then records that rows have left.  A
# reader that reads pdb_edges and counts, ranks or walks what it finds
# without joining the far end then counts relationships of a node that
# MATCH (n) no longer returns, while the shapes that join both ends do not:
# one graph, two answers.  The same holds under row security, which hides
# a node but not its relationships.
#
# THE RULE
#
#   1. cypher_hop_end_join_required() (src/query/cypher/cypher_exec_helpers.c)
#      returns exactly !pdb_use_junction_fastpath(): the end join may be
#      left out only while the catalog proves every row is in the default
#      graph and no policy hides a row.
#   2. A relationship-count emitter -- a C function in src/query/cypher/
#      whose string literals hold a count( and a read of pdb_edges
#      (FROM or JOIN pdb_edges, or the store's pdb_csr_expand) -- calls
#      cypher_hop_end_join_required(), or declines unless the junction fast
#      path holds (its text tests !pdb_use_junction_fastpath() or
#      pdb_ctx_default_graph), or is listed in EXEMPT with the reason it
#      needs no end join.
#   3. The readers in REQUIRED feed counts and walks without writing a
#      count themselves; each calls cypher_hop_end_join_required().
#
#   A listed function that no longer exists fails, so the lists cannot
#   outlive their cases.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import sys
from pathlib import Path

HELPER = "cypher_hop_end_join_required"

# "file:function" -> why it counts relationships with no end join
EXEMPT = {
    "src/query/cypher/cypher_exec.c:exec_call":
        "its counts are of locks and catalog rows; its one relationship read "
        "lists label and type triples for the schema procedures and counts none",
    "src/query/cypher/cypher_exec_agg.c:build_tree_pushdown_sql_csr":
        "runs only when agg_csr_topo_usable admits it, and that declines "
        "while the end join is required",
    "src/query/cypher/cypher_exec_agg.c:try_aggregate_tree_pushdown":
        "its heap emission joins every hop's far end with its membership and "
        "scope; its store emission is build_tree_pushdown_sql_csr",
    "src/query/cypher/cypher_exec_agg.c:try_dst_grouped_pushdown":
        "it always joins the far end, whose properties it groups by, with its "
        "membership and scope; its sources are rows a scoped scan returned",
    "src/query/cypher/cypher_exec_traverse.c:bound_list_edges_admit":
        "checks relationships an earlier clause bound, which reached the row "
        "through a read that judged their ends",
}

# "file:function" -> what it feeds
REQUIRED = {
    "src/query/cypher/cypher_exec_traverse.c:dfs_fetch_neighbors_spi":
        "the variable-length walk's neighbours, read one node at a time",
    "src/query/cypher/cypher_exec_agg.c:agg_csr_topo_usable":
        "the gate of the aggregate tree's store expansion, which answers by a "
        "relationship's own bit",
    "src/query/cypher/cypher_exec_agg.c:try_count_match_pushdown":
        "a count over one hop as one SQL join",
    "src/query/cypher/cypher_exec_agg.c:try_aggregate_pushdown":
        "a grouped count over one hop",
    "src/query/cypher/cypher_exec_agg.c:try_topn_degree_pushdown":
        "the top-k degree count",
    "src/query/cypher/cypher_exec.c:exec_analyze_graph":
        "ANALYZE GRAPH's relationship count, beside the nodes it counts",
    "src/query/cypher/cypher_func.c:func_apoc_scoped":
        "a node's degree and a relationship's ends, by id",
}

errors = []


def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def functions(path):
    """(name, line, body) for each top-level function definition."""
    lines = strip_comments(path.read_text()).split("\n")
    out = []
    depth = 0
    cand = None
    name = None
    start = 0
    body = []
    for i, line in enumerate(lines):
        if depth == 0:
            m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\(", line)
            if m:
                cand = (m.group(1), i + 1)
        opens = line.count("{")
        closes = line.count("}")
        if depth == 0 and opens > 0 and cand is not None and name is None:
            name, start = cand
            body = []
        if name is not None:
            body.append(line)
        depth += opens - closes
        if depth == 0 and name is not None and closes > 0:
            out.append((name, start, "\n".join(body)))
            name = None
            cand = None
    return out


def literals(body):
    return " ".join(re.findall(r'"((?:[^"\\]|\\.)*)"', body))


# 1. the helper's answer
helpers = Path("src/query/cypher/cypher_exec_helpers.c")
found = {n: b for n, _, b in functions(helpers)}
if HELPER not in found:
    errors.append(f"{helpers}: {HELPER} is not defined")
else:
    stmts = re.sub(r"\s+", " ", found[HELPER].split("{", 1)[1].rsplit("}", 1)[0]).strip()
    if stmts != "return !pdb_use_junction_fastpath();":
        errors.append(f"{helpers}: {HELPER} must return exactly "
                      f"!pdb_use_junction_fastpath(), found: {stmts}")

# 2 and 3
seen = set()
for path in sorted(Path("src/query/cypher").glob("*.c")):
    for name, line, body in functions(path):
        key = f"{path}:{name}"
        lit = literals(body)
        calls = re.search(rf"\b{HELPER}\s*\(\s*\)", body) is not None
        if key in REQUIRED:
            seen.add(key)
            if not calls:
                errors.append(f"{key} (line {line}): {REQUIRED[key]} does not call {HELPER}()")
            continue
        counts = re.search(r"count\s*\(", lit, re.I) is not None
        reads = re.search(r"\b(FROM|JOIN)\s+pdb_edges\b|pdb_csr_expand\s*\(", lit) is not None
        if not (counts and reads):
            continue
        if key in EXEMPT:
            seen.add(key)
            continue
        gated = ("!pdb_use_junction_fastpath()" in body or "pdb_ctx_default_graph(" in body)
        if not (calls or gated):
            errors.append(f"{key} (line {line}): counts relationships it reads from "
                          f"pdb_edges without {HELPER}() and without declining unless "
                          f"the junction fast path holds")

for key in list(EXEMPT) + list(REQUIRED):
    if key not in seen:
        errors.append(f"{key}: listed, but no such relationship-count emitter or reader")

if errors:
    print("check-hop-end-join: FAILED")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"check-hop-end-join: OK -- {len(seen)} listed functions, the helper pinned")
PY
