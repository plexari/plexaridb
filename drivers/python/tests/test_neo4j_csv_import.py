# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# Tests for tools/neo4j_csv_import.py
# ----------------------------------------------------------------------------
#   1. Parse tests -- pure, no DB. Verify the APOC CSV (the real flat
#      _id/_labels/_start/_end/_type format) is split into nodes/relationships
#      correctly, labels and array properties decoded. Always run.
#   2. Sink round-trip -- write a real APOC CSV to a temp file, import it into
#      live PlexariDB via pdb_graph_bulk_load, read it back through Cypher
#      (including a multi-label node). Skipped when psycopg2/DB unavailable.
# ============================================================================

import importlib.util
import os
import tempfile

import pytest

import sys  # noqa: E402
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

_TOOL = os.path.normpath(
    os.path.join(os.path.dirname(__file__), "..", "..", "..",
                 "tools", "neo4j_csv_import.py")
)
_spec = importlib.util.spec_from_file_location("neo4j_csv_import", _TOOL)
nci = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(nci)


# A real apoc.export.csv.data() file: one multi-label node, one single-label
# node, one relationship with an array property. Property columns are shared
# between node and rel rows, exactly as APOC emits.
_APOC_CSV = (
    '"_id","_labels","born","name","released","title","_start","_end","_type","roles"\n'
    '"970501",":Actor:CsvTestPerson","1964","Keanu","","",,,,\n'
    '"970502",":CsvTestMovie","","","1999","Matrix",,,,\n'
    ',,,,,,"970501","970502","CSVTEST_ACTED","[""Neo""]"\n'
)
_P, _P2, _M, _R = "CsvTestPerson", "Actor", "CsvTestMovie", "CSVTEST_ACTED"
_PID, _MID = 970501, 970502


def _write_csv(text):
    fd, path = tempfile.mkstemp(suffix=".csv")
    with os.fdopen(fd, "w") as f:
        f.write(text)
    return path


# ---------------------------------------------------------------------------
# Tier 1: parse tests (no DB)
# ---------------------------------------------------------------------------

def test_parse_splits_nodes_and_relationships():
    path = _write_csv(_APOC_CSV)
    try:
        recs = list(nci.iter_records(path))
    finally:
        os.unlink(path)
    kinds = [k for k, _ in recs]
    assert kinds.count("node") == 2
    assert kinds.count("rel") == 1


def test_parse_node_labels_and_props():
    """':Actor:CsvTestPerson' -> both labels; only this row's non-empty
    property columns become properties; types coerced (born is an int)."""
    path = _write_csv(_APOC_CSV)
    try:
        nodes = [r for k, r in nci.iter_records(path) if k == "node"]
    finally:
        os.unlink(path)
    person = next(n for n in nodes if n["id"] == _PID)
    assert person["labels"] == [_P2, _P]      # order as written
    assert person["props"]["name"] == "Keanu"
    assert person["props"]["born"] == 1964     # JSON-coerced to int
    # The movie's columns must not leak into the person row.
    assert "title" not in person["props"]


def test_parse_relationship_endpoints_and_array_prop():
    path = _write_csv(_APOC_CSV)
    try:
        rels = [r for k, r in nci.iter_records(path) if k == "rel"]
    finally:
        os.unlink(path)
    assert len(rels) == 1
    r = rels[0]
    assert r["start"] == _PID and r["end"] == _MID
    assert r["type"] == _R
    assert r["props"]["roles"] == ["Neo"]      # JSON array decoded


def test_coerce_value():
    assert nci.coerce_value("") is None
    assert nci.coerce_value("1999") == 1999
    assert nci.coerce_value('["a","b"]') == ["a", "b"]
    assert nci.coerce_value("plain") == "plain"


def test_parse_labels():
    assert nci.parse_labels(":Actor:Person") == ["Actor", "Person"]
    assert nci.parse_labels("") == []


