#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Reference values for test/sql/plexaridb_algo_accuracy.sql.

The regress test compares the graph algorithms with NetworkX on three small
graphs.  NetworkX is NOT a dependency of the test or of the extension: this
script runs once, at authoring time, and prints the SQL literal blocks
(fixture rows and reference tables) that the test file embeds.  It needs
NetworkX (written against 3.6.1) only to regenerate those literals.

    python3 test/accuracy/gen_reference.py              # every block
    python3 test/accuracy/gen_reference.py karate_ref   # one block by name

Each block is a complete SQL statement printed between `-- BEGIN <name>` and
`-- END <name>` lines; the test file carries the same markers, so a block is
replaced whole.  The fixtures (node ids, labels, edges, weights) are defined
here and nowhere else: a change to a graph is made here, and the fixture rows
and the reference values are regenerated together.
"""

import sys

import networkx as nx
from networkx.algorithms.community import modularity

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# Zachary's karate club: NetworkX node i is node id KARATE_BASE + i.  The
# edges are taken unweighted (NetworkX ships interaction counts as 'weight';
# every reference below ignores them) and stored once, lower id to higher.
KARATE_BASE = 940001
KARATE_EDGE_BASE = 940001
KARATE_REVERSE_EDGE_BASE = 940101
KARATE_LABEL = "AccKarate"
KARATE_TYPE = "ACC_KNOWS"

# A weighted directed graph: the cycles 1-3-2-7 and 4-5-6, 5-8-9 joined one
# way by 2->4 and 3->4, node 10 that only points in (no path from node 1
# reaches it) and node 11 with no edges.  No two edges are antiparallel, so
# its undirected view is a simple graph with the same weights.  Weights are
# exact in float4, the weight column's type.
ROAD_BASE = 941000          # local id k is node id ROAD_BASE + k
ROAD_EDGE_BASE = 941001
ROAD_LABEL = "AccRoad"
ROAD_TYPE = "ACC_ROAD"
ROAD_NODES = list(range(1, 12))
ROAD_EDGES = [
    (1, 2, 4.0), (1, 3, 1.0), (3, 2, 2.0), (2, 4, 5.0), (3, 4, 8.0),
    (4, 5, 3.0), (5, 6, 1.0), (6, 4, 2.0), (2, 7, 3.0), (7, 1, 6.0),
    (5, 8, 2.0), (8, 9, 1.5), (9, 5, 4.0), (10, 9, 7.0), (7, 6, 9.5),
]
ROAD_SOURCE = 1
ROAD_PATH_TARGET = 9

# A disconnected undirected graph: two triangles joined by a bridge, with a
# pendant (bridges, articulation points), a path, a 4-cycle and an isolated
# node.  Distinct weights make the minimum spanning forest unique.
PARTS_BASE = 942000
PARTS_EDGE_BASE = 942001
PARTS_LABEL = "AccParts"
PARTS_TYPE = "ACC_LINK"
PARTS_NODES = list(range(1, 16))
PARTS_EDGES = [
    (1, 2, 1.5), (2, 3, 2.0), (1, 3, 3.0), (3, 4, 4.0), (4, 5, 1.0),
    (5, 6, 2.5), (4, 6, 3.5), (6, 7, 5.0),
    (8, 9, 2.0), (9, 10, 1.0),
    (11, 12, 1.0), (12, 13, 2.0), (13, 14, 3.0), (14, 11, 4.0),
]

# Node pairs scored by the link-prediction functions (NetworkX ids).
KARATE_PAIRS = [
    (0, 33), (0, 1), (5, 16), (2, 32), (23, 25), (11, 12), (4, 10),
    (8, 30), (13, 33), (26, 29), (24, 25), (16, 33),
]

# Personalized PageRank sources (NetworkX ids).
PPR_SOURCES = [0, 33]

# Katz attenuation: below 1 / (largest adjacency eigenvalue), about 0.1487 for
# the karate club, so the series converges.
KATZ_ALPHA = 0.1

# The k of the k-core whose membership is checked.
KARATE_K_CORE = 4
PARTS_K_CORE = 2

# k-shortest-path queries on the road graph (local ids): source, target, k.
KSP_QUERIES = [(1, 9, 4), (1, 6, 3), (3, 8, 3)]

# Traversal starts on the road graph (local ids): node 1 reaches both
# cycles, node 4 only the second, node 10 only what it points into.
REACH_SOURCES = [1, 4, 10]

# A* pairs on the road graph (local ids); 1 -> 11 has no path.
ASTAR_PAIRS = [(1, 9), (1, 6), (3, 10), (7, 8), (2, 2), (1, 11)]

# A write to the road graph after its store is built, read without a
# rebuild: one edge added (4 -> 1 joins the two strong components) and one
# removed (8 -> 9 breaks the cycle 5-8-9).
ROAD_DELTA_ADD = (4, 1, 5.0)
ROAD_DELTA_ADD_ID = ROAD_EDGE_BASE + len(ROAD_EDGES)
ROAD_DELTA_DEL = (8, 9)

# A directed multigraph for the centralities that follow direction: the road
# graph's edges, unweighted, plus a second 1->2 and a self-loop on 5.  Katz
# and Article Rank count a repeated relationship as often as it is stored and
# a self-loop once.  Node 11 has no relationships.
FLOW_BASE = 944000          # local id k is node id FLOW_BASE + k
FLOW_EDGE_BASE = 944001
FLOW_LABEL = "AccFlow"
FLOW_TYPE = "ACC_FLOW"
FLOW_EDGES = [(u, v) for u, v, _ in ROAD_EDGES] + [(1, 2), (5, 5)]
FLOW_KATZ_ALPHA = 0.1
FLOW_AR_DAMPING = 0.85

# The karate club again, each edge stored once but every other one
# high-to-low: a function that reads the graph undirected must find the
# same graph either way round.  MIX_ISOLATED is added late, with no edges,
# to read the same functions on a disconnected graph.
MIX_BASE = 943001           # NetworkX node i is node id MIX_BASE + i
MIX_EDGE_BASE = 943001
MIX_LABEL = "AccMix"
MIX_TYPE = "ACC_MIX"
MIX_ISOLATED = MIX_BASE + 34
MIX_SOURCE = 0              # the commute-time source


def karate():
    return nx.Graph(nx.karate_club_graph().edges())


def road_digraph():
    d = nx.DiGraph()
    d.add_nodes_from(ROAD_NODES)
    d.add_weighted_edges_from(ROAD_EDGES)
    return d


def road_delta_digraph():
    d = road_digraph()
    u, v, w = ROAD_DELTA_ADD
    d.add_edge(u, v, weight=w)
    d.remove_edge(*ROAD_DELTA_DEL)
    return d


def parts_graph():
    g = nx.Graph()
    g.add_nodes_from(PARTS_NODES)
    g.add_weighted_edges_from(PARTS_EDGES)
    return g


# ---------------------------------------------------------------------------
# Formatting
# ---------------------------------------------------------------------------

def lit(x):
    """One SQL literal; floats in repr form, which reads back exactly."""
    if x is None:
        return "NULL"
    if isinstance(x, bool):
        return "true" if x else "false"
    if isinstance(x, int):
        return str(x)
    if isinstance(x, str):
        return "'%s'" % x.replace("'", "''")
    return repr(float(x))


def rows_sql(rows, per_line=1):
    out = []
    for i in range(0, len(rows), per_line):
        out.append("    " + ", ".join(
            "(" + ", ".join(lit(c) for c in r) + ")" for r in rows[i:i + per_line]))
    return ",\n".join(out)


def ref_table(name, columns, rows, per_line=1):
    """CREATE TEMP TABLE name (columns) plus one INSERT of rows."""
    cols = ",\n".join("    %s %s" % c for c in columns)
    return ("CREATE TEMP TABLE %s (\n%s\n);\nINSERT INTO %s VALUES\n%s;"
            % (name, cols, name, rows_sql(rows, per_line)))


BLOCKS = {}


def block(fn):
    BLOCKS[fn.__name__] = fn
    return fn


# ---------------------------------------------------------------------------
# Fixture rows
# ---------------------------------------------------------------------------

def node_insert(base, first, last, label):
    return ("INSERT INTO pdb_nodes (node_id, node_type, node_labels)\n"
            "SELECT id, '%s', ARRAY['%s'] FROM generate_series(%d, %d) id;"
            % (label, label, base + first, base + last))


def edge_insert(edge_base, rows, etype):
    return ("INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight)\n"
            "SELECT v.edge_id, v.from_node, v.to_node, '%s', v.weight FROM (VALUES\n%s\n"
            ") AS v (edge_id, from_node, to_node, weight);"
            % (etype, rows_sql([(edge_base + i, u, v, w) for i, (u, v, w) in enumerate(rows)],
                               per_line=3)))


def karate_pairs_sorted():
    return sorted((min(u, v), max(u, v)) for u, v in karate().edges())


@block
def karate_fixture():
    rows = [(KARATE_BASE + u, KARATE_BASE + v, 1.0) for u, v in karate_pairs_sorted()]
    return (node_insert(KARATE_BASE, 0, 33, KARATE_LABEL) + "\n"
            + edge_insert(KARATE_EDGE_BASE, rows, KARATE_TYPE))


@block
def karate_reverse_edges():
    rows = [(KARATE_BASE + v, KARATE_BASE + u, 1.0) for u, v in karate_pairs_sorted()]
    return edge_insert(KARATE_REVERSE_EDGE_BASE, rows, KARATE_TYPE)


@block
def road_fixture():
    rows = [(ROAD_BASE + u, ROAD_BASE + v, w) for u, v, w in ROAD_EDGES]
    return (node_insert(ROAD_BASE, ROAD_NODES[0], ROAD_NODES[-1], ROAD_LABEL) + "\n"
            + edge_insert(ROAD_EDGE_BASE, rows, ROAD_TYPE))


@block
def parts_fixture():
    rows = [(PARTS_BASE + u, PARTS_BASE + v, w) for u, v, w in PARTS_EDGES]
    return (node_insert(PARTS_BASE, PARTS_NODES[0], PARTS_NODES[-1], PARTS_LABEL) + "\n"
            + edge_insert(PARTS_EDGE_BASE, rows, PARTS_TYPE))


# ---------------------------------------------------------------------------
# Reference values: karate club
# ---------------------------------------------------------------------------

@block
def karate_ref():
    g = karate()
    n = g.number_of_nodes()
    club = nx.karate_club_graph()
    deg = dict(g.degree())
    btw = nx.betweenness_centrality(g, normalized=False)
    clo = nx.closeness_centrality(g)
    har = nx.harmonic_centrality(g)
    eig = nx.eigenvector_centrality(g, max_iter=10000, tol=1e-12)
    pr = nx.pagerank(g, alpha=0.85, max_iter=10000, tol=1e-14)
    # A fixed start vector: hits() starts its SVD from a random one otherwise,
    # and the last digits would change from run to run.
    hub, auth = nx.hits(g, max_iter=10000, tol=1e-14, nstart={v: 1.0 for v in g})
    tri = nx.triangles(g)
    clu = nx.clustering(g)
    core = nx.core_number(g)
    in_k_core = set(nx.k_core(g, KARATE_K_CORE))
    ecc = nx.eccentricity(g)
    center = set(nx.center(g))
    periphery = set(nx.periphery(g))
    leff = {v: nx.global_efficiency(g.subgraph(g[v])) for v in g}
    # pdb_katz_centrality scales its scores so the largest is 1.
    katz = nx.katz_centrality(g, alpha=KATZ_ALPHA, beta=1.0, max_iter=10000, tol=1e-14,
                              normalized=False)
    katz_max = max(katz.values())
    load = nx.load_centrality(g)
    columns = [
        ("node_id", "bigint"), ("club", "integer"), ("degree", "integer"),
        ("betweenness", "float8"), ("closeness", "float8"),
        ("harmonic", "float8"), ("harmonic_normalized", "float8"),
        ("eigenvector", "float8"), ("pagerank", "float8"),
        ("hub", "float8"), ("authority", "float8"),
        ("triangles", "integer"), ("clustering", "float8"),
        ("core_number", "integer"), ("in_k_core", "boolean"),
        ("eccentricity", "integer"), ("is_center", "boolean"),
        ("is_peripheral", "boolean"), ("local_efficiency", "float8"),
        ("katz", "float8"), ("load", "float8"),
    ]
    rows = [(KARATE_BASE + v, 0 if club.nodes[v]["club"] == "Mr. Hi" else 1,
             deg[v], btw[v], clo[v], har[v], har[v] / (n - 1), eig[v], pr[v],
             hub[v], auth[v], tri[v], clu[v], core[v], v in in_k_core, ecc[v],
             v in center, v in periphery, leff[v], katz[v] / katz_max, load[v])
            for v in sorted(g)]
    return ref_table("acc_karate_ref", columns, rows)


@block
def karate_scalars():
    g = karate()
    club = nx.karate_club_graph()
    split = [{v for v in club if club.nodes[v]["club"] == c} for c in ("Mr. Hi", "Officer")]
    rows = [
        ("triangle_total", float(sum(nx.triangles(g).values()) // 3)),
        ("average_clustering", nx.average_clustering(g)),
        ("avg_path_length", nx.average_shortest_path_length(g)),
        ("global_efficiency", nx.global_efficiency(g)),
        ("avg_local_efficiency", nx.local_efficiency(g)),
        ("club_split_modularity", modularity(g, split)),
    ]
    return ref_table("acc_karate_scalar", [("metric", "text"), ("value", "float8")], rows)


@block
def karate_pairs():
    g = karate()
    jac = {(u, v): p for u, v, p in nx.jaccard_coefficient(g, KARATE_PAIRS)}
    aa = {(u, v): p for u, v, p in nx.adamic_adar_index(g, KARATE_PAIRS)}
    ra = {(u, v): p for u, v, p in nx.resource_allocation_index(g, KARATE_PAIRS)}
    pa = {(u, v): p for u, v, p in nx.preferential_attachment(g, KARATE_PAIRS)}
    columns = [("a", "integer"), ("b", "integer"), ("common", "integer"),
               ("jaccard", "float8"), ("adamic_adar", "float8"),
               ("resource_allocation", "float8"), ("preferential", "bigint")]
    rows = [(KARATE_BASE + u, KARATE_BASE + v, len(list(nx.common_neighbors(g, u, v))),
             jac[(u, v)], aa[(u, v)], ra[(u, v)], pa[(u, v)])
            for u, v in KARATE_PAIRS]
    return ref_table("acc_karate_pair", columns, rows)


@block
def karate_ppr():
    g = karate()
    rows = []
    for s in PPR_SOURCES:
        ppr = nx.pagerank(g, alpha=0.85, personalization={s: 1}, max_iter=10000, tol=1e-14)
        rows += [(KARATE_BASE + s, KARATE_BASE + v, ppr[v]) for v in sorted(g)]
    columns = [("source", "integer"), ("node_id", "integer"), ("score", "float8")]
    return ref_table("acc_karate_ppr", columns, rows, per_line=2)


@block
def karate_cut():
    g = karate()
    br = sorted((KARATE_BASE + min(u, v), KARATE_BASE + max(u, v)) for u, v in nx.bridges(g))
    ap = sorted((KARATE_BASE + v,) for v in nx.articulation_points(g))
    return (ref_table("acc_karate_bridge", [("a", "integer"), ("b", "integer")], br) + "\n"
            + ref_table("acc_karate_cut_node", [("node_id", "integer")], ap))


# ---------------------------------------------------------------------------
# Reference values: weighted directed graph
# ---------------------------------------------------------------------------

@block
def road_ref():
    # Per node: the shortest weighted distance from ROAD_SOURCE along edge
    # direction and over the undirected view (NULL where no path exists),
    # out- and in-degree, and HITS hub and authority scores, which are
    # unweighted (hits() would read the 'weight' attribute, so it runs on a
    # copy without weights) and sum to 1, rounded to 12 places so the SVD's
    # residue on zero scores prints as 0.
    d = road_digraph()
    out = nx.single_source_dijkstra_path_length(d, ROAD_SOURCE)
    both = nx.single_source_dijkstra_path_length(d.to_undirected(), ROAD_SOURCE)
    plain = nx.DiGraph(d.edges())
    plain.add_nodes_from(ROAD_NODES)
    hub, auth = nx.hits(plain, max_iter=10000, tol=1e-14, nstart={v: 1.0 for v in plain})
    columns = [("node_id", "integer"), ("dist_outgoing", "float8"), ("dist_both", "float8"),
               ("out_degree", "integer"), ("in_degree", "integer"),
               ("hub", "float8"), ("authority", "float8")]
    rows = [(ROAD_BASE + k, out.get(k), both.get(k), d.out_degree(k), d.in_degree(k),
             round(abs(hub[k]), 12), round(abs(auth[k]), 12))
            for k in ROAD_NODES]
    return ref_table("acc_road_ref", columns, rows)


@block
def road_scc():
    d = road_digraph()
    comps = sorted(sorted(c) for c in nx.strongly_connected_components(d))
    rows = sorted((ROAD_BASE + k, i) for i, c in enumerate(comps) for k in c)
    return ref_table("acc_road_scc", [("node_id", "integer"), ("component", "integer")],
                     rows, per_line=6)


@block
def road_hops():
    # Every finite hop count (weights ignored), along edge direction and over
    # the undirected view.
    d = road_digraph()
    rows = []
    for name, g in (("outgoing", d), ("both", d.to_undirected())):
        for s, dist in sorted(nx.all_pairs_shortest_path_length(g)):
            for t in sorted(dist):
                rows.append((name, ROAD_BASE + s, ROAD_BASE + t, dist[t]))
    columns = [("direction", "text"), ("from_node", "integer"), ("to_node", "integer"),
               ("hops", "integer")]
    return ref_table("acc_road_hop", columns, rows, per_line=3)


@block
def road_pairs():
    # Every finite shortest distance, per direction: 'outgoing' follows the
    # edges, 'incoming' runs against them, 'both' ignores direction.
    d = road_digraph()
    rows = []
    for name, g in (("outgoing", d), ("incoming", d.reverse()), ("both", d.to_undirected())):
        for s, dist in sorted(nx.all_pairs_dijkstra_path_length(g)):
            for t in sorted(dist):
                rows.append((name, ROAD_BASE + s, ROAD_BASE + t, float(dist[t])))
    columns = [("direction", "text"), ("from_node", "integer"), ("to_node", "integer"),
               ("distance", "float8")]
    return ref_table("acc_road_pair", columns, rows, per_line=3)


@block
def road_reach():
    # The nodes a traversal from each source reaches, the source included:
    # NetworkX descendants() along edge direction, ancestors() against it,
    # and the connected component over the undirected view.
    d = road_digraph()
    u = d.to_undirected()
    rows = []
    for k in REACH_SOURCES:
        for name, reached in (("outgoing", nx.descendants(d, k)),
                              ("incoming", nx.ancestors(d, k)),
                              ("both", nx.node_connected_component(u, k) - {k})):
            rows += [(name, ROAD_BASE + k, ROAD_BASE + t) for t in sorted(reached | {k})]
    columns = [("direction", "text"), ("source", "integer"), ("node_id", "integer")]
    return ref_table("acc_road_reach", columns, rows, per_line=4)


@block
def road_path():
    # The one shortest path from ROAD_SOURCE to ROAD_PATH_TARGET along edge
    # direction, with the distance travelled at each step.
    d = road_digraph()
    paths = list(nx.all_shortest_paths(d, ROAD_SOURCE, ROAD_PATH_TARGET, weight="weight"))
    assert len(paths) == 1, paths
    path = paths[0]
    rows, acc = [], 0.0
    for i, k in enumerate(path):
        if i:
            acc += d[path[i - 1]][k]["weight"]
        rows.append((i, ROAD_BASE + k, acc))
    columns = [("step", "integer"), ("node_id", "integer"), ("distance", "float8")]
    return ref_table("acc_road_path", columns, rows, per_line=4)


@block
def road_astar():
    u = road_digraph().to_undirected()
    rows = []
    for s, t in ASTAR_PAIRS:
        try:
            dist = float(nx.astar_path_length(u, s, t, weight="weight"))
        except nx.NetworkXNoPath:
            dist = None
        rows.append((ROAD_BASE + s, ROAD_BASE + t, dist))
    columns = [("a", "integer"), ("b", "integer"), ("distance", "float8")]
    return ref_table("acc_road_astar", columns, rows, per_line=3)


@block
def road_ksp():
    # The costs of the k cheapest simple paths over the undirected view.
    u = road_digraph().to_undirected()
    rows = []
    for s, t, k in KSP_QUERIES:
        for i, p in enumerate(nx.shortest_simple_paths(u, s, t, weight="weight")):
            if i == k:
                break
            rows.append((ROAD_BASE + s, ROAD_BASE + t, k, i + 1,
                         float(nx.path_weight(u, p, "weight"))))
    columns = [("a", "integer"), ("b", "integer"), ("k", "integer"),
               ("rank", "integer"), ("distance", "float8")]
    return ref_table("acc_road_ksp", columns, rows, per_line=3)


@block
def road_delta():
    # The write itself: the added edge by its id, the removed one by its
    # endpoints (the fixture holds one edge per ordered pair).
    u, v, w = ROAD_DELTA_ADD
    a, b = ROAD_DELTA_DEL
    eid = [ROAD_EDGE_BASE + i for i, (x, y, _) in enumerate(ROAD_EDGES)
           if (x, y) == ROAD_DELTA_DEL]
    assert len(eid) == 1, eid
    return (edge_insert(ROAD_DELTA_ADD_ID, [(ROAD_BASE + u, ROAD_BASE + v, w)], ROAD_TYPE)
            + "\nDELETE FROM pdb_edges WHERE edge_id = %d;" % eid[0])


@block
def road_delta_ref():
    # The written graph: out- and in-degree, strong components, and what a
    # traversal from each of REACH_SOURCES reaches per direction (as
    # road_reach).
    d = road_delta_digraph()
    u = d.to_undirected()
    deg = [(ROAD_BASE + k, d.out_degree(k), d.in_degree(k)) for k in ROAD_NODES]
    comps = sorted(sorted(c) for c in nx.strongly_connected_components(d))
    scc = sorted((ROAD_BASE + k, i) for i, c in enumerate(comps) for k in c)
    reach = []
    for k in REACH_SOURCES:
        for name, reached in (("outgoing", nx.descendants(d, k)),
                              ("incoming", nx.ancestors(d, k)),
                              ("both", nx.node_connected_component(u, k) - {k})):
            reach += [(name, ROAD_BASE + k, ROAD_BASE + t) for t in sorted(reached | {k})]
    return (ref_table("acc_road_delta_deg", [("node_id", "integer"), ("out_degree", "integer"),
                                             ("in_degree", "integer")], deg, per_line=4)
            + "\n"
            + ref_table("acc_road_delta_scc", [("node_id", "integer"), ("component", "integer")],
                        scc, per_line=6)
            + "\n"
            + ref_table("acc_road_delta_reach", [("direction", "text"), ("source", "integer"),
                                                 ("node_id", "integer")], reach, per_line=4))


# ---------------------------------------------------------------------------
# Reference values: disconnected undirected graph
# ---------------------------------------------------------------------------

@block
def parts_ref():
    g = parts_graph()
    comps = sorted(sorted(c) for c in nx.connected_components(g))
    comp = {k: i for i, c in enumerate(comps) for k in c}
    core = nx.core_number(g)
    kcore = nx.k_core(g, PARTS_K_CORE)
    ap = set(nx.articulation_points(g))
    load = nx.load_centrality(g, weight=None)
    columns = [("node_id", "integer"), ("component", "integer"), ("core_number", "integer"),
               ("k_core_degree", "integer"), ("is_cut_node", "boolean"), ("load", "float8")]
    rows = [(PARTS_BASE + k, comp[k], core[k],
             kcore.degree(k) if k in kcore else None, k in ap, load[k])
            for k in PARTS_NODES]
    return ref_table("acc_parts_ref", columns, rows)


@block
def parts_cut():
    g = parts_graph()
    br = sorted((PARTS_BASE + min(u, v), PARTS_BASE + max(u, v)) for u, v in nx.bridges(g))
    mst = nx.minimum_spanning_tree(g, weight="weight")
    forest = sorted((PARTS_BASE + min(u, v), PARTS_BASE + max(u, v), w["weight"])
                    for u, v, w in mst.edges(data=True))
    return (ref_table("acc_parts_bridge", [("a", "integer"), ("b", "integer")], br, per_line=4)
            + "\n"
            + ref_table("acc_parts_forest", [("a", "integer"), ("b", "integer"),
                                             ("weight", "float8")], forest, per_line=4))


def mixed_pairs():
    """Karate's edges, every other one stored high-to-low."""
    return [(u, v) if i % 2 == 0 else (v, u) for i, (u, v) in enumerate(karate_pairs_sorted())]


