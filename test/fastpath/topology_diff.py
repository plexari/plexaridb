#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""topology_diff.py -- generated Cypher against a topology graph and a copy.

The fast-path differential's graph, written as tables: a table a label, a
jsonb column a property (so a value keeps its JSON type, a mistyped one
included), and a join table a relationship type.  One database registers the
tables as a topology graph in the default graph, the store keeping ids and
connections and every value read from the tables.  The other holds the same
rows as a native graph: the nodes the registration made, under the same ids,
with the same properties, and the same relationships under the same ids.  So
any difference in an answer is the topology graph's read path.

Generated reads run against the copy at the defaults, and against the
topology graph at the defaults and with each of its switches at the
fallback.  Then a named topology graph is registered beside the copy and the
copy answers again: a topology graph must not change what a native graph
answers, and with a second graph registered the copy is read by other paths
than the store's fast paths, which the topology graph was read by.  What a
topology graph cannot hold is left out of the graph on both sides, not
filtered from the queries: a node's second label, a
relationship's properties, stored embeddings.

Usage: topology_diff.py [--seeds 1,2] [--reads N] [--keep-db]
"""
import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import gen  # noqa: E402
import fastpath_diff as fd  # noqa: E402

# The switches a topology graph reads through: each at its fallback, alone.
TOPOLOGY_SWITCHES = [("plexaridb.scan_topology_key", "off")]

# Each relationship type's two labels, as the generator draws them.
ENDS = {
    "KNOWS": ("Person", "Person"), "LIKES": ("Person", "Post"),
    "CREATED": ("Person", "Post"), "HAS_TAG": ("Post", "Tag"),
    "LIVES_IN": ("Person", "City"), "REPLY_OF": ("Post", "Post"),
    "HAS_CREATOR": ("Post", "Person"),
}
LABELS = ["Person", "Post", "Tag", "City"]


def q_ident(s):
    return '"' + s.replace('"', '""') + '"'


def table_of(label):
    return "td." + label.lower()


def setup(seed, scale):
    g = gen.Graph(seed, scale)
    seen = set(e[3] for e in g.edges)
    unknown = seen - set(ENDS)
    if unknown:
        raise RuntimeError(f"relationship types with no ends here: {sorted(unknown)}")
    by_nid = {nid: (labels[0], props) for nid, labels, props in g.nodes}
    for _eid, src, dst, etype, _p in g.edges:
        if (by_nid[src][0], by_nid[dst][0]) != ENDS[etype]:
            raise RuntimeError(f"{etype} joins {by_nid[src][0]} to {by_nid[dst][0]}")

    topo, copy = f"td_topo_{seed}", f"td_copy_{seed}"
    for db in (topo, copy):
        fd.psql_once("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE);\n")
        fd.psql_once("postgres", f"CREATE DATABASE {db};\n")
        fd.psql_once("postgres", f"ALTER DATABASE {db} SET search_path = plexaridb, public, pg_catalog;\n")
        fd.psql_once(db, "CREATE EXTENSION plexaridb;\n")

    # The tables.  A JSON null is a property not set, as the native store keeps it.
    keys = {lab: sorted({k for _n, ls, p in g.nodes if ls[0] == lab for k in p if k != "id"})
            for lab in LABELS}
    ddl = ["SET client_min_messages = warning;", "CREATE SCHEMA td;"]
    for lab in LABELS:
        cols = ", ".join(f"{q_ident(k)} jsonb" for k in keys[lab])
        ddl.append(f"CREATE TABLE {table_of(lab)} (id bigint PRIMARY KEY{', ' + cols if cols else ''});")
        # node ids follow the generator's: labels in its order, rows in id order
        for i in range(0, len([n for n in g.nodes if n[1][0] == lab]), 500):
            rows = [n for n in g.nodes if n[1][0] == lab][i:i + 500]
            vals = []
            for _nid, _ls, p in rows:
                parts = [str(p["id"])]
                for k in keys[lab]:
                    v = p.get(k)
                    parts.append("NULL" if v is None else gen.sql_text(json.dumps(v)) + "::jsonb")
                vals.append("(" + ", ".join(parts) + ")")
            ddl.append(f"INSERT INTO {table_of(lab)} VALUES " + ", ".join(vals) + ";")
    for etype, (fl, tl) in ENDS.items():
        ddl.append(f"CREATE TABLE td.{etype.lower()} (src bigint, dst bigint);")
        rows = [(by_nid[s][1]["id"], by_nid[d][1]["id"]) for _e, s, d, t, _p in g.edges if t == etype]
        for i in range(0, len(rows), 1000):
            ddl.append(f"INSERT INTO td.{etype.lower()} VALUES "
                       + ", ".join(f"({a}, {b})" for a, b in rows[i:i + 1000]) + ";")
    fd.psql_once(topo, "\n".join(ddl) + "\n")

    reg = ["SET client_min_messages = warning;", "SELECT setval('pdb_node_id_seq', 1, false);"]
    for lab in LABELS:
        props = ", ".join(gen.sql_text(k) for k in ["id"] + keys[lab])
        reg.append(f"SELECT nodes_synced FROM pdb_mapped_graph_create_topology('default', "
                   f"'{table_of(lab)}', ARRAY['id'], '{lab}', ARRAY[{props}]);")
    fd.psql_once(topo, "\n".join(reg) + "\n")
    edges = [f"SELECT pdb_mapped_graph_add_join_table('default', 'td.{t.lower()}', ARRAY['src'], "
             f"'{table_of(fl)}', ARRAY['dst'], '{table_of(tl)}', '{t}');" for t, (fl, tl) in ENDS.items()]
    fd.psql_once(topo, "SET client_min_messages = warning;\n" + "\n".join(edges) + "\n")
    fd.psql_once(topo, "SET client_min_messages = warning;\nSELECT pdb_graph_store_build() IS NOT NULL;\n")

    # What the registration made: node ids by (label, key), and the relationships.
    idmap = {}
    for line in fd.psql_once(topo, "SELECT m.source_table, m.source_pk[1], m.node_id "
                                   "FROM pdb_mapped_node_map m WHERE m.deleted_at IS NULL;\n").split("\n"):
        if line:
            t, k, n = line.split("|")
            idmap[(t, int(k))] = int(n)
    moved = sum(1 for nid, ls, p in g.nodes if idmap.get((ls[0].lower(), p["id"])) != nid)
    rels = [tuple(line.split("|")) for line in fd.psql_once(
        topo, "SELECT e.edge_id, e.from_node, e.to_node, t.edge_type FROM pdb_edges_topology e "
              "JOIN pdb_edge_type_counts t ON t.type_id = e.edge_type_id ORDER BY 1;\n").split("\n") if line]

    # The copy: the same nodes under the same ids, the same relationships.
    load = ["SET client_min_messages = warning;"]
    for i in range(0, len(g.nodes), 500):
        vals = []
        for nid, ls, p in g.nodes[i:i + 500]:
            node = idmap[(ls[0].lower(), p["id"])]
            props = {k: v for k, v in p.items() if v is not None}
            vals.append(f"({node}, {gen.sql_text(ls[0])}, ARRAY[{gen.sql_text(ls[0])}], "
                        f"{gen.sql_text(json.dumps(props))}::jsonb)")
        load.append("INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES "
                    + ", ".join(vals) + ";")
    for i in range(0, len(rels), 1000):
        load.append("INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES "
                    + ", ".join(f"({e}, {f}, {t}, {gen.sql_text(ty)})" for e, f, t, ty in rels[i:i + 1000])
                    + ";")
    load.append("SELECT setval('pdb_node_id_seq', (SELECT max(node_id) FROM pdb_nodes));")
    load.append("SELECT setval('pdb_edge_id_seq', (SELECT max(edge_id) FROM pdb_edges));")
    load.append("SELECT pdb_graph_store_build() IS NOT NULL;")
    fd.psql_once(copy, "\n".join(load) + "\n")
    return g, topo, copy, moved, len(rels)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seeds", default=",".join(map(str, fd.GATE_SEEDS)))
    ap.add_argument("--reads", type=int, default=300)
    ap.add_argument("--scale", type=float, default=1.0)
    ap.add_argument("--keep-db", action="store_true")
    ap.add_argument("--show", type=int, default=8, help="differences printed per seed")
    a = ap.parse_args()

    total, bad = 0, 0
    for seed in [int(s) for s in a.seeds.split(",") if s]:
        g, topo, copy, moved, nrels = setup(seed, a.scale)
        print(f"seed {seed}: {len(g.nodes)} nodes ({moved} under another id), {nrels} relationships")
        C = fd.Session(copy, label="copy")
        legs = [("topology", fd.Session(topo, label="topology"))]
        legs += [(f"topology, {k} = {v}", fd.Session(topo, [(k, v)], label=k)) for k, v in TOPOLOGY_SWITCHES]
        qg = gen.QueryGen(g, seed)
        shown = 0
        reads = []

        def report(name, q, text, params, ref, got):
            nonlocal shown
            if shown < a.show:
                shown += 1
                print(f"  DIFF [{name}] {q.family}: {text}\n    params {json.dumps(params)}\n"
                      f"    copy     {json.dumps(ref.summary())}\n    topology {json.dumps(got.summary())}")

        for _ in range(a.reads):
            q = qg.read()
            text, params = q.render(False)
            ordered = fd.is_ordered(q)
            bags = q.bags()
            ref = fd.outcome_of(*C.batch([fd.cypher_sql(text, params)]), bags)
            topo_default = None
            for name, s in legs:
                got = fd.outcome_of(*s.batch([fd.cypher_sql(text, params)]), bags)
                topo_default = topo_default or got
                total += 1
                if fd.differs(ref, got, ordered):
                    bad += 1
                    report(name, q, text, params, ref, got)
            reads.append((q, text, params, ordered, bags, topo_default))
        C.close()
        for _, x in legs:
            x.close()

        # The copy again, with a named topology graph registered beside it.
        fd.psql_once(copy, "SET client_min_messages = warning;\n"
                           "CREATE SCHEMA td_beside;\n"
                           "CREATE TABLE td_beside.items (id bigint PRIMARY KEY, name text);\n"
                           "INSERT INTO td_beside.items SELECT i, 'i' || i FROM generate_series(1, 20) i;\n"
                           "CREATE TABLE td_beside.links (a bigint, b bigint);\n"
                           "INSERT INTO td_beside.links SELECT i, i % 20 + 1 FROM generate_series(1, 20) i;\n"
                           "SELECT nodes_synced FROM pdb_mapped_graph_create_topology('td_beside', "
                           "'td_beside.items', ARRAY['id'], 'BesideItem', ARRAY['id', 'name']);\n"
                           "SELECT pdb_mapped_graph_add_join_table('td_beside', 'td_beside.links', "
                           "ARRAY['a'], 'td_beside.items', ARRAY['b'], 'td_beside.items', 'BESIDE');\n")
        B = fd.Session(copy, label="copy beside")
        for q, text, params, ordered, bags, topo_default in reads:
            got = fd.outcome_of(*B.batch([fd.cypher_sql(text, params)]), bags)
            total += 1
            if fd.differs(topo_default, got, ordered):
                bad += 1
                report("copy beside a named topology graph", q, text, params, got, topo_default)
        B.close()
        if not a.keep_db:
            for db in (topo, copy):
                fd.psql_once("postgres", f"DROP DATABASE IF EXISTS {db} WITH (FORCE);\n")
    print(f"topology_diff: {total} comparisons, {bad} differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
