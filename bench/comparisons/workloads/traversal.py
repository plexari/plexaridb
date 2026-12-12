# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Graph Traversal Benchmark Workloads for PlexariDB
Professional benchmark suite for graph traversal algorithm performance
"""

import random
from typing import List, Tuple, Dict, Any
from .base import GraphWorkload, BenchmarkContext


class BfsTraversalSmall(GraphWorkload):
    """Small BFS Traversal workload - 1K nodes, 3K edges"""
    
    NAME = "bfs_small"
    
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
    
    def benchmark__performance__bfs_depth_3(self):
        """BFS traversal to depth 3"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 3), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..3]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1})-[*1..3]-(end) RETURN count(DISTINCT end)", {})
        else:
            raise NotImplementedError(f"BFS not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__bfs_depth_5(self):
        """BFS traversal to depth 5"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 5), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..5]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1})-[*1..5]-(end) RETURN count(DISTINCT end)", {})
        else:
            raise NotImplementedError(f"BFS not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__bfs_depth_4(self):
        """BFS traversal to depth 4"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 4), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..4]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1})-[*1..4]-(end) RETURN count(DISTINCT end)", {})
        else:
            raise NotImplementedError(f"BFS not implemented for {self.benchmark_context.vendor_name}")


class DfsTraversalSmall(GraphWorkload):
    """Small DFS Traversal workload - 1K nodes, 3K edges"""
    
    NAME = "dfs_small"
    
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
    
    def benchmark__performance__dfs_depth_3(self):
        """DFS traversal to depth 3"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_dfs_traversal(1, 3), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # Neo4j GDS DFS traversal
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..3]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        else:
            raise NotImplementedError(f"DFS not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__dfs_depth_5(self):
        """DFS traversal to depth 5"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_dfs_traversal(1, 5), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..5]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        else:
            raise NotImplementedError(f"DFS not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__dfs_depth_4(self):
        """DFS traversal to depth 4"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_dfs_traversal(1, 4), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..4]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        else:
            raise NotImplementedError(f"DFS not implemented for {self.benchmark_context.vendor_name}")


class ShortestPathSmall(GraphWorkload):
    """Small Shortest Path workload - 1K nodes, 3K edges"""
    
    NAME = "shortest_path_small"
    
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
    
    def benchmark__performance__shortest_path_single(self):
        """Single shortest path between two nodes"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_find_shortest_path(1, 100), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # gds.util.asNode takes a numeric node id, not (label, {props}).
            # Resolve TestNode→internal_id first via MATCH, then pass to gds.
            return (
                "MATCH (s:TestNode {id:1}), (t:TestNode {id:100}) "
                "WITH s, t "
                "CALL gds.shortestPath.dijkstra.stream('testGraph', "
                "  {sourceNode: s, targetNode: t}) "
                "YIELD totalCost RETURN totalCost",
                {})
        else:
            raise NotImplementedError(f"Shortest path not implemented for {self.benchmark_context.vendor_name}")

    def benchmark__performance__shortest_path_multiple(self):
        """Multiple shortest paths from one source"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM (SELECT array_length(pdb_find_shortest_path(1, target.node_id::integer), 1) FROM (SELECT node_id FROM pdb_nodes LIMIT 10) target) t", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # gds.shortestPath.dijkstra requires both source and target; for
            # "shortest paths from one source to many", iterate 10 target IDs
            # in Cypher (matches the SQL side which loops 10 target nodes).
            return (
                "MATCH (s:TestNode {id:1}), (t:TestNode) WHERE t.id <= 10 "
                "WITH s, collect(t) AS targets "
                "UNWIND targets AS t "
                "CALL gds.shortestPath.dijkstra.stream('testGraph', "
                "  {sourceNode: s, targetNode: t}) "
                "YIELD totalCost RETURN count(*)",
                {})
        else:
            raise NotImplementedError(f"Multiple shortest paths not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__scalability__all_pairs_shortest_path_sample(self):
        """Sample of all-pairs shortest paths (limited for performance)"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM (SELECT array_length(pdb_find_shortest_path(s.node_id::integer, t.node_id::integer), 1) FROM (SELECT node_id FROM pdb_nodes LIMIT 5) s CROSS JOIN (SELECT node_id FROM pdb_nodes LIMIT 5) t WHERE s.node_id != t.node_id) pairs", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # gds.allShortestPaths.stream is BFS-based unweighted APSP (matches
            # our SQL: pdb_find_shortest_path counts hops, not weighted distance).
            return ("CALL gds.allShortestPaths.stream('testGraph') YIELD sourceNodeId, targetNodeId, distance RETURN count(*) LIMIT 25", {})
        else:
            raise NotImplementedError(f"All-pairs shortest path not implemented for {self.benchmark_context.vendor_name}")


class KHopNeighborsSmall(GraphWorkload):
    """Small K-Hop Neighbors workload - 1K nodes, 3K edges"""
    
    NAME = "k_hop_small"
    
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
    
    def benchmark__performance__one_hop_neighbors(self):
        """Find 1-hop neighbors"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 1), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1})-[]-(neighbor) RETURN count(DISTINCT neighbor)", {})
        else:
            raise NotImplementedError(f"K-hop neighbors not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__two_hop_neighbors(self):
        """Find 2-hop neighbors"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 2), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..2]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        else:
            raise NotImplementedError(f"K-hop neighbors not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__three_hop_neighbors(self):
        """Find 3-hop neighbors"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 3), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..3]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        else:
            raise NotImplementedError(f"K-hop neighbors not implemented for {self.benchmark_context.vendor_name}")


class TraversalMedium(GraphWorkload):
    """Medium Traversal workload - 10K nodes, 30K edges"""
    
    NAME = "traversal_medium"
    
    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=10000, edge_count=30000)
    
    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate medium graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries
    
    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        return BfsTraversalSmall(self.benchmark_context).indexes_generator()
    
    def benchmark__scalability__bfs_medium_scale(self):
        """Medium-scale BFS traversal"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 4), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..4]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1})-[*1..4]-(end) RETURN count(DISTINCT end)", {})
        else:
            raise NotImplementedError(f"BFS not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__bfs_medium_depth_3(self):
        """BFS traversal to depth 3 on medium graph"""
        if self.benchmark_context.uses_sql:
            return ("SELECT array_length(pdb_bfs_traversal(1, 3), 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1}) CALL { WITH start MATCH (start)-[*1..3]-(end) RETURN DISTINCT end } RETURN count(end)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("MATCH (start:TestNode {id: 1})-[*1..3]-(end) RETURN count(DISTINCT end)", {})
        else:
            raise NotImplementedError(f"BFS not implemented for {self.benchmark_context.vendor_name}")
