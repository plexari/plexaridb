# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Neo4j Benchmark Runner
Professional runner for Neo4j benchmarks
"""

import os
import subprocess
import time
import json
from typing import List, Dict, Any, Optional
from .base import DatabaseRunner

try:
    from neo4j import GraphDatabase

    NEO4J_DRIVER_AVAILABLE = True
except ImportError:
    NEO4J_DRIVER_AVAILABLE = False


class Neo4jRunner(DatabaseRunner):
    """Runner for Neo4j Docker container"""

    def __init__(self, benchmark_context):
        super().__init__(benchmark_context)
        import os
        from .base import detect_docker_port, resolve_neo4j_endpoint

        # One resolver, shared with validate_ldbc.py, so both read the
        # same endpoint variables.
        self.host, self.bolt_port = resolve_neo4j_endpoint()
        self.http_port = os.getenv(
            "NEO4J_HTTP_PORT",
            detect_docker_port("neo4j", 7474) or "7474",
        )
        self.username = os.getenv("NEO4J_USER", "neo4j")
        self.password = os.getenv("NEO4J_PASSWORD", "benchmark")
        self.database_name = os.getenv("NEO4J_DB", "neo4j")
        self.driver = None

    def initialize(self):
        """Initialize Neo4j for benchmarking with performance optimizations"""

        # Ensure container is running
        self._ensure_container_running()

        # Apply performance optimizations
        self._apply_performance_optimizations()

        # Clear any existing test data
        self._cleanup_test_data()

        # JVM warm-up for fair comparison
        self._jvm_warmup()

    def _ensure_connection(self):
        """Ensure connection without cleanup (for --skip-load)."""
        self._ensure_container_running()
        self._apply_performance_optimizations()
        self._jvm_warmup()

    def _ensure_container_running(self):
        """Ensure Neo4j container is running"""
        if not NEO4J_DRIVER_AVAILABLE:
            raise RuntimeError(
                "Neo4j Python driver not available. Please install: pip install neo4j"
            )

        # Wait for Neo4j to be ready with retries
        for attempt in range(12):  # 12 attempts * 5 seconds = 60 seconds max
            try:
                # Create driver and test connection
                uri = f"bolt://{self.host}:{self.bolt_port}"
                self.driver = GraphDatabase.driver(
                    uri, auth=(self.username, self.password)
                )

                # Test connection with a simple query
                with self.driver.session() as session:
                    result = session.run("RETURN 1 as health_check")
                    result.single()

                return
            except Exception as e:
                if self.driver:
                    self.driver.close()
                    self.driver = None
                if attempt < 11:
                    time.sleep(5)
                else:
                    raise RuntimeError(f"Neo4j connection failed after 60 seconds: {e}")

    def _cleanup_test_data(self):
        """Clean up any existing test data"""
        try:
            # Clear all nodes and relationships
            self.execute_query("MATCH (n) DETACH DELETE n", {})

            # Drop any existing graph projections (avoid deprecation warnings)
            graph_names = ["testGraph", "facebookGraph", "githubGraph", "ldbcGraph"]
            for graph_name in graph_names:
                try:
                    # Check if graph exists before dropping to avoid deprecation warnings
                    result = self.execute_query(
                        f"CALL gds.graph.exists('{graph_name}') YIELD exists", {}
                    )
                    if result and result[0].get("exists", False):
                        self.execute_query(
                            f"CALL gds.graph.drop('{graph_name}') YIELD graphName", {}
                        )
                except:
                    pass  # Graph operations might fail, ignore

            # Drop all indexes to ensure clean state
            indexes_result = self.execute_query("SHOW INDEXES", {})
            for index in indexes_result:
                if "name" in index:
                    index_name = index["name"]
                    self.execute_query(f"DROP INDEX {index_name} IF EXISTS", {})

        except Exception as e:
            # Ignore cleanup errors - objects might not exist yet
            pass

    def execute_query(self, query: str, params: Dict[str, Any]) -> List[Dict[str, Any]]:
        """Execute query in Neo4j using Python driver.

        Per-query timeout: at the largest scale factors some Neo4j plans
        run for hours with no progress (a three-hop traversal across the
        HAS_MEMBER edges builds billions of intermediate paths before
        DISTINCT collapses them), and the bench runs each query several
        times for warm-up and samples, so one such query would stall the
        run.  NEO4J_QUERY_TIMEOUT_S caps each call so the runner records a
        failure and moves on, as a real user would give up.  Default
        300 s; a query exceeding it surfaces as "Neo4j query timed out
        (>Ns)" in the bench output.
        """
        if not self.driver:
            raise RuntimeError("Neo4j driver not initialized. Call initialize() first.")

        timeout_s = float(os.getenv("NEO4J_QUERY_TIMEOUT_S", "300"))

        try:
            with self.driver.session() as session:
                # begin_transaction(timeout=...) sets a server-enforced cap;
                # the server kills a runaway query after the deadline and the
                # client raises TransactionTimedOut, which we catch below.
                tx = session.begin_transaction(timeout=timeout_s)
                try:
                    result = tx.run(query, params)
                    records = []
                    for record in result:
                        records.append({k: record[k] for k in record.keys()})
                    tx.commit()
                    return records
                except Exception:
                    try:
                        tx.rollback()
                    except Exception:
                        pass
                    raise

        except Exception as e:
            error_msg = str(e)
            # Server-side timeout signals
            if (
                "transaction has been terminated" in error_msg.lower()
                or "TransactionTimedOut" in error_msg
                or "timed out" in error_msg.lower()
            ):
                raise RuntimeError(
                    f"Neo4j query timed out (>{timeout_s:.0f}s): {error_msg[:200]}"
                )
            # Some Neo4j operations (like graph drops) may "fail" but still work
            if "does not exist" in error_msg or "NotFound" in error_msg:
                return []
            raise RuntimeError(f"Neo4j query failed: {e}")

    def _detect_container(self):
        """Find the Neo4j Docker container name. Returns None if not running
        as a discoverable container (e.g. remote Neo4j) — in which case
        bulk_load falls back to UNWIND-over-Bolt."""
        try:
            result = subprocess.run(
                ["docker", "ps", "--format", "{{.Names}}\t{{.Image}}"],
                capture_output=True, text=True, timeout=5,
            )
            for line in result.stdout.splitlines():
                if not line:
                    continue
                name, image = (line.split("\t", 1) + [""])[:2]
                if "neo4j" in name.lower() or "neo4j" in image.lower():
                    return name
        except Exception:
            pass
        return None

    def bulk_load(self, dataset_queries):
        """Bulk-load via `neo4j-admin database import full` when the runner
        controls a Docker'd Neo4j; falls back to UNWIND-over-Bolt otherwise.

        neo4j-admin reads CSVs and writes store files directly — bypasses the
        transaction layer, indexes, and constraints, where the UNWIND batch
        path still routes every edge through MATCH+CREATE.

        Required dance: stop Neo4j, write CSVs to /var/lib/neo4j/import/,
        run the importer with --overwrite-destination, fix file ownership
        (importer runs as root inside the container), restart Neo4j, wait
        for Bolt readiness, reconnect.
        """
        container = self._detect_container()
        if container:
            return self._bulk_load_neo4j_admin(container, dataset_queries)
        # Fallback: UNWIND-over-Bolt (batched, so far cheaper than per-row,
        # but dearer than neo4j-admin import; used when the container is
        # unreachable, e.g. remote Neo4j).
        return self._bulk_load_unwind(dataset_queries)

    def _bulk_load_neo4j_admin(self, container, dataset_queries):
        import re
        import os
        import csv
        import tempfile

        # Bucketing every record into Python dicts before writing CSVs holds
        # the whole dataset in the Python heap, which does not fit at the
        # larger scale factors. Stream instead:
        #   pass 1 — scan once to discover the per-label / per-edge-type key
        #            union (cheap: only the schema, not the data, is kept).
        #   pass 2 — re-iterate and write rows directly to disk-backed CSVs.
        # This depends on dataset_queries being re-iterable; the LDBC
        # workload's _StreamedDataset re-builds the iterator on each pass.

        # UNWIND-style queries self-batch (one query = N rows) and will be
        # mishandled by the CSV pipeline below (one query treated as one row).
        # Detect them up-front and route through the Bolt fallback path.
        unwind_re = re.compile(r"\bUNWIND\b", re.IGNORECASE)

        node_re = re.compile(r"CREATE \(n:(\w+) \{(.+)\}\)")
        edge_re = re.compile(
            r"MATCH \(a \{id: \$from_id\}\), \(b \{id: \$to_id\}\) "
            r"CREATE \(a\)-\[:(\w+)(?: \{(.+)\})?\]->\(b\)"
        )

        # Pass 1 — schema discovery + counts (used for the "unrecognised"
        # fallback decision below). We stash unrecognised queries as we go;
        # there are typically only a handful so the memory cost is fine.
        node_keys = {}      # label -> set of property keys seen
        edge_keys = {}      # etype -> set of property keys (excluding from/to)
        node_types = {}     # label -> {key: neo4j-admin type suffix}
        edge_types = {}     # etype -> {key: neo4j-admin type suffix}
        any_node = False
        any_edge = False
        any_unwind = False
        unrecognised = []

        def _type_suffix(v):
            """neo4j-admin CSV header type for a Python value. Untyped
            columns import as strings, which silently diverges from the
            Bolt/PG loaders (workFrom would read back as '2001', not 2001,
            and the engines' results would differ)."""
            if isinstance(v, bool):
                return ":boolean"
            if isinstance(v, int):
                return ":long"
            if isinstance(v, float):
                return ":double"
            return ""

        def _merge_types(tmap, params, skip):
            for k, v in params.items():
                if k in skip or v is None:
                    continue
                s = _type_suffix(v)
                if k not in tmap:
                    tmap[k] = s
                elif tmap[k] != s:
                    tmap[k] = ""  # mixed types — import as string

        for query, params in dataset_queries:
            q = query.strip()
            if unwind_re.search(q):
                # UNWIND queries get the unwind fallback — defer all to it.
                any_unwind = True
                break
            mn = node_re.search(q)
            if mn:
                any_node = True
                label = mn.group(1)
                ks = node_keys.setdefault(label, set())
                ks.update(k for k in params if k != "id")
                _merge_types(node_types.setdefault(label, {}), params, ("id",))
                continue
            me = edge_re.search(q)
            if me:
                any_edge = True
                etype = me.group(1)
                ks = edge_keys.setdefault(etype, set())
                ks.update(k for k in params if k not in ("from_id", "to_id"))
                _merge_types(edge_types.setdefault(etype, {}), params,
                             ("from_id", "to_id"))
                continue
            unrecognised.append((query, params))

        if any_unwind:
            # Route the whole dataset through the UNWIND fallback path, which
            # has its own unwind_re check and forwards UNWIND queries to
            # execute_query as-is.
            return self._bulk_load_unwind(dataset_queries)

        if not any_node and not any_edge:
            # Nothing to bulk — just run anything else through normal path.
            for q, p in unrecognised:
                self.execute_query(q, p)
            return

        # Build CSVs in a host tempdir then copy into the container's import dir.
        host_tmp = tempfile.mkdtemp(prefix="neo4j_bulk_")
        try:
            # Open one writer per label/etype so pass 2 can dispatch by
            # regex match without buffering. Stable column order: id first
            # for nodes, then sorted props.
            node_writers = {}   # label -> (file_handle, csv.writer, sorted_keys)
            node_csv_paths = []
            for label, ks in node_keys.items():
                keys = sorted(ks)
                path = os.path.join(host_tmp, f"nodes_{label}.csv")
                fh = open(path, "w", newline="")
                w = csv.writer(fh)
                w.writerow(["id:ID", ":LABEL"] +
                           [k + node_types.get(label, {}).get(k, "")
                            for k in keys])
                node_writers[label] = (fh, w, keys)
                node_csv_paths.append((label, path))

            rel_writers = {}   # etype -> (file_handle, csv.writer, sorted_keys)
            rel_csv_paths = []
            for etype, ks in edge_keys.items():
                keys = sorted(ks)
                path = os.path.join(host_tmp, f"rels_{etype}.csv")
                fh = open(path, "w", newline="")
                w = csv.writer(fh)
                w.writerow([":START_ID", ":END_ID", ":TYPE"] +
                           [k + edge_types.get(etype, {}).get(k, "")
                            for k in keys])
                rel_writers[etype] = (fh, w, keys)
                rel_csv_paths.append((etype, path))

            try:
                # Pass 2 — write rows. We re-iterate the dataset; this
                # requires the workload to provide a re-iterable object
                # (LDBC's _StreamedDataset does — it calls the factory
                # again on each __iter__).
                for query, params in dataset_queries:
                    q = query.strip()
                    mn = node_re.search(q)
                    if mn:
                        label = mn.group(1)
                        _fh, w, keys = node_writers[label]
                        w.writerow(
                            [params.get("id", ""), label]
                            + [self._csv_value(params.get(k)) for k in keys]
                        )
                        continue
                    me = edge_re.search(q)
                    if me:
                        etype = me.group(1)
                        _fh, w, keys = rel_writers[etype]
                        w.writerow(
                            [params["from_id"], params["to_id"], etype]
                            + [self._csv_value(params.get(k)) for k in keys]
                        )
                        continue
                    # Unrecognised — already captured in pass 1, deferred.
            finally:
                for fh, _, _ in node_writers.values():
                    fh.close()
                for fh, _, _ in rel_writers.values():
                    fh.close()

            # Copy CSVs into the container's import dir.
            container_import = "/var/lib/neo4j/import/_bench"
            subprocess.run(
                ["docker", "exec", "--user", "root", container,
                 "rm", "-rf", container_import],
                check=False, capture_output=True,
            )
            subprocess.run(
                ["docker", "exec", "--user", "root", container,
                 "mkdir", "-p", container_import],
                check=True, capture_output=True,
            )
            for _, hp in node_csv_paths + rel_csv_paths:
                subprocess.run(
                    ["docker", "cp", hp, f"{container}:{container_import}/"],
                    check=True, capture_output=True,
                )

            # Stop Neo4j (the import requires the database offline).
            self._close_driver()
            subprocess.run(
                ["docker", "exec", "--user", "root", container, "neo4j", "stop"],
                check=False, capture_output=True, timeout=60,
            )

            # Build import command.
            cmd = [
                "docker", "exec", "--user", "root", container,
                "neo4j-admin", "database", "import", "full",
                "--overwrite-destination",
                "--id-type=integer",
            ]
            for label, hp in node_csv_paths:
                cmd.append(f"--nodes={container_import}/{os.path.basename(hp)}")
            for etype, hp in rel_csv_paths:
                cmd.append(f"--relationships={container_import}/{os.path.basename(hp)}")
            cmd.append(self.database_name)

            r = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
            if r.returncode != 0:
                raise RuntimeError(
                    f"neo4j-admin import failed (rc={r.returncode}):\n{r.stderr[-2000:]}"
                )

            # Importer ran as root; fix ownership so Neo4j can read the new
            # store files. Without this, Neo4j fails to start the database.
            subprocess.run(
                ["docker", "exec", "--user", "root", container,
                 "chown", "-R", "neo4j:neo4j", "/data"],
                check=False, capture_output=True,
            )

            # Restart container — `neo4j start` inside docker exec doesn't
            # always reattach cleanly; a full container restart is reliable.
            subprocess.run(
                ["docker", "restart", container],
                check=True, capture_output=True, timeout=60,
            )

            # Wait for Bolt to come back, then reconnect.
            self._wait_for_bolt_ready()
            self._ensure_container_running()

            # Run any unrecognised queries that we deferred.
            for q, p in unrecognised:
                self.execute_query(q, p)
        finally:
            import shutil
            shutil.rmtree(host_tmp, ignore_errors=True)

    @staticmethod
    def _csv_value(v):
        """Render a Python value for a Neo4j-admin CSV cell. Strings as-is
        (csv module handles quoting); None/empty as empty string."""
        if v is None:
            return ""
        return v

    def _close_driver(self):
        if self.driver:
            try:
                self.driver.close()
            except Exception:
                pass
            self.driver = None

    def _wait_for_bolt_ready(self, timeout_s=120):
        import socket
        import time as _t
        deadline = _t.time() + timeout_s
        while _t.time() < deadline:
            try:
                with socket.create_connection(
                    (self.host, int(self.bolt_port)), timeout=2
                ):
                    pass
                # Bolt port open; also check the database is online by
                # attempting a quick connect.
                try:
                    drv = GraphDatabase.driver(
                        f"bolt://{self.host}:{self.bolt_port}",
                        auth=(self.username, self.password),
                    )
                    with drv.session() as s:
                        s.run("RETURN 1").single()
                    drv.close()
                    return
                except Exception:
                    pass
            except Exception:
                pass
            _t.sleep(1)
        raise RuntimeError(
            f"Neo4j Bolt not ready after {timeout_s}s post-import"
        )

    def _bulk_load_unwind(self, dataset_queries):
        """Fallback when no Docker'd Neo4j container is reachable. Slower
        than neo4j-admin at million-edge scale (every edge goes through
        MATCH+CREATE) but stays online; useful for managed/remote Neo4j."""
        if not self.driver:
            raise RuntimeError("Neo4j driver not initialized. Call initialize() first.")

        import re

        BATCH = 10000
        node_buckets = {}
        edge_buckets = {}

        # UNWIND-style queries already do their own batching inline; the
        # bucketing-by-regex below assumes one query per row and double-counts
        # if we let UNWIND queries through.  Run them straight via Bolt.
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
            if not rows:
                return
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
                for i in range(0, len(payload), BATCH):
                    chunk = payload[i : i + BATCH]
                    session.run(cypher, {"rows": chunk})

        def flush_all():
            for label, rows in list(node_buckets.items()):
                flush_node_bucket(label, rows)
                node_buckets[label] = []
            for (label, prop_keys), rows in list(edge_buckets.items()):
                flush_edge_bucket(label, list(prop_keys), rows)
                edge_buckets[(label, prop_keys)] = []

        for query, params in dataset_queries:
            q = query.strip()
            # Skip UNWIND queries — they self-batch. Letting them through the
            # node_re/edge_re bucketing causes the regex to match the inner
            # CREATE clause and treat the whole UNWIND as a single empty row.
            # 100 batches of 1000-node UNWINDs → 100 empty nodes loaded.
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

    def cleanup(self, **kwargs):
        """Cleanup after benchmarking (data preserved for --skip-load reuse)."""
        try:
            if self.driver:
                self.driver.close()
                self.driver = None
        except Exception as e:
            pass

    def get_version(self) -> str:
        """Get Neo4j version"""
        try:
            result = self.execute_query(
                "CALL dbms.components() YIELD versions RETURN versions[0] as version",
                {},
            )
            return result[0]["version"] if result else "unknown"
        except:
            return "unknown"

    def engine_info(self) -> Dict[str, Any]:
        """The versions measured: Neo4j kernel, edition and GDS.  Recorded
        in every result file so a comparison names its baseline."""
        info = {"neo4j": self.get_version()}
        try:
            rows = self.execute_query(
                "CALL dbms.components() YIELD edition RETURN edition", {})
            info["edition"] = rows[0]["edition"] if rows else "unknown"
        except Exception:
            info["edition"] = "unknown"
        try:
            rows = self.execute_query("RETURN gds.version() AS v", {})
            info["gds"] = rows[0]["v"] if rows else "unknown"
        except Exception:
            info["gds"] = "absent"
        return info

    def get_performance_stats(self) -> Dict[str, Any]:
        """Get performance statistics"""
        try:
            # Get node and relationship counts
            nodes = self.execute_query("MATCH (n) RETURN count(n) as count", {})
            edges = self.execute_query("MATCH ()-[r]->() RETURN count(r) as count", {})

            return {
                "node_count": nodes[0]["count"] if nodes else 0,
                "edge_count": edges[0]["count"] if edges else 0,
                "version": self.get_version(),
            }
        except:
            return {"error": "Failed to get stats"}

    def create_graph_projection(self, graph_name: str = "testGraph"):
        """Create GDS graph projection for algorithms"""
        try:
            projection_query = f"""
            CALL gds.graph.project(
                '{graph_name}',
                'Person',
                {{
                    FRIEND: {{
                        orientation: 'UNDIRECTED',
                        properties: 'weight'
                    }}
                }},
                {{
                    nodeProperties: 'id',
                    readConcurrency: 4
                }}
            )
            """
            self.execute_query(projection_query, {})
        except Exception as e:
            # Graph might already exist
            if "already exists" not in str(e):
                raise

    def preserve_projections_for_speed(self):
        """Skip dropping graph projections to speed up repeated benchmarks"""
        # This method can be called to preserve projections between runs
        # for faster subsequent benchmarks on the same dataset
        pass

    def _apply_performance_optimizations(self):
        """Apply enterprise-grade performance optimizations to Neo4j"""
        try:
            # Set optimal configuration values for benchmarking
            optimizations = [
                "CALL dbms.setConfigValue('dbms.memory.heap.max_size', '6G')",
                "CALL dbms.setConfigValue('dbms.memory.pagecache.size', '4G')",
                "CALL dbms.setConfigValue('server.bolt.thread_pool_max_size', '16')",
                "CALL dbms.setConfigValue('server.bolt.thread_pool_min_size', '4')",
                "CALL dbms.setConfigValue('server.db.checkpoint.interval.time', '15m')",
                "CALL dbms.setConfigValue('server.db.checkpoint.interval.tx', '100000')",
                "CALL dbms.setConfigValue('gds.graph.store.arrow.batch_size', '10000')",
            ]

            for optimization in optimizations:
                try:
                    self.execute_query(optimization, {})
                except Exception as e:
                    # Some settings might not be changeable at runtime
                    if "read-only" not in str(e).lower():
                        pass
        except Exception:
            pass

    def _jvm_warmup(self):
        """Perform JVM warm-up for fair performance comparison"""
        try:
            # Create small test data for warm-up
            warmup_queries = [
                "CREATE (n1:WarmupNode {id: 1}) RETURN n1",
                "CREATE (n2:WarmupNode {id: 2}) RETURN n2",
                "MATCH (n1:WarmupNode {id: 1}), (n2:WarmupNode {id: 2}) CREATE (n1)-[:WARMUP]->(n2)",
                "CALL gds.graph.project('warmupGraph', 'WarmupNode', {WARMUP: {orientation: 'UNDIRECTED'}})",
                "CALL gds.pageRank.stream('warmupGraph') YIELD nodeId, score RETURN count(*)",
                "CALL gds.graph.drop('warmupGraph') YIELD graphName",
                "MATCH (n:WarmupNode) DETACH DELETE n",
            ]

            # Run warm-up queries multiple times to warm JVM
            for iteration in range(3):
                for query in warmup_queries:
                    try:
                        self.execute_query(query, {})
                    except Exception as e:
                        # Ignore warm-up errors
                        pass

        except Exception as e:
            pass

    def create_optimized_graph_projection(self, graph_name: str = "testGraph"):
        """Create optimized GDS graph projection with performance tuning"""
        try:
            # Enhanced graph projection with performance optimizations
            projection_query = f"""
            CALL gds.graph.project(
                '{graph_name}',
                'Person',
                {{
                    FRIEND: {{
                        orientation: 'UNDIRECTED',
                        properties: 'weight'
                    }}
                }},
                {{
                    nodeProperties: ['id'],
                    readConcurrency: 4,
                    validateRelationships: false,
                    indexInverse: true
                }}
            )
            """
            self.execute_query(projection_query, {})

        except Exception as e:
            # Graph might already exist, try basic projection
            if "already exists" not in str(e):
                try:
                    basic_query = f"CALL gds.graph.project('{graph_name}', 'Person', {{FRIEND: {{orientation: 'UNDIRECTED'}}}})"
                    self.execute_query(basic_query, {})
                except Exception as e2:
                    pass
            else:
                pass