def exact_det(m):
    """Determinant of an integer matrix by fraction-free elimination."""
    m = [row[:] for row in m]
    n, sign, prev = len(m), 1, 1
    for k in range(n - 1):
        if m[k][k] == 0:
            swap = next((i for i in range(k + 1, n) if m[i][k] != 0), None)
            if swap is None:
                return 0
            m[k], m[swap] = m[swap], m[k]
            sign = -sign
        for i in range(k + 1, n):
            for j in range(k + 1, n):
                m[i][j] = (m[i][j] * m[k][k] - m[i][k] * m[k][j]) // prev
        prev = m[k][k]
    return sign * m[n - 1][n - 1]


@block
def mixed_fixture():
    rows = [(MIX_BASE + u, MIX_BASE + v, 1.0) for u, v in mixed_pairs()]
    return (node_insert(MIX_BASE, 0, 33, MIX_LABEL) + "\n"
            + edge_insert(MIX_EDGE_BASE, rows, MIX_TYPE))


@block
def mixed_ref():
    """Per node: the Fiedler vector (unit length, the lowest id negative),
    and from MIX_SOURCE the effective resistance (NetworkX
    resistance_distance), the hitting time back to the source (the grounded
    Laplacian solve L_g h = deg) and the commute time 2|E| R."""
    import numpy as np
    g = karate()
    nodes = sorted(g)
    lap = nx.laplacian_matrix(g, nodelist=nodes).toarray().astype(float)
    vals, vecs = np.linalg.eigh(lap)
    fied = vecs[:, 1] / np.linalg.norm(vecs[:, 1])
    if fied[0] > 0:
        fied = -fied
    others = [v for v in nodes if v != MIX_SOURCE]
    grounded = lap[np.ix_(others, others)]
    hit = np.linalg.solve(grounded, np.array([g.degree(v) for v in others], dtype=float))
    hit = dict(zip(others, hit))
    vol = 2 * g.number_of_edges()
    rows = []
    for v in nodes:
        r = 0.0 if v == MIX_SOURCE else nx.resistance_distance(g, MIX_SOURCE, v)
        rows.append((MIX_BASE + v, float(fied[v]), r, hit.get(v, 0.0), vol * r))
    return ref_table("acc_mix_ref", [("node_id", "bigint"), ("fiedler", "float8"),
                                     ("resistance", "float8"), ("hitting", "float8"),
                                     ("commute", "float8")], rows)


