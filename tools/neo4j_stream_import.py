#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# Streaming Neo4j -> PlexariDB importer
# ----------------------------------------------------------------------------
# Pages a *live* Neo4j graph over Bolt and streams it into PlexariDB in
# bounded chunks, so the whole graph never has to fit in one buffer or one
# transaction.  This is the large-graph counterpart to pdb_neo4j_import(),
# which loads an entire JSON export as a single in-memory JSONB value.
#
# Source : official neo4j driver (Bolt), paged with SKIP/LIMIT.
# Sink   : psycopg2 -> the C batch functions pdb_batch_create_nodes (the
#          multi-label JSONB-labels overload) / pdb_batch_create_edges, then
#          pdb_graph_store_build() once at the end.
#
# Identity: Neo4j ids are passed straight through as PlexariDB node_ids, so the
# relationship pass needs no id map and id(n) lines up across the two systems,
# as pdb_neo4j_import does with preserve_ids set.  The original id is
# also stored as the _neo4j_id property for queries that key on it.
#
# Order  : nodes are loaded before relationships, because edges reference
# node_ids.
# ============================================================================

import argparse
import json
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner
from concurrent.futures import ThreadPoolExecutor, as_completed

try:
    import psycopg2
except ImportError:  # pragma: no cover - dependency hint
    sys.exit("error: psycopg2 is required.  pip install psycopg2-binary")

try:
    from neo4j import GraphDatabase
except ImportError:  # pragma: no cover - dependency hint
    sys.exit("error: the neo4j driver is required.  pip install 'neo4j>=5.0'")


def _json_default(o):
    """Serialize values the stock json encoder rejects.

    Neo4j returns temporal types (Date/DateTime/Time/Duration), spatial Points,
    and byte arrays for the corresponding property types.  Round-trip them as
    strings (their ISO / repr form) so a property never aborts an import; the
    target column is JSONB, which has no native equivalent anyway."""
    if isinstance(o, (bytes, bytearray)):
        return o.hex()
    iso = getattr(o, "isoformat", None)
    if callable(iso):
        return iso()
    return str(o)


def _dumps(value):
    return json.dumps(value, default=_json_default)


# ---------------------------------------------------------------------------
# Source: page nodes and relationships from Neo4j
# ---------------------------------------------------------------------------

def fetch_node_page(session, skip, limit):
    """Return up to `limit` nodes starting at offset `skip`, ordered by id so
    paging is stable across queries.

    Uses the legacy integer id() rather than elementId() on purpose: the source
    id maps straight onto PlexariDB's BIGINT node_id, and elementId() returns
    an opaque string. Neo4j 5 marks id() deprecated; the driver's notification
    log is silenced for that reason (see neo4j_driver)."""
    q = (
        "MATCH (n) RETURN id(n) AS id, labels(n) AS labels, "
        "properties(n) AS props ORDER BY id(n) SKIP $skip LIMIT $limit"
    )
    return list(session.run(q, skip=skip, limit=limit))


def fetch_edge_page(session, skip, limit):
    """Return up to `limit` relationships starting at offset `skip`, ordered by
    id for stable paging."""
    q = (
        "MATCH ()-[r]->() RETURN id(r) AS id, type(r) AS type, "
        "id(startNode(r)) AS start, id(endNode(r)) AS end, "
        "properties(r) AS props ORDER BY id(r) SKIP $skip LIMIT $limit"
    )
    return list(session.run(q, skip=skip, limit=limit))


def count_one(session, cypher):
    return session.run(cypher).single()[0]


# ---------------------------------------------------------------------------
# Sink: hand a chunk to the C batch functions
# ---------------------------------------------------------------------------

def load_node_chunk(pg_conn, records):
    """Load a chunk of nodes via the multi-label pdb_batch_create_nodes overload.

    The JSONB-labels overload (node_ids bigint[], labels jsonb, properties
    jsonb[]) keeps the FULL label set, so a :Person:Actor node stays matchable
    on either label -- the plain TEXT[] overload stores only the first.  Source
    ids are reused as node_id, so the relationship pass needs no id remapping."""
    ids, label_sets, props = [], [], []
    for r in records:
        lbls = r["labels"] or ["Node"]
        p = dict(r["props"] or {})
        p["_neo4j_id"] = str(r["id"])
        ids.append(r["id"])
        label_sets.append(lbls)
        props.append(_dumps(p))
    if pg_conn is None:          # --dry-run: count only, no write
        return len(records)
    with pg_conn.cursor() as cur:
        cur.execute(
            "SELECT plexaridb.pdb_batch_create_nodes(%s, %s::jsonb, %s::jsonb[])",
            (ids, json.dumps(label_sets), props),
        )
        return cur.fetchone()[0]


def load_edge_chunk(pg_conn, records):
    """Insert a chunk of relationship records via pdb_batch_create_edges.

    from_node/to_node are the source Neo4j ids, which the node pass loaded
    verbatim as PlexariDB node_ids, so no id translation is needed."""
    froms, tos, types, props = [], [], [], []
    for r in records:
        p = dict(r["props"] or {})
        p["_neo4j_id"] = str(r["id"])
        froms.append(r["start"])
        tos.append(r["end"])
        types.append(r["type"])
        props.append(_dumps(p))
    if pg_conn is None:          # --dry-run: count only, no write
        return len(records)
    with pg_conn.cursor() as cur:
        cur.execute(
            "SELECT plexaridb.pdb_batch_create_edges(%s, %s, %s, %s::jsonb[])",
            (froms, tos, types, props),
        )
        return cur.fetchone()[0]


# ---------------------------------------------------------------------------
# Connection helpers (defaults from NEO4J_* and PLEXARIDB_* environment variables)
# ---------------------------------------------------------------------------

