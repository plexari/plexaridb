# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PlexariDB Professional Benchmark Framework
Base workload class inspired by Memgraph's benchgraph methodology
"""

import random
from abc import ABC, abstractmethod
from typing import List, Tuple, Dict, Any


# Vendors that use native SQL (psycopg2). All others use Cypher (Bolt).
_SQL_VENDORS = {"plexaridb", "age"}


class BenchmarkContext:
    """Stores benchmark configuration and runtime context"""

    def __init__(self, vendor_name: str, **kwargs):
        self.vendor_name = vendor_name
        self.single_threaded_runtime_sec = kwargs.get("single_threaded_runtime_sec", 10)
        self.num_workers = kwargs.get("num_workers", 1)
        self.warm_up = kwargs.get("warm_up", "cold")
        self.export_results = kwargs.get("export_results", None)

    @property
    def uses_sql(self) -> bool:
        """True if this vendor uses native SQL, False if Cypher/Bolt."""
        return self.vendor_name in _SQL_VENDORS


class Workload(ABC):
    """
    Base workload class for PlexariDB benchmarks

    Inspired by Memgraph's benchgraph framework:
    https://memgraph.com/blog/benchmark-memgraph-or-neo4j-with-benchgraph
    """

    NAME = None  # Must be defined in subclasses

    def __init__(self, benchmark_context: BenchmarkContext):
        self.benchmark_context = benchmark_context
        if not self.NAME:
            raise ValueError("Workload must define NAME class attribute")

    @abstractmethod
    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """
        Generate dataset creation queries

        Returns:
            List of (query_string, parameters) tuples
        """
        pass

    @abstractmethod
    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """
        Generate index creation queries

        Returns:
            List of (query_string, parameters) tuples
        """
        pass

    def get_benchmark_queries(self) -> Dict[str, callable]:
        """
        Get all benchmark queries from methods starting with 'benchmark__'

        Returns:
            Dict mapping query names to callable methods
        """
        # BENCH_SKIP_QUERIES: full names ("interactive.ic9_recent_messages_fof")
        # a run leaves out, comma-separated -- a Bolt pass skips the
        # queries the engine does not yet answer on that path,
        # and the record names them as not run rather than timing a
        # failure.
        import os
        skip = {q.strip() for q in os.getenv("BENCH_SKIP_QUERIES", "").split(",") if q.strip()}
        queries = {}
        for attr_name in dir(self):
            if attr_name.startswith("benchmark__"):
                # Parse benchmark__group__name format
                parts = attr_name.split("__")
                if len(parts) >= 3:
                    group = parts[1]
                    name = parts[2]
                    full_name = f"{group}.{name}"
                    if full_name in skip:
                        continue
                    queries[full_name] = getattr(self, attr_name)
        return queries

    def post_load_queries(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Queries to run after dataset loading (e.g., GDS projections).

        For PlexariDB, build the graph store (pdb_graph_store_build).  This
        is analogous to Neo4j's gds.graph.project — a one-time setup cost
        paid before per-query timing starts, so the algorithms that read
        the store's CSR (compressed sparse row) adjacency directly
        (triangle count, clustering and the rest) can use it.

        Excluded from per-query timing for fairness (Neo4j projection is
        also excluded).  Subclasses overriding this should call super().
        """
        vendor = getattr(self.benchmark_context, "vendor_name", "")
        if vendor == "plexaridb":
            return [("SELECT pdb_graph_store_build()", {})]
        if vendor == "plexaridb-bolt":
            return [("CALL pdb_graph_store_build()", {})]
        if "neo4j" in vendor:
            # GDS projection — analogous to pdb_graph_store_build above.
            # Without this, gds.pageRank.stream('testGraph') errors with
            # "Graph with name `testGraph` does not exist" and the bench
            # harness silently records a near-instant "success" instead of
            # failing.
            # Drop any stale projection from a previous run first.
            return [
                (
                    "CALL gds.graph.exists('testGraph') YIELD exists "
                    "WITH exists WHERE exists "
                    "CALL gds.graph.drop('testGraph') YIELD graphName "
                    "RETURN graphName",
                    {},
                ),
                (
                    "CALL gds.graph.project('testGraph', 'TestNode', "
                    "{CONNECTS: {orientation: 'NATURAL'}})",
                    {},
                ),
            ]
        return []

    def supports_vendor(self, vendor_name: str) -> bool:
        """Check if this workload supports the given vendor"""
        return True  # Default: support all vendors

    def get_vendor_specific_query(self, base_query: str, vendor_name: str) -> str:
        """
        Adapt queries for specific vendors if needed

        Args:
            base_query: The base SQL/Cypher query
            vendor_name: Target vendor (plexaridb, neo4j, memgraph)

        Returns:
            Vendor-specific query string
        """
        # Default: return base query unchanged
        # Subclasses can override for vendor-specific adaptations
        return base_query


