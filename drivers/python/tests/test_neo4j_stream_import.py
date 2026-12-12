# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# Tests for tools/neo4j_stream_import.py
# ----------------------------------------------------------------------------
# Two tiers:
#   1. Transform tests -- pure, no DB. Verify the Python side builds the exact
#      arrays the C batch functions expect (label flattening, identity
#      preservation, JSON-unsafe property types). Always run.
#   2. Sink round-trip -- psycopg2 -> live PlexariDB. Drives the real
#      pdb_batch_create_nodes/edges with a transformed chunk and reads it back
#      through Cypher. Skipped when psycopg2 or the DB is unavailable.
# ============================================================================

import datetime
import importlib.util
import json
import os
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tools"))
import pdb_env  # noqa: E402  the dev container and its ports, one way for every runner

# Load the importer by path -- it lives in tools/, not on sys.path.
_TOOL = os.path.normpath(
    os.path.join(os.path.dirname(__file__), "..", "..", "..",
                 "tools", "neo4j_stream_import.py")
)
_spec = importlib.util.spec_from_file_location("neo4j_stream_import", _TOOL)
nsi = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(nsi)


# ---------------------------------------------------------------------------
# Tier 1: transform tests (no DB)
# ---------------------------------------------------------------------------

def test_node_transform_preserves_full_label_set():
    """The node loader sends the multi-label overload the FULL label set as a
    JSON array of label arrays (so :Person:Director stays matchable on either),
    with the source id reused as node_id and kept in _neo4j_id."""
    recs = [{"id": 5, "labels": ["Person", "Director"], "props": {"name": "Lana"}}]
    ids, label_sets, props = _capture_node_params(recs)
    assert ids == [5]
    assert label_sets == [["Person", "Director"]]
    p = json.loads(props[0])
    assert p["name"] == "Lana"
    assert p["_neo4j_id"] == "5"


def test_node_transform_empty_label_defaults_to_node():
    """A node with no labels falls back to 'Node' so Cypher matching still
    works."""
    recs = [{"id": 6, "labels": [], "props": None}]
    ids, label_sets, props = _capture_node_params(recs)
    assert label_sets == [["Node"]]
    assert ids == [6]


def test_edge_transform_uses_source_ids_directly():
    """from/to are the source Neo4j ids verbatim -- they were loaded as
    PlexariDB node_ids, so no remapping is needed."""
    recs = [{"id": 99, "type": "KNOWS", "start": 5, "end": 6,
             "props": {"since": 2020}}]
    froms, tos, types, props = _capture_edge(recs)
    assert froms == [5] and tos == [6] and types == ["KNOWS"]
    p = json.loads(props[0])
    assert p["since"] == 2020 and p["_neo4j_id"] == "99"


def test_dumps_handles_json_unsafe_types():
    """Neo4j temporal/spatial/bytes property values must not abort an import."""
    class FakePoint:
        def __repr__(self):
            return "POINT(1 2)"

    out = json.loads(nsi._dumps({
        "d": datetime.date(2020, 1, 2),
        "b": b"\x00\xff",
        "pt": FakePoint(),
    }))
    assert out["d"] == "2020-01-02"   # isoformat()
    assert out["b"] == "00ff"         # hex()
    assert out["pt"] == "POINT(1 2)"  # str()


def test_dry_run_paths_count_without_db():
    """With pg_conn=None (the --dry-run path) the loaders transform and count
    but never touch a connection."""
    assert nsi.load_node_chunk(None, [{"id": 1, "labels": ["X"], "props": {}}]) == 1
    assert nsi.load_edge_chunk(
        None, [{"id": 1, "type": "R", "start": 1, "end": 2, "props": {}}]) == 1


# ---------------------------------------------------------------------------
# Tier 2: sink round-trip against a live PlexariDB (skipped if unavailable)
# ---------------------------------------------------------------------------

def _pg_conn_or_skip():
    try:
        import psycopg2
    except ImportError:
        pytest.skip("psycopg2 not installed")
    try:
        conn = psycopg2.connect(
            host=os.getenv("PLEXARIDB_HOST", "localhost"),
            port=pdb_env.port(),
            dbname=os.getenv("PLEXARIDB_DB", "plexaridb"),
            user=os.getenv("PLEXARIDB_USER", "postgres"),
            password=os.getenv("PLEXARIDB_PASSWORD", "postgres"),
            connect_timeout=3,
        )
    except Exception as e:  # pragma: no cover - environment dependent
        pytest.skip(f"PlexariDB not reachable: {e}")
    conn.autocommit = True
    return conn