@block
def mixed_edges():
    """Per edge (lower id first): triangles, Radicchi's edge clustering
    (t + 1) / (min(d) - 1) (1.0 when min(d) <= 1), embeddedness (common
    over the union of the other neighbours), edge betweenness
    (unnormalized), and whether the edge is a bridge."""
    g = karate()
    ebc = {tuple(sorted(e)): b for e, b in nx.edge_betweenness_centrality(g, normalized=False).items()}
    bridges = {tuple(sorted(e)) for e in nx.bridges(g)}
    rows = []
    for u, v in karate_pairs_sorted():
        nu, nv = set(g[u]), set(g[v])
        t = len(nu & nv)
        md = min(g.degree(u), g.degree(v))
        union = (nu | nv) - {u, v}
        rows.append((MIX_BASE + u, MIX_BASE + v, t,
                     (t + 1) / (md - 1) if md > 1 else 1.0,
                     t / len(union) if union else 0.0,
                     ebc[(u, v)], (u, v) in bridges))
    return ref_table("acc_mix_edge", [("a", "bigint"), ("b", "bigint"), ("triangles", "integer"),
                                      ("ecc", "float8"), ("embeddedness", "float8"),
                                      ("betweenness", "float8"), ("is_bridge", "boolean")], rows)


@block
def mixed_scalars():
    """The spanning-tree count by Kirchhoff's theorem, exact (NetworkX's
    number_of_spanning_trees is a float determinant, off at this size), and
    the theoretical bond percolation threshold <k> / (<k^2> - <k>)."""
    g = karate()
    nodes = sorted(g)
    lap = [[(g.degree(i) if i == j else (-1 if g.has_edge(i, j) else 0)) for j in nodes] for i in nodes]
    trees = exact_det([row[1:] for row in lap[1:]])
    k = [g.degree(v) for v in nodes]
    k1 = sum(k) / len(k)
    k2 = sum(x * x for x in k) / len(k)
    rows = [("spanning_trees", trees), ("mean_degree", k1), ("bond_threshold", k1 / (k2 - k1))]
    return ref_table("acc_mix_scalar", [("metric", "text"), ("value", "numeric")], rows)


