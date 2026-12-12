#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-snapshot-graph.sh — a whole-graph reader on a graph taking writes
# reads its snapshot, and all of it through one thing.
#
# THE CLASS
#
# Whole-graph readers list the base's nodes and walk its adjacency, which
# answers only while nothing was written since the build.  The snapshot graph
# lays the snapshot's changes over the base, but only for a reader that reads
# everything through it: a reader that took the view and then asked the store
# directly would mix the snapshot's runs with a base the snapshot need not
# see, and answer quietly wrong.  A relaxed base predicate would do the same
# to every reader at once.
#
# WHAT IT FLAGS
#
#  1. a function that calls graphview_default() and reads store adjacency or
#     the node list raw;
#  2. graphview_default not asking row security first, then
#     graph_store_answers_snapshot, then the snapshot graph;
#  3. graph_store_answers_snapshot losing a condition: the delta, staging,
#     segments, the node epoch, or the snapshot floor;
#  4. graph_store_snapshot_graph losing a decline: the switch, row security,
#     a statement scope, a standby, the floor, overlayability, an edge type
#     the base cannot name; or its cached graph being taken without checking
#     the snapshot, the staging, the base and the scope;
#  5. a run not coming from graph_store_rows_for_node through gs_scope_admits;
#  6. a compute loop reading gs.offsets in place of gs_raw_run;
#  7. an algorithm gate that takes the graph and does not hand it to its
#     compute and its id list;
#  8. a helper walk refusing on a node written since the build while a snapshot
#     graph could answer: pdb_friends_within and pdb_find_shortest_path walk it,
#     and only gs_walk_graph refuses, when there is none.
#
# scripts/check-rule-teeth.sh holds it to these.
# Pass a repository root to check another tree (the teeth do).
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 - <<'PY'
import glob, re, sys

fails = []
FN = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)\s*\(', re.M)
RAW = re.compile(r'\bgraph_store_(?:get_neighbors|get_all_nodes|node_count|total_neighbors'
                 r'|get_typed_neighbors|get_directed_neighbors|node_index)\s*\(|\bgs\.[a-z_]+')


def functions(text):
    pos = [(m.start(), m.group(1)) for m in FN.finditer(text)]
    pos.append((len(text), None))
    return [(n, text[a:b]) for (a, n), (b, _) in zip(pos, pos[1:])]


def body_of(text, name):
    """The function's code, its comments removed: a comment naming a call
    is not the call."""
    for n, b in functions(text):
        if n == name:
            return re.sub(r'/\*.*?\*/|//[^\n]*', ' ', b, flags=re.S)
    return None


for path in glob.glob('src/engine/**/*.c', recursive=True) + glob.glob('src/query/**/*.c', recursive=True):
    text = open(path, encoding='utf-8', errors='replace').read()
    if 'graphview_default()' not in text or path.endswith('storage/graphview.c'):
        continue
    for name, body in functions(text):
        if 'graphview_default()' in body and RAW.search(body):
            fails.append(f"{path}: {name} takes the default view and reads the store raw "
                         f"({RAW.search(body).group(0).strip()}): it would mix the snapshot's "
                         "runs with the base's")

gv = open('src/engine/storage/graphview.c').read()
b = body_of(gv, 'graphview_default') or ''
order = ['pdb_row_security_restricts()', 'graph_store_answers_snapshot()', 'graph_store_snapshot_graph()']
at = [b.find(x) for x in order]
if -1 in at or at != sorted(at):
    fails.append("graphview_default: must ask row security, then the base, then the snapshot graph")

gs = open('src/engine/csr/graph_store.c').read()
b = body_of(gs, 'graph_store_answers_snapshot') or ''
for need in ['graph_store_delta_count() != 0', 'graph_store_staged_count() != 0',
             'graph_store_segments_pending() != 0', 'graph_store_node_epoch_fresh()',
             'gs.loaded_build_time >= snapshot_floor']:
    if need not in b:
        fails.append(f"graph_store_answers_snapshot: lost {need}: it says the base ALONE "
                     "answers; relax nothing here, every other reader of it depends on that")

b = body_of(gs, 'graph_store_snapshot_graph') or ''
for need in ['plexaridb_snapshot_graph', 'pdb_row_security_restricts()', 'pdb_cypher_scope_in_force',
             'RecoveryInProgress()', 'gs.loaded_build_time >= snapshot_floor',
             'graph_store_delta_edges_overlayable()', 'gs_et.unknown_type', 'gs_et.over_cap']:
    if need not in b:
        fails.append(f"graph_store_snapshot_graph: lost the decline on {need}")
for need in ['gs_sg->xmin == snap->xmin', 'gs_sg->curcid == snap->curcid',
             'snapXactCompletionCount', 'gs_sg->staged == gs_staged_count',
             'gs_sg->staged_gen == gs_staged_gen', 'gs_sg->build_time == gs.loaded_build_time',
             'gs_sg->scope_gid == sc->gid', 'gs_sg->user == GetUserId()']:
    if need not in b:
        fails.append(f"graph_store_snapshot_graph: the cached graph is taken without {need}")

b = body_of(gs, 'gs_snapshot_graph_build') or ''
for need in ['graph_store_rows_for_node(', 'gs_scope_admits(', 'graph_store_pin()']:
    if need not in b:
        fails.append(f"gs_snapshot_graph_build: lost {need}")

# PageRank's loops are gs_pagerank_gds's; the store's filtered PageRank
# runs them over the base alone, for a caller whose base answers its
# snapshot (graph_analytics.c asks graph_store_answers_snapshot first)
if 'gs_pagerank_gds(g, true,' not in (body_of(gs, 'graph_store_pagerank_compute_gds') or ''):
    fails.append("graph_store_pagerank_compute_gds: does not run gs_pagerank_gds on its graph")
for name in ['gs_pagerank_gds', 'graph_store_closeness_compute',
             'graph_store_betweenness_compute_sampled', 'graph_store_triangle_count_typed']:
    b = body_of(gs, name) or ''
    if 'gs_raw_run(' not in b:
        fails.append(f"{name}: does not read its runs through gs_raw_run")
    if 'gs.offsets[' in b:
        fails.append(f"{name}: reads gs.offsets directly: a touched node's run would be the base's")

for name in ['pdb_friends_within', 'pdb_find_shortest_path64']:
    b = body_of(gs, name) or ''
    if 'gs_sg_walk_typed(gs_walk_graph(' not in b:
        fails.append(f"{name}: does not walk the snapshot graph where the base cannot")
if gs.count('a node written since the build is in the walk') != 1:
    fails.append("graph_store.c: a helper refuses on a pending node outside gs_walk_graph")

ga = open('src/engine/storage/graph_analytics.c').read()
for name, call in [('pdb_pagerank_stream', 'graph_store_pagerank_compute_gds(sg,'),
                   ('pdb_betweenness_centrality', 'graph_store_betweenness_compute_sampled(sg,'),
                   ('pdb_closeness_centrality', 'graph_store_closeness_compute(sg,')]:
    if call not in ga:
        fails.append(f"graph_analytics.c: {call} missing: the gate took a graph and does not use it")
if ga.count('graph_store_sg_index_ids(sg,') != 3:
    fails.append("graph_analytics.c: an algorithm lists the base's ids in place of its graph's")
if 'graph_store_triangle_count_typed(sg,' not in ga:
    fails.append("graph_analytics.c: the triangle count does not read its graph")

if fails:
    print("check-snapshot-graph: a whole-graph reader may not read its snapshot:")
    for f in fails:
        print("  " + f)
    sys.exit(1)
print("check-snapshot-graph: ok")
PY