# ---------------------------------------------------------------------------
# Tier 2: sink round-trip against live PlexariDB (skipped if unavailable)
# ---------------------------------------------------------------------------

def _args(csv_path):
    class A:
        pass
    a = A()
    a.csv = csv_path
    a.pg_host = os.getenv("PLEXARIDB_HOST", "localhost")
    a.pg_port = pdb_env.port()
    a.pg_db = os.getenv("PLEXARIDB_DB", "plexaridb")
    a.pg_user = os.getenv("PLEXARIDB_USER", "postgres")
    a.pg_password = os.getenv("PLEXARIDB_PASSWORD", "postgres")
    a.batch_size = 1000
    a.skip_build = False
    a.dry_run = False
    return a


def _conn_or_skip(args):
    try:
        import psycopg2
    except ImportError:
        pytest.skip("psycopg2 not installed")
    try:
        conn = psycopg2.connect(
            host=args.pg_host, port=args.pg_port, dbname=args.pg_db,
            user=args.pg_user, password=args.pg_password, connect_timeout=3)
    except Exception as e:  # pragma: no cover - environment dependent
        pytest.skip(f"PlexariDB not reachable: {e}")
    conn.autocommit = True
    return conn


def test_dry_run_counts_without_db():
    path = _write_csv(_APOC_CSV)
    try:
        a = _args(path)
        a.dry_run = True
        counts = nci.import_csv(a)
    finally:
        os.unlink(path)
    assert counts == {"node": 2, "rel": 1}


def test_csv_import_roundtrip():
    """Import a real APOC CSV into live PlexariDB and read it back, matching on
    the multi-label node's SECOND label and checking the array property."""
    args = _args(_write_csv(_APOC_CSV))
    conn = _conn_or_skip(args)
    try:
        with conn.cursor() as cur:
            cur.execute("SET search_path = plexaridb, public, pg_catalog")
        _cleanup(conn)

        counts = nci.import_csv(args)
        assert counts == {"node": 2, "rel": 1}

        with conn.cursor() as cur:
            # Multi-label preserved.
            cur.execute("SELECT node_labels FROM pdb_nodes WHERE node_id = %s",
                        (_PID,))
            assert sorted(cur.fetchone()[0]) == sorted([_P, _P2])

            # Identity preserved from _id.
            cur.execute("SELECT properties->>'_neo4j_id' FROM pdb_nodes "
                        "WHERE node_id = %s", (_PID,))
            assert cur.fetchone()[0] == str(_PID)

            # Cypher on the SECOND label + array prop.
            cur.execute(
                "SELECT plexaridb.pdb_cypher('"
                f"MATCH (p:{_P})-[r:{_R}]->(m:{_M}) "
                "RETURN p.name AS actor, p.born AS born, "
                "r.roles AS roles, m.title AS movie')")
            res = cur.fetchone()[0]
            assert res["actor"] == "Keanu"
            assert res["born"] == 1964
            assert res["roles"] == ["Neo"]
            assert res["movie"] == "Matrix"
    finally:
        os.unlink(args.csv)
        _cleanup(conn)
        conn.close()


def _cleanup(conn):
    with conn.cursor() as cur:
        cur.execute("DELETE FROM plexaridb.pdb_edges WHERE edge_type = %s", (_R,))
        cur.execute("DELETE FROM plexaridb.pdb_node_graphs "
                    "WHERE node_id = ANY(%s)", ([_PID, _MID],))
        cur.execute("DELETE FROM plexaridb.pdb_nodes "
                    "WHERE node_id = ANY(%s)", ([_PID, _MID],))


if __name__ == "__main__":
    import sys
    failures = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print(f"PASS {name}")
            except Exception as e:
                kind = "SKIP" if e.__class__.__name__ == "Skipped" else "FAIL"
                if kind == "FAIL":
                    failures += 1
                print(f"{kind} {name}: {e}")
    sys.exit(1 if failures else 0)
