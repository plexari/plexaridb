# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB Benchmark Runner
Professional runner for PlexariDB benchmarks
"""

import subprocess
import time
from typing import List, Dict, Any, Optional
from .base import DatabaseRunner

try:
    import psycopg2
    import psycopg2.extras

    PSYCOPG2_AVAILABLE = True
except ImportError:
    PSYCOPG2_AVAILABLE = False


class PlexariDBRunner(DatabaseRunner):
    """Runner for PlexariDB Docker container"""

    def __init__(self, benchmark_context):
        super().__init__(benchmark_context)
        import os
        from .base import detect_docker_port

        self.host = os.getenv("PLEXARIDB_HOST", "localhost")
        self.port = os.getenv(
            "PLEXARIDB_PORT",
            detect_docker_port("plexaridb", 5432) or "5434",
        )
        self.database_name = os.getenv("PLEXARIDB_DB", "plexaridb")
        self.user = os.getenv("PLEXARIDB_USER", "postgres")
        self.password = os.getenv("PLEXARIDB_PASSWORD", "postgres")
        self.connection = None

    def initialize(self):
        """Initialize PlexariDB for benchmarking"""
        self._ensure_container_running()
        self._ensure_extension_installed()
        self._cleanup_test_data()

    def _ensure_connection(self):
        """Connect without wiping data — used by --skip-load to bench
        against a pre-loaded dataset."""
        self._ensure_container_running()
        self._ensure_extension_installed()

    def _ensure_container_running(self):
        """Ensure PlexariDB is accessible and create native connection"""
        if not PSYCOPG2_AVAILABLE:
            raise RuntimeError(
                "psycopg2 not available. Please install: pip install psycopg2-binary"
            )

        for attempt in range(12):
            try:
                self.connection = psycopg2.connect(
                    host=self.host,
                    port=int(self.port),
                    database=self.database_name,
                    user=self.user,
                    password=self.password,
                    connect_timeout=10,
                )
                self.connection.autocommit = True
                with self.connection.cursor() as cursor:
                    cursor.execute("SELECT 1")
                    cursor.fetchone()
                return
            except Exception as e:
                if self.connection:
                    self.connection.close()
                    self.connection = None
                if attempt < 11:
                    time.sleep(5)
                else:
                    raise RuntimeError(
                        f"PlexariDB connection failed after 60 seconds: {e}"
                    )

    def _ensure_extension_installed(self):
        """Ensure PlexariDB extension is installed"""
        try:
            # Check if extension exists using native connection
            with self.connection.cursor() as cursor:
                cursor.execute("SELECT 1 FROM pg_extension WHERE extname = 'plexaridb'")
                result = cursor.fetchone()

                if not result:
                    cursor.execute("CREATE EXTENSION IF NOT EXISTS plexaridb")
                # Tables live in the plexaridb schema; bench SQL uses bare
                # `pdb_nodes`/`pdb_edges` references, so make sure the schema
                # is on the search_path for this session.
                cursor.execute("SET search_path = plexaridb, public, pg_catalog")
                cursor.execute("CREATE SEQUENCE IF NOT EXISTS pdb_edge_id_seq START 1")
                cursor.execute("CREATE SEQUENCE IF NOT EXISTS pdb_node_id_seq START 1")

        except Exception as e:
            raise RuntimeError(f"Failed to verify PlexariDB extension: {e}")

    def _cleanup_test_data(self):
        """Clean up any existing test data.

        TRUNCATE instead of DELETE: at the largest scale factors a DELETE
        of every row, maintaining each secondary index and firing each row
        trigger, runs for a long time and generates gigabytes of WAL.
        TRUNCATE drops the heap immediately regardless
        of size, doesn't fire row-level triggers, and resets the table
        statistics — exactly what we want between bench iterations.
        Includes the junction tables (named-graph memberships), so the
        next iteration's projection_create sees no stale entries.
        """
        try:
            if self.connection:
                with self.connection.cursor() as cursor:
                    cursor.execute(
                        "TRUNCATE plexaridb.pdb_edges_topology, plexaridb.pdb_edge_payload, "
                        "plexaridb.pdb_nodes, plexaridb.pdb_node_graphs, "
                        "plexaridb.pdb_edge_scope RESTART IDENTITY CASCADE"
                    )
                    # RESTART IDENTITY only resets owned sequences; the bench's
                    # explicit pdb_edge_id_seq / pdb_node_id_seq aren't owned,
                    # so reset them by hand.
                    cursor.execute("ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1")
                    cursor.execute("ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1")

        except Exception:
            # Ignore cleanup errors — tables might not exist on first init.
            pass

    def execute_query(self, query: str, params: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Execute query in PlexariDB using native connection"""
        if not self.connection:
            raise RuntimeError(
                "PlexariDB connection not initialized. Call initialize() first."
            )

        # Auto-reconnect when the previous statement (e.g. a CREATE INDEX
        # that timed out, or a post-load setup query that crashed PG)
        # left the connection in a broken state.  Without this, every
        # subsequent benchmark query fails with "connection already
        # closed".
        if self.connection.closed:
            self._ensure_container_running()

        try:
            # The workload defines queries with Cypher-style `$key` placeholders.
            # For psycopg2 we rewrite those to `%(key)s` and pass `params`
            # directly so the driver does the type-aware escaping.  A
            # hand-rolled `'`-doubler can be bypassed with Unicode quote
            # escapes; benchmark inputs are operator-controlled, but
            # parameters keep that pattern out of anything that reads this
            # runner as an example.
            if params:
                bound_params = {}
                for key, value in params.items():
                    if isinstance(value, dict):
                        bound_params[key] = psycopg2.extras.Json(value)
                    else:
                        bound_params[key] = value
                # 1) Escape any literal `%` in the query first.  Once we pass
                #    a non-None params dict to cursor.execute, psycopg2
                #    interprets `%` as a placeholder marker; pre-existing
                #    `%` (e.g. inside a LIKE pattern) must be doubled.
                # 2) Replace `$key` placeholders in DESCENDING key-length
                #    order — otherwise `$node` would clobber `$node_id`
                #    when both are present in the same params dict.
                pyfmt_query = query.replace("%", "%%")
                for key in sorted(params.keys(), key=len, reverse=True):
                    pyfmt_query = pyfmt_query.replace(f"${key}", f"%({key})s")
            else:
                bound_params = None
                pyfmt_query = query

            # Execute via native connection (autocommit=True, each statement is its own transaction)
            with self.connection.cursor(
                cursor_factory=psycopg2.extras.RealDictCursor
            ) as cursor:
                cursor.execute(pyfmt_query, bound_params)

                # Handle different query types
                if cursor.description:
                    # Query returns results
                    results = cursor.fetchall()
                    # Convert to list of dictionaries
                    return [dict(row) for row in results]
                else:
                    return []

        except Exception as e:
            error_msg = str(e)
            # If the error indicates a broken/closed connection, reconnect
            # so subsequent queries don't all fail with "connection already
            # closed" cascading from one transient issue.
            if "connection" in error_msg.lower() and (
                "closed" in error_msg.lower()
                or "lost" in error_msg.lower()
                or "broken" in error_msg.lower()
            ):
                try:
                    if self.connection and not self.connection.closed:
                        self.connection.close()
                except Exception:
                    pass
                self.connection = None
                try:
                    self._ensure_container_running()
                except Exception:
                    pass
            raise RuntimeError(f"PlexariDB query failed: {error_msg}")

    def bulk_load(self, dataset_queries):
        """Bulk-load a list of (query, params) tuples generated by a
        workload's dataset_generator(). Detects pdb_create_node /
        pdb_create_edge patterns and routes them through psycopg2's
        COPY FROM STDIN, which at million-edge scale skips the
        per-statement round trip a per-row execute_query pays.

        At hundreds of millions of edges the per-row index and trigger
        maintenance dominates wall time.  Mirror bench/load_ldbc.sh and
        drop secondary indexes + disable
        triggers for the duration of the COPY phase, then rebuild from
        the captured DDL. PKs are kept to preserve uniqueness during load.

        Anything that isn't a recognised insert (e.g. constraint setup
        embedded in the query stream) falls back to execute_query.
        """
        if not self.connection:
            raise RuntimeError(
                "PlexariDB connection not initialized. Call initialize() first."
            )

        import json
        import io

        # Drop+rebuild has a fixed cost (a sequential CREATE INDEX per index
        # still has to scan and build a B-tree, even on tiny data).
        # Below the threshold the per-row maintenance during COPY is cheaper
        # than the rebuild. Above it the rebuild wins, by a margin that grows
        # with the row count. Use the dataset's known length to decide.
        # The edge row is split: pdb_edges is a view over the topology and
        # payload tables.
        bulk_tables = ("pdb_nodes", "pdb_edges_topology", "pdb_edge_payload")
        try:
            est_rows = len(dataset_queries)
        except TypeError:
            est_rows = None
        DROP_REBUILD_THRESHOLD = 250_000
        do_drop_rebuild = est_rows is None or est_rows >= DROP_REBUILD_THRESHOLD

        index_ddls = []
        if do_drop_rebuild:
            with self.connection.cursor() as cursor:
                cursor.execute(
                    "SELECT i.indexname, i.indexdef "
                    "FROM pg_indexes i "
                    "JOIN pg_class c ON c.relname = i.indexname "
                    "JOIN pg_index x ON x.indexrelid = c.oid "
                    "WHERE i.schemaname = 'plexaridb' "
                    "  AND i.tablename = ANY(%s) "
                    "  AND NOT x.indisprimary",
                    (list(bulk_tables),),
                )
                index_ddls = cursor.fetchall()
                for name, _ddl in index_ddls:
                    cursor.execute(f"DROP INDEX IF EXISTS plexaridb.{name}")
                # Disable triggers — backfill is handled explicitly post-load below.
                for tbl in bulk_tables:
                    cursor.execute(f"ALTER TABLE plexaridb.{tbl} DISABLE TRIGGER USER")

        # If anything below raises, restore the indexes/triggers we dropped
        # so the DB isn't left in an unusable state for the next run.
        try:
            self._bulk_load_inner(dataset_queries, index_ddls, bulk_tables)
        except Exception:
            with self.connection.cursor() as cursor:
                # Re-enable triggers first; index recreation can be slow but
                # at least leaves the DB queryable.
                for tbl in bulk_tables:
                    try:
                        cursor.execute(f"ALTER TABLE plexaridb.{tbl} ENABLE TRIGGER USER")
                    except Exception:
                        pass
                for _name, ddl in index_ddls:
                    try:
                        cursor.execute(ddl)
                    except Exception:
                        pass
            raise

    def _bulk_load_inner(self, dataset_queries, index_ddls, bulk_tables):
        import json
        import io
        node_buf = []   # rows of (node_id, node_type, node_labels, properties_json)
        edge_buf = []   # rows of (from_node, to_node, edge_type, properties_json)
        edge_id = 1     # contiguous edge_id stream — sequence is restarted in cleanup
        type_ids = {}   # edge_type -> interned id (pdb_edge_type_id registers-or-returns)

        def type_id_of(etype):
            tid = type_ids.get(etype)
            if tid is None:
                with self.connection.cursor() as cursor:
                    cursor.execute("SELECT pdb_edge_type_id(%s)", (etype,))
                    tid = cursor.fetchone()[0]
                type_ids[etype] = tid
            return tid

        def flush_nodes():
            if not node_buf:
                return
            sio = io.StringIO()
            for nid, ntype, labels, props in node_buf:
                # Tab-delimited COPY format: empty array as {}, jsonb as text.
                # Escape backslashes/tabs/newlines in the JSON literal.
                lbl = "{" + ntype + "}"  # node_labels = ARRAY[node_type] — required for Cypher
                pj = props.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")
                sio.write(f"{nid}\t{ntype}\t{lbl}\t{pj}\n")
            sio.seek(0)
            with self.connection.cursor() as cursor:
                cursor.copy_expert(
                    "COPY pdb_nodes (node_id, node_type, node_labels, properties) "
                    "FROM STDIN WITH (FORMAT text, DELIMITER E'\\t')",
                    sio,
                )
            node_buf.clear()

        def flush_edges():
            nonlocal edge_id
            if not edge_buf:
                return
            # Topology for every edge; a payload row only where there are
            # properties (the split edge row).
            topo = io.StringIO()
            payload = io.StringIO()
            for src, dst, etype, props in edge_buf:
                topo.write(f"{edge_id}\t{src}\t{dst}\t{type_id_of(etype)}\n")
                if props not in ("{}", ""):
                    pj = props.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")
                    payload.write(f"{edge_id}\t{pj}\n")
                edge_id += 1
            topo.seek(0)
            payload.seek(0)
            with self.connection.cursor() as cursor:
                cursor.copy_expert(
                    "COPY pdb_edges_topology (edge_id, from_node, to_node, edge_type_id) "
                    "FROM STDIN WITH (FORMAT text, DELIMITER E'\\t')",
                    topo,
                )
                cursor.copy_expert(
                    "COPY pdb_edge_payload (edge_id, properties) "
                    "FROM STDIN WITH (FORMAT text, DELIMITER E'\\t')",
                    payload,
                )
            edge_buf.clear()

        BATCH = 50000

        for query, params in dataset_queries:
            q = query.strip()
            if "pdb_create_node" in q:
                # params: {node_id, node_type, properties}
                props = params.get("properties", {})
                pj = json.dumps(props) if isinstance(props, dict) else str(props)
                node_buf.append(
                    (params["node_id"], params["node_type"], params["node_type"], pj)
                )
                if len(node_buf) >= BATCH:
                    flush_nodes()
            elif "pdb_create_edge" in q:
                # params: {from_node, to_node, edge_type, properties}
                props = params.get("properties", {})
                pj = json.dumps(props) if isinstance(props, dict) else str(props)
                # Edges depend on nodes existing — flush nodes first.
                if node_buf:
                    flush_nodes()
                edge_buf.append(
                    (params["from_node"], params["to_node"], params["edge_type"], pj)
                )
                if len(edge_buf) >= BATCH:
                    flush_edges()
            else:
                # Unknown query in the load stream — flush what we have so
                # ordering is preserved, then run it normally.
                flush_nodes()
                flush_edges()
                self.execute_query(query, params)

        # Final flush
        flush_nodes()
        flush_edges()

        # Rebuild the indexes we dropped above and re-enable triggers. The
        # rebuild on a fully populated table is much cheaper than maintaining
        # the indexes during COPY: a single sorted scan vs N×log(N) per-row
        # B-tree inserts.
        if index_ddls:
            with self.connection.cursor() as cursor:
                for _name, ddl in index_ddls:
                    cursor.execute(ddl)
                for tbl in bulk_tables:
                    cursor.execute(f"ALTER TABLE plexaridb.{tbl} ENABLE TRIGGER USER")

        # Default-graph membership is the row's in_default bit (column
        # default true), so a COPY with the triggers disabled lands every
        # row in the default graph with nothing to backfill; the junction
        # tables hold named-graph rows only and refuse a graph-1 row.
        # Check rather than assume: pdb_projection_create reads through
        # the membership layer, and a row outside the default graph would
        # silently vanish from pagerank / community_detection.
        with self.connection.cursor() as cursor:
            cursor.execute(
                "SELECT (SELECT count(*) FROM pdb_nodes WHERE NOT in_default), "
                "       (SELECT count(*) FROM pdb_edges_topology WHERE NOT in_default)"
            )
            nodes_out, edges_out = cursor.fetchone()
            if nodes_out or edges_out:
                raise RuntimeError(
                    f"bulk_load: {nodes_out} nodes and {edges_out} edges are "
                    "outside the default graph after COPY"
                )

    def cleanup(self):
        """Cleanup after benchmarking"""
        try:
            # Clear test data (skip when PLEXARIDB_KEEP_DATA=1 is set, useful
            # for inspecting query plans against the just-loaded dataset)
            import os
            if os.getenv("PLEXARIDB_KEEP_DATA") != "1":
                self._cleanup_test_data()

            # Close connection
            if self.connection:
                self.connection.close()
                self.connection = None

        except Exception:
            pass

    def get_version(self) -> str:
        """Get PlexariDB version"""
        try:
            result = self.execute_query("SELECT version()", {})
            return result[0]["version"] if result else "unknown"
        except:
            return "unknown"

    def engine_info(self) -> Dict[str, Any]:
        """The versions measured: PostgreSQL server and the extension."""
        info = {}
        try:
            rows = self.execute_query("SELECT version() AS v", {})
            info["postgresql"] = rows[0]["v"] if rows else "unknown"
        except Exception:
            info["postgresql"] = "unknown"
        try:
            rows = self.execute_query(
                "SELECT extversion AS v FROM pg_extension WHERE extname = 'plexaridb'", {})
            info["plexaridb"] = rows[0]["v"] if rows else "absent"
        except Exception:
            info["plexaridb"] = "unknown"
        return info

    def get_performance_stats(self) -> Dict[str, Any]:
        """Get performance statistics"""
        try:
            # Get node and edge counts
            nodes = self.execute_query("SELECT COUNT(*) as count FROM pdb_nodes", {})
            edges = self.execute_query("SELECT COUNT(*) as count FROM pdb_edges", {})

            return {
                "node_count": int(nodes[0]["count"]) if nodes else 0,
                "edge_count": int(edges[0]["count"]) if edges else 0,
                "version": self.get_version(),
            }
        except:
            return {"error": "Failed to get stats"}
