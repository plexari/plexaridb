#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
# check-store-projection-gate.sh -- no graph read escapes a graph
# projection's restriction.
#
# THE CLASS
#
# pdb_gds_run runs an algorithm on a projection that is not the whole graph
# by setting a restriction (plexaridb.h, pdb_gds_projection_in_force): the
# scope functions pdb_scope_clause and pdb_scope_join then admit only the
# projection's node and edge ids.  A read that does not go through them
# answers for the whole graph: the graph store, which holds every row and
# knows no projection, and a reader that leaves its scope out on the
# junction fast path's proof that every row is visible.
#
# THE RULE
#
#   1. Every store-answer gate (GATES below) reads pdb_gds_projection_in_force
#      and so declines while a restriction is set.
#   2. Only plexaridb.c assigns pdb_gds_projection_in_force.
#   3. Outside the Cypher engine (src/query), plexaridb.c and graph_store.c,
#      no C file calls pdb_use_junction_fastpath(): a reader asks
#      pdb_scope_elidable(), which is false while a restriction is set.
#      The Cypher engine never sees the restriction (rule 4), and
#      graph_store.c's uses are behind the gates of rule 1.
#   4. The Cypher engine scopes through pdb_scope_clause_membership, never
#      pdb_scope_clause or pdb_scope_join, so a Cypher statement run while a
#      restriction is set does not inherit it.
#   5. The files whose readers pdb_gds_run's algorithms reach (READERS)
#      keep no plan from one call to the next -- no SPI_keepplan, no
#      SPI_saveplan, no static SPIPlanPtr -- and do not scope through
#      pdb_scope_clause_param: a plan kept from a call without the
#      restriction would run without it, and the parameterized form never
#      carries it.  Each plan is prepared from text built while the call's
#      restriction is set, and freed with its SPI connection.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

python3 - <<'PY'
import re
import subprocess
import sys

GATES = {
    "src/engine/csr/graph_store.c": [
        "graph_store_ensure_loaded", "graph_store_is_loaded",
        "graph_store_snapshot_graph", "graph_store_edge_overlay_ready",
        "graph_store_node_epoch_fresh", "gs_etouched_use",
    ],
    "src/engine/storage/graphview.c": ["graphview_default"],
    "src/query/cypher/cypher_exec_traverse.c": [
        "fused_csr_edges_eligible", "fused_csr_edges_overlayable",
    ],
}
FLAG = "pdb_gds_projection_in_force"
READERS = [
    "src/engine/storage/graph_analytics.c",
    "src/engine/storage/graphview.c",
    "src/engine/algorithms/centrality/article_rank.c",
    "src/engine/algorithms/centrality/eigenvector_centrality.c",
    "src/engine/algorithms/centrality/harmonic_centrality.c",
    "src/engine/algorithms/community/louvain.c",
    "src/engine/algorithms/community/leiden.c",
    "src/engine/algorithms/community/label_propagation.c",
    "src/engine/algorithms/structure/connected_components.c",
    "src/engine/algorithms/structure/strongly_connected_components.c",
    "src/engine/algorithms/structure/directed_adjacency.c",
    "src/engine/algorithms/structure/neighbour_source.c",
    "src/engine/algorithms/embedding/node2vec.c",
    "src/engine/algorithms/similarity/knn_graph.c",
]
problems = []


def body(text, name):
    m = re.search(r"^%s\([^;{]*\)\s*\n\{\n" % re.escape(name), text, re.M)
    if not m:
        return None
    end = text.find("\n}\n", m.end())
    return text[m.end():end]


for path, names in GATES.items():
    text = open(path).read()
    for name in names:
        b = body(text, name)
        if b is None:
            problems.append("%s: store gate %s not found" % (path, name))
        elif FLAG not in b:
            problems.append("%s: store gate %s does not read %s"
                            % (path, name, FLAG))

files = subprocess.run(["git", "ls-files", "src", "enterprise/src"],
                       capture_output=True, text=True,
                       check=True).stdout.split()
files = [f for f in files if f.endswith((".c", ".h"))]


def code(text):
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"),
                  text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


for path in files:
    try:
        text = code(open(path, errors="replace").read())
    except FileNotFoundError:
        continue
    for i, line in enumerate(text.split("\n"), 1):
        if (re.search(r"\b%s\s*=[^=]" % FLAG, line) and
                path != "src/engine/storage/plexaridb.c"):
            problems.append("%s:%d assigns %s" % (path, i, FLAG))
        if ("pdb_use_junction_fastpath()" in line and
                not path.startswith("src/query/") and
                path not in ("src/engine/storage/plexaridb.c",
                             "src/engine/csr/graph_store.c",
                             "src/include/plexaridb.h")):
            problems.append("%s:%d calls pdb_use_junction_fastpath(); a "
                            "reader asks pdb_scope_elidable()" % (path, i))
        if path.startswith("src/query/") and re.search(
                r"\bpdb_scope_(clause|join)\s*\(", line):
            problems.append("%s:%d scopes Cypher through %s, which carries "
                            "a projection's restriction; use "
                            "pdb_scope_clause_membership"
                            % (path, i, re.search(r"pdb_scope_\w+", line).group(0)))

for path in READERS:
    text = code(open(path).read())
    for i, line in enumerate(text.split("\n"), 1):
        m = re.search(r"\b(SPI_keepplan|SPI_saveplan|pdb_scope_clause_param)\s*\(", line)
        if m:
            problems.append("%s:%d calls %s; a reader of the dispatched "
                            "algorithms keeps no plan" % (path, i, m.group(1)))
        if re.search(r"^\s*static\s+SPIPlanPtr\s+\w+\s*(=|;|\[)", line):
            problems.append("%s:%d keeps a static SPIPlanPtr; a reader of the "
                            "dispatched algorithms keeps no plan" % (path, i))

if problems:
    for p in problems:
        print("check-store-projection-gate: " + p)
    sys.exit(1)
print("check-store-projection-gate: every store gate declines under a "
      "projection's restriction, and no reader skips the scope functions")
PY
