# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Centrality Benchmark Workloads for PlexariDB
Professional benchmark suite for centrality algorithm performance
"""

import random
from typing import List, Tuple, Dict, Any
from .base import GraphWorkload, BenchmarkContext


# The sampled betweenness arm on both engines samples this many source
# nodes and keeps this many of the highest scores, so the two engines do
# the same work.
BETWEENNESS_SAMPLE_SIZE = 100
BETWEENNESS_SAMPLE_TOP_K = 50


class BetweennessCentralitySmall(GraphWorkload):
    """Small Betweenness Centrality workload - 1K nodes, 3K edges"""
    
    NAME = "betweenness_small"
    
    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=1000, edge_count=3000)
    
    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate small graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries
    
    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        if self.benchmark_context.uses_sql:
            # PlexariDB has built-in optimizations
            return []
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return [
                ("CREATE INDEX test_node_id IF NOT EXISTS FOR (n:TestNode) ON (n.id)", {}),
                ("CREATE INDEX test_edge_weight IF NOT EXISTS FOR ()-[r:CONNECTS]-() ON (r.weight)", {}),
            ]
        else:
            return []
    
    def benchmark__performance__betweenness_basic(self):
        """Basic Betweenness Centrality execution"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_betweenness_centrality(10)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.betweenness.stream('testGraph') YIELD nodeId, score RETURN count(*)", {})
        else:
            raise NotImplementedError(f"Betweenness not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__betweenness_top_5(self):
        """Betweenness Centrality with top 5 results"""
        if self.benchmark_context.uses_sql:
            return ("SELECT node_id, centrality_score FROM pdb_betweenness_centrality(5) ORDER BY centrality_score DESC LIMIT 5", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.betweenness.stream('testGraph') YIELD nodeId, score RETURN nodeId, score ORDER BY score DESC LIMIT 5", {})
        else:
            raise NotImplementedError(f"Betweenness not implemented for {self.benchmark_context.vendor_name}")


class ClosenessCentralitySmall(GraphWorkload):
    """Small Closeness Centrality workload - 1K nodes, 3K edges"""
    
    NAME = "closeness_small"
    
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
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return [
                ("CREATE INDEX test_node_id IF NOT EXISTS FOR (n:TestNode) ON (n.id)", {}),
                ("CREATE INDEX test_edge_weight IF NOT EXISTS FOR ()-[r:CONNECTS]-() ON (r.weight)", {}),
            ]
        else:
            return []
    
    def benchmark__performance__closeness_basic(self):
        """Basic Closeness Centrality execution"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_closeness_centrality(10)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # Neo4j Community has no closeness centrality; a plain node count
            # stands in, so the two engines' numbers are not comparable.
            return ("MATCH (n:TestNode) RETURN count(n)", {})  # a stand-in, not closeness
        else:
            raise NotImplementedError(f"Closeness not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__closeness_top_5(self):
        """Closeness Centrality with top 5 results"""
        if self.benchmark_context.uses_sql:
            return ("SELECT node_id, centrality_score FROM pdb_closeness_centrality(5) ORDER BY centrality_score DESC LIMIT 5", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # Degree stands in for closeness, which Neo4j Community lacks.
            return ("MATCH (n:TestNode) RETURN n.id as nodeId, size((n)--()) as score ORDER BY score DESC LIMIT 5", {})
        else:
            raise NotImplementedError(f"Closeness not implemented for {self.benchmark_context.vendor_name}")


class DegreeCentralitySmall(GraphWorkload):
    """Small Degree Centrality workload - 1K nodes, 3K edges"""
    
    NAME = "degree_small"
    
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
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return [
                ("CREATE INDEX test_node_id IF NOT EXISTS FOR (n:TestNode) ON (n.id)", {}),
            ]
        else:
            return []
    
    def benchmark__performance__degree_basic(self):
        """Basic Degree Centrality execution"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_degree_centrality('both', 10)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.degree.stream('testGraph') YIELD nodeId, score RETURN count(*)", {})
        else:
            raise NotImplementedError(f"Degree centrality not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__degree_top_10(self):
        """Degree Centrality with top 10 results"""
        if self.benchmark_context.uses_sql:
            return ("SELECT node_id, degree_score FROM pdb_degree_centrality('both', 10) ORDER BY degree_score DESC", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.degree.stream('testGraph') YIELD nodeId, score RETURN nodeId, score ORDER BY score DESC LIMIT 10", {})
        else:
            raise NotImplementedError(f"Degree centrality not implemented for {self.benchmark_context.vendor_name}")


class BetweennessCentralityMedium(GraphWorkload):
    """Medium Betweenness Centrality workload - 10K nodes, 30K edges"""
    
    NAME = "betweenness_medium"
    
    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=10000, edge_count=30000)
    
    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate medium graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries
    
    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        return BetweennessCentralitySmall(self.benchmark_context).indexes_generator()
    
    def benchmark__scalability__betweenness_medium(self):
        """Medium-scale Betweenness Centrality test"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_betweenness_centrality(20)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.betweenness.stream('testGraph') YIELD nodeId, score RETURN count(*)", {})
        else:
            raise NotImplementedError(f"Betweenness not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__betweenness_sampling(self):
        """Betweenness Centrality with sampling optimization"""
        if self.benchmark_context.uses_sql:
            # Both arms do the same work: sample BETWEENNESS_SAMPLE_SIZE
            # random source nodes and keep the BETWEENNESS_SAMPLE_TOP_K
            # highest scores.  The first argument is top_k and the second
            # the number of sampled sources.
            return (
                "SELECT COUNT(*) FROM pdb_betweenness_centrality("
                f"{BETWEENNESS_SAMPLE_TOP_K}, {BETWEENNESS_SAMPLE_SIZE})",
                {},
            )
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return (
                "CALL gds.betweenness.stream('testGraph', "
                f"{{samplingSize: {BETWEENNESS_SAMPLE_SIZE}}}) "
                "YIELD nodeId, score "
                f"WITH score ORDER BY score DESC LIMIT {BETWEENNESS_SAMPLE_TOP_K} "
                "RETURN count(*)",
                {},
            )
        else:
            raise NotImplementedError(f"Betweenness not implemented for {self.benchmark_context.vendor_name}")
