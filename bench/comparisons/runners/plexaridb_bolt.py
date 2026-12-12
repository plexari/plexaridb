# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB Bolt Protocol Benchmark Runner
Connects to PlexariDB via Bolt protocol using the neo4j Python driver.
Enables true apples-to-apples comparison with Neo4j: same protocol, same query language.
"""

import os
import time
from typing import List, Dict, Any
from .base import DatabaseRunner

try:
    from neo4j import GraphDatabase

    NEO4J_DRIVER_AVAILABLE = True
except ImportError:
    NEO4J_DRIVER_AVAILABLE = False


# Database-level GUCs the Bolt pass needs, applied through psycopg2 before
# the runs: the Bolt protocol refuses SET, so anything the native runner
# sets per session must be set here for parity. Values are the native
# runner's; see _apply_bench_gucs for why each exists.
BENCH_DATABASE_GUCS = (
    ("plexaridb.cypher_supernode_degree_cap", "0"),
    ("plexaridb.leiden_parallel_workers", "4"),
)


class PlexariDBBoltRunner(DatabaseRunner):
    """Runner for PlexariDB via Bolt protocol (drop-in Neo4j comparison)."""

    def __init__(self, benchmark_context):
        super().__init__(benchmark_context)
        from .base import detect_docker_port

        self.host = os.getenv("PLEXARIDB_BOLT_HOST", "localhost")
        self.port = os.getenv(
            "PLEXARIDB_BOLT_PORT",
            detect_docker_port("plexaridb", 7687) or "7687",
        )
        self.username = os.getenv("PLEXARIDB_BOLT_USER", "neo4j")
        self.password = os.getenv("PLEXARIDB_BOLT_PASSWORD", "password")
        self.driver = None

    def initialize(self):
        """Initialize PlexariDB Bolt connection."""

        if not NEO4J_DRIVER_AVAILABLE:
            raise RuntimeError("neo4j Python driver not available. pip install neo4j")

        self._ensure_connection()
        self._cleanup_test_data()
        self._apply_bench_gucs()

    def _apply_bench_gucs(self):
        """Set database-level GUCs that need to apply to all Bolt sessions.

        The Bolt protocol doesn't accept `SET <guc>` (server returns
        UnknownError), so any GUC the bench needs in the Bolt session has
        to be set via ALTER DATABASE through a direct psycopg2 connection.
        The setting persists in pg_db_role_setting and applies to new Bolt
        backends.  Reset is a separate concern — for the bench we just
        overwrite the value each run.

        Currently sets (BENCH_DATABASE_GUCS):
          - plexaridb.cypher_supernode_degree_cap = 0  (a seed Person at
            the largest scale factors has more KNOWS edges than the
            default cap of 10,000; ic2 needs every friend to find the
            correct top-20 messages).
          - plexaridb.leiden_parallel_workers = 4  (the native runner SETs
            this per session; the Bolt path cannot, so without it the
            Bolt community-detection number times a serial Leiden
            against the native path's parallel one).
        """
        try:
            import psycopg2 as _pg
            from .base import detect_docker_port as _detect_port
            _port = os.getenv("PLEXARIDB_PORT",
                              _detect_port("plexaridb", 5432) or "5432")
            _conn = _pg.connect(host=os.getenv("PLEXARIDB_HOST", "localhost"),
                                port=_port, user="postgres",
                                password="postgres", dbname="plexaridb")
            _conn.autocommit = True
            with _conn.cursor() as _cur:
                for _guc, _val in BENCH_DATABASE_GUCS:
                    _cur.execute(f"ALTER DATABASE plexaridb SET {_guc} = {_val}")
            _conn.close()
        except Exception as e:
            import sys
            sys.stderr.write(f"plexaridb-bolt _apply_bench_gucs warning: {e}\n")

    def execute_setup_query(self, query: str, params: Dict[str, Any]):
        """Run one post-load setup statement.

        Cypher (CALL / MATCH / ...) goes over Bolt like any query.  Plain
        SQL goes over a direct psycopg2 connection: the projections and
        prepared plans the workload needs are SQL, and a Bolt pass must
        not depend on a native pass having run them in the same engine
        lifetime, or a Bolt pass after an engine restart loses PageRank
        and community detection to 'projection not found'.
        """
        head = query.lstrip()[:8].upper()
        if head.startswith(("CALL", "MATCH", "RETURN", "UNWIND", "WITH", "CREATE", "MERGE")):
            return self.execute_query(query, params)
        import psycopg2 as _pg
        from .base import detect_docker_port as _detect_port
        _port = os.getenv("PLEXARIDB_PORT",
                          _detect_port("plexaridb", 5432) or "5432")
        _conn = _pg.connect(host=os.getenv("PLEXARIDB_HOST", "localhost"),
                            port=_port, user="postgres",
                            password="postgres", dbname="plexaridb")
        try:
            _conn.autocommit = True
            with _conn.cursor() as _cur:
                _cur.execute(query, params or None)
                return _cur.fetchall() if _cur.description else []
        finally:
            _conn.close()

    def _ensure_connection(self):
        """Establish Bolt connection to PlexariDB."""
        uri = f"bolt://{self.host}:{self.port}"

        for attempt in range(12):
            try:
                self.driver = GraphDatabase.driver(
                    uri, auth=(self.username, self.password), max_connection_pool_size=5
                )
                self.driver.verify_connectivity()
                return
            except Exception as e:
                if self.driver:
                    self.driver.close()
                    self.driver = None
                if attempt < 11:
                    time.sleep(5)
                else:
                    raise RuntimeError(f"PlexariDB Bolt connection failed: {e}")

    def _cleanup_test_data(self):
        """Clean up existing data via Cypher.

        Honors PLEXARIDB_KEEP_DATA=1 so that a single pre-loaded dataset
        can serve multiple bench iterations.  Without this guard, every
        plexaridb-bolt initialize() wipes the graph — including in
        --skip-load mode if the harness ever falls through to
        initialize() rather than _ensure_connection().  Mirror the
        behavior of the native PG runner for parity.
        """
        if os.getenv("PLEXARIDB_KEEP_DATA") == "1":
            return
        try:
            self.execute_query("MATCH (n) DETACH DELETE n", {})
        except Exception:
            pass

    def execute_query(self, query: str, params: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Execute Cypher query via Bolt protocol."""
        if not self.driver:
            raise RuntimeError("Driver not initialized")

        try:
            with self.driver.session() as session:
                result = session.run(query, params)
                records = []
                for record in result:
                    records.append({k: record[k] for k in record.keys()})
                return records
        except Exception as e:
            error_msg = str(e)
            if "does not exist" in error_msg or "NotFound" in error_msg:
                return []
            raise RuntimeError(f"PlexariDB Bolt query failed: {error_msg}")

    def _detect_container(self):
        """Always return None so Neo4jRunner.bulk_load() falls through to
        the UNWIND-over-Bolt path.  We don't have neo4j-admin available for
        PlexariDB — nodes/edges go through the Bolt protocol's MERGE/CREATE
        layer, then PG's pdb_create_node/pdb_create_edge under the hood."""
        return None

    def _bulk_load_unwind(self, dataset_queries):
        """Use the Neo4j loader's bucketing logic, but with a smaller
        edge batch (see _bulk_load_unwind_inline)."""
        from . import neo4j as _neo4j_mod
        from .neo4j import Neo4jRunner

        saved = _neo4j_mod.__dict__.get("BATCH", None)  # not actually a module-level
        # The BATCH constant is local to _bulk_load_unwind in neo4j.py
        # (defined as `BATCH = 10000` inside the function), so we can't
        # patch it at import time.  Inline a copy of the bucketing code
        # with our smaller batch size for edges only.
        return self._bulk_load_unwind_inline(dataset_queries)

    def _bulk_load_unwind_inline(self, dataset_queries):
        """Copy of Neo4jRunner._bulk_load_unwind specialized for PlexariDB.

        Differences from the parent: edge flushes use a small batch
        (PLEXARIDB_BOLT_EDGE_BATCH), which bounds one UNWIND+MATCH+MATCH
        statement's work should the planner join the two MATCHes as a
        Cartesian product rather than the correlated nested loop
        flush_edge_bucket describes.  Node CREATEs use BATCH=10000, as
        the parent does: they have no MATCH to join."""
        if not self.driver:
            raise RuntimeError("plexaridb-bolt driver not initialized.")

        # Bolt-arm CREATE uses `nextval('pdb_node_id_seq')` for node_id
        # (the underlying exec_create_node path).  If the database has
        # data left over from a previous vendor's load (e.g. PG-SQL bench
        # ran with PLEXARIDB_KEEP_DATA=1 and used explicit IDs from
        # the dataset params), the sequence is way behind MAX(node_id),
        # and every nextval collides with `ON CONFLICT DO NOTHING` until
        # the retry budget is exhausted → "INSERT failed after retries
        # and resync".
        #
        # `MATCH (n) DETACH DELETE n` over a large graph can outrun the
        # Bolt server's statement_timeout (default 30 s); use a direct
        # psycopg2 connection so
        # we can TRUNCATE + restart the sequence in one fast transaction.
        # Done unconditionally so cross-vendor data sharing never bites
        # — PLEXARIDB_KEEP_DATA's intent is iteration reuse within a
        # single vendor, not vendor handoff.
        try:
            import psycopg2 as _pg
            import os as _os
            from .base import detect_docker_port as _detect_port
            _port = _os.getenv("PLEXARIDB_PORT",
                               _detect_port("plexaridb", 5432) or "5432")
            _conn = _pg.connect(host=_os.getenv("PLEXARIDB_HOST", "localhost"),
                                 port=_port, user="postgres",
                                 password="postgres", dbname="plexaridb")
            _conn.autocommit = True
            _cur = _conn.cursor()
            _cur.execute("SET search_path = plexaridb, public, pg_catalog")
            # Wipe the edge tables explicitly (pdb_edges is a view over
            # them), then nodes + the related junction tables,
            # then reset both ID sequences.
            _cur.execute("TRUNCATE pdb_edges_topology, pdb_edge_payload CASCADE")
            _cur.execute("TRUNCATE pdb_nodes CASCADE")
            for _t in ("pdb_node_graphs", "pdb_edge_scope"):
                try:
                    _cur.execute(f"TRUNCATE {_t}")
                except Exception:
                    pass
            _cur.execute("ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1")
            _cur.execute("ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1")
            try:
                _cur.execute("TRUNCATE pdb_label_count_base, pdb_label_count_deltas")
            except Exception:
                pass
            _cur.close()
            _conn.close()
        except Exception as e:
            import sys
            sys.stderr.write(f"plexaridb-bolt pre-load wipe failed: {e}\n")

        import re

        BATCH = 10000
        node_buckets = {}
        edge_buckets = {}

        unwind_re = re.compile(r"\bUNWIND\b", re.IGNORECASE)
        node_re = re.compile(r"CREATE \(n:(\w+) \{(.+)\}\)")
        edge_re = re.compile(
            r"MATCH \(a \{id: \$from_id\}\), \(b \{id: \$to_id\}\) "
            r"CREATE \(a\)-\[:(\w+)(?: \{(.+)\})?\]->\(b\)"
        )

        def flush_node_bucket(label, rows):
            if not rows:
                return
            with self.driver.session() as session:
                for i in range(0, len(rows), BATCH):
                    chunk = rows[i : i + BATCH]
                    session.run(
                        f"UNWIND $rows AS row CREATE (n:{label}) SET n = row",
                        {"rows": chunk},
                    )

        def flush_edge_bucket(label, prop_keys, rows):
            """UNWIND-batched edge insertion.  The planner recognizes
            `UNWIND $rows MATCH (a {id: row.from_id}), (b {id: row.to_id})`
            as correlated and runs it as an indexed nested loop, not a
            CartesianProduct — see cypher_planner.c
            CYP_PLAN_CARTESIAN.correlated_nl and cypher_exec.c."""
            if not rows:
                return
            EDGE_BATCH = 1000
            if prop_keys:
                shaped = [
                    {"from_id": r["from_id"], "to_id": r["to_id"],
                     "props": {k: r[k] for k in prop_keys}}
                    for r in rows
                ]
                cypher = (
                    "UNWIND $rows AS row "
                    "MATCH (a {id: row.from_id}), (b {id: row.to_id}) "
                    f"CREATE (a)-[r:{label}]->(b) SET r = row.props"
                )
                payload = shaped
            else:
                cypher = (
                    "UNWIND $rows AS row "
                    "MATCH (a {id: row.from_id}), (b {id: row.to_id}) "
                    f"CREATE (a)-[:{label}]->(b)"
                )
                payload = rows
            with self.driver.session() as session:
                for i in range(0, len(payload), EDGE_BATCH):
                    chunk = payload[i : i + EDGE_BATCH]
                    session.run(cypher, {"rows": chunk}).consume()

        def flush_all():
            for label, rows in list(node_buckets.items()):
                flush_node_bucket(label, rows)
                node_buckets[label] = []
            for (label, prop_keys), rows in list(edge_buckets.items()):
                flush_edge_bucket(label, list(prop_keys), rows)
                edge_buckets[(label, prop_keys)] = []

        for query, params in dataset_queries:
            q = query.strip()
            if unwind_re.search(q):
                flush_all()
                self.execute_query(query, params)
                continue
            mn = node_re.search(q)
            me = edge_re.search(q)
            if mn:
                label = mn.group(1)
                node_buckets.setdefault(label, []).append(dict(params))
            elif me:
                if any(node_buckets.values()):
                    for nl, nrows in list(node_buckets.items()):
                        flush_node_bucket(nl, nrows)
                        node_buckets[nl] = []
                label = me.group(1)
                edge_props = {k: v for k, v in params.items()
                              if k not in ("from_id", "to_id")}
                key = (label, tuple(sorted(edge_props.keys())))
                edge_buckets.setdefault(key, []).append(dict(params))
            else:
                flush_all()
                self.execute_query(query, params)

        flush_all()

    def bulk_load(self, dataset_queries):
        """Bulk-load via UNWIND batches over Bolt.  Forwards to a copy of
        Neo4j's loader with a smaller edge batch (see
        _bulk_load_unwind_inline for why)."""
        if not self.driver:
            raise RuntimeError("plexaridb-bolt driver not initialized.")
        return self._bulk_load_unwind_inline(dataset_queries)

    def cleanup(self, **kwargs):
        """Cleanup after benchmarking (data preserved for --skip-load reuse)."""
        try:
            if self.driver:
                self.driver.close()
                self.driver = None
        except Exception as e:
            pass

    def get_version(self) -> str:
        return "PlexariDB-Bolt/1.0"

    def engine_info(self) -> Dict[str, Any]:
        """The versions measured, read through Bolt."""
        try:
            rows = self.execute_query(
                "CALL dbms.components() YIELD name, versions RETURN name, versions", {})
            return {r["name"]: r["versions"] for r in rows} if rows else {}
        except Exception:
            return {"bolt": "unknown"}

    def get_performance_stats(self) -> Dict[str, Any]:
        try:
            nodes = self.execute_query("MATCH (n) RETURN count(n) AS count", {})
            edges = self.execute_query("MATCH ()-[r]->() RETURN count(r) AS count", {})
            return {
                "node_count": nodes[0]["count"] if nodes else 0,
                "edge_count": edges[0]["count"] if edges else 0,
            }
        except Exception:
            return {"error": "Failed to get stats"}