class GraphWorkload(Workload):
    """Base class for graph algorithm workloads"""

    def __init__(
        self,
        benchmark_context: BenchmarkContext,
        node_count: int = 1000,
        edge_count: int = 3000,
    ):
        super().__init__(benchmark_context)
        self.node_count = node_count
        self.edge_count = edge_count

    def generate_random_graph(
        self,
    ) -> Tuple[List[Tuple[str, Dict]], List[Tuple[str, Dict]]]:
        """
        Generate a random graph using optimized batch operations.

        PlexariDB: uses pdb_batch_create_nodes/edges (array-based, single call
        per batch). Falls back to generate_series for very large graphs.

        Neo4j/Memgraph: uses UNWIND for batch Cypher creates.

        Returns:
            Tuple of (node_queries, edge_queries)
        """
        random.seed(42)
        vendor = self.benchmark_context.vendor_name
        batch_size = 1000  # Rows per batch call

        node_queries = []
        edge_queries = []

        if self.benchmark_context.uses_sql:
            # Batch node creation via pdb_batch_create_nodes(bigint[], text[], jsonb[])
            for start in range(1, self.node_count + 1, batch_size):
                end = min(start + batch_size, self.node_count + 1)
                ids = list(range(start, end))
                count = len(ids)
                node_queries.append(
                    (
                        f"SELECT pdb_batch_create_nodes("
                        f"  (SELECT array_agg(id) FROM generate_series({start}, {end - 1}) id),"
                        f"  (SELECT array_agg('TestNode'::text) FROM generate_series(1, {count})),"
                        f"  (SELECT array_agg(jsonb_build_object('benchmark', true, 'id', id)) "
                        f"   FROM generate_series({start}, {end - 1}) id)"
                        f")",
                        {},
                    )
                )

            # Generate edge data
            from_nodes = []
            to_nodes = []
            for _ in range(self.edge_count):
                f = random.randint(1, self.node_count)
                t = random.randint(1, self.node_count)
                if f != t:
                    from_nodes.append(f)
                    to_nodes.append(t)

            # Batch edge creation via pdb_batch_create_edges
            for start in range(0, len(from_nodes), batch_size):
                batch_from = from_nodes[start : start + batch_size]
                batch_to = to_nodes[start : start + batch_size]
                count = len(batch_from)
                from_arr = (
                    "ARRAY[" + ",".join(str(x) for x in batch_from) + "]::bigint[]"
                )
                to_arr = "ARRAY[" + ",".join(str(x) for x in batch_to) + "]::bigint[]"
                edge_queries.append(
                    (
                        f"SELECT pdb_batch_create_edges("
                        f"  {from_arr},"
                        f"  {to_arr},"
                        f"  (SELECT array_agg('CONNECTS'::text) FROM generate_series(1, {count})),"
                        f"  (SELECT array_agg(jsonb_build_object('weight', 1.0)) FROM generate_series(1, {count}))"
                        f")",
                        {},
                    )
                )
        else:
            # Cypher-based runners (Neo4j, Memgraph, plexaridb-bolt)
            # Create index for Neo4j/Memgraph (plexaridb-bolt has built-in indexes)
            if vendor in ("neo4j", "memgraph"):
                node_queries.append(
                    (
                        "CREATE INDEX test_node_id IF NOT EXISTS FOR (n:TestNode) ON (n.id)",
                        {},
                    )
                )

            # Batch node creation via UNWIND
            for start in range(1, self.node_count + 1, batch_size):
                end = min(start + batch_size, self.node_count + 1)
                node_queries.append(
                    (
                        f"UNWIND range({start}, {end - 1}) AS id "
                        f"CREATE (n:TestNode {{id: id, type: 'test'}})",
                        {},
                    )
                )

            # Step 3: Generate edge pairs
            from_nodes = []
            to_nodes = []
            for _ in range(self.edge_count):
                f = random.randint(1, self.node_count)
                t = random.randint(1, self.node_count)
                if f != t:
                    from_nodes.append(f)
                    to_nodes.append(t)

            # Step 4: Batch edge creation via UNWIND (index makes MATCH fast)
            for start in range(0, len(from_nodes), batch_size):
                batch_from = from_nodes[start : start + batch_size]
                batch_to = to_nodes[start : start + batch_size]
                pairs = list(zip(batch_from, batch_to))
                pairs_str = "[" + ",".join(f"{{f:{f},t:{t}}}" for f, t in pairs) + "]"
                edge_queries.append(
                    (
                        f"UNWIND {pairs_str} AS pair "
                        f"MATCH (a:TestNode {{id: pair.f}}), (b:TestNode {{id: pair.t}}) "
                        f"CREATE (a)-[:CONNECTS {{weight: 1.0}}]->(b)",
                        {},
                    )
                )

        return node_queries, edge_queries
