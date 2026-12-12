#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# APOC CSV -> PlexariDB importer (offline / bulk path)
# ----------------------------------------------------------------------------
# Loads a Neo4j graph exported with apoc.export.csv.all() / .data(), which is
# the format most Neo4j migrations use for medium and large graphs.  This is
# the offline counterpart to the live-Bolt streaming importer
# (neo4j_stream_import.py): no source connection, just the CSV file.
#
# The APOC "all" CSV is a single wide file:
#
#   "_id","_labels","<node props...>","_start","_end","_type","<rel props...>"
#   "648",":Actor:CsvPerson","1964","Keanu","","",,,,        <- a node row
#   ,,,,,,"648","649","CSV_ACTED","[""Neo""]"                 <- a rel row
#
# Node rows populate _id/_labels and node-property columns; relationship rows
# populate _start/_end/_type and relationship-property columns.  Property
# columns are shared in the header, so a value belongs to whichever entity the
# row is (decided by _id vs _start being present).  Each row's properties
# JSONB is rebuilt from its non-empty, non-reserved columns.
#
# Identity: _id is reused verbatim as the PlexariDB node_id (like the streaming
# importer, and pdb_neo4j_import with preserve_ids), so _start/_end line up with no
# remapping, and id(n) matches across systems.  The original is also kept as
# the _neo4j_id property.
#
# Sink: rows are staged into TEMP tables and loaded with pdb_graph_bulk_load,
# which keeps multi-label nodes (:Person:Actor), creates edge endpoints that
# are missing as nodes, and runs pdb_graph_store_build() once at the end
# (unless --skip-build).  The TEXT[] form of pdb_batch_create_nodes stores
# only one label per node, which is one reason this path doesn't use it.
# ============================================================================

import argparse
import csv
import json
import os
import sys
import time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

try:
    import psycopg2
except ImportError:  # pragma: no cover - dependency hint
    sys.exit("error: psycopg2 is required.  pip install psycopg2-binary")

# APOC reserved columns; everything else in a row is a property.
RESERVED = {"_id", "_labels", "_start", "_end", "_type"}


def parse_labels(raw):
    """':Actor:CsvPerson' -> ['Actor', 'CsvPerson'].  Empty -> []."""
    return [p for p in raw.split(":") if p] if raw else []


def coerce_value(s):
    """APOC writes JSON for arrays/maps and bare text for scalars.  Try JSON
    first (so [\"Neo\"] and 1999 become a list / int), fall back to the raw
    string.  Empty string means the column is absent for this row."""
    if s == "":
        return None
    try:
        return json.loads(s)
    except (ValueError, TypeError):
        return s


def row_properties(row, prop_cols):
    """Collect this row's non-empty property columns into a dict."""
    props = {}
    for col in prop_cols:
        v = coerce_value(row.get(col, ""))
        if v is not None:
            props[col] = v
    return props