def flow_pairs(direction):
    """The relationships followed in one direction, as (from, to) pairs."""
    if direction == "outgoing":
        return list(FLOW_EDGES)
    if direction == "incoming":
        return [(v, u) for u, v in FLOW_EDGES]
    return list(FLOW_EDGES) + [(v, u) for u, v in FLOW_EDGES if u != v]


def flow_katz(direction):
    """Katz centrality from its definition, x = alpha A^T x + beta with A
    counting each pair (a repeated relationship twice, a self-loop once),
    solved exactly and divided by its largest score."""
    import numpy as np
    idx = {k: i for i, k in enumerate(ROAD_NODES)}
    a = np.zeros((len(ROAD_NODES), len(ROAD_NODES)))
    for u, v in flow_pairs(direction):
        a[idx[u], idx[v]] += 1
    x = np.linalg.solve(np.eye(len(ROAD_NODES)) - FLOW_KATZ_ALPHA * a.T,
                        np.ones(len(ROAD_NODES)))
    x = x / x.max()
    return {k: float(x[idx[k]]) for k in ROAD_NODES}


def flow_katz_networkx_check():
    """On the simple road graph NetworkX's katz_centrality on the DiGraph
    agrees with the definition used above, so the two read A the same way."""
    import numpy as np
    d = nx.DiGraph([(u, v) for u, v, _ in ROAD_EDGES])
    d.add_nodes_from(ROAD_NODES)
    ref = nx.katz_centrality(d, alpha=FLOW_KATZ_ALPHA, beta=1.0, normalized=False,
                             max_iter=100000, tol=1e-15)
    idx = {k: i for i, k in enumerate(ROAD_NODES)}
    a = np.zeros((len(ROAD_NODES), len(ROAD_NODES)))
    for u, v in d.edges():
        a[idx[u], idx[v]] += 1
    x = np.linalg.solve(np.eye(len(ROAD_NODES)) - FLOW_KATZ_ALPHA * a.T,
                        np.ones(len(ROAD_NODES)))
    for k in ROAD_NODES:
        assert abs(ref[k] - x[idx[k]]) < 1e-9, (k, ref[k], x[idx[k]])


