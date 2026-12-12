# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
PageRank Benchmark Workloads for PlexariDB
Professional benchmark suite for PageRank algorithm performance
"""

import random
from typing import List, Tuple, Dict, Any
from .base import GraphWorkload, BenchmarkContext


class PageRankSmall(GraphWorkload):
    """Small PageRank workload - 1K nodes, 3K edges"""

    NAME = "pagerank_small"

    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=1000, edge_count=3000)

    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate small graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries

    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        if self.benchmark_context.uses_sql:
            return []
        elif "plexaridb" in self.benchmark_context.vendor_name:
            # PlexariDB has built-in indexes on pdb_nodes
            return []
        elif "neo4j" in self.benchmark_context.vendor_name:
            return [
                (
                    "CREATE INDEX test_node_id IF NOT EXISTS FOR (n:TestNode) ON (n.id)",
                    {},
                ),
                (
                    "CREATE INDEX test_edge_weight IF NOT EXISTS FOR ()-[r:CONNECTS]-() ON (r.weight)",
                    {},
                ),
            ]
        else:
            # Generic indexes
            return []

    def benchmark__performance__pagerank_basic(self):
        """Basic PageRank execution"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 1000)", {})
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        elif "memgraph" in self.benchmark_context.vendor_name:
            return ("CALL pagerank.get() YIELD node, rank RETURN count(*)", {})
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )

    def benchmark__performance__pagerank_top_10(self):
        """PageRank with top 10 results"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT node_id, pagerank_score FROM pdb_pagerank(0.85, 10, 10) ORDER BY pagerank_score DESC LIMIT 10",
                {},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 10) YIELD node_id, pagerank_score RETURN node_id, pagerank_score ORDER BY pagerank_score DESC LIMIT 10",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN nodeId, score ORDER BY score DESC LIMIT 10",
                {},
            )
        elif "memgraph" in self.benchmark_context.vendor_name:
            return (
                "CALL pagerank.get() YIELD node, rank RETURN node, rank ORDER BY rank DESC LIMIT 10",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )


class PageRankMedium(GraphWorkload):
    """Medium PageRank workload - 10K nodes, 30K edges"""

    NAME = "pagerank_medium"

    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=10000, edge_count=30000)

    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate medium graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries

    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        return PageRankSmall(self.benchmark_context).indexes_generator()

    def benchmark__performance__pagerank_enterprise(self):
        """Enterprise PageRank with optimizations"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)", {})
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 10) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        elif "memgraph" in self.benchmark_context.vendor_name:
            return ("CALL pagerank.get() YIELD node, rank RETURN count(*)", {})
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )

    def benchmark__convergence__pagerank_iterations(self):
        """Test PageRank convergence speed"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_pagerank(0.85, 3, 10)", {})
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 3, 10) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph', {maxIterations: 3}) YIELD nodeId, score RETURN count(*)",
                {},
            )
        elif "memgraph" in self.benchmark_context.vendor_name:
            return ("CALL pagerank.get() YIELD node, rank RETURN count(*)", {})
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )


class PageRankLarge(GraphWorkload):
    """Large PageRank workload - 100K nodes, 300K edges"""

    NAME = "pagerank_large"

    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=100000, edge_count=300000)

    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate large graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries

    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        return PageRankSmall(self.benchmark_context).indexes_generator()

    def benchmark__scalability__pagerank_massive(self):
        """Massive scale PageRank test"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT COUNT(*) FROM pdb_pagerank(0.85, 5, $node_count)",
                {"node_count": self.node_count},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )

    def benchmark__memory__pagerank_optimization(self):
        """Test memory optimization strategies"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT node_id FROM pdb_pagerank(0.85, 5, $node_count) ORDER BY pagerank_score DESC LIMIT 1",
                {"node_count": self.node_count},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN nodeId ORDER BY score DESC LIMIT 1",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )


class PageRankUltra(GraphWorkload):
    """Ultra-scale PageRank workload - 500K nodes, 1.5M edges"""

    NAME = "pagerank_ultra"

    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=500000, edge_count=1500000)

    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate ultra-scale graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries

    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        return PageRankSmall(self.benchmark_context).indexes_generator()

    def benchmark__scalability__pagerank_ultra_massive(self):
        """Ultra-massive scale PageRank test - 500K nodes"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT COUNT(*) FROM pdb_pagerank(0.85, 5, $node_count)",
                {"node_count": self.node_count},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )

    def benchmark__performance__pagerank_ultra_speed(self):
        """Test ultra-scale performance optimization"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT node_id FROM pdb_pagerank(0.85, 5, $node_count) ORDER BY pagerank_score DESC LIMIT 1",
                {"node_count": self.node_count},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('testGraph') YIELD nodeId, score RETURN nodeId ORDER BY score DESC LIMIT 1",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )


class PageRankRealWorld(GraphWorkload):
    """Real-world PageRank workload using Stanford SNAP data"""

    NAME = "pagerank_real_world"

    def __init__(
        self, benchmark_context: BenchmarkContext, dataset_name: str = "facebook"
    ):
        # Real-world datasets have varying sizes
        self.dataset_name = dataset_name
        if dataset_name == "facebook":
            super().__init__(benchmark_context, node_count=4039, edge_count=88234)
        elif dataset_name == "github":
            super().__init__(benchmark_context, node_count=37700, edge_count=289003)
        else:
            super().__init__(benchmark_context, node_count=5000, edge_count=15000)

    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Use pre-loaded real-world dataset"""
        # Assume dataset is already loaded via separate loader script
        return []

    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Indexes for real-world data"""
        return PageRankSmall(self.benchmark_context).indexes_generator()

    def benchmark__real_world__facebook_pagerank(self):
        """PageRank on Facebook social network"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, $node_count)",
                {"node_count": self.node_count},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('facebookGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )

    def benchmark__real_world__github_pagerank(self):
        """PageRank on GitHub developer network"""
        if self.benchmark_context.uses_sql:
            return (
                "SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, $node_count)",
                {"node_count": self.node_count},
            )
        elif "plexaridb" in self.benchmark_context.vendor_name:
            return (
                "CALL pdb.pagerank(0.85, 10, 1000) YIELD node_id, pagerank_score RETURN count(*) AS cnt",
                {},
            )
        elif "neo4j" in self.benchmark_context.vendor_name:
            return (
                "CALL gds.pageRank.stream('githubGraph') YIELD nodeId, score RETURN count(*)",
                {},
            )
        else:
            raise NotImplementedError(
                f"PageRank not implemented for {self.benchmark_context.vendor_name}"
            )
