#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-algo-per-node-sql.sh -- graph algorithms that build a query per node.
#
# THE CLASS
#
# An algorithm that reads a node's neighbours with SQL text built around
# that one node's id (WHERE e.from_node = <id>), planned and run once per
# node, turns a walk over the graph into one planned query per node.  On
# the SQL path (a named graph, row security, no built store) a k-core, a
# colouring or a centrality then costs a plan and an execution for every
# node, and a shortest path pays a plan for every node it visits.
#
# THE RULE
#
# In the graph algorithms -- src/engine/algorithms/ and the storage files
# in STORAGE_ALGO below -- no string literal holds SQL keyed on a node id
# (from_node, to_node, node_id, source_id or target_id) either formatted
# into it (= INT64_FORMAT / %ld / %lld) or as a parameter (= $1) in a
# function that runs it with SPI_execute_with_args, planned on every call.
# A function that prepares its plan once (SPI_prepare...) passes.  The
# exceptions are the functions listed in ALLOWED below with why one query
# per call is their shape: a score of one pair, a lookup of one node, a walk
# whose length the caller bounds.  Neighbour reads go through
# pdb_neighbours.h: the graph read once (PDB_NBR_WHOLE) or one keyed read on
# a plan prepared once (PDB_NBR_KEYED).
#
# Pass a repository root to check another tree.

set -euo pipefail
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root"

# storage files that hold graph algorithms or their neighbour reads
STORAGE_ALGO="src/engine/storage/graph_analytics.c src/engine/storage/graph_projection.c"

# shellcheck disable=SC2086
git ls-files 'src/engine/algorithms/*.c' $STORAGE_ALGO | python3 -c '
import re, sys

# (file, function) -> why one query per call is that function'"'"'s shape
ALLOWED = {
    ("src/engine/algorithms/apoc/apoc_path.c", "do_bfs"):
        "one query per BFS level, the frontier in it, not one per node; the caller bounds the depth",
    ("src/engine/algorithms/embedding/hybrid_search.c", "pdb_semantic_expand"):
        "the start node'"'"'s own embedding, read once per call",
    ("src/engine/algorithms/similarity/adamic_adar.c", "get_degree"):
        "a common neighbour'"'"'s degree for one pair'"'"'s score: bounded by the pair'"'"'s degrees",
    ("src/engine/algorithms/similarity/adamic_adar.c", "get_neighbors"):
        "a node of the pair, or of the caller'"'"'s array in the _pairs form, read once; pairs scored in memory",
    ("src/engine/algorithms/similarity/common_neighbors.c", "get_neighbors"):
        "a node of the pair, or of the caller'"'"'s array in the _pairs form, read once; pairs scored in memory",
    ("src/engine/algorithms/similarity/cosine_similarity.c", "get_neighbor_vector"):
        "one of the two nodes compared",
    ("src/engine/algorithms/similarity/jaccard_similarity.c", "get_neighbors"):
        "a node of the pair, or of the caller'"'"'s array in the _pairs form, read once; pairs scored in memory",
    ("src/engine/algorithms/similarity/preferential_attachment.c", "get_degree"):
        "a node of the pair, or of the caller'"'"'s array in the _pairs form, read once",
    ("src/engine/algorithms/similarity/resource_allocation.c", "get_degree"):
        "a common neighbour'"'"'s degree for one pair'"'"'s score: bounded by the pair'"'"'s degrees",
    ("src/engine/algorithms/similarity/resource_allocation.c", "get_neighbors"):
        "a node of the pair, or of the caller'"'"'s array in the _pairs form, read once; pairs scored in memory",
    ("src/engine/algorithms/structure/connected_components.c", "pdb_wcc_add_node"):
        "an incremental update of the one node given",
    ("src/engine/algorithms/structure/connected_components.c", "pdb_wcc_add_edge"):
        "an incremental update of the one edge given",
    ("src/engine/algorithms/structure/connected_components.c", "pdb_wcc_lookup"):
        "a lookup of the one node given",
    ("src/engine/algorithms/traversal/graph_traversal.c", "node_exists"):
        "the start or target node'"'"'s existence, read once or twice per call",
    ("src/engine/algorithms/traversal/graph_traversal_filtered.c", "pdb_bfs_filtered_pg"):
        "the start node'"'"'s existence and label, read once per call",
    ("src/engine/algorithms/traversal/graph_traversal_filtered.c", "pdb_dfs_filtered_pg"):
        "the start node'"'"'s existence and label, read once per call",
}

FUNC = re.compile(r"^(?:static\s+)?(?:inline\s+)?[A-Za-z_][\w\s\*]*?\b(\w+)\s*\(([^;{]*)\)\s*\{", re.M)
KEYED = re.compile(r"\"[^\"\n]*\b(?:from_node|to_node|node_id|source_id|target_id)\s*=\s*(?:\"\s*INT64_FORMAT|%l?ld|%lld)")
PARAM = re.compile(r"\"[^\"\n]*\b(?:from_node|to_node|node_id|source_id|target_id)\s*=\s*\$[0-9]")
ATTR = re.compile(r"__attribute__\s*\(\([^()]*(?:\([^()]*\)[^()]*)*\)\)")
COMMENT = re.compile(r"/\*.*?\*/|//[^\n]*", re.S)

def blank(m):
    return re.sub(r"[^\n]", " ", m.group(0))

bad = []
used = set()
for path in sys.stdin.read().split():
    src = COMMENT.sub(blank, open(path, encoding="utf-8", errors="replace").read())
    src = ATTR.sub(blank, src)
    funcs = [(m.start(), m.group(1)) for m in FUNC.finditer(src)
             if m.group(1) not in ("if", "for", "while", "switch", "return", "sizeof")]
    seen = set()
    spans = {}
    for i, (start, name) in enumerate(funcs):
        end = funcs[i + 1][0] if i + 1 < len(funcs) else len(src)
        spans[start] = src[start:end]
    def per_call(m):
        if KEYED.match(src, m.start()):
            return True
        body = spans.get(owner_start(m.start()), "")
        return "SPI_execute_with_args" in body and "SPI_prepare" not in body
    def owner_start(pos):
        found = None
        for start, name in funcs:
            if start <= pos:
                found = start
            else:
                break
        return found
    hits = sorted(list(KEYED.finditer(src)) + list(PARAM.finditer(src)), key=lambda m: m.start())
    for k in hits:
        if not per_call(k):
            continue
        owner = None
        for start, name in funcs:
            if start <= k.start():
                owner = name
            else:
                break
        key = (path, owner)
        if key in ALLOWED:
            used.add(key)
            continue
        if key in seen:
            continue
        seen.add(key)
        line = src.count("\n", 0, k.start()) + 1
        bad.append(f"{path}:{line}: {owner} builds a query keyed on one node id: "
                   "read neighbours through pdb_neighbours.h, or list the function in ALLOWED with why")

stale = sorted(set(ALLOWED) - used)
if bad or stale:
    print("check-algo-per-node-sql: a query built per node in a graph algorithm:")
    for b in bad:
        print("  " + b)
    for path, fn in stale:
        print(f"  ALLOWED lists {path}:{fn}, which no longer builds one: remove it")
    sys.exit(1)
print(f"check-algo-per-node-sql: OK ({len(used)} listed functions query once per call by design; "
      "no other algorithm builds a query per node)")
'