# A unique label and ids, so the test never touches other data.
_P = "NSIStreamPerson"
_M = "NSIStreamMovie"
_R = "NSI_ACTED_IN"
_PID, _MID = 970101, 970102


_P2 = "NSIStreamActor"   # second label on the person node


def test_sink_roundtrip_through_real_functions():
    """Transform a multi-label node + a single-label node + one edge exactly as
    the importer does, push them through the real load functions, and read the
    graph back via Cypher -- including matching on the node's SECOND label."""
    conn = _pg_conn_or_skip()
    try:
        with conn.cursor() as cur:
            cur.execute("SET search_path = plexaridb, public, pg_catalog")
        _cleanup(conn)

        nodes = [
            {"id": _PID, "labels": [_P, _P2], "props": {"name": "Carrie"}},
            {"id": _MID, "labels": [_M], "props": {"title": "The Matrix"}},
        ]
        edges = [{"id": 970199, "type": _R, "start": _PID, "end": _MID,
                  "props": {"role": "Trinity"}}]

        assert nsi.load_node_chunk(conn, nodes) == 2
        assert nsi.load_edge_chunk(conn, edges) == 1
        with conn.cursor() as cur:
            cur.execute("SELECT plexaridb.pdb_graph_store_build()")

            # Identity preserved: source ids became PlexariDB node_ids.
            cur.execute(
                "SELECT node_id, properties->>'_neo4j_id' FROM pdb_nodes "
                "WHERE node_id = ANY(%s) ORDER BY node_id", ([_PID, _MID],))
            assert cur.fetchall() == [(_PID, str(_PID)), (_MID, str(_MID))]

            # FULL label set kept: the person node carries both labels.
            cur.execute("SELECT node_labels FROM pdb_nodes WHERE node_id = %s",
                        (_PID,))
            assert sorted(cur.fetchone()[0]) == sorted([_P, _P2])

            # Match on the SECOND label: every label of a node is kept.
            cur.execute(
                "SELECT plexaridb.pdb_cypher('"
                f"MATCH (p:{_P2})-[r:{_R}]->(m:{_M}) "
                "RETURN p.name AS actor, r.role AS role, m.title AS movie')")
            result = cur.fetchone()[0]
            assert result["actor"] == "Carrie"
            assert result["role"] == "Trinity"
            assert result["movie"] == "The Matrix"
    finally:
        _cleanup(conn)
        conn.close()


def _capture_node_params(recs):
    """The node loader sends (ids, labels-json, props-json-list).  Return
    (ids, parsed-label-sets, props-list) for assertions."""
    ids, labels_json, props = _capture(
        nsi.load_node_chunk, recs, fetchone_val=(len(recs),))
    return ids, json.loads(labels_json), props


def _capture_edge(recs):
    """The edge loader sends parallel arrays (from, to, type, props-json)."""
    return _capture(nsi.load_edge_chunk, recs, fetchone_val=(len(recs),))


def _capture(loader, recs, fetchone_val):
    captured = {}

    class _Cur:
        def execute(self, sql, params):
            captured["params"] = params

        def fetchone(self):
            return fetchone_val

        def __enter__(self):
            return self

        def __exit__(self, *a):
            pass

    class _Conn:
        def cursor(self):
            return _Cur()

    loader(_Conn(), recs)
    return captured["params"]


def _cleanup(conn):
    with conn.cursor() as cur:
        cur.execute("DELETE FROM plexaridb.pdb_edges WHERE edge_type = %s", (_R,))
        cur.execute("DELETE FROM plexaridb.pdb_node_graphs "
                    "WHERE node_id = ANY(%s)", ([_PID, _MID],))
        cur.execute("DELETE FROM plexaridb.pdb_nodes "
                    "WHERE node_id = ANY(%s)", ([_PID, _MID],))


# Standalone runner so this works without pytest, matching test_driver.py.
if __name__ == "__main__":
    failures = 0
    for name, fn in sorted(globals().items()):
        if name.startswith("test_") and callable(fn):
            try:
                fn()
                print(f"PASS {name}")
            except Exception as e:  # pytest.skip raises; treat as skip
                kind = "SKIP" if e.__class__.__name__ == "Skipped" else "FAIL"
                if kind == "FAIL":
                    failures += 1
                print(f"{kind} {name}: {e}")
    sys.exit(1 if failures else 0)