def flow_article_rank(direction):
    """Article Rank by its formula, iterated to a fixed point:
    AR(v) = (1 - d) / N + d * sum over u -> v of AR(u) / (out(u) + avg_out)."""
    pairs = flow_pairs(direction)
    n = len(ROAD_NODES)
    out = {k: 0 for k in ROAD_NODES}
    for u, _ in pairs:
        out[u] += 1
    avg = len(pairs) / n
    ar = {k: 1.0 / n for k in ROAD_NODES}
    for _ in range(100000):
        new = {k: (1 - FLOW_AR_DAMPING) / n for k in ROAD_NODES}
        for u, v in pairs:
            new[v] += FLOW_AR_DAMPING * ar[u] / (out[u] + avg)
        diff = max(abs(new[k] - ar[k]) for k in ROAD_NODES)
        ar = new
        if diff < 1e-16:
            break
    return ar


@block
def flow_fixture():
    rows = [(FLOW_BASE + u, FLOW_BASE + v, 1.0) for u, v in FLOW_EDGES]
    return (node_insert(FLOW_BASE, ROAD_NODES[0], ROAD_NODES[-1], FLOW_LABEL) + "\n"
            + edge_insert(FLOW_EDGE_BASE, rows, FLOW_TYPE))


@block
def flow_ref():
    # Per node and direction: Katz centrality divided by its largest score,
    # and Article Rank.
    flow_katz_networkx_check()
    columns = [("node_id", "integer"), ("direction", "text"),
               ("katz", "float8"), ("article_rank", "float8")]
    rows = []
    for direction in ("outgoing", "incoming", "both"):
        katz = flow_katz(direction)
        ar = flow_article_rank(direction)
        rows += [(FLOW_BASE + k, direction, katz[k], ar[k]) for k in ROAD_NODES]
    return ref_table("acc_flow_ref", columns, rows)


def main(argv):
    names = argv[1:] or list(BLOCKS)
    for name in names:
        print("-- BEGIN %s" % name)
        print(BLOCKS[name]())
        print("-- END %s" % name)


if __name__ == "__main__":
    main(sys.argv)
