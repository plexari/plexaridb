# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
Community Detection Benchmark Workloads for PlexariDB
Professional benchmark suite for community detection algorithm performance
"""

import random
from typing import List, Tuple, Dict, Any
from .base import GraphWorkload, BenchmarkContext


class TriangleCountingSmall(GraphWorkload):
    """Small Triangle Counting workload - 1K nodes, 3K edges"""
    
    NAME = "triangle_small"
    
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
    
    def benchmark__performance__triangle_count_basic(self):
        """Basic triangle counting"""
        if self.benchmark_context.uses_sql:
            return ("SELECT pdb_triangle_count(true)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.triangleCount.stream('testGraph') YIELD nodeId, triangleCount RETURN sum(triangleCount) / 3 as totalTriangles", {})
        else:
            raise NotImplementedError(f"Triangle counting not implemented for {self.benchmark_context.vendor_name}")

    def benchmark__performance__triangle_analysis(self):
        """Triangle analysis with node details"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_node_triangle_count(true, 1000)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.triangleCount.stream('testGraph') YIELD nodeId, triangleCount RETURN count(*)", {})
        else:
            raise NotImplementedError(f"Triangle analysis not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__scalability__triangle_count_top_nodes(self):
        """Find nodes with most triangles"""
        if self.benchmark_context.uses_sql:
            return ("SELECT node_id, triangle_count FROM pdb_node_triangle_count(true, 10) ORDER BY triangle_count DESC", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.triangleCount.stream('testGraph') YIELD nodeId, triangleCount RETURN nodeId, triangleCount ORDER BY triangleCount DESC LIMIT 10", {})
        else:
            raise NotImplementedError(f"Triangle analysis not implemented for {self.benchmark_context.vendor_name}")


class LeidenCommunitiesSmall(GraphWorkload):
    """Small Leiden Community Detection workload - 1K nodes, 3K edges"""
    
    NAME = "leiden_small"
    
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
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return [
                ("CREATE INDEX ON :TestNode(id)", {}),
            ]
        else:
            return []
    
    def benchmark__performance__leiden_basic(self):
        """Basic Leiden community detection"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_leiden_communities(ARRAY(SELECT node_id::INTEGER FROM pdb_nodes LIMIT 500), 0.5, 0.1, 20)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.leiden.stream('testGraph') YIELD nodeId, communityId RETURN count(*)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("CALL leiden.get() YIELD node, community_id RETURN count(*)", {})
        else:
            raise NotImplementedError(f"Leiden not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__leiden_community_stats(self):
        """Leiden with community statistics"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(DISTINCT community_id) as num_communities FROM pdb_leiden_communities(ARRAY(SELECT node_id::INTEGER FROM pdb_nodes LIMIT 500), 0.5, 0.1, 20)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.leiden.stream('testGraph') YIELD nodeId, communityId RETURN count(DISTINCT communityId) as num_communities", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("CALL leiden.get() YIELD node, community_id RETURN count(DISTINCT community_id) as num_communities", {})
        else:
            raise NotImplementedError(f"Leiden not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__scalability__leiden_high_resolution(self):
        """High-resolution Leiden algorithm (gamma=2.0)"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_leiden_communities(ARRAY(SELECT node_id::INTEGER FROM pdb_nodes LIMIT 500), 2.0, 0.1, 20)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.leiden.stream('testGraph') YIELD nodeId, communityId RETURN count(*)", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("CALL leiden.get() YIELD node, community_id RETURN count(*)", {})
        else:
            raise NotImplementedError(f"High-resolution Leiden not implemented for {self.benchmark_context.vendor_name}")


class ClusteringCoefficientSmall(GraphWorkload):
    """Small Clustering Coefficient workload - 1K nodes, 3K edges"""
    
    NAME = "clustering_small"
    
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
    
    def benchmark__performance__local_clustering_coefficient(self):
        """Local clustering coefficient calculation"""
        if self.benchmark_context.uses_sql:
            return ("SELECT AVG(clustering_coefficient) FROM pdb_clustering_coefficient(true, 1000)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.localClusteringCoefficient.stream('testGraph') YIELD nodeId, localClusteringCoefficient RETURN avg(localClusteringCoefficient)", {})
        else:
            raise NotImplementedError(f"Clustering coefficient not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__global_clustering_coefficient(self):
        """Global clustering coefficient calculation"""
        if self.benchmark_context.uses_sql:
            return ("SELECT AVG(clustering_coefficient) FROM pdb_clustering_coefficient(true, 1000)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            # Calculate manually since Neo4j doesn't have direct global clustering
            return ("CALL gds.triangleCount.stream('testGraph') YIELD nodeId, triangleCount WITH sum(triangleCount) / 3 as triangles MATCH ()-[]-() WITH triangles, count(*) as paths RETURN (3.0 * triangles) / paths as globalClusteringCoefficient", {})
        else:
            raise NotImplementedError(f"Global clustering not implemented for {self.benchmark_context.vendor_name}")


class CommunityMedium(GraphWorkload):
    """Medium Community Detection workload - 10K nodes, 30K edges"""
    
    NAME = "community_medium"
    
    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=10000, edge_count=30000)
    
    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate medium graph dataset"""
        node_queries, edge_queries = self.generate_random_graph()
        return node_queries + edge_queries
    
    def indexes_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate indexes for optimal performance"""
        return TriangleCountingSmall(self.benchmark_context).indexes_generator()
    
    def benchmark__scalability__triangle_count_medium(self):
        """Medium-scale triangle counting"""
        if self.benchmark_context.uses_sql:
            return ("SELECT pdb_triangle_count(true)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.triangleCount.stream('testGraph') YIELD nodeId, triangleCount RETURN sum(triangleCount) / 3 as totalTriangles", {})
        else:
            raise NotImplementedError(f"Triangle counting not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__scalability__leiden_medium(self):
        """Medium-scale Leiden community detection"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(DISTINCT community_id) as num_communities FROM pdb_leiden_communities(ARRAY(SELECT node_id::INTEGER FROM pdb_nodes LIMIT 500), 0.5, 0.1, 20)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.leiden.stream('testGraph') YIELD nodeId, communityId RETURN count(DISTINCT communityId) as num_communities", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("CALL leiden.get() YIELD node, community_id RETURN count(DISTINCT community_id) as num_communities", {})
        else:
            raise NotImplementedError(f"Leiden not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__community_modularity(self):
        """Community modularity calculation with Leiden"""
        if self.benchmark_context.uses_sql:
            # Use actual modularity from Leiden results
            return ("SELECT AVG(modularity) as avg_modularity FROM pdb_leiden_communities(ARRAY(SELECT node_id::INTEGER FROM pdb_nodes LIMIT 500))", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.leiden.stream('testGraph', {includeIntermediateCommunities: true}) YIELD nodeId, communityId, intermediateCommunityIds RETURN count(DISTINCT communityId) / count(*)::float as modularity_proxy", {})
        elif 'memgraph' in self.benchmark_context.vendor_name:
            return ("CALL leiden_community_detection.get('weight', 1.0, 0.01, 0.01, 100) YIELD node, community_id, communities RETURN count(DISTINCT community_id) / count(*)::float as modularity_proxy", {})
        else:
            raise NotImplementedError(f"Modularity not implemented for {self.benchmark_context.vendor_name}")


class WeaklyConnectedComponentsSmall(GraphWorkload):
    """Small Weakly Connected Components workload - 1K nodes, 3K edges"""
    
    NAME = "wcc_small"
    
    def __init__(self, benchmark_context: BenchmarkContext):
        super().__init__(benchmark_context, node_count=1000, edge_count=3000)
    
    def dataset_generator(self) -> List[Tuple[str, Dict[str, Any]]]:
        """Generate small graph dataset with some disconnected components"""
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
    
    def benchmark__performance__connected_components_basic(self):
        """Basic connected components detection"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(DISTINCT component_id) FROM pdb_connected_components()", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.wcc.stream('testGraph') YIELD nodeId, componentId RETURN count(DISTINCT componentId) as num_components", {})
        else:
            raise NotImplementedError(f"Connected components not implemented for {self.benchmark_context.vendor_name}")
    
    def benchmark__performance__largest_component(self):
        """Find largest connected component"""
        if self.benchmark_context.uses_sql:
            return ("SELECT COUNT(*) FROM pdb_connected_components() WHERE component_id = (SELECT component_id FROM pdb_connected_components() GROUP BY component_id ORDER BY COUNT(*) DESC LIMIT 1)", {})
        elif 'neo4j' in self.benchmark_context.vendor_name:
            return ("CALL gds.wcc.stream('testGraph') YIELD nodeId, componentId WITH componentId, count(*) as componentSize ORDER BY componentSize DESC LIMIT 1 RETURN componentSize", {})
        else:
            raise NotImplementedError(f"Connected components not implemented for {self.benchmark_context.vendor_name}")