def iter_records(path):
    """Yield ('node', record) / ('rel', record) tuples from an APOC CSV file.

    A row is a node when _id is set, a relationship when _start is set."""
    with open(path, newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        prop_cols = [c for c in reader.fieldnames if c not in RESERVED]
        for row in reader:
            if row.get("_id"):
                yield "node", {
                    "id": int(row["_id"]),
                    "labels": parse_labels(row.get("_labels", "")),
                    "props": row_properties(row, prop_cols),
                }
            elif row.get("_start"):
                yield "rel", {
                    "start": int(row["_start"]),
                    "end": int(row["_end"]),
                    "type": row.get("_type") or "RELATED_TO",
                    "props": row_properties(row, prop_cols),
                }


# ---------------------------------------------------------------------------
# Sink: stage into TEMP tables, then pdb_graph_bulk_load
# ---------------------------------------------------------------------------
# pdb_graph_bulk_load reads columns by name from the staging queries; these
# name every column it reads, NULL where the CSV has no data.

_NODES_QUERY = (
    "SELECT node_id, node_labels, node_type, properties, "
    "NULL::real[] AS vector_embedding FROM _stg_nodes"
)
_EDGES_QUERY = (
    "SELECT from_node, to_node, edge_type, properties, "
    "NULL::bigint AS edge_id, NULL::real AS weight FROM _stg_edges"
)


def node_row(r):
    """(node_id, node_labels[], node_type, properties-json) for staging.
    The full label set is kept so :Person:Actor stays matchable."""
    lbls = r["labels"] or ["Node"]
    p = dict(r["props"])
    p["_neo4j_id"] = str(r["id"])
    return (r["id"], lbls, lbls[0], json.dumps(p))


def edge_row(r):
    p = dict(r["props"])
    return (r["start"], r["end"], r["type"], json.dumps(p))


def pg_connect(args):
    conn = psycopg2.connect(
        host=args.pg_host, port=args.pg_port, dbname=args.pg_db,
        user=args.pg_user, password=args.pg_password)
    conn.autocommit = True
    return conn


def import_csv(args):
    """Stage nodes + edges from the CSV into TEMP tables, then hand them to
    pdb_graph_bulk_load, which keeps every label and runs the store build
    itself unless --skip-build is given."""
    if args.dry_run:
        # Parse + count only; never open a connection.
        counts = {"node": 0, "rel": 0}
        for kind, _ in iter_records(args.csv):
            counts["node" if kind == "node" else "rel"] += 1
        print(f"  nodes: {counts['node']}\n  rels: {counts['rel']}  (parsed)")
        return counts

    conn = pg_connect(args)
    try:
        with conn.cursor() as cur:
            cur.execute("SET search_path = plexaridb, public, pg_catalog")
            # No ON COMMIT DROP: the connection is autocommit, so each
            # statement commits; the temp tables live for the session and go
            # away when the connection closes at the end.
            cur.execute("CREATE TEMP TABLE _stg_nodes(node_id bigint, "
                        "node_labels text[], node_type text, properties jsonb)")
            cur.execute("CREATE TEMP TABLE _stg_edges(from_node bigint, "
                        "to_node bigint, edge_type text, properties jsonb)")

        t0 = time.monotonic()
        n_nodes = _stage(conn, "_stg_nodes",
                         (node_row(r) for k, r in iter_records(args.csv)
                          if k == "node"), args.batch_size, "nodes")
        n_edges = _stage(conn, "_stg_edges",
                         (edge_row(r) for k, r in iter_records(args.csv)
                          if k == "rel"), args.batch_size, "rels")

        # One bulk load, which loads the nodes and then the edges; the store
        # build runs at its end unless --skip-build was given.
        with conn.cursor() as cur:
            cur.execute(
                "SELECT plexaridb.pdb_graph_bulk_load(%s, %s, 'default', "
                "'append', %s)",
                (_EDGES_QUERY, _NODES_QUERY, not args.skip_build))
            report = cur.fetchone()[0]
        dt = time.monotonic() - t0
        print(f"  loaded {report['nodes_loaded']} nodes, "
              f"{report['edges_loaded']} edges in {dt:.1f}s"
              + ("" if report.get("csr_rebuilt") else "  (CSR not rebuilt)"))
        return {"node": n_nodes, "rel": n_edges}
    finally:
        conn.close()


def _stage(conn, table, rows, batch_size, label):
    """Bulk-insert rows into a staging table with execute_values."""
    from psycopg2.extras import execute_values
    cols = {"_stg_nodes": "(node_id, node_labels, node_type, properties)",
            "_stg_edges": "(from_node, to_node, edge_type, properties)"}[table]
    total, batch = 0, []
    with conn.cursor() as cur:
        for row in rows:
            batch.append(row)
            if len(batch) >= batch_size:
                execute_values(cur, f"INSERT INTO {table} {cols} VALUES %s",
                               batch)
                total += len(batch)
                batch = []
                print(f"  staging {label}: {total}", end="\r", flush=True)
        if batch:
            execute_values(cur, f"INSERT INTO {table} {cols} VALUES %s", batch)
            total += len(batch)
    print(f"  staged {label}: {total}        ")
    return total


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Import an apoc.export.csv.all() file into PlexariDB.")
    ap.add_argument("csv", help="path to the APOC CSV export")
    ap.add_argument("--pg-host", default=os.getenv("PLEXARIDB_HOST", "localhost"))
    ap.add_argument("--pg-port",
                    type=int, default=pdb_env.port())
    ap.add_argument("--pg-db", default=os.getenv("PLEXARIDB_DB", "plexaridb"))
    ap.add_argument("--pg-user", default=os.getenv("PLEXARIDB_USER", "postgres"))
    ap.add_argument("--pg-password",
                    default=os.getenv("PLEXARIDB_PASSWORD", "postgres"))
    ap.add_argument("--batch-size", type=int, default=10000,
                    help="records per batch call (default 10000)")
    ap.add_argument("--skip-build", action="store_true",
                    help="do not run pdb_graph_store_build() at the end")
    ap.add_argument("--dry-run", action="store_true",
                    help="parse and count the CSV but write nothing")
    args = ap.parse_args(argv)

    if not os.path.exists(args.csv):
        sys.exit(f"error: no such file: {args.csv}")
    print(f"importing {args.csv}" + ("  [dry-run]" if args.dry_run else ""))
    import_csv(args)
    print("import complete")
    return 0


if __name__ == "__main__":
    sys.exit(main())