def pg_connect(args):
    conn = psycopg2.connect(
        host=args.pg_host, port=args.pg_port, dbname=args.pg_db,
        user=args.pg_user, password=args.pg_password,
    )
    conn.autocommit = True
    return conn


def neo4j_driver(args):
    # The importer uses the deprecated id() on purpose (see fetch_node_page);
    # silence the per-query deprecation notifications so progress output stays
    # readable.
    import logging
    logging.getLogger("neo4j.notifications").setLevel(logging.ERROR)
    return GraphDatabase.driver(
        args.neo4j_uri, auth=(args.neo4j_user, args.neo4j_password)
    )


# ---------------------------------------------------------------------------
# Streaming drivers (one pass for nodes, one for relationships)
# ---------------------------------------------------------------------------

def stream_pass(kind, total, fetch, load, neo_drv, args):
    """Page `total` records of `kind` ('nodes'/'relationships') through Neo4j
    and into PlexariDB, optionally across `args.jobs` worker threads.

    Each worker owns its own Neo4j session and PG connection -- psycopg2
    connections are not thread-safe to share."""
    bs = args.batch_size
    offsets = list(range(0, total, bs))
    loaded = 0
    t0 = time.monotonic()

    def do_offset(offset):
        with neo_drv.session(database=args.neo4j_db) as sess:
            page = fetch(sess, offset, bs)
        if not page:
            return 0
        if args.dry_run:                 # transform + count, never touch PG
            return load(None, page)
        conn = pg_connect(args)
        try:
            return load(conn, page)
        finally:
            conn.close()

    if args.jobs <= 1:
        for off in offsets:
            loaded += do_offset(off)
            print(f"  {kind}: {loaded}/{total}", end="\r", flush=True)
    else:
        with ThreadPoolExecutor(max_workers=args.jobs) as ex:
            futs = {ex.submit(do_offset, off): off for off in offsets}
            for fut in as_completed(futs):
                loaded += fut.result()
                print(f"  {kind}: {loaded}/{total}", end="\r", flush=True)
    dt = time.monotonic() - t0
    rate = f"{loaded / dt:,.0f}/s" if dt > 0 else "n/a"
    print(f"  {kind}: {loaded}/{total}  done in {dt:.1f}s ({rate})")
    return loaded


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Stream a live Neo4j graph into PlexariDB in bounded chunks."
    )
    # Source (Neo4j)
    ap.add_argument("--neo4j-uri",
                    default=os.getenv("NEO4J_URI", "bolt://localhost:7687"))
    ap.add_argument("--neo4j-user", default=os.getenv("NEO4J_USER", "neo4j"))
    ap.add_argument("--neo4j-password",
                    default=os.getenv("NEO4J_PASSWORD", "password"))
    ap.add_argument("--neo4j-db", default=os.getenv("NEO4J_DB", "neo4j"))
    # Sink (PlexariDB / Postgres)
    ap.add_argument("--pg-host", default=os.getenv("PLEXARIDB_HOST", "localhost"))
    ap.add_argument("--pg-port",
                    type=int, default=pdb_env.port())
    ap.add_argument("--pg-db", default=os.getenv("PLEXARIDB_DB", "plexaridb"))
    ap.add_argument("--pg-user", default=os.getenv("PLEXARIDB_USER", "postgres"))
    ap.add_argument("--pg-password",
                    default=os.getenv("PLEXARIDB_PASSWORD", "postgres"))
    # Tuning
    ap.add_argument("--batch-size", type=int, default=10000,
                    help="records per chunk/transaction (default 10000)")
    ap.add_argument("--jobs", type=int, default=1,
                    help="parallel worker threads (default 1)")
    ap.add_argument("--skip-build", action="store_true",
                    help="do not run pdb_graph_store_build() at the end")
    ap.add_argument("--dry-run", action="store_true",
                    help="read and transform the source but write nothing")
    ap.add_argument("--truncate-graph", action="store_true",
                    help="clear graph_id 1 in PlexariDB before loading. Nodes "
                         "upsert on node_id and so re-run safely, but edges use "
                         "fresh ids and would duplicate; use this for a clean "
                         "re-import.")
    args = ap.parse_args(argv)

    if args.truncate_graph and not args.dry_run:
        conn = pg_connect(args)
        try:
            with conn.cursor() as cur:
                # Edges before nodes, since an edge needs its endpoints;
                # graph 1 only.
                cur.execute("DELETE FROM plexaridb.pdb_edges WHERE graph_id = 1")
                cur.execute("DELETE FROM plexaridb.pdb_nodes WHERE graph_id = 1")
            print("cleared existing graph_id 1")
        finally:
            conn.close()

    neo_drv = neo4j_driver(args)
    try:
        with neo_drv.session(database=args.neo4j_db) as sess:
            n_nodes = count_one(sess, "MATCH (n) RETURN count(n)")
            n_edges = count_one(sess, "MATCH ()-[r]->() RETURN count(r)")
        print(f"source: {n_nodes} nodes, {n_edges} relationships"
              + ("  [dry-run]" if args.dry_run else ""))

        # Nodes first -- relationships reference node_ids.
        stream_pass("nodes", n_nodes, fetch_node_page, load_node_chunk,
                    neo_drv, args)
        stream_pass("relationships", n_edges, fetch_edge_page, load_edge_chunk,
                    neo_drv, args)
    finally:
        neo_drv.close()

    # One store build at the end, so reads served from the store (the
    # algorithms and the fast paths) see the new data.
    if not args.skip_build and not args.dry_run:
        conn = pg_connect(args)
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT plexaridb.pdb_graph_store_build()")
            print("graph store rebuilt")
        finally:
            conn.close()

    print("import complete")
    return 0


if __name__ == "__main__":
    sys.exit(main())
