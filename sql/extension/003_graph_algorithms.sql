-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- DIJKSTRA'S WEIGHTED SHORTEST PATH
-- ============================================================================
-- Dijkstra's algorithm (1959) for weighted shortest paths
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_dijkstra(
    source_id BIGINT,
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (
    node_id BIGINT,
    distance DOUBLE PRECISION,
    predecessor BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dijkstra'
LANGUAGE C;

COMMENT ON FUNCTION pdb_dijkstra(BIGINT, BIGINT[], TEXT) IS
'Compute shortest weighted paths from source to all reachable nodes using Dijkstra''s algorithm.

Dijkstra''s algorithm (1959) is one of the most widely-used graph algorithms, finding optimal
shortest paths in weighted graphs with non-negative edge weights.

Algorithm: Dijkstra (1959)
Complexity: O((V + E) log V) with binary heap
Performance: Very efficient for sparse graphs

Parameters:
  source_id: Source node ID to compute paths from
  node_ids: Array of node IDs to consider (NULL = all nodes in pdb_nodes)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: Table with node_id, distance, and predecessor
  - distance: Shortest weighted path distance from source (INFINITY if unreachable)
  - predecessor: Previous node in shortest path (NULL for source/unreachable)

Edge Weights:
  - Uses pdb_edges.weight column (defaults to 1.0 if NULL)
  - Requires NON-NEGATIVE weights (use Bellman-Ford for negative weights)
  - Will error if negative weights are encountered

Use Cases:
  - GPS navigation and route planning
  - Network routing protocols (OSPF, IS-IS)
  - Transportation networks (shortest travel time/cost)
  - Resource optimization (minimize cost/distance)
  - Game pathfinding
  - Supply chain logistics

Difference from pdb_find_shortest_path:
  - pdb_find_shortest_path: Unweighted (all edges cost 1)
  - pdb_dijkstra: Weighted (uses edge weights for optimal paths)

Examples:
  -- Find shortest weighted paths from node 1 to all nodes
  SELECT * FROM pdb_dijkstra(1)
  WHERE distance < infinity()
  ORDER BY distance;

  -- Find path to specific node
  SELECT * FROM pdb_dijkstra(1)
  WHERE node_id = 10;

  -- Reconstruct shortest path (walk backwards via predecessors)
  WITH RECURSIVE path AS (
    SELECT node_id, distance, predecessor, 0 AS step
    FROM pdb_dijkstra(1)
    WHERE node_id = 10
    UNION ALL
    SELECT d.node_id, d.distance, d.predecessor, p.step + 1
    FROM path p
    JOIN pdb_dijkstra(1) d ON d.node_id = p.predecessor
  )
  SELECT node_id, distance, step
  FROM path
  ORDER BY step DESC;

  -- Find all nodes within distance 5 from source
  SELECT node_id, distance
  FROM pdb_dijkstra(1)
  WHERE distance <= 5.0
  ORDER BY distance;

  -- Find neighbors sorted by travel time
  SELECT e.to_node, d.distance
  FROM pdb_edges e
  JOIN pdb_dijkstra(1) d ON e.to_node = d.node_id
  WHERE e.from_node = 1
  ORDER BY d.distance;
';

CREATE OR REPLACE FUNCTION pdb_dijkstra_path(
    source_id BIGINT,
    target_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (
    step INTEGER,
    node_id BIGINT,
    distance DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dijkstra_path'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_dijkstra_path(BIGINT, BIGINT, TEXT) IS
'Find shortest weighted path from source to target using Dijkstra''s algorithm.

Convenience function that computes the shortest path and returns it as a sequence.

Parameters:
  source_id: Source node ID
  target_id: Target node ID
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error

Returns: Table with step, node_id, and cumulative distance
  - step: Position in path (0 = source, 1 = next, etc.)
  - node_id: Node at this step
  - distance: Cumulative distance from source to this node

Examples:
  -- Find shortest path from node 1 to node 10
  SELECT * FROM pdb_dijkstra_path(1, 10)
  ORDER BY step;

  -- Get total path cost
  SELECT MAX(distance) AS total_cost
  FROM pdb_dijkstra_path(1, 10);

  -- Get path length (number of edges)
  SELECT COUNT(*) - 1 AS path_length
  FROM pdb_dijkstra_path(1, 10);
';

CREATE OR REPLACE FUNCTION pdb_shortest_path_auto(
    source_id BIGINT,
    target_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (
    algorithm TEXT,
    step INTEGER,
    node_id BIGINT,
    distance DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_shortest_path_auto'
LANGUAGE C;

COMMENT ON FUNCTION pdb_shortest_path_auto(BIGINT, BIGINT, TEXT) IS
'Automatic algorithm selection for shortest path queries.

Probes graph properties and selects the optimal algorithm:
  - BFS: Unweighted graphs (all weights = 1.0 or NULL), direction ''outgoing'' — O(V+E)
  - S-T Dijkstra: Weighted graphs, or an unweighted one in any other direction,
    with early termination — O(search_space · log V)
  - A*: Weighted graphs with spatial coordinates (x/y), direction ''both'' — O(search_space · log V)

The ''algorithm'' column in the result indicates which was selected.

Parameters:
  source_id: Source node ID
  target_id: Target node ID
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: Table with algorithm, step, node_id, and distance

Examples:
  -- Auto-select best algorithm
  SELECT * FROM pdb_shortest_path_auto(1, 10);

  -- Check which algorithm was chosen
  SELECT DISTINCT algorithm FROM pdb_shortest_path_auto(1, 10);
';

CREATE OR REPLACE FUNCTION pdb_dijkstra_bidirectional(
    source_id BIGINT,
    target_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (
    step INTEGER,
    node_id BIGINT,
    distance DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dijkstra_bidirectional'
LANGUAGE C;

COMMENT ON FUNCTION pdb_dijkstra_bidirectional(BIGINT, BIGINT, TEXT) IS
'Bidirectional Dijkstra — searches from both source and target simultaneously.

Explores roughly half the nodes of unidirectional Dijkstra by expanding two
search frontiers that meet in the middle. Optimal for large weighted graphs
when both endpoints are known.

Algorithm: Nicholson (1966), Pohl (1971)
Complexity: O(search_space · log V) where search_space ≈ V/2

Parameters:
  source_id: Source node ID
  target_id: Target node ID
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: Table with step, node_id, and cumulative distance from source

Examples:
  SELECT * FROM pdb_dijkstra_bidirectional(1, 100);
';

-- ============================================================================
-- LANDMARK-BASED SHORTEST PATH INDEX (ALT Algorithm)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_sp_landmarks_build(
    k INTEGER DEFAULT 5
) RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_sp_landmarks_build'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_sp_landmarks_build(INTEGER) IS
'Build landmark index for accelerated shortest path queries.

Selects k high-degree nodes as landmarks, pre-computes distances from each
to all reachable nodes, and stores in pdb_sp_landmarks table. These distances
enable the ALT heuristic (A* with Landmarks and Triangle inequality).

Pre-computation cost: O(k * (V + E) log V)
Storage: O(k * V) rows in pdb_sp_landmarks

Parameters:
  k: Number of landmarks (default 5, max 100)

Returns: Number of landmarks created

Examples:
  -- Build with 5 landmarks (default)
  SELECT pdb_sp_landmarks_build();

  -- Build with 10 landmarks for better heuristics
  SELECT pdb_sp_landmarks_build(10);
';

CREATE OR REPLACE FUNCTION pdb_sp_landmarks_query(
    source_id BIGINT,
    target_id BIGINT
) RETURNS TABLE (
    step INTEGER,
    node_id BIGINT,
    distance DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_sp_landmarks_query'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_sp_landmarks_query(BIGINT, BIGINT) IS
'Query shortest path using landmark-based A* (ALT algorithm).

Uses pre-computed landmark distances as admissible A* heuristic via
triangle inequality: h(u,t) = max_L |d(u,L) - d(t,L)|.
Falls back to regular Dijkstra if no landmarks have been built.

Parameters:
  source_id: Source node ID
  target_id: Target node ID

Returns: Table with step, node_id, and cumulative distance

Examples:
  -- First build landmarks, then query
  SELECT pdb_sp_landmarks_build(5);
  SELECT * FROM pdb_sp_landmarks_query(1, 100);
';

CREATE OR REPLACE FUNCTION pdb_sp_landmarks_stats()
RETURNS TABLE (
    landmark_id BIGINT,
    reachable_nodes INTEGER,
    max_distance DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_sp_landmarks_stats'
LANGUAGE C;

COMMENT ON FUNCTION pdb_sp_landmarks_stats() IS
'Show statistics about the landmark shortest path index.

Returns one row per landmark with the number of reachable nodes
and maximum distance from that landmark.

Examples:
  SELECT * FROM pdb_sp_landmarks_stats();
';


-- ============================================================================
-- EDGE-EXPANDED DIJKSTRA WITH TURN COSTS
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_dijkstra_turn_cost(
    source_id BIGINT,
    target_id BIGINT,
    turn_cost_fn TEXT,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (
    step INTEGER,
    node_id BIGINT,
    distance DOUBLE PRECISION,
    edge_type TEXT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dijkstra_turn_cost'
LANGUAGE C;

COMMENT ON FUNCTION pdb_dijkstra_turn_cost(BIGINT, BIGINT, TEXT, TEXT) IS
'Shortest path with user-defined turn costs via edge-expanded Dijkstra.

Operates on an edge-expanded graph where each state is (node, incoming_edge_type).
When transitioning between edges at a node, calls the user-defined turn-cost
function to compute a penalty.

The turn-cost function must have signature:
  fn(from_type TEXT, to_type TEXT, via_node BIGINT) RETURNS FLOAT8

Parameters:
  source_id:    Start node
  target_id:    End node
  turn_cost_fn: Name of a SQL function for turn cost calculation
  direction:    ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: Table with step, node_id, cumulative distance, and edge type at each hop

Examples:
  -- Create a turn cost function
  CREATE FUNCTION my_turn_cost(from_type TEXT, to_type TEXT, via_node BIGINT)
  RETURNS FLOAT8 
  SET search_path = plexaridb, pg_catalog, pg_temp
  AS $$
    SELECT CASE
      WHEN from_type = ''highway'' AND to_type = ''local'' THEN 5.0
      WHEN from_type <> to_type THEN 2.0
      ELSE 0.0
    END;
  $$ LANGUAGE sql IMMUTABLE;

  -- Find path with turn penalties
  SELECT * FROM pdb_dijkstra_turn_cost(1, 10, ''my_turn_cost'', ''outgoing'');
';
-- ============================================================================
-- GRAPH ANALYTICS FUNCTIONS
-- ============================================================================
-- Graph algorithms for ranking, centrality and community detection; the
-- implementations are C functions in graph_analytics.c.
-- ============================================================================

-- PageRank Algorithm
CREATE OR REPLACE FUNCTION pdb_pagerank(
    damping_factor FLOAT8 DEFAULT 0.85,
    max_iterations INTEGER DEFAULT 20,
    top_k INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    pagerank_score FLOAT8
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_pagerank'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_pagerank(FLOAT8, INTEGER, INTEGER) IS
'Calculate PageRank scores for all nodes in the graph, on the Neo4j GDS scale.

Directed and unnormalised: every node starts at 1, and each iteration sets
  score(v) = (1 - d) + d * sum over relationships u -> v of score(u) / outdeg(u)
where outdeg counts u''s outgoing relationships (parallel ones each count).
A node nothing points to scores 1 - d (0.15 at d = 0.85); a node with no
outgoing relationship passes its score to nobody.  It runs exactly
max_iterations iterations, or stops earlier once no score moves by 0.0001.
The store path and the SQL path give the same scores; equal scores are
ordered by node id.  pdb_pagerank_stream computes the same scores.

Approximations: when the graph store does not answer, a graph of 10 million
or more nodes is computed by a streaming variant, and one of 50 million or
more by Monte Carlo sampling; their scores approximate the formula above.

Parameters:
  damping_factor: Probability of following a link (default: 0.85)
  max_iterations: Maximum number of iterations (default: 20)
  top_k: Number of top-ranked nodes to return (default: 10)

Returns: Table with node_id and pagerank_score

Example:
  SELECT * FROM pdb_pagerank(0.85, 20, 5);
  SELECT * FROM pdb_pagerank() LIMIT 10;  -- Use defaults
';

-- PageRank Streaming Version  
CREATE OR REPLACE FUNCTION pdb_pagerank_stream(
    damping_factor FLOAT8 DEFAULT 0.85,
    max_iterations INTEGER DEFAULT 20
) RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_pagerank_stream'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_pagerank_stream(FLOAT8, INTEGER) IS
'Streaming version of PageRank for memory-efficient processing of large graphs.

Parameters:
  damping_factor: Probability of following a link (default: 0.85)
  max_iterations: Maximum number of iterations (default: 20)

Returns: one row per node (node_id BIGINT, score DOUBLE PRECISION); no
column definition list, so Cypher can CALL pdb.pagerank.stream() YIELD
node_id, score.
';

-- Betweenness Centrality
-- sampling_size: 0 (default) = full Brandes from every source;
-- N > 0 = sample N random sources and scale up (compatible with
-- Neo4j GDS gds.betweenness.stream(graph, {samplingSize: N})).
CREATE OR REPLACE FUNCTION pdb_betweenness_centrality(
    top_k INTEGER DEFAULT 10,
    sampling_size INTEGER DEFAULT 0
) RETURNS TABLE (
    node_id BIGINT,
    centrality_score FLOAT8
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_betweenness_centrality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_betweenness_centrality(INTEGER, INTEGER) IS
'Calculate betweenness centrality scores (measures node importance as bridge/connector).

Betweenness centrality identifies nodes that lie on many shortest paths between
other nodes, making them important for information flow and network connectivity.

Directed shortest paths, unnormalised (Brandes): the sum over pairs (s, t) of
the fraction of shortest s -> t paths through the node; parallel
relationships are paths of their own.  The store path and the SQL path give
the same scores at sampling_size 0; equal scores are ordered by node id.

Parameters:
  top_k: Number of top-ranked nodes to return (default: 10; 0 or less: all)
  sampling_size: 0 (default) for every source; N > 0 samples N sources at
    random and scales up (an estimate)

Returns: Table with node_id and centrality_score

Example:
  SELECT * FROM pdb_betweenness_centrality(5);
  SELECT * FROM pdb_betweenness_centrality() ORDER BY centrality_score DESC;
';

-- Closeness Centrality
CREATE OR REPLACE FUNCTION pdb_closeness_centrality(
    top_k INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    centrality_score FLOAT8
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_closeness_centrality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_closeness_centrality(INTEGER) IS
'Calculate closeness centrality scores (measures node importance by proximity to others).

Closeness centrality identifies nodes that are close to all other nodes in the
network, making them efficient for broadcasting information.

Over directed shortest paths: the nodes the node reaches divided by the sum
of the distances to them, 0 when it reaches none.  The store path and the
SQL path give the same scores; equal scores are ordered by node id.

Parameters:
  top_k: Number of top-ranked nodes to return (default: 10; 0 or less: all)

Returns: Table with node_id and centrality_score

Example:
  SELECT * FROM pdb_closeness_centrality(5);
  SELECT * FROM pdb_closeness_centrality() WHERE centrality_score > 0.5;
';

CREATE OR REPLACE FUNCTION pdb_degree_centrality(
    direction TEXT DEFAULT 'both',
    top_k INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    degree_score FLOAT8
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_centrality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_centrality(TEXT, INTEGER) IS
'Calculate degree centrality scores (measures node importance by connection count).

Degree centrality is the simplest centrality measure, counting the number of
connections each node has. High degree indicates a highly connected node.

Variants:
  - in: Count incoming edges (nodes being influenced)
  - out: Count outgoing edges (nodes influencing others)
  - both: Count all edges (total connectivity)

Parameters:
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error
  top_k: Number of top-ranked nodes to return (default: 10)

Returns: Table with node_id and degree_score

Examples:
  SELECT * FROM pdb_degree_centrality(''out'', 5);  -- Top 5 by outgoing edges
  SELECT * FROM pdb_degree_centrality(''in'', 10);  -- Top 10 by incoming edges
  SELECT * FROM pdb_degree_centrality();             -- Top 10 by total degree
  SELECT * FROM pdb_degree_centrality(''both'') WHERE degree_score > 10;
';

-- Eigenvector Centrality - measures importance based on neighbor importance
CREATE OR REPLACE FUNCTION pdb_eigenvector_centrality(
    node_ids BIGINT[],
    max_iterations INTEGER DEFAULT 100,
    tolerance REAL DEFAULT 0.0001
) RETURNS TABLE (
    node_id BIGINT,
    centrality REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_eigenvector_centrality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_eigenvector_centrality(BIGINT[], INTEGER, REAL) IS
'Calculate eigenvector centrality scores (measures node importance by connections to important nodes).

Eigenvector centrality extends the idea that a node is important if it is connected
to other important nodes. This is the principal eigenvector of the adjacency matrix.

Similar to PageRank but for undirected graphs. A node with high eigenvector centrality
is connected to many nodes that themselves have high centrality.

Algorithm:
  - Uses power iteration to compute the dominant eigenvector
  - Converges when change between iterations < tolerance
  - Returns normalized centrality scores (0 to 1 range)

Parameters:
  node_ids: Array of node IDs to analyze
  max_iterations: Maximum number of iterations (default: 100)
  tolerance: Convergence threshold (default: 0.0001)

Returns: Table with node_id and centrality score

Use Cases:
  - Social network influence (well-connected influencers)
  - Citation networks (papers cited by important papers)
  - Web page ranking (pages linked by important pages)
  - Protein interaction networks (central proteins)

Examples:
  SELECT * FROM pdb_eigenvector_centrality(
    ARRAY(SELECT DISTINCT from_node FROM pdb_edges)
  ) ORDER BY centrality DESC LIMIT 10;

Comparison with other centrality measures:
  - Degree: Counts connections (local)
  - PageRank: Random walk importance (directed)
  - Betweenness: Bridging importance
  - Eigenvector: Recursive importance (undirected)
';

-- Harmonic Centrality
CREATE OR REPLACE FUNCTION pdb_harmonic_centrality(
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both',
    normalized BOOLEAN DEFAULT false
) RETURNS TABLE (
    node_id BIGINT,
    harmonic_centrality REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_harmonic_centrality'
LANGUAGE C;

COMMENT ON FUNCTION pdb_harmonic_centrality(BIGINT[], TEXT, BOOLEAN) IS
'Compute harmonic centrality for all nodes (improved closeness centrality).

Harmonic centrality measures node importance based on the harmonic mean of distances
to all other nodes. It is a variant of closeness centrality that handles disconnected
graphs gracefully.

Formula: H(v) = Σ(1 / d(v,u)) for all u ≠ v
where d(v,u) is shortest path distance from v to u

Key Advantages over Closeness Centrality:
- No infinity problem for disconnected graphs (unreachable nodes contribute 0)
- More intuitive interpretation (higher = more central)
- Better correlation with influence in real networks
- Works naturally with directed graphs
- More robust to network structure

Algorithm: BFS from each node
Complexity: O(V * (V+E)) where V = nodes, E = edges

Parameters:
  node_ids: Array of node IDs to analyze (NULL = all nodes from pdb_nodes)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error
  normalize: Normalize to [0,1] range by dividing by (n-1) (default false)

Returns: Table with node_id and harmonic_centrality score

Interpretation:
  - Higher score = more central (better connected to rest of network)
  - Unnormalized range: [0, n-1] where n = number of nodes
  - Normalized range: [0, 1]
  - Score of 0 = isolated node (no connections)
  - Score of n-1 (or 1.0 normalized) = directly connected to all nodes
  - Score between = proportional to average closeness to other nodes

Comparison with Closeness Centrality:
  - Closeness: C(v) = (n-1) / Σd(v,u)  [infinity for unreachable nodes!]
  - Harmonic: H(v) = Σ(1/d(v,u))       [unreachable contributes 0]
  - Harmonic handles disconnected graphs better
  - Harmonic is preferred in modern network analysis

Use Cases:
  - Social network influence (who reaches most people quickly?)
  - Infrastructure planning (optimal hub placement for minimal travel time)
  - Epidemic modeling (identify superspreaders)
  - Network resilience (identify critical nodes)
  - Information diffusion (who spreads information fastest?)
  - Recommendation hubs (central nodes in preference networks)

Examples:
  -- Find most central nodes
  SELECT * FROM pdb_harmonic_centrality()
  ORDER BY harmonic_centrality DESC
  LIMIT 10;

  -- Normalized scores [0,1]
  SELECT node_id, harmonic_centrality
  FROM pdb_harmonic_centrality(NULL, ''both'', true)
  ORDER BY harmonic_centrality DESC;

  -- Compare with closeness centrality
  SELECT
    h.node_id,
    h.harmonic_centrality,
    c.closeness_centrality
  FROM pdb_harmonic_centrality() h
  JOIN pdb_closeness_centrality() c ON h.node_id = c.node_id
  ORDER BY h.harmonic_centrality DESC;

  -- Find influential nodes in directed graph
  SELECT * FROM pdb_harmonic_centrality(NULL, ''outgoing'')
  WHERE harmonic_centrality > 0.5
  ORDER BY harmonic_centrality DESC;

  -- Analyze subset of nodes
  SELECT * FROM pdb_harmonic_centrality(ARRAY[1,2,3,4,5])
  ORDER BY harmonic_centrality DESC;

References:
  - Marchiori & Latora (2000): "Harmony in the Small-World"
  - Boldi & Vigna (2014): "Axioms for Centrality"
  - Newman (2018): "Networks", Chapter 7
';

-- ============================================================================
-- SIMILARITY ALGORITHMS
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_jaccard_similarity(
    node1_id BIGINT,
    node2_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_jaccard_similarity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_jaccard_similarity IS
'Compute Jaccard similarity between two nodes based on neighbor overlap.
Jaccard coefficient = |neighbors(A) ∩ neighbors(B)| / |neighbors(A) ∪ neighbors(B)|

Parameters:
  node1_id: First node ID
  node2_id: Second node ID
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL answers NULL); any other value is an error

Returns: Similarity coefficient (0.0 = no overlap, 1.0 = identical neighbors)

Examples:
  -- Find similarity between two users
  SELECT pdb_jaccard_similarity(1, 2, ''both'');

  -- Compare outgoing connections only
  SELECT pdb_jaccard_similarity(1, 2, ''outgoing'');

Use cases:
  - Recommendation systems (similar users/items)
  - Link prediction (high similarity → likely connection)
  - Deduplication (find similar/duplicate entities)
  - Collaborative filtering';

CREATE OR REPLACE FUNCTION pdb_jaccard_similarity_pairs(
    node_ids BIGINT[],
    direction TEXT DEFAULT 'both',
    min_similarity REAL DEFAULT 0.0
) RETURNS TABLE (node1_id BIGINT, node2_id BIGINT, similarity REAL)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_jaccard_similarity_pairs'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_jaccard_similarity_pairs IS
'Compute Jaccard similarity for all pairs of nodes in the given set.
Efficient bulk operation for finding similar nodes.

Parameters:
  node_ids: Array of node IDs to compare
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error
  min_similarity: Minimum similarity threshold to return (default 0.0)

Returns: TABLE (node1_id INTEGER, node2_id INTEGER, similarity REAL)

Examples:
  -- Find all similar user pairs (similarity > 0.5)
  SELECT node1_id, node2_id, similarity
  FROM pdb_jaccard_similarity_pairs(
    ARRAY(SELECT node_id FROM pdb_nodes WHERE node_type = ''User''),
    ''both'',
    0.5
  )
  ORDER BY similarity DESC;

  -- Find top 10 most similar node pairs
  SELECT node1_id, node2_id, similarity
  FROM pdb_jaccard_similarity_pairs(
    ARRAY(SELECT node_id FROM pdb_nodes LIMIT 100)
  )
  ORDER BY similarity DESC
  LIMIT 10;

Performance: Optimized batch operation - fetches neighbors once per node.
Use cases:
  - Bulk similarity analysis
  - Finding communities of similar nodes
  - Recommendation systems at scale';

-- ============================================================================
-- ONLINE/INCREMENTAL PAGERANK
-- ============================================================================

-- State table for persistent PageRank scores
CREATE TABLE IF NOT EXISTS pdb_pagerank_state (
    node_id     BIGINT PRIMARY KEY,
    score       FLOAT8 NOT NULL DEFAULT 0.0
);

-- Initialize or reinitialize persistent PageRank state from the full graph
CREATE OR REPLACE FUNCTION pdb_pagerank_init(
    damping FLOAT8 DEFAULT 0.85,
    max_iters INTEGER DEFAULT 20
) RETURNS TABLE (nodes INTEGER)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    n_nodes INTEGER;
BEGIN
    -- Clear existing state
    TRUNCATE pdb_pagerank_state;

    -- Run full PageRank and store results (use large top_k to get all)
    INSERT INTO pdb_pagerank_state (node_id, score)
    SELECT pr.node_id, pr.pagerank_score
    FROM pdb_pagerank(damping, max_iters, 2147483647) pr;

    -- Ensure all nodes have an entry even if PageRank didn't return them
    INSERT INTO pdb_pagerank_state (node_id, score)
    SELECT n.node_id, 0.0
    FROM pdb_nodes n
    WHERE NOT EXISTS (SELECT 1 FROM pdb_pagerank_state s WHERE s.node_id = n.node_id)
    ON CONFLICT (node_id) DO NOTHING;

    SELECT COUNT(*) INTO n_nodes FROM pdb_pagerank_state;
    RETURN QUERY SELECT n_nodes;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_init(FLOAT8, INTEGER) IS
'Initialize persistent PageRank state from the full graph.
Runs the full PageRank algorithm and stores results in pdb_pagerank_state.
Subsequent changes can be incorporated incrementally via pdb_pagerank_update.

Returns: (nodes)

Examples:
  SELECT * FROM pdb_pagerank_init();
  SELECT * FROM pdb_pagerank_init(0.9, 50);
';

-- Incrementally update PageRank after graph changes
CREATE OR REPLACE FUNCTION pdb_pagerank_update(
    affected_nodes BIGINT[],
    damping FLOAT8 DEFAULT 0.85,
    max_iters INTEGER DEFAULT 20
) RETURNS TABLE (nodes_recomputed INTEGER)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    neighborhood BIGINT[];
    n_recomputed INTEGER;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_pagerank_state LIMIT 1) THEN
        RAISE EXCEPTION 'PageRank state not initialized. Call pdb_pagerank_init() first.';
    END IF;

    -- Collect affected nodes + their 1-hop neighbors (in both directions)
    SELECT array_agg(DISTINCT nid) INTO neighborhood
    FROM (
        SELECT unnest(affected_nodes) AS nid
        UNION
        SELECT DISTINCT e.to_node AS nid FROM plexaridb._pdb_scope_topology() e WHERE e.from_node = ANY(affected_nodes)
        UNION
        SELECT DISTINCT e.from_node AS nid FROM plexaridb._pdb_scope_topology() e WHERE e.to_node = ANY(affected_nodes)
    ) sub
    WHERE EXISTS (SELECT 1 FROM plexaridb._pdb_scope_nodes() n WHERE n.node_id = sub.nid);

    IF neighborhood IS NULL OR array_length(neighborhood, 1) = 0 THEN
        RETURN QUERY SELECT 0;
        RETURN;
    END IF;

    -- Full recompute PageRank and update only the affected neighborhood
    WITH fresh AS (
        SELECT pr.node_id AS nid, pr.pagerank_score AS sc
        FROM pdb_pagerank(damping, max_iters, 2147483647) pr
    )
    INSERT INTO pdb_pagerank_state (node_id, score)
    SELECT f.nid, f.sc FROM fresh f WHERE f.nid = ANY(neighborhood)
    ON CONFLICT (node_id) DO UPDATE SET score = EXCLUDED.score;

    -- Also insert any new nodes not in fresh results with score 0
    INSERT INTO pdb_pagerank_state (node_id, score)
    SELECT unnest(neighborhood), 0.0
    ON CONFLICT (node_id) DO NOTHING;

    n_recomputed := array_length(neighborhood, 1);
    RETURN QUERY SELECT n_recomputed;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_update(BIGINT[], FLOAT8, INTEGER) IS
'Incrementally update PageRank scores after graph changes.

Recomputes PageRank and updates scores for affected nodes and their
1-hop neighborhood.

Parameters:
  affected_nodes: Node IDs that were added/modified/had edges changed
  damping, max_iters: Same as pdb_pagerank

Returns: (nodes_recomputed)

Examples:
  SELECT * FROM pdb_pagerank_update(ARRAY[999, 1, 5]);
';

-- Query the current PageRank state
CREATE OR REPLACE FUNCTION pdb_pagerank_query(
    target_node_id BIGINT DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, score FLOAT8)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF target_node_id IS NOT NULL THEN
        RETURN QUERY
            SELECT s.node_id, s.score
            FROM pdb_pagerank_state s
            WHERE s.node_id = target_node_id;
    ELSE
        RETURN QUERY
            SELECT s.node_id, s.score
            FROM pdb_pagerank_state s
            ORDER BY s.score DESC, s.node_id;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_query(BIGINT) IS
'Query the persistent PageRank state.

With no argument: returns all (node_id, score) ordered by score DESC.
With a node_id: returns that node''s score.

Examples:
  SELECT * FROM pdb_pagerank_query();
  SELECT * FROM pdb_pagerank_query(42);
';

-- Clear the PageRank state
CREATE OR REPLACE FUNCTION pdb_pagerank_clear()
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    TRUNCATE pdb_pagerank_state;
END;
$$;

COMMENT ON FUNCTION pdb_pagerank_clear() IS
'Clear the persistent PageRank state table.

Examples:
  SELECT pdb_pagerank_clear();
';

-- ============================================================================
-- LINK PREDICTION
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_common_neighbors(
    node1_id BIGINT,
    node2_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_common_neighbors'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_common_neighbors IS
'Count common neighbors between two nodes (link prediction metric).
Formula: CN(u,v) = |neighbors(u) ∩ neighbors(v)|

Parameters:
  node1_id: First node ID
  node2_id: Second node ID
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL answers NULL); any other value is an error

Returns: Count of shared neighbors (INTEGER)

Examples:
  SELECT pdb_common_neighbors(1, 2);
  SELECT pdb_common_neighbors(1, 2, ''outgoing'');

Use cases:
  - Link prediction (friend recommendations)
  - Network growth modeling
  - Foundation for Adamic-Adar, Resource Allocation';

CREATE OR REPLACE FUNCTION pdb_common_neighbors_pairs(
    node_ids BIGINT[],
    direction TEXT DEFAULT 'both',
    min_common INTEGER DEFAULT 1
) RETURNS TABLE (node1_id BIGINT, node2_id BIGINT, common_neighbors INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_common_neighbors_pairs'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_common_neighbors_pairs IS
'Compute common neighbors for all node pairs (bulk link prediction).

Parameters:
  node_ids: Array of node IDs
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error
  min_common: Minimum common neighbors to return (default 1)

Returns: TABLE (node1_id, node2_id, common_neighbors)

Examples:
  -- Find pairs with >= 3 common neighbors
  SELECT * FROM pdb_common_neighbors_pairs(
    ARRAY(SELECT node_id FROM pdb_nodes LIMIT 100),
    ''both'',
    3
  )
  ORDER BY common_neighbors DESC;

Use cases: Bulk link prediction, friend recommendations at scale';

-- Cosine similarity.  It is a similarity measure, not link prediction,
-- and sits here between the link-prediction functions.

CREATE OR REPLACE FUNCTION pdb_cosine_similarity(
    vector1 REAL[],
    vector2 REAL[]
) RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cosine_similarity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_cosine_similarity IS
'Compute cosine similarity between two vectors.
Formula: cos(θ) = (A·B) / (||A|| * ||B||)

Parameters:
  vector1: First vector (REAL[])
  vector2: Second vector (REAL[])

Returns: Cosine similarity [-1, 1] (REAL)

Examples:
  SELECT pdb_cosine_similarity(
    ARRAY[1.0, 2.0, 3.0]::REAL[],
    ARRAY[2.0, 4.0, 6.0]::REAL[]
  ); -- Returns 1.0 (same direction)

Use cases:
  - Content similarity (documents, images)
  - Recommendation systems
  - Feature vector comparison';

CREATE OR REPLACE FUNCTION pdb_cosine_similarity_neighbors(
    node1_id BIGINT,
    node2_id BIGINT,
    node_ids BIGINT[],
    direction TEXT DEFAULT 'both'
) RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_cosine_similarity_neighbors'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_cosine_similarity_neighbors IS
'Compute cosine similarity between nodes based on neighbor vectors.

Parameters:
  node1_id: First node
  node2_id: Second node
  node_ids: All node IDs (defines vector space)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL answers NULL); any other value is an error

Returns: Cosine similarity [0, 1] (REAL)

Example:
  SELECT pdb_cosine_similarity_neighbors(
    1, 2,
    ARRAY(SELECT node_id FROM pdb_nodes)
  );

Use case: Graph-based similarity (alternative to Jaccard)';

-- Link prediction: the Adamic-Adar index.

CREATE OR REPLACE FUNCTION pdb_adamic_adar(
    node1_id BIGINT,
    node2_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_adamic_adar'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_adamic_adar IS
'Compute Adamic-Adar index (weighted link prediction).
Formula: AA(u,v) = Σ(1/log(degree(z))) for common neighbors z

Gives more weight to rare connections (low-degree common neighbors).

Parameters:
  node1_id: First node
  node2_id: Second node
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL answers NULL); any other value is an error

Returns: Adamic-Adar score (REAL, typically 0-10)

Example:
  SELECT pdb_adamic_adar(1, 2);

Use cases: Link prediction (better than common neighbors), friend recommendations';

CREATE OR REPLACE FUNCTION pdb_adamic_adar_pairs(
    node_ids BIGINT[],
    direction TEXT DEFAULT 'both',
    min_score REAL DEFAULT 0.0
) RETURNS TABLE (node1_id BIGINT, node2_id BIGINT, score REAL)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_adamic_adar_pairs'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_adamic_adar_pairs IS
'Compute Adamic-Adar for all pairs (bulk link prediction).

Parameters:
  node_ids: Array of node IDs
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error
  min_score: Minimum score to return (default 0.0)

Returns: TABLE (node1_id, node2_id, score)

Example:
  SELECT * FROM pdb_adamic_adar_pairs(
    ARRAY(SELECT node_id FROM pdb_nodes LIMIT 100),
    ''both'',
    1.0
  )
  ORDER BY score DESC
  LIMIT 10;

Use case: Bulk friend recommendations at scale';

-- Resource Allocation Index
CREATE OR REPLACE FUNCTION pdb_resource_allocation(
    node1_id BIGINT,
    node2_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_resource_allocation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_resource_allocation IS
'Compute Resource Allocation index (link prediction with network flow interpretation).

Resource Allocation simulates resource transmission through common neighbors.
Each common neighbor contributes weight = 1/degree, representing resource flow.

Formula: RA(u,v) = Σ(1/degree(z)) for all common neighbors z

Network Flow Interpretation:
Each common neighbor has 1 unit of resource to distribute equally among its
neighbors. RA index sums how much resource flows from u to v through all
common neighbors.

Parameters:
  node1_id: First node
  node2_id: Second node
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL answers NULL); any other value is an error

Returns: Resource Allocation score (REAL, typically 0-5)

Comparison with Other Link Prediction Methods:
  - Common Neighbors: CN(u,v) = count of common neighbors
  - Adamic-Adar: AA(u,v) = Σ(1/log(degree(z))) - logarithmic penalty
  - Resource Allocation: RA(u,v) = Σ(1/degree(z)) - linear penalty

Key Difference from Adamic-Adar:
  - RA penalizes high-degree nodes MORE aggressively (1/d vs 1/log(d))
  - Common neighbor with degree 100:
    - Adamic-Adar weight: 1/log(100) = 0.217
    - Resource Allocation weight: 1/100 = 0.01
  - RA gives lower scores but sharper distinctions
  - RA often outperforms AA in dense networks

Example Weighting:
  Degree 2   → 0.50 weight (highly focused resource)
  Degree 10  → 0.10 weight (moderately spread)
  Degree 100 → 0.01 weight (very diluted resource)

Use Cases:
  - Link prediction in social networks
  - Friend recommendations (prefer low-degree common friends)
  - Collaboration prediction
  - Resource allocation optimization
  - Network flow analysis

Examples:
  -- Single pair link prediction
  SELECT pdb_resource_allocation(1, 2);

  -- Compare with Adamic-Adar
  SELECT
    pdb_resource_allocation(1, 2) AS ra_score,
    pdb_adamic_adar(1, 2) AS aa_score;

References:
  - Zhou et al. (2009): "Predicting missing links via local information"
  - Lü & Zhou (2011): "Link prediction in complex networks: A survey"
';

CREATE OR REPLACE FUNCTION pdb_resource_allocation_pairs(
    node_ids BIGINT[],
    direction TEXT DEFAULT 'both',
    min_score REAL DEFAULT 0.0
) RETURNS TABLE (node1_id BIGINT, node2_id BIGINT, score REAL)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_resource_allocation_pairs'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_resource_allocation_pairs IS
'Compute Resource Allocation for all pairs (bulk link prediction).

Parameters:
  node_ids: Array of node IDs
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error
  min_score: Minimum score to return (default 0.0)

Returns: TABLE (node1_id, node2_id, score)

Example:
  SELECT * FROM pdb_resource_allocation_pairs(
    ARRAY(SELECT node_id FROM pdb_nodes LIMIT 100)
  )
  ORDER BY score DESC
  LIMIT 10;

Use case: Bulk link prediction with aggressive hub penalty';

-- Pearson Correlation Coefficient (Pearson Similarity)
CREATE OR REPLACE FUNCTION pdb_pearson_similarity(
    vector1 REAL[],
    vector2 REAL[]
) RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_pearson_similarity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_pearson_similarity IS
'Compute Pearson correlation coefficient between two vectors.

Pearson correlation measures the strength and direction of linear relationship
between two variables. It is mean-centered, making it superior to cosine similarity
for comparing ratings or features with different baselines.

Formula: r = Σ((Xi - X̄)(Yi - Ȳ)) / √(Σ(Xi - X̄)² × Σ(Yi - Ȳ)²)

Result Range: [-1, 1]
  +1.0 = Perfect positive correlation (both increase together)
   0.0 = No linear correlation
  -1.0 = Perfect negative correlation (inverse relationship)

Parameters:
  vector1: First vector (REAL[])
  vector2: Second vector (REAL[])

Returns: Pearson correlation coefficient [-1, 1] (REAL)

Key Differences from Other Similarities:
  - Jaccard: Set overlap (presence/absence binary)
  - Cosine: Vector angle (direction, not magnitude-sensitive)
  - Pearson: Linear correlation (accounts for different scales/baselines)

Pearson vs Cosine Example:
  User A ratings: [4, 5, 4, 5] (rates high)
  User B ratings: [1, 2, 1, 2] (rates low, but same preferences)

  Cosine: Low similarity (different magnitudes)
  Pearson: High correlation (same trend, different baseline)

Common Correlation Strength Thresholds:
  |r| > 0.7 = Strong correlation
  |r| > 0.4 = Moderate correlation
  |r| > 0.2 = Weak correlation
  |r| < 0.2 = No meaningful correlation

Use Cases:
  - Collaborative filtering recommendation systems (Netflix, Amazon)
  - User-user similarity for personalized recommendations
  - Item-item similarity for "customers also bought" features
  - Feature correlation analysis
  - Anomaly detection (unexpected correlations)
  - A/B testing correlation analysis

Examples:
  -- Perfect positive correlation
  SELECT pdb_pearson_similarity(
    ARRAY[1,2,3,4,5]::real[],
    ARRAY[2,4,6,8,10]::real[]
  );  -- Returns: 1.0

  -- Perfect negative correlation
  SELECT pdb_pearson_similarity(
    ARRAY[1,2,3,4,5]::real[],
    ARRAY[5,4,3,2,1]::real[]
  );  -- Returns: -1.0

  -- No correlation (constant vector)
  SELECT pdb_pearson_similarity(
    ARRAY[1,2,3,4,5]::real[],
    ARRAY[3,3,3,3,3]::real[]
  );  -- Returns: 0.0

  -- User-User similarity (collaborative filtering)
  WITH user_ratings AS (
    SELECT
      user_id,
      array_agg(rating ORDER BY item_id) AS ratings
    FROM ratings
    WHERE user_id IN (1, 2)
      AND item_id IN (SELECT item_id FROM ratings GROUP BY item_id HAVING COUNT(*) >= 2)
    GROUP BY user_id
  )
  SELECT pdb_pearson_similarity(
    (SELECT ratings FROM user_ratings WHERE user_id = 1),
    (SELECT ratings FROM user_ratings WHERE user_id = 2)
  ) AS user_similarity;

  -- Item-Item similarity
  WITH item_ratings AS (
    SELECT
      item_id,
      array_agg(rating ORDER BY user_id) AS ratings
    FROM ratings
    WHERE item_id IN (101, 102)
    GROUP BY item_id
  )
  SELECT pdb_pearson_similarity(
    (SELECT ratings FROM item_ratings WHERE item_id = 101),
    (SELECT ratings FROM item_ratings WHERE item_id = 102)
  ) AS item_similarity;

  -- Find users similar to user 1
  WITH user1_ratings AS (
    SELECT array_agg(rating ORDER BY item_id) AS ratings
    FROM ratings WHERE user_id = 1
  ),
  other_users AS (
    SELECT
      user_id,
      array_agg(rating ORDER BY item_id) AS ratings
    FROM ratings
    WHERE user_id != 1
    GROUP BY user_id
  )
  SELECT
    user_id,
    pdb_pearson_similarity(
      (SELECT ratings FROM user1_ratings),
      other_users.ratings
    ) AS similarity
  FROM other_users
  WHERE array_length(ratings, 1) = (SELECT array_length(ratings, 1) FROM user1_ratings)
  ORDER BY similarity DESC
  LIMIT 10;

References:
  - Pearson (1895): "Correlation coefficient"
  - Herlocker et al. (2004): "Evaluating collaborative filtering recommender systems"
  - Ricci et al. (2011): "Recommender Systems Handbook"
';

-- ============================================================================
-- CLUSTERING AND TRIANGLE ANALYSIS
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_triangle_count(
    undirected BOOLEAN DEFAULT true
) RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_triangle_count'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_triangle_count(BOOLEAN) IS
'Count total number of triangles in the graph.

A triangle is a set of three nodes where all three pairs are connected.
Triangles are fundamental for measuring clustering and community structure.

Parameters:
  undirected: If true, treat graph as undirected (default: true)

Returns: Total count of triangles (BIGINT)

Example:
  SELECT pdb_triangle_count();              -- Count triangles treating as undirected
  SELECT pdb_triangle_count(false);         -- Count triangles in directed graph
';

CREATE OR REPLACE FUNCTION pdb_triangle_count_typed(
    edge_type TEXT,
    undirected BOOLEAN DEFAULT true
) RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_triangle_count_typed'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_triangle_count_typed(TEXT, BOOLEAN) IS
'Count the triangles among relationships of one type, each triangle once.

Over the undirected simple graph: relationships in either direction, and
parallel ones, are one side; a self-relationship closes no triangle.  The
undirected argument is accepted for compatibility.  The store path and the
SQL path give the same count.

Example:
  SELECT pdb_triangle_count_typed(''KNOWS'');
  SELECT pdb_triangle_count_typed(''KNOWS'', true);
';

CREATE OR REPLACE FUNCTION pdb_node_triangle_count(
    undirected BOOLEAN DEFAULT true,
    top_k INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    triangle_count BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_triangle_count'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node_triangle_count(BOOLEAN, INTEGER) IS
'Count triangles per node (local clustering measure).

For each node, counts how many triangles it participates in. Nodes with
high triangle counts are typically part of tightly-knit communities.

Over the undirected simple graph (direction and parallel relationships
collapse; a self-relationship closes no triangle), for every node, 0 for a
node in none.  The store path and the SQL path give the same rows.

Parameters:
  undirected: accepted for compatibility (the graph is read undirected)
  top_k: Number of top results to return (default: 10)

Returns: Table with node_id and triangle_count

Examples:
  SELECT * FROM pdb_node_triangle_count();           -- Top 10 nodes by triangle count
  SELECT * FROM pdb_node_triangle_count(true, 5);    -- Top 5 nodes
  SELECT * FROM pdb_node_triangle_count() WHERE triangle_count > 10;
';

CREATE OR REPLACE FUNCTION pdb_clustering_coefficient(
    undirected BOOLEAN DEFAULT true,
    top_k INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    clustering_coefficient FLOAT8
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_clustering_coefficient'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_clustering_coefficient(BOOLEAN, INTEGER) IS
'Calculate local clustering coefficient for each node.

The clustering coefficient measures how much a node''s neighbors tend to be
connected to each other. Formula: C(v) = (2 × triangles) / (degree × (degree - 1)),
over the undirected simple graph (degree counts distinct neighbors other than
the node itself), 0 below degree 2, for every node.  The store path and the
SQL path give the same rows.

Range: [0, 1]
  - 0 = No clustering (neighbors are not connected)
  - 1 = Perfect clustering (all neighbors are connected)

Use cases:
  - Identify tightly-knit communities
  - Measure local graph density
  - Find bridge nodes (low coefficient but high degree)

Parameters:
  undirected: If true, treat graph as undirected (default: true)
  top_k: Number of top results to return (default: 10)

Returns: Table with node_id and clustering_coefficient

Examples:
  SELECT * FROM pdb_clustering_coefficient();              -- Top 10 most clustered nodes
  SELECT * FROM pdb_clustering_coefficient(true, 5);       -- Top 5
  SELECT * FROM pdb_clustering_coefficient() WHERE clustering_coefficient > 0.5;

  -- Find bridge nodes (low clustering, high degree)
  SELECT n.node_id, n.clustering_coefficient, d.degree_score
  FROM pdb_clustering_coefficient() n
  JOIN pdb_degree_centrality() d ON n.node_id = d.node_id
  WHERE n.clustering_coefficient < 0.3 AND d.degree_score > 10;
';

CREATE OR REPLACE FUNCTION pdb_global_clustering_coefficient(
    undirected BOOLEAN DEFAULT true
) RETURNS FLOAT8
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_global_clustering_coefficient'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_global_clustering_coefficient(BOOLEAN) IS
'Calculate global clustering coefficient (average across all nodes).

The global clustering coefficient is the average of all local clustering
coefficients (pdb_clustering_coefficient), over every node. It measures
overall tendency of the graph to cluster.  The store path and the SQL path
give the same value.

Range: [0, 1]
  - Low values: Sparse, tree-like structure
  - High values: Dense, highly clustered communities

Parameters:
  undirected: If true, treat graph as undirected (default: true)

Returns: Average clustering coefficient (FLOAT8)

Examples:
  SELECT pdb_global_clustering_coefficient();        -- Global clustering
  SELECT pdb_global_clustering_coefficient(false);   -- For directed graph

  -- Compare global vs specific nodes
  SELECT
    ''Global'' AS type,
    pdb_global_clustering_coefficient() AS coefficient
  UNION ALL
  SELECT
    ''Top Nodes'' AS type,
    AVG(clustering_coefficient)
  FROM (SELECT * FROM pdb_clustering_coefficient() LIMIT 10) t;
';


-- ============================================================================
-- CONNECTED COMPONENTS: declared further down this file ("Connected
-- Components (Union-Find)"), over the union-find implementation in
-- connected_components.c.
-- ============================================================================

-- ============================================================================
-- STRONGLY CONNECTED COMPONENTS
-- ============================================================================
-- Tarjan's algorithm for finding strongly connected components in directed graphs
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_strongly_connected_components(
    node_ids BIGINT[]
) RETURNS TABLE (
    node_id BIGINT,
    component_id INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_strongly_connected_components'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_strongly_connected_components(BIGINT[]) IS
'Find strongly connected components using Tarjan''s algorithm.

A strongly connected component (SCC) is a maximal set of vertices where every
vertex is reachable from every other vertex following DIRECTED edges.

This is different from weakly connected components (which treat edges as undirected).
In SCCs, you must be able to reach from A to B AND from B to A following edge directions.

Algorithm: Tarjan (1972) - Single DFS pass
Complexity: O(V + E) where V = nodes, E = edges
Performance: Very efficient, single-pass algorithm

Parameters:
  node_ids: Array of node IDs to analyze

Returns: Table with node_id and component_id

Key Concepts:
  - Nodes in same component are mutually reachable via directed paths
  - Single-node components indicate nodes not in any cycle
  - Essential for analyzing directed graph structure

Use Cases:
  - Package dependency analysis (circular dependencies)
  - Call graph analysis (recursive function cycles)
  - Web page navigation (strongly connected web clusters)
  - Circuit design (feedback loops)
  - Program analysis (control flow cycles)

Examples:
  -- Find all SCCs
  SELECT component_id, COUNT(*) AS size
  FROM pdb_strongly_connected_components(
    ARRAY(SELECT node_id FROM pdb_nodes)
  )
  GROUP BY component_id
  ORDER BY size DESC;

  -- Find nodes in cycles (components with size > 1)
  SELECT node_id
  FROM pdb_strongly_connected_components(
    ARRAY(SELECT node_id FROM pdb_nodes)
  )
  WHERE component_id IN (
    SELECT component_id
    FROM pdb_strongly_connected_components(
      ARRAY(SELECT node_id FROM pdb_nodes)
    )
    GROUP BY component_id
    HAVING COUNT(*) > 1
  );

  -- Find circular package dependencies
  SELECT p1.package_name, p2.package_name
  FROM packages p1
  JOIN pdb_edges e1 ON p1.id = e1.from_node
  JOIN packages p2 ON e1.to_node = p2.id
  JOIN pdb_edges e2 ON p2.id = e2.from_node AND e2.to_node = p1.id
  JOIN pdb_strongly_connected_components(
    ARRAY(SELECT id FROM packages)
  ) scc1 ON scc1.node_id = p1.id
  JOIN pdb_strongly_connected_components(
    ARRAY(SELECT id FROM packages)
  ) scc2 ON scc2.node_id = p2.id
  WHERE scc1.component_id = scc2.component_id
    AND scc1.component_id IN (
      SELECT component_id
      FROM pdb_strongly_connected_components(
        ARRAY(SELECT id FROM packages)
      )
      GROUP BY component_id
      HAVING COUNT(*) > 1
    );
';


-- ============================================================================
-- COMMUNITY DETECTION FUNCTIONS
-- ============================================================================
-- Community detection with the Leiden algorithm, implemented in C in
-- leiden.c, followed by Louvain and label propagation.
-- ============================================================================

-- Leiden Community Detection Algorithm
-- Node ids are BIGINT in and out, so ids beyond the int32 range (such as
-- the 10^14-scale ids of LDBC data) do not overflow.  PostgreSQL
-- implicitly widens an int4[] argument, and an int4 = int8 join compares
-- without a cast.
DROP FUNCTION IF EXISTS pdb_leiden_communities(BIGINT[], REAL, REAL, INTEGER);
CREATE OR REPLACE FUNCTION pdb_leiden_communities(
    node_ids BIGINT[],
    gamma REAL DEFAULT 1.0,
    theta REAL DEFAULT 0.01,
    max_iterations INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    community_id INTEGER,
    modularity REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_leiden_communities'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_leiden_communities(BIGINT[], REAL, REAL, INTEGER) IS
'Detect communities in a graph using the Leiden algorithm.

The Leiden algorithm improves upon the Louvain method by guaranteeing well-connected
communities and faster convergence, and is widely used for community detection in
large networks.

Parameters:
  node_ids: Array of node IDs to analyze
  gamma: Resolution parameter (default: 1.0, higher = more communities)
  theta: Quality threshold for refinement (default: 0.01)
  max_iterations: Maximum optimization iterations, 1 to 1000 (default: 10)

Returns: Table with node_id, community_id, and final modularity score

Example:
  -- Detect communities in nodes 1-1000
  SELECT * FROM pdb_leiden_communities(
    (SELECT array_agg(id) FROM pdb_nodes WHERE id BETWEEN 1 AND 1000),
    1.0, 0.01, 10
  );

  -- Use defaults
  SELECT community_id, COUNT(*) as members
  FROM pdb_leiden_communities((SELECT array_agg(id) FROM pdb_nodes LIMIT 1000))
  GROUP BY community_id
  ORDER BY members DESC;
';

-- Overload: pdb_leiden_communities(TEXT, ...) operates on a pre-built
-- projection by name.  Same call pattern Neo4j users know:
--   gds.leiden.stream('myGraph') YIELD nodeId, communityId
-- becomes
--   pdb_leiden_communities('myProjection') -- same shape
-- The projection MUST already exist (build with pdb_projection_create).
-- Walks the mmap'd CSR directly, skipping the SPI edge-fetch that
-- the BIGINT[] form pays per call.
CREATE OR REPLACE FUNCTION pdb_leiden_communities(
    projection_name TEXT,
    gamma REAL DEFAULT 1.0,
    theta REAL DEFAULT 0.01,
    max_iterations INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    community_id INTEGER,
    modularity REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_leiden_communities_proj'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_leiden_communities(TEXT, REAL, REAL, INTEGER) IS
'Detect Leiden communities over a pre-built CSR projection.

Same name as the BIGINT[] overload; PG dispatches by argument type.
Build the projection once via pdb_projection_create, then call this
for each Leiden run — fast path, walks the mmap''d CSR directly.

Single-seed (no multi-seed ensemble), matching most graphs'' typical
need; the BIGINT[] form runs 3 seeds for ad-hoc subgraphs where
quality matters more than throughput.

Example:
  SELECT pdb_projection_create(''my_graph'',
      ''{"node_types":"Person","edge_types":"KNOWS"}''::jsonb);
  SELECT community_id, count(*) FROM pdb_leiden_communities(''my_graph'')
  GROUP BY community_id ORDER BY count(*) DESC;
';

-- Louvain Community Detection Algorithm
DROP FUNCTION IF EXISTS pdb_louvain_communities(BIGINT[], REAL, INTEGER);
CREATE OR REPLACE FUNCTION pdb_louvain_communities(
    node_ids BIGINT[],
    resolution REAL DEFAULT 1.0,
    max_iterations INTEGER DEFAULT 10
) RETURNS TABLE (
    node_id BIGINT,
    community_id INTEGER,
    modularity REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_louvain_communities'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_louvain_communities(BIGINT[], REAL, INTEGER) IS
'Detect communities using the Louvain algorithm (most widely-used method).

The Louvain algorithm is the classic modularity-based community detection method.
It is simpler than Leiden (no refinement phase) and is the most widely used
community detection algorithm in practice.

Algorithm:
  Step 1 - Local Moving: Optimize modularity by moving nodes to neighbor communities
  Step 2 - Aggregation: Create super-graph from communities
  Repeat until convergence

Parameters:
  node_ids: Array of node IDs to analyze
  resolution: Resolution parameter (default: 1.0, higher = more/smaller communities)
  max_iterations: Maximum optimization iterations, 1 to 1000 (default: 10)

Returns: Table with node_id, community_id, and final modularity score

Use cases:
  - Social network analysis (find friend groups)
  - Citation networks (research communities)
  - Biological networks (functional modules)
  - Web graphs (topic clusters)

Performance:
  - Faster than Leiden (simpler algorithm)
  - O(n log n) complexity on sparse graphs
  - Scales to millions of nodes

Examples:
  -- Detect communities in nodes 1-1000
  SELECT * FROM pdb_louvain_communities(
    (SELECT array_agg(id) FROM pdb_nodes WHERE id BETWEEN 1 AND 1000),
    1.0, 10
  );

  -- Use defaults
  SELECT community_id, COUNT(*) as members
  FROM pdb_louvain_communities((SELECT array_agg(id) FROM pdb_nodes LIMIT 1000))
  GROUP BY community_id
  ORDER BY members DESC;

  -- Higher resolution = more communities
  SELECT community_id, COUNT(*) as members
  FROM pdb_louvain_communities(
    (SELECT array_agg(id) FROM pdb_nodes LIMIT 1000),
    2.0, 10
  )
  GROUP BY community_id;

  -- Compare with Leiden
  WITH louvain AS (
    SELECT node_id, community_id as louvain_comm
    FROM pdb_louvain_communities((SELECT array_agg(id) FROM pdb_nodes LIMIT 100))
  ),
  leiden AS (
    SELECT node_id, community_id as leiden_comm
    FROM pdb_leiden_communities((SELECT array_agg(id) FROM pdb_nodes LIMIT 100))
  )
  SELECT l1.node_id, l1.louvain_comm, l2.leiden_comm
  FROM louvain l1
  JOIN leiden l2 ON l1.node_id = l2.node_id
  WHERE l1.louvain_comm != l2.leiden_comm;
';

-- Label Propagation Community Detection Algorithm
CREATE OR REPLACE FUNCTION pdb_label_propagation_communities(
    node_ids BIGINT[],
    max_iterations INTEGER DEFAULT 10,
    seed INTEGER DEFAULT -1
) RETURNS TABLE (
    node_id BIGINT,
    community_id INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_label_propagation_communities'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_label_propagation_communities(BIGINT[], INTEGER, INTEGER) IS
'Detect communities using label propagation (near-linear time).

Label propagation runs in near-linear time, making it suitable for
very large graphs and real-time applications, at lower quality than
modularity-optimizing methods.

Algorithm: Each node iteratively adopts the most common label among its neighbors
Complexity: O(m) per iteration, typically converges in < 10 iterations

Parameters:
  node_ids: Array of node IDs
  max_iterations: Max iterations (default: 10)
  seed: Random seed (default: -1 for random)

Returns: TABLE (node_id INTEGER, community_id INTEGER)

Use cases: Real-time detection, very large graphs (millions of nodes), quick analysis

Performance: near-linear O(m) per iteration; substantially faster than Leiden/Louvain on large graphs, at lower quality

Examples:
  SELECT * FROM pdb_label_propagation_communities(
    (SELECT array_agg(id) FROM pdb_nodes)
  );

Comparison: Leiden (highest quality), Louvain (balanced), Label Propagation (highest speed)
';

-- ============================================================================
-- Incremental/Online Leiden
-- ============================================================================

-- State table for persistent Leiden community assignments.
-- node_id is BIGINT to match pdb_nodes and pdb_leiden_communities, so the
-- state holds ids beyond the int32 range.  A table whose node_id is
-- INTEGER is altered to BIGINT by the DO block below.
CREATE TABLE IF NOT EXISTS pdb_leiden_state (
    node_id     BIGINT PRIMARY KEY,
    community_id INTEGER NOT NULL,
    modularity  REAL NOT NULL DEFAULT 0.0
);
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'pdb_leiden_state' AND column_name = 'node_id'
          AND data_type = 'integer'
    ) THEN
        ALTER TABLE pdb_leiden_state ALTER COLUMN node_id TYPE BIGINT;
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS idx_leiden_state_comm ON pdb_leiden_state(community_id);

-- Initialize or reinitialize persistent Leiden state from the full graph
CREATE OR REPLACE FUNCTION pdb_leiden_init(
    gamma REAL DEFAULT 1.0,
    theta REAL DEFAULT 0.01,
    max_iterations INTEGER DEFAULT 10
) RETURNS TABLE (communities INTEGER, nodes INTEGER, modularity REAL)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    all_nodes BIGINT[];
    n_communities INTEGER;
    n_nodes INTEGER;
    mod_score REAL;
BEGIN
    -- Gather all node IDs
    SELECT array_agg(node_id) INTO all_nodes FROM pdb_nodes;
    IF all_nodes IS NULL OR array_length(all_nodes, 1) = 0 THEN
        RAISE EXCEPTION 'No nodes in pdb_nodes';
    END IF;

    -- Clear existing state
    TRUNCATE pdb_leiden_state;

    -- Run full Leiden and store results
    INSERT INTO pdb_leiden_state (node_id, community_id, modularity)
    SELECT lc.node_id, lc.community_id, lc.modularity
    FROM pdb_leiden_communities(all_nodes, gamma, theta, max_iterations) lc;

    -- Compute stats (qualify column names to avoid ambiguity with RETURNS TABLE columns)
    SELECT COUNT(DISTINCT ls.community_id), COUNT(*), MAX(ls.modularity)
    INTO n_communities, n_nodes, mod_score
    FROM pdb_leiden_state ls;

    RETURN QUERY SELECT n_communities, n_nodes, mod_score;
END;
$$;

COMMENT ON FUNCTION pdb_leiden_init(REAL, REAL, INTEGER) IS
'Initialize persistent Leiden community state from the full graph.
Runs the full Leiden algorithm and stores results in pdb_leiden_state.
Subsequent changes can be incorporated incrementally via pdb_leiden_update.

Returns: (communities, nodes, modularity)

Examples:
  SELECT * FROM pdb_leiden_init();
  SELECT * FROM pdb_leiden_init(gamma := 1.5);
';

-- Incrementally update Leiden communities after graph changes
DROP FUNCTION IF EXISTS pdb_leiden_update(BIGINT[], REAL, REAL, INTEGER);
CREATE OR REPLACE FUNCTION pdb_leiden_update(
    affected_nodes BIGINT[],
    gamma REAL DEFAULT 1.0,
    theta REAL DEFAULT 0.01,
    max_iterations INTEGER DEFAULT 10
) RETURNS TABLE (communities_changed INTEGER, nodes_recomputed INTEGER, modularity REAL)
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    neighborhood BIGINT[];
    affected_communities INTEGER[];
    n_changed INTEGER;
    n_recomputed INTEGER;
    mod_score REAL;
    max_existing_comm INTEGER;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pdb_leiden_state LIMIT 1) THEN
        RAISE EXCEPTION 'Leiden state not initialized. Call pdb_leiden_init() first.';
    END IF;

    -- Step 1: Find communities containing the affected nodes
    SELECT array_agg(DISTINCT community_id) INTO affected_communities
    FROM pdb_leiden_state
    WHERE node_id = ANY(affected_nodes);

    -- Step 2: Collect ALL nodes in affected communities + the affected nodes themselves
    SELECT array_agg(DISTINCT nid) INTO neighborhood
    FROM (
        -- All nodes in affected communities
        SELECT node_id AS nid FROM pdb_leiden_state
        WHERE community_id = ANY(COALESCE(affected_communities, ARRAY[]::INTEGER[]))
        UNION
        -- The affected nodes (may be new, not yet in state)
        SELECT unnest(affected_nodes) AS nid
        UNION
        -- 1-hop neighbors of affected nodes (boundary expansion)
        SELECT DISTINCT e.to_node AS nid
        FROM plexaridb._pdb_scope_topology() e
        WHERE e.from_node = ANY(affected_nodes)
        UNION
        SELECT DISTINCT e.from_node AS nid
        FROM plexaridb._pdb_scope_topology() e
        WHERE e.to_node = ANY(affected_nodes)
    ) sub
    WHERE EXISTS (SELECT 1 FROM plexaridb._pdb_scope_nodes() n WHERE n.node_id = sub.nid);

    IF neighborhood IS NULL OR array_length(neighborhood, 1) < 2 THEN
        -- Not enough nodes to run Leiden (need at least 2)
        -- Just ensure affected nodes are in state as singletons
        INSERT INTO pdb_leiden_state (node_id, community_id, modularity)
        SELECT a, a, 0.0 FROM unnest(affected_nodes) a
        WHERE NOT EXISTS (SELECT 1 FROM pdb_leiden_state s WHERE s.node_id = a)
        ON CONFLICT (node_id) DO NOTHING;
        RETURN QUERY SELECT 0, 0, 0.0::REAL;
        RETURN;
    END IF;

    -- Step 3: Get max existing community_id to offset new assignments
    SELECT COALESCE(MAX(community_id), 0) INTO max_existing_comm FROM pdb_leiden_state;

    -- Step 4: Delete old state for nodes being recomputed
    DELETE FROM pdb_leiden_state WHERE node_id = ANY(neighborhood);

    -- Step 5: Run Leiden on the neighborhood subgraph
    INSERT INTO pdb_leiden_state (node_id, community_id, modularity)
    SELECT lc.node_id, lc.community_id + max_existing_comm + 1, lc.modularity
    FROM pdb_leiden_communities(neighborhood, gamma, theta, max_iterations) lc;

    -- Step 6: Compact community IDs (renumber to fill gaps)
    WITH ranked AS (
        SELECT community_id, DENSE_RANK() OVER (ORDER BY community_id) AS new_comm
        FROM pdb_leiden_state
    )
    UPDATE pdb_leiden_state s
    SET community_id = r.new_comm
    FROM ranked r
    WHERE s.community_id = r.community_id AND s.community_id != r.new_comm;

    -- Compute stats
    n_recomputed := array_length(neighborhood, 1);
    SELECT COUNT(DISTINCT s.community_id), MAX(s.modularity)
    INTO n_changed, mod_score
    FROM pdb_leiden_state s;

    RETURN QUERY SELECT n_changed, n_recomputed, mod_score;
END;
$$;

COMMENT ON FUNCTION pdb_leiden_update(BIGINT[], REAL, REAL, INTEGER) IS
'Incrementally update Leiden communities after graph changes.

Only recomputes the local neighborhood of affected nodes — much faster
than full recomputation for large graphs with small changes.

Algorithm:
  1. Find communities containing affected nodes
  2. Collect all nodes in those communities + 1-hop neighbors
  3. Run full Leiden on just that subgraph
  4. Merge results back into persistent state

Parameters:
  affected_nodes: Node IDs that were added/modified/had edges changed
  gamma, theta, max_iterations: Same as pdb_leiden_communities

Returns: (communities_changed, nodes_recomputed, modularity)

Examples:
  -- After adding node 999 with edges to nodes 1 and 5:
  SELECT * FROM pdb_leiden_update(ARRAY[999, 1, 5]);

  -- After modifying edges around nodes 10-15:
  SELECT * FROM pdb_leiden_update(ARRAY[10, 11, 12, 13, 14, 15]);
';

-- Query the current Leiden state
DROP FUNCTION IF EXISTS pdb_leiden_query(BIGINT);
CREATE OR REPLACE FUNCTION pdb_leiden_query(
    target_node_id BIGINT DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, community_id INTEGER, modularity REAL)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF target_node_id IS NOT NULL THEN
        RETURN QUERY
            SELECT s.node_id, s.community_id, s.modularity
            FROM pdb_leiden_state s
            WHERE s.community_id = (
                SELECT s2.community_id FROM pdb_leiden_state s2
                WHERE s2.node_id = target_node_id
            )
            ORDER BY s.node_id;
    ELSE
        RETURN QUERY
            SELECT s.node_id, s.community_id, s.modularity
            FROM pdb_leiden_state s
            ORDER BY s.community_id, s.node_id;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_leiden_query(BIGINT) IS
'Query the persistent Leiden community state.

With no argument: returns all (node_id, community_id, modularity).
With a node_id: returns all members of that node''s community.

Examples:
  SELECT * FROM pdb_leiden_query();
  SELECT * FROM pdb_leiden_query(42);
  SELECT community_id, COUNT(*) FROM pdb_leiden_query() GROUP BY community_id;
';

-- Clear the Leiden state
CREATE OR REPLACE FUNCTION pdb_leiden_clear()
RETURNS VOID
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    TRUNCATE pdb_leiden_state;
END;
$$;

COMMENT ON FUNCTION pdb_leiden_clear() IS
'Clear the persistent Leiden community state table.

Examples:
  SELECT pdb_leiden_clear();
';

-- ============================================================================
-- GRAPH STRUCTURE METRICS
-- ============================================================================

-- Graph Diameter
CREATE OR REPLACE FUNCTION pdb_graph_diameter()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_diameter'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_diameter() IS
'Calculate the diameter of the graph (maximum shortest path distance).

The diameter represents the longest shortest path between any two nodes in the graph.
It measures how "far apart" the most distant nodes are.

Algorithm: BFS from each node to compute eccentricities, return maximum
Complexity: O(V² × E) where V = nodes, E = edges

Returns: INTEGER
  - Diameter value (maximum eccentricity)
  - -1 if graph is empty or has no edges

Use cases:
  - Network analysis (communication delay bounds)
  - Social network analysis (degrees of separation)
  - Graph topology characterization
  - Identify elongated vs compact structures

Examples:
  SELECT pdb_graph_diameter();

  -- Compare diameter to average path length
  WITH stats AS (
    SELECT
      pdb_graph_diameter() AS diameter,
      AVG(array_length(pdb_find_shortest_path(a.node_id, b.node_id), 1)) AS avg_path_length
    FROM (SELECT DISTINCT from_node AS node_id FROM pdb_edges LIMIT 100) a
    CROSS JOIN (SELECT DISTINCT to_node AS node_id FROM pdb_edges LIMIT 100) b
    WHERE a.node_id != b.node_id
  )
  SELECT diameter, avg_path_length, diameter::FLOAT / avg_path_length AS ratio
  FROM stats;
';

-- Graph Radius
CREATE OR REPLACE FUNCTION pdb_graph_radius()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_radius'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_radius() IS
'Calculate the radius of the graph (minimum eccentricity).

The radius represents the minimum eccentricity across all nodes. Nodes with
eccentricity equal to the radius are considered "center" nodes - they can reach
all other nodes with minimal maximum distance.

Eccentricity: For a node, the maximum shortest path distance to any other node
Radius: Minimum eccentricity across all nodes

Algorithm: BFS from each node to compute eccentricities, return minimum
Complexity: O(V² × E) where V = nodes, E = edges

Returns: INTEGER
  - Radius value (minimum eccentricity)
  - -1 if graph is empty or has no edges

Use cases:
  - Find central nodes (nodes with eccentricity = radius)
  - Facility location problems (optimal placement)
  - Network design (minimize worst-case distance)
  - Graph topology analysis

Examples:
  SELECT pdb_graph_radius();

  -- Find center nodes (eccentricity = radius)
  WITH radius AS (
    SELECT pdb_graph_radius() AS r
  )
  SELECT node_id, eccentricity
  FROM (
    -- Would need to expose eccentricity computation
    -- This is a simplified example
    SELECT DISTINCT from_node AS node_id FROM pdb_edges
  ) nodes
  CROSS JOIN radius
  WHERE eccentricity = radius.r;

  -- Compare radius to diameter
  SELECT
    pdb_graph_radius() AS radius,
    pdb_graph_diameter() AS diameter,
    pdb_graph_diameter()::FLOAT / pdb_graph_radius() AS ratio;
';

-- Graph Density
CREATE OR REPLACE FUNCTION pdb_graph_density()
RETURNS FLOAT8
LANGUAGE SQL
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN node_count <= 1 THEN 0.0
        ELSE (2.0 * edge_count) / (node_count * (node_count - 1))
    END AS density
    FROM (
        SELECT
            COUNT(DISTINCT node_id)::FLOAT8 AS node_count,
            (SELECT COUNT(*)::FLOAT8 FROM plexaridb._pdb_scope_topology()) AS edge_count
        FROM (
            SELECT from_node AS node_id FROM plexaridb._pdb_scope_topology()
            UNION
            SELECT to_node AS node_id FROM plexaridb._pdb_scope_topology()
        ) nodes
    ) stats;
$$;

COMMENT ON FUNCTION pdb_graph_density() IS
'Calculate the density of the graph (how complete/connected it is).

Graph density measures the ratio of actual edges to possible edges in the graph.
For undirected graphs, the formula is: density = 2E / (V × (V-1))

Range: [0, 1]
  - 0 = No edges (empty graph)
  - 1 = Complete graph (all possible edges exist)
  - Typical real-world graphs: 0.01 - 0.1 (sparse)
  - Social networks: Often 0.001 - 0.01 (very sparse)

Returns: FLOAT8
  - Density value between 0 and 1
  - Returns 0.0 if graph has 0 or 1 nodes

Use cases:
  - Characterize graph structure (sparse vs dense)
  - Compare different graphs
  - Estimate algorithm complexity
  - Network analysis

Examples:
  SELECT pdb_graph_density();

  -- Complete graph check (density = 1.0 means all possible edges exist)
  SELECT
    pdb_graph_density() AS density,
    CASE
      WHEN pdb_graph_density() > 0.9 THEN ''Nearly complete''
      WHEN pdb_graph_density() > 0.5 THEN ''Dense''
      WHEN pdb_graph_density() > 0.1 THEN ''Moderate''
      ELSE ''Sparse''
    END AS graph_type;

  -- Compare density to clustering
  SELECT
    pdb_graph_density() AS density,
    pdb_global_clustering_coefficient() AS clustering,
    pdb_graph_density() / pdb_global_clustering_coefficient() AS ratio;

  -- Graph statistics summary
  SELECT
    COUNT(DISTINCT from_node) + COUNT(DISTINCT to_node) AS approx_nodes,
    COUNT(*) AS edges,
    pdb_graph_density() AS density,
    pdb_graph_diameter() AS diameter,
    pdb_graph_radius() AS radius
  FROM pdb_edges;
';


-- ============================================================================
-- LINK PREDICTION: Preferential Attachment Index
-- ============================================================================

-- Preferential Attachment (pairwise)
CREATE OR REPLACE FUNCTION pdb_preferential_attachment(
    node1_id BIGINT,
    node2_id BIGINT,
    direction TEXT DEFAULT 'both'
)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_preferential_attachment'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_preferential_attachment(BIGINT, BIGINT, TEXT) IS
'Compute Preferential Attachment score between two nodes (degree product).

Preferential Attachment (PA) measures link prediction potential based on the
"rich get richer" principle. Nodes with higher degrees are more likely to
form connections, which is characteristic of scale-free networks.

Formula: PA(u,v) = degree(u) × degree(v)

This is one of the simplest yet most effective link prediction baselines,
especially for networks that grow through preferential attachment mechanisms
(social networks, citation networks, web graphs).

Parameters:
  node1_id: First node ID (INTEGER)
  node2_id: Second node ID (INTEGER)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL answers NULL); any other value is an error

Returns: BIGINT
  - Preferential Attachment score (product of degrees)
  - Higher score = both nodes have high degrees = higher connection likelihood
  - Range: [0, max_degree²]
  - Returns 0 if comparing same node

Comparison with other link prediction methods:
  - Common Neighbors: Counts shared neighbors (local structure)
  - Adamic-Adar: Weighted common neighbors with 1/log(degree) (local + weights)
  - Resource Allocation: Weighted common neighbors with 1/degree (local + weights)
  - Preferential Attachment: Product of degrees (global structure, no common neighbors)

Advantages:
  - Extremely fast: O(1) per pair
  - No common neighbor computation needed
  - Effective for scale-free networks
  - Good baseline for comparison

Disadvantages:
  - Ignores local structure (common neighbors)
  - May overpredict hub-to-hub connections
  - Less effective for non-scale-free networks

Use cases:
  - Social network friend recommendations
  - Citation prediction (highly-cited papers attract more citations)
  - Collaboration prediction (prolific authors attract more collaborators)
  - Web link prediction (popular pages attract more links)
  - Baseline for evaluating sophisticated link prediction methods

Examples:
  -- Basic preferential attachment
  SELECT pdb_preferential_attachment(1, 34);
  -- Returns: degree(1) × degree(34), e.g., 16 × 5 = 80

  -- Compare all link prediction methods
  SELECT
    1 AS node1, 34 AS node2,
    pdb_common_neighbors(1, 34) AS cn,
    pdb_adamic_adar(1, 34) AS aa,
    pdb_resource_allocation(1, 34) AS ra,
    pdb_preferential_attachment(1, 34) AS pa;

  -- Outgoing edges only (directed graph)
  SELECT pdb_preferential_attachment(1, 34, ''outgoing'');

  -- Find predicted links for a specific node
  SELECT
    node_id,
    pdb_preferential_attachment(1, node_id) AS pa_score
  FROM pdb_nodes
  WHERE node_id != 1
  ORDER BY pa_score DESC
  LIMIT 10;

  -- Hybrid approach: PA + Common Neighbors
  SELECT
    node1, node2,
    (pa::FLOAT + cn * 100) AS hybrid_score
  FROM (
    SELECT DISTINCT
      e1.from_node AS node1,
      e2.from_node AS node2,
      pdb_preferential_attachment(e1.from_node, e2.from_node) AS pa,
      pdb_common_neighbors(e1.from_node, e2.from_node) AS cn
    FROM pdb_edges e1
    CROSS JOIN pdb_edges e2
    WHERE e1.from_node < e2.from_node
    LIMIT 100
  ) candidates
  ORDER BY hybrid_score DESC
  LIMIT 20;
';

-- Preferential Attachment (bulk pairs)
CREATE OR REPLACE FUNCTION pdb_preferential_attachment_pairs(
    node_ids BIGINT[],
    direction TEXT DEFAULT 'both',
    min_score BIGINT DEFAULT 0
)
RETURNS TABLE (
    node1_id BIGINT,
    node2_id BIGINT,
    score BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_preferential_attachment_pairs'
LANGUAGE C;

COMMENT ON FUNCTION pdb_preferential_attachment_pairs(BIGINT[], TEXT, BIGINT) IS
'Compute Preferential Attachment scores for all node pairs (bulk link prediction).

Efficiently computes PA scores for all pairs in the given node array by caching
degrees and avoiding redundant computations. Returns only pairs above the minimum
score threshold.

Parameters:
  node_ids: Array of node IDs to analyze (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error
  min_score: Minimum score threshold to return (default 0) (BIGINT)

Returns: TABLE
  node1_id: First node ID (INTEGER)
  node2_id: Second node ID (INTEGER)  
  score: Preferential Attachment score = degree(node1) × degree(node2) (BIGINT)

Performance:
  - O(n) degree lookups + O(n²) pair computations
  - Degrees cached for efficiency
  - Much faster than calling pdb_preferential_attachment(i,j) in a loop

Examples:
  -- Find high-degree pair candidates
  SELECT * FROM pdb_preferential_attachment_pairs(
    ARRAY[1,2,3,4,5,6,7,8,9,10]
  )
  WHERE score > 100
  ORDER BY score DESC
  LIMIT 20;

  -- Compare link prediction methods for same node set
  WITH nodes AS (SELECT ARRAY[1,2,3,4,5,6,7,8,9,10] AS arr)
  SELECT
    ''Common Neighbors'' AS method,
    node1_id, node2_id, score::REAL
  FROM nodes, pdb_common_neighbors_pairs(arr, ''both'', 1)
  UNION ALL
  SELECT
    ''Adamic-Adar'' AS method,
    node1_id, node2_id, score::REAL
  FROM nodes, pdb_adamic_adar_pairs(arr, ''both'', 0.5)
  UNION ALL
  SELECT
    ''Resource Allocation'' AS method,
    node1_id, node2_id, score::REAL
  FROM nodes, pdb_resource_allocation_pairs(arr, ''both'', 0.1)
  UNION ALL
  SELECT
    ''Preferential Attachment'' AS method,
    node1_id, node2_id, score::REAL
  FROM nodes, pdb_preferential_attachment_pairs(arr, ''both'', 50)
  ORDER BY method, score DESC;

  -- Link prediction for entire subgraph
  WITH subgraph_nodes AS (
    SELECT ARRAY_AGG(DISTINCT from_node) AS nodes
    FROM pdb_edges
    WHERE from_node <= 20
  )
  SELECT *
  FROM subgraph_nodes,
       pdb_preferential_attachment_pairs(nodes, ''both'', 0)
  ORDER BY score DESC;

  -- Correlation between PA and other methods
  WITH predictions AS (
    SELECT
      p.node1_id, p.node2_id,
      p.score AS pa_score,
      c.score AS cn_score
    FROM pdb_preferential_attachment_pairs(ARRAY[1,2,3,4,5,6,7,8,9,10]) p
    LEFT JOIN pdb_common_neighbors_pairs(ARRAY[1,2,3,4,5,6,7,8,9,10]) c
      ON p.node1_id = c.node1_id AND p.node2_id = c.node2_id
  )
  SELECT
    CORR(pa_score, cn_score) AS correlation,
    AVG(pa_score) AS avg_pa,
    AVG(cn_score) AS avg_cn
  FROM predictions;
';

-- ============================================================================
-- GRAPH STRUCTURE: k-Core Decomposition
-- ============================================================================

-- k-Core Extraction
CREATE OR REPLACE FUNCTION pdb_k_core(
    k INTEGER,
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    node_id BIGINT,
    degree INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_k_core'
LANGUAGE C;

COMMENT ON FUNCTION pdb_k_core(INTEGER, BIGINT[], TEXT) IS
'Find all nodes in the k-core (maximal subgraph where all nodes have degree >= k).

A k-core is a maximal connected subgraph where every vertex has at least k neighbors
within that subgraph. k-cores reveal the hierarchical structure of networks and
identify cohesive groups.

Algorithm:
  Iteratively remove vertices with degree < k until no such vertices remain.
  The remaining vertices form the k-core.

Parameters:
  k: Minimum degree threshold (INTEGER)
  node_ids: Array of node IDs to analyze (NULL = all nodes) (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  node_id: Node ID in the k-core (INTEGER)
  degree: Degree of node within the k-core subgraph (INTEGER)

Properties:
  - A k-core is a subset of a (k-1)-core (nested hierarchy)
  - k-core is unique for a given k
  - Empty result if no nodes satisfy the k-core constraint
  - Higher k = more cohesive/dense subgraph

Use Cases:
  - Community Detection: k-cores often correspond to communities
  - Network Pruning: Remove peripheral nodes (not in k-core for reasonable k)
  - Influential Group Discovery: High-k cores contain central actors
  - Graph Visualization: Focus on dense regions
  - Spam Detection: Identify fake account clusters (low core membership)

Examples:
  -- Find 3-core (nodes with at least 3 connections in the core)
  SELECT * FROM pdb_k_core(3)
  ORDER BY degree DESC;

  -- Find most cohesive subgraph (try different k values)
  SELECT 
    k,
    COUNT(*) AS nodes_in_k_core,
    AVG(degree) AS avg_degree
  FROM generate_series(1, 10) k
  CROSS JOIN LATERAL pdb_k_core(k)
  GROUP BY k
  ORDER BY k DESC;

  -- Identify peripheral vs core nodes
  WITH core_membership AS (
    SELECT node_id, 3 AS min_core FROM pdb_k_core(3)
  )
  SELECT 
    n.node_id,
    CASE 
      WHEN c.min_core IS NOT NULL THEN ''Core''
      ELSE ''Peripheral''
    END AS node_type
  FROM pdb_nodes n
  LEFT JOIN core_membership c ON n.node_id = c.min_core;

  -- Find densest k-core (highest k with non-empty result)
  WITH k_values AS (
    SELECT generate_series(1, 20) AS k
  )
  SELECT k, COUNT(*) AS core_size
  FROM k_values
  CROSS JOIN LATERAL pdb_k_core(k)
  GROUP BY k
  ORDER BY k DESC
  LIMIT 1;

Complexity: O((V + E) × iterations) where iterations depends on k
';

-- Core Number Computation
CREATE OR REPLACE FUNCTION pdb_core_numbers(
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    node_id BIGINT,
    core_number INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_core_numbers'
LANGUAGE C;

COMMENT ON FUNCTION pdb_core_numbers(BIGINT[], TEXT) IS
'Compute the core number (maximum k-core membership) for all nodes.

The core number of a node is the highest value of k for which that node belongs
to the k-core. This provides a hierarchical decomposition of the graph into
increasingly cohesive shells.

Algorithm:
  Uses the efficient Batagelj-Zaversnik O(V+E) bucket-based algorithm.
  Processes nodes in order of increasing degree, updating neighbors incrementally.

Parameters:
  node_ids: Array of node IDs to analyze (NULL = all nodes) (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  node_id: Node ID (INTEGER)
  core_number: Maximum k for which node is in k-core (INTEGER)

Interpretation:
  - core_number = 0: Isolated node (no edges)
  - core_number = 1: Node in 1-core but not 2-core (leaf-like)
  - core_number = 2: Node in 2-core but not 3-core (in cycles)
  - Higher core_number = more central position in network
  - Maximum core_number indicates most cohesive subgraph

Use Cases:
  - Node Importance Ranking: Higher core number = more central
  - Graph Visualization: Color nodes by core number (shells)
  - Community Structure: Nodes with same core number form shells
  - Network Resilience: High core nodes critical for connectivity
  - Influence Propagation: High core nodes reach more of network

Examples:
  -- Get core numbers for all nodes
  SELECT * FROM pdb_core_numbers()
  ORDER BY core_number DESC, node_id;

  -- Find nodes in the highest core (most cohesive group)
  WITH max_core AS (
    SELECT MAX(core_number) AS max_k FROM pdb_core_numbers()
  )
  SELECT c.node_id, c.core_number
  FROM pdb_core_numbers() c
  CROSS JOIN max_core
  WHERE c.core_number = max_core.max_k;

  -- Visualize k-shell distribution
  SELECT 
    core_number,
    COUNT(*) AS num_nodes,
    ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS pct
  FROM pdb_core_numbers()
  GROUP BY core_number
  ORDER BY core_number DESC;

  -- Compare core number with degree centrality
  WITH degrees AS (
    SELECT node_id, COUNT(*) AS degree
    FROM (
      SELECT from_node AS node_id FROM pdb_edges
      UNION ALL
      SELECT to_node AS node_id FROM pdb_edges
    ) e
    GROUP BY node_id
  )
  SELECT 
    c.node_id,
    c.core_number,
    COALESCE(d.degree, 0) AS degree,
    c.core_number::FLOAT / NULLIF(d.degree, 0) AS core_to_degree_ratio
  FROM pdb_core_numbers() c
  LEFT JOIN degrees d ON c.node_id = d.node_id
  ORDER BY core_number DESC, degree DESC;

  -- Find boundary nodes (nodes connecting different k-shells)
  WITH core_nums AS (
    SELECT * FROM pdb_core_numbers()
  ),
  neighbor_cores AS (
    SELECT 
      c1.node_id,
      c1.core_number,
      c2.core_number AS neighbor_core
    FROM core_nums c1
    JOIN pdb_edges e ON c1.node_id = e.from_node
    JOIN core_nums c2 ON e.to_node = c2.node_id
  )
  SELECT 
    node_id,
    core_number,
    COUNT(DISTINCT neighbor_core) AS unique_neighbor_shells
  FROM neighbor_cores
  WHERE neighbor_core != core_number
  GROUP BY node_id, core_number
  ORDER BY unique_neighbor_shells DESC;

Complexity: O(V + E) with the Batagelj-Zaversnik algorithm

References:
  - Batagelj & Zaversnik (2003): "An O(m) Algorithm for Cores Decomposition"
  - Seidman (1983): "Network structure and minimum degree"
';

-- ============================================================================
-- GRAPH STRUCTURE: Bridges and Articulation Points
-- ============================================================================

-- Find Bridges (Cut Edges)
CREATE OR REPLACE FUNCTION pdb_find_bridges(
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    from_node BIGINT,
    to_node BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_find_bridges'
LANGUAGE C;

COMMENT ON FUNCTION pdb_find_bridges(BIGINT[], TEXT) IS
'Find all bridges (cut edges) in the graph using Tarjan''s algorithm.

A bridge is an edge whose removal increases the number of connected components.
Bridges are critical edges for network connectivity and represent single points
of failure in the network.

Algorithm: Tarjan''s Bridge-Finding Algorithm
  Uses DFS with discovery time and low-link values
  - Edge (u,v) is a bridge if: low[v] > discovery[u]
  - Complexity: O(V + E) - single DFS traversal

Parameters:
  node_ids: Array of node IDs to analyze (NULL = all nodes) (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  from_node: Source node of bridge edge (INTEGER)
  to_node: Target node of bridge edge (INTEGER)

Properties:
  - Removing all bridges yields maximal 2-edge-connected subgraphs
  - Every bridge connects two different biconnected components
  - A graph with no bridges is 2-edge-connected (biconnected for edges)
  - Bridges are always part of simple paths (not cycles)

Use Cases:
  - Network Infrastructure: Identify critical routers, links that cannot fail
  - Transportation: Find bottleneck roads, bridges (literal!) in road networks
  - Social Networks: Identify brokers connecting different communities
  - Power Grids: Find critical transmission lines whose failure causes blackouts
  - Supply Chains: Detect single points of failure in logistics
  - Internet Topology: Discover critical AS (Autonomous System) connections
  - Biological Networks: Find essential protein interactions

Examples:
  -- Find all bridges in the graph
  SELECT * FROM pdb_find_bridges()
  ORDER BY from_node, to_node;

  -- Count bridges (network vulnerability metric)
  SELECT COUNT(*) AS num_bridges FROM pdb_find_bridges();

  -- Find nodes connected by bridges (community boundaries)
  WITH bridges AS (
    SELECT from_node, to_node FROM pdb_find_bridges()
  )
  SELECT 
    b.from_node,
    b.to_node,
    ''Critical Connection'' AS edge_type
  FROM bridges b
  ORDER BY from_node;

  -- Identify most vulnerable edges (bridges with high betweenness)
  WITH bridges AS (
    SELECT from_node, to_node FROM pdb_find_bridges()
  )
  SELECT 
    b.from_node,
    b.to_node,
    COUNT(*) OVER (PARTITION BY b.from_node) AS bridges_from_node
  FROM bridges b
  ORDER BY bridges_from_node DESC;

  -- Network resilience: ratio of bridges to total edges
  SELECT 
    COUNT(*) AS total_edges,
    (SELECT COUNT(*) FROM pdb_find_bridges()) AS bridges,
    ROUND(100.0 * (SELECT COUNT(*) FROM pdb_find_bridges()) / COUNT(*), 2) AS pct_critical
  FROM pdb_edges;

Complexity: O(V + E)

References:
  - Tarjan (1974): "A Note on Finding the Bridges of a Graph"
  - Cormen et al. (2009): "Introduction to Algorithms" (CLRS)
';

-- Find Articulation Points (Cut Vertices)
CREATE OR REPLACE FUNCTION pdb_find_articulation_points(
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    node_id BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_find_articulation_points'
LANGUAGE C;

COMMENT ON FUNCTION pdb_find_articulation_points(BIGINT[], TEXT) IS
'Find all articulation points (cut vertices) in the graph using Tarjan''s algorithm.

An articulation point is a vertex whose removal increases the number of connected
components. These are critical nodes whose failure would partition the network.

Algorithm: Tarjan''s Articulation Point Algorithm
  Uses DFS with discovery time and low-link values
  - Vertex u is articulation point if:
    * u is root of DFS tree and has 2+ children, OR
    * u is not root and has child v where low[v] >= discovery[u]
  - Complexity: O(V + E) - single DFS traversal

Parameters:
  node_ids: Array of node IDs to analyze (NULL = all nodes) (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  node_id: ID of articulation point (INTEGER)

Properties:
  - A graph with no articulation points is biconnected
  - Removing all articulation points yields maximal biconnected components
  - Articulation points are crucial for network resilience
  - Leaf nodes (degree 1) are never articulation points

Use Cases:
  - Network Infrastructure: Identify critical servers/routers whose failure disconnects network
  - Social Networks: Find influential individuals who bridge communities
  - Transportation: Discover critical junctions in road/rail networks
  - Organizational Structure: Identify key personnel whose departure impacts connectivity
  - Biological Networks: Find essential proteins whose removal disrupts pathways
  - Security: Identify high-value targets for protection
  - Redundancy Planning: Nodes that need backup/failover systems

Examples:
  -- Find all articulation points
  SELECT * FROM pdb_find_articulation_points()
  ORDER BY node_id;

  -- Count articulation points (network vulnerability)
  SELECT COUNT(*) AS critical_nodes FROM pdb_find_articulation_points();

  -- Identify nodes by criticality
  SELECT 
    n.node_id,
    n.label,
    CASE 
      WHEN a.node_id IS NOT NULL THEN ''Critical''
      ELSE ''Non-Critical''
    END AS criticality
  FROM pdb_nodes n
  LEFT JOIN pdb_find_articulation_points() a ON n.node_id = a.node_id
  ORDER BY criticality DESC, n.node_id;

  -- Find articulation points with their degree
  WITH art_points AS (
    SELECT node_id FROM pdb_find_articulation_points()
  ),
  degrees AS (
    SELECT node_id, COUNT(*) AS degree
    FROM (
      SELECT from_node AS node_id FROM pdb_edges
      UNION ALL
      SELECT to_node AS node_id FROM pdb_edges
    ) e
    GROUP BY node_id
  )
  SELECT 
    a.node_id,
    COALESCE(d.degree, 0) AS degree
  FROM art_points a
  LEFT JOIN degrees d ON a.node_id = d.node_id
  ORDER BY degree DESC;

  -- Network resilience analysis: both bridges and articulation points
  SELECT 
    ''Bridges'' AS metric,
    COUNT(*)::TEXT AS count
  FROM pdb_find_bridges()
  UNION ALL
  SELECT 
    ''Articulation Points'' AS metric,
    COUNT(*)::TEXT AS count
  FROM pdb_find_articulation_points()
  UNION ALL
  SELECT 
    ''Total Nodes'' AS metric,
    COUNT(*)::TEXT AS count
  FROM pdb_nodes
  UNION ALL
  SELECT 
    ''Total Edges'' AS metric,
    COUNT(*)::TEXT AS count
  FROM pdb_edges;

  -- Find nodes that are both articulation points and on bridges
  WITH art_points AS (
    SELECT node_id FROM pdb_find_articulation_points()
  ),
  bridge_nodes AS (
    SELECT from_node AS node_id FROM pdb_find_bridges()
    UNION
    SELECT to_node AS node_id FROM pdb_find_bridges()
  )
  SELECT DISTINCT a.node_id
  FROM art_points a
  JOIN bridge_nodes b ON a.node_id = b.node_id
  ORDER BY node_id;

Complexity: O(V + E)

References:
  - Hopcroft & Tarjan (1973): "Efficient algorithms for graph manipulation"
  - Cormen et al. (2009): "Introduction to Algorithms" (CLRS)
';

-- ============================================================================
-- SHORTEST PATHS: Floyd-Warshall All Pairs Shortest Path
-- ============================================================================

-- Floyd-Warshall All Pairs Shortest Path
CREATE OR REPLACE FUNCTION pdb_floyd_warshall(
    node_ids BIGINT[] DEFAULT NULL,
    use_weights BOOLEAN DEFAULT true,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    from_node BIGINT,
    to_node BIGINT,
    distance REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_floyd_warshall'
LANGUAGE C;

COMMENT ON FUNCTION pdb_floyd_warshall(BIGINT[], BOOLEAN, TEXT) IS
'Compute shortest paths between all pairs of vertices using Floyd-Warshall algorithm.

The Floyd-Warshall algorithm computes the complete distance matrix for a graph,
finding shortest paths between every pair of vertices. Unlike Dijkstra (single-source),
this provides all-to-all distances in a single O(V³) computation.

Algorithm: Dynamic Programming
  For each intermediate vertex k:
    For each pair (i,j):
      dist[i][j] = min(dist[i][j], dist[i][k] + dist[k][j])

Parameters:
  node_ids: Array of node IDs to analyze (NULL = all nodes) (INTEGER[])
  use_weights: Whether to use edge weights (default true) (BOOLEAN)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  from_node: Source node (INTEGER)
  to_node: Target node (INTEGER)
  distance: Shortest path distance (REAL)

Properties:
  - Handles positive and negative edge weights (not negative cycles)
  - Returns error if negative cycle detected
  - Computes complete O(V²) distance matrix
  - Simple implementation, no priority queue

Use Cases:
  - Network Analysis: Compute graph diameter, radius, average path length
  - Transportation: All-to-all travel times in road/rail networks
  - Social Networks: "Six degrees of separation" analysis
  - Network Design: Optimal hub placement
  - Routing Tables: Precompute all routes in small networks
  - Game Theory: Payoff matrix computation

Examples:
  -- Compute all-pairs shortest paths
  SELECT * FROM pdb_floyd_warshall()
  WHERE from_node != to_node
  ORDER BY distance DESC
  LIMIT 20;

  -- Graph diameter (maximum shortest path)
  SELECT MAX(distance) AS diameter
  FROM pdb_floyd_warshall()
  WHERE from_node != to_node;

  -- Average path length
  SELECT AVG(distance) AS avg_path_length
  FROM pdb_floyd_warshall()
  WHERE from_node != to_node;

  -- Distance distribution
  SELECT 
    FLOOR(distance)::INTEGER AS distance_bucket,
    COUNT(*) AS num_pairs
  FROM pdb_floyd_warshall()
  WHERE from_node != to_node
  GROUP BY distance_bucket
  ORDER BY distance_bucket;

  -- Find most distant node pairs
  WITH max_dist AS (
    SELECT MAX(distance) AS d FROM pdb_floyd_warshall()
    WHERE from_node != to_node
  )
  SELECT f.from_node, f.to_node, f.distance
  FROM pdb_floyd_warshall() f
  CROSS JOIN max_dist
  WHERE f.distance = max_dist.d;

Complexity: O(V³) time, O(V²) space

When to Use:
  - Dense graphs (many edges)
  - Need all-pairs distances
  - Small to moderate graphs (< 1000 vertices)
  
When NOT to Use:
  - Very large graphs (use Dijkstra multiple times instead)
  - Only need single-source paths (use Dijkstra/BFS)
  - Sparse graphs with few queries (use on-demand BFS/Dijkstra)

References:
  - Floyd (1962): "Algorithm 97: Shortest Path"
  - Warshall (1962): "A theorem on boolean matrices"
';

-- Graph Eccentricity
CREATE OR REPLACE FUNCTION pdb_graph_eccentricity(
    node_ids BIGINT[] DEFAULT NULL,
    use_weights BOOLEAN DEFAULT true,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    node_id BIGINT,
    eccentricity REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_eccentricity'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_eccentricity(BIGINT[], BOOLEAN, TEXT) IS
'Compute eccentricity for each node (maximum distance to any other node).

Eccentricity measures how far a node is from its farthest neighbor. It is used
to compute important graph metrics: diameter (max eccentricity), radius (min
eccentricity), and center (nodes with eccentricity = radius).

Eccentricity(v) = max{distance(v,u)} for all u in graph

Parameters:
  node_ids: Array of node IDs to analyze (NULL = all nodes) (INTEGER[])
  use_weights: Whether to use edge weights (default true) (BOOLEAN)
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  node_id: Node ID (INTEGER)
  eccentricity: Maximum distance from this node to any other (REAL)

Graph Metrics:
  - Diameter: MAX(eccentricity) - longest shortest path
  - Radius: MIN(eccentricity) - smallest maximum distance
  - Center: Nodes where eccentricity = radius
  - Periphery: Nodes where eccentricity = diameter

Interpretation:
  - Low eccentricity: Central node, close to all others
  - High eccentricity: Peripheral node, far from some nodes
  - Eccentricity = diameter: Node is on graph periphery

Use Cases:
  - Network Design: Place critical resources at center nodes (low eccentricity)
  - Social Networks: Identify peripheral vs central actors
  - Transportation: Optimize hub locations for minimal max distance
  - Facility Location: Minimize worst-case travel time
  - Graph Visualization: Layout by eccentricity shells

Examples:
  -- Compute eccentricity for all nodes
  SELECT * FROM pdb_graph_eccentricity()
  ORDER BY eccentricity ASC;

  -- Find graph diameter and radius
  SELECT 
    MAX(eccentricity) AS diameter,
    MIN(eccentricity) AS radius
  FROM pdb_graph_eccentricity();

  -- Find center nodes (minimum eccentricity)
  WITH radius AS (
    SELECT MIN(eccentricity) AS r FROM pdb_graph_eccentricity()
  )
  SELECT e.node_id, e.eccentricity
  FROM pdb_graph_eccentricity() e
  CROSS JOIN radius
  WHERE e.eccentricity = radius.r;

  -- Find peripheral nodes (maximum eccentricity)
  WITH diameter AS (
    SELECT MAX(eccentricity) AS d FROM pdb_graph_eccentricity()
  )
  SELECT e.node_id, e.eccentricity
  FROM pdb_graph_eccentricity() e
  CROSS JOIN diameter
  WHERE e.eccentricity = diameter.d;

  -- Eccentricity distribution
  SELECT 
    FLOOR(eccentricity)::INTEGER AS ecc_bucket,
    COUNT(*) AS num_nodes
  FROM pdb_graph_eccentricity()
  GROUP BY ecc_bucket
  ORDER BY ecc_bucket;

  -- Compare centrality metrics
  WITH ecc AS (
    SELECT * FROM pdb_graph_eccentricity()
  ),
  deg AS (
    SELECT node_id, degree FROM pdb_degree_centrality()
  )
  SELECT 
    e.node_id,
    e.eccentricity,
    d.degree,
    RANK() OVER (ORDER BY e.eccentricity ASC) AS ecc_rank,
    RANK() OVER (ORDER BY d.degree DESC) AS deg_rank
  FROM ecc e
  JOIN deg d ON e.node_id = d.node_id
  ORDER BY ecc_rank;

Complexity: O(V³) - uses Floyd-Warshall internally

References:
  - Harary (1969): "Graph Theory"
  - Buckley & Harary (1990): "Distance in Graphs"
';

-- ============================================================================
-- GRAPH OPTIMIZATION: Minimum Spanning Tree
-- ============================================================================

-- Minimum Spanning Tree (Kruskal's Algorithm)
CREATE OR REPLACE FUNCTION pdb_minimum_spanning_tree(
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
)
RETURNS TABLE (
    from_node BIGINT,
    to_node BIGINT,
    weight REAL
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_minimum_spanning_tree'
LANGUAGE C;

COMMENT ON FUNCTION pdb_minimum_spanning_tree(BIGINT[], TEXT) IS
'Find minimum spanning tree using Kruskal''s algorithm with Union-Find.

A spanning tree connects all vertices with minimum total edge weight. The MST
is the subset of edges that connects all nodes with the smallest possible sum
of weights, forming a tree (connected and acyclic).

Kruskal''s Algorithm:
  1. Sort edges by weight (ascending)
  2. Use Union-Find for efficient cycle detection
  3. Add edges that don''t create cycles
  4. Stop at V-1 edges (tree property)

Parameters:
  node_ids: Array of node IDs to include (NULL = all nodes) (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: TABLE
  from_node: Source node of MST edge (INTEGER)
  to_node: Target node of MST edge (INTEGER)
  weight: Edge weight (REAL)
  
Returns V-1 edges for connected graph with V vertices

Properties:
  - MST is unique if all edge weights are distinct
  - May have multiple MSTs with equal weight edges
  - For disconnected graphs, returns minimum spanning forest
  - Greedy algorithm (locally optimal → globally optimal)

Applications:
  - Network Design: Minimize cable/pipe/wire length
  - Clustering: Hierarchical single-linkage clustering
  - Circuit Design: Minimize VLSI wire length
  - Transportation: Build minimal road network
  - Image Segmentation: Cluster similar pixels
  - Approximation: TSP approximation, Steiner tree

Examples:
  -- Find MST edges
  SELECT * FROM pdb_minimum_spanning_tree()
  ORDER BY weight;

  -- Total MST cost
  SELECT SUM(weight) AS total_cost
  FROM pdb_minimum_spanning_tree();

  -- Compare MST vs all edges
  SELECT 
    (SELECT COUNT(*) FROM pdb_edges) AS total_edges,
    COUNT(*) AS mst_edges,
    SUM(weight) AS mst_weight
  FROM pdb_minimum_spanning_tree();

  -- Visualize MST structure
  SELECT 
    from_node,
    to_node,
    weight,
    RANK() OVER (ORDER BY weight) AS edge_rank
  FROM pdb_minimum_spanning_tree()
  ORDER BY weight;

  -- Hierarchical clustering: Remove heaviest edge
  WITH mst AS (
    SELECT * FROM pdb_minimum_spanning_tree()
  ),
  max_edge AS (
    SELECT MAX(weight) AS w FROM mst
  )
  SELECT 
    CASE 
      WHEN m.weight = max_edge.w THEN ''Removed (creates 2 clusters)''
      ELSE ''Kept in tree''
    END AS status,
    m.*
  FROM mst m
  CROSS JOIN max_edge
  ORDER BY m.weight DESC;

  -- Network cost savings
  WITH all_edges AS (
    SELECT SUM(weight) AS total FROM pdb_edges
  ),
  mst_cost AS (
    SELECT SUM(weight) AS total FROM pdb_minimum_spanning_tree()
  )
  SELECT 
    all_edges.total AS all_edges_cost,
    mst_cost.total AS mst_cost,
    all_edges.total - mst_cost.total AS savings,
    ROUND(100.0 * (all_edges.total - mst_cost.total) / all_edges.total, 2) AS pct_savings
  FROM all_edges, mst_cost;

Complexity: O(E log E) for sorting + O(E α(V)) for Union-Find ≈ O(E log E)

Use Cases:
  - Telecommunication: Minimize fiber optic cable
  - Water/Gas: Minimize pipeline infrastructure
  - Electrical Grids: Minimize power line cost
  - Road Networks: Essential road connections
  - Computer Networks: Minimize network cost

References:
  - Kruskal (1956): "On the shortest spanning subtree of a graph"
  - Tarjan (1975): "Efficiency of a good but not linear set union algorithm"
';

-- MST Total Weight
CREATE OR REPLACE FUNCTION pdb_mst_total_weight(
    node_ids BIGINT[] DEFAULT NULL,
    direction TEXT DEFAULT 'both'
)
RETURNS REAL
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_mst_total_weight'
LANGUAGE C;

COMMENT ON FUNCTION pdb_mst_total_weight(BIGINT[], TEXT) IS
'Compute total weight of minimum spanning tree.

Convenience function that returns the sum of all MST edge weights, representing
the minimum cost to connect all vertices.

Parameters:
  node_ids: Array of node IDs to include (NULL = all nodes) (INTEGER[])
  direction: ''outgoing'' (or ''out''), ''incoming'' (or ''in''), or ''both'', in any letter case (default ''both''; NULL is the default); any other value is an error

Returns: REAL
  Total weight of all edges in the MST

Use Cases:
  - Network cost estimation
  - Budget planning for infrastructure
  - Clustering quality metric
  - Optimization objective value

Examples:
  -- Get MST total cost
  SELECT pdb_mst_total_weight() AS mst_cost;

  -- Compare with full graph cost
  SELECT 
    pdb_mst_total_weight() AS mst_cost,
    (SELECT SUM(weight) FROM pdb_edges) AS total_cost,
    (SELECT SUM(weight) FROM pdb_edges) - pdb_mst_total_weight() AS potential_savings;

  -- Cost per node
  SELECT 
    pdb_mst_total_weight() AS total,
    (SELECT COUNT(*) FROM pdb_nodes) AS nodes,
    pdb_mst_total_weight() / (SELECT COUNT(*) FROM pdb_nodes) AS cost_per_node;

  -- Track MST cost over time (if building network incrementally)
  WITH node_subsets AS (
    SELECT generate_series(3, (SELECT COUNT(*) FROM pdb_nodes)) AS n
  )
  SELECT 
    n AS num_nodes,
    pdb_mst_total_weight((SELECT ARRAY_AGG(node_id) FROM pdb_nodes LIMIT n)) AS mst_cost
  FROM node_subsets;
';

-- ============================================================================
-- DIRECTED GRAPHS: Topological Sort & DAG Detection
-- ============================================================================

-- Topological Sort (Kahn's Algorithm)
CREATE OR REPLACE FUNCTION pdb_topological_sort(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS TABLE (
    node_id BIGINT,
    order_position INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_topological_sort'
LANGUAGE C;

COMMENT ON FUNCTION pdb_topological_sort(BIGINT[]) IS
'Compute topological ordering of nodes using Kahn''s algorithm.

Topological sort orders vertices in a DAG so that for every directed edge (u,v),
vertex u appears before vertex v. Essential for dependency resolution.

Kahn''s Algorithm:
1. Start with nodes having in-degree 0
2. Remove nodes and edges iteratively
3. Add to result in dependency order
4. Detect cycles if nodes remain

Parameters:
  node_ids: Nodes to sort (NULL = all nodes) (INTEGER[])

Returns: TABLE
  node_id: Node ID (INTEGER)
  order_position: Position in topological order (1-based) (INTEGER)

Throws ERROR if graph contains cycle (not a DAG)

Applications:
- Build systems: Compile dependencies
- Package managers: Installation order  
- Task scheduling: Precedence constraints
- Course planning: Prerequisites
- Spreadsheets: Formula evaluation

Examples:
  -- Get build order
  SELECT * FROM pdb_topological_sort()
  ORDER BY order_position;

  -- Reverse topological order
  SELECT * FROM pdb_topological_sort()
  ORDER BY order_position DESC;

Complexity: O(V+E)
';

-- DAG Detection
CREATE OR REPLACE FUNCTION pdb_is_dag(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_is_dag'
LANGUAGE C;

COMMENT ON FUNCTION pdb_is_dag(BIGINT[]) IS
'Check if graph is a Directed Acyclic Graph (DAG).

Returns true if graph has no cycles, false if cycle exists.

Parameters:
  node_ids: Nodes to check (NULL = all nodes) (INTEGER[])

Returns: BOOLEAN
  true if DAG (no cycles), false if contains cycle

Use Cases:
- Validate dependency graphs
- Detect circular dependencies
- Check if topological sort possible

Examples:
  SELECT pdb_is_dag() AS is_acyclic;

  -- Check before topological sort
  SELECT
    CASE
      WHEN pdb_is_dag() THEN ''Can sort''
      ELSE ''Has cycles''
    END;

Complexity: O(V+E)
';

-- ============================================================================
-- BIPARTITE GRAPHS: Detection & 2-Coloring
-- ============================================================================

-- Bipartite Detection
CREATE OR REPLACE FUNCTION pdb_is_bipartite(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_is_bipartite'
LANGUAGE C;

COMMENT ON FUNCTION pdb_is_bipartite(BIGINT[]) IS
'Check if graph is bipartite (2-colorable).

A bipartite graph is one whose vertices can be divided into two disjoint sets
such that every edge connects a vertex in one set to a vertex in the other.
Equivalently, a graph is bipartite ⟺ it has no odd-length cycles.

2-Coloring Algorithm:
1. Use BFS to assign colors (0 or 1) to vertices
2. Start with any vertex, assign color 0
3. Assign opposite color to all neighbors
4. If edge found between same-colored vertices → not bipartite
5. If successfully 2-color the graph → bipartite

Parameters:
  node_ids: Nodes to check (NULL = all nodes) (INTEGER[])

Returns: BOOLEAN
  true if bipartite, false if contains odd-length cycle

Properties:
- Trees are always bipartite
- Even-length cycles are bipartite
- Odd-length cycles are NOT bipartite

Applications:
- Job matching: Workers ↔ Jobs
- Course scheduling: Students ↔ Courses
- Recommendation systems: Users ↔ Items
- Network design: Two-layer separation
- Conflict detection: Find incompatible pairs

Examples:
  SELECT pdb_is_bipartite() AS is_bipartite;

  -- Check subset of nodes
  SELECT pdb_is_bipartite(ARRAY[1,2,3,4,5]);

  -- Validate before bipartite matching
  SELECT
    CASE
      WHEN pdb_is_bipartite() THEN ''Can do bipartite matching''
      ELSE ''Not bipartite - has odd cycles''
    END;

Complexity: O(V+E)
';

-- Bipartite Sets (2-Coloring)
CREATE OR REPLACE FUNCTION pdb_bipartite_sets(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS TABLE (
    node_id BIGINT,
    set_id INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_bipartite_sets'
LANGUAGE C;

COMMENT ON FUNCTION pdb_bipartite_sets(BIGINT[]) IS
'Get the two sets of a bipartite graph (2-coloring).

Returns the partition of nodes into two disjoint sets such that
all edges connect nodes from different sets.

Parameters:
  node_ids: Nodes to partition (NULL = all nodes) (INTEGER[])

Returns: TABLE
  node_id: Node ID (INTEGER)
  set_id: Set identifier (0 or 1) (INTEGER)

Throws ERROR if graph is not bipartite (contains odd cycle)

Use Cases:
- Bipartite matching preparation
- Network partitioning
- Job assignment visualization
- Two-layer network design

Examples:
  -- Get bipartite partition
  SELECT * FROM pdb_bipartite_sets()
  ORDER BY set_id, node_id;

  -- Count nodes in each set
  SELECT set_id, COUNT(*) AS node_count
  FROM pdb_bipartite_sets()
  GROUP BY set_id;

  -- Find cross-set edges
  SELECT e.from_node, e.to_node, s1.set_id AS from_set, s2.set_id AS to_set
  FROM pdb_edges e
  JOIN pdb_bipartite_sets() s1 ON e.from_node = s1.node_id
  JOIN pdb_bipartite_sets() s2 ON e.to_node = s2.node_id
  WHERE s1.set_id != s2.set_id;

Complexity: O(V+E)
';

-- ============================================================================
-- EULERIAN PATHS & CIRCUITS: Hierholzer's Algorithm
-- ============================================================================

-- Eulerian Circuit Detection
CREATE OR REPLACE FUNCTION pdb_is_eulerian(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_is_eulerian'
LANGUAGE C;

COMMENT ON FUNCTION pdb_is_eulerian(BIGINT[]) IS
'Check if graph has an Eulerian circuit (visits every edge exactly once).

An Eulerian circuit is a path that visits every edge exactly once and returns
to the starting vertex. Famous problem: Seven Bridges of Königsberg.

Eulerian Circuit Exists When:
- All vertices have even degree (undirected graph)
- Graph is connected (ignoring isolated vertices)

Eulerian Path Exists When:
- Exactly 0 or 2 vertices have odd degree
- 0 odd vertices → Eulerian circuit
- 2 odd vertices → Eulerian path (between odd vertices)
- More than 2 odd → No Eulerian path

Parameters:
  node_ids: Nodes to check (NULL = all nodes); only edges with both ends
            among them count (BIGINT[])

Returns: BOOLEAN
  true if Eulerian circuit exists, false otherwise

Applications:
- Route planning (mail delivery, street sweeping)
- Circuit design (PCB routing, VLSI)
- DNA sequencing (De Bruijn graphs)
- Network inspection
- Puzzle solving (Seven Bridges problem)

Famous Problems:
- Seven Bridges of Königsberg: Euler proved no solution (1736)
- Chinese Postman Problem: Minimum route covering all edges

Examples:
  SELECT pdb_is_eulerian() AS has_circuit;

  -- Check if route exists visiting all streets exactly once
  SELECT
    CASE
      WHEN pdb_is_eulerian() THEN ''Mail route exists''
      ELSE ''Need to revisit some streets''
    END;

Complexity: O(V+E)
';

-- Eulerian Path Finding
CREATE OR REPLACE FUNCTION pdb_eulerian_path(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS TABLE (
    step INTEGER,
    node_id BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_eulerian_path'
LANGUAGE C;

COMMENT ON FUNCTION pdb_eulerian_path(BIGINT[]) IS
'Find an Eulerian path/circuit using Hierholzer''s algorithm.

Returns a sequence of vertices that visits every edge exactly once.
Uses Hierholzer''s efficient O(E) algorithm discovered in 1873.

Parameters:
  node_ids: Nodes to include (NULL = all nodes); only edges with both ends
            among them are walked (BIGINT[])

Returns: TABLE
  step: Position in path (0-indexed) (INTEGER)
  node_id: Vertex at this step (INTEGER)

Throws ERROR if no Eulerian path exists: more than 2 vertices of odd degree,
or edges in more than one connected piece

Algorithm (Hierholzer, 1873):
1. Start at odd-degree vertex (or any vertex for circuit)
2. Follow edges, marking them as used
3. When stuck, backtrack to vertex with unused edges
4. Merge sub-paths to form complete Eulerian path

Applications:
- Street sweeping: Optimal route covering all streets
- Network cable testing: Visit every connection once
- DNA assembly: Reconstruct genome from fragments
- Circuit board routing: Minimize trace crossings

Examples:
  -- Get complete Eulerian path
  SELECT * FROM pdb_eulerian_path()
  ORDER BY step;

  -- Show path as comma-separated list
  SELECT string_agg(node_id::TEXT, '' -> '' ORDER BY step) AS path
  FROM pdb_eulerian_path();

  -- Count vertices in path (should be edges + 1 for circuit)
  SELECT COUNT(*) AS path_length FROM pdb_eulerian_path();

Real-World Use:
- Mail carrier route optimization
- Snow plow route planning
- Museum gallery tour design
- Network topology verification

Complexity: O(V+E)

References:
- Euler (1736): Seven Bridges of Königsberg
- Hierholzer (1873): Efficient algorithm for finding paths
';

-- ============================================================================
-- GRAPH COLORING: Greedy Algorithm (Welsh-Powell)
-- ============================================================================

-- Graph Coloring
CREATE OR REPLACE FUNCTION pdb_graph_coloring(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS TABLE (
    node_id BIGINT,
    color INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_coloring'
LANGUAGE C;

COMMENT ON FUNCTION pdb_graph_coloring(BIGINT[]) IS
'Assign colors to vertices using greedy algorithm (Welsh-Powell).

A vertex coloring assigns colors (integers) to vertices such that no two
adjacent vertices have the same color. This is a fundamental problem in
graph theory with numerous practical applications.

Greedy Algorithm (Welsh-Powell, 1967):
1. Sort vertices by degree (descending)
2. For each vertex, assign smallest color not used by neighbors
3. Returns valid coloring (not necessarily optimal)

The algorithm runs in O(V+E) time but may use more colors than the minimum
(chromatic number). Finding the optimal coloring is NP-complete.

Parameters:
  node_ids: Nodes to color (NULL = all nodes) (INTEGER[])

Returns: TABLE
  node_id: Node identifier (INTEGER)
  color: Assigned color (0-indexed) (INTEGER)

Guarantees:
- No adjacent vertices have the same color
- Uses at most Δ(G) + 1 colors (Δ = maximum degree)

Applications:
- Exam scheduling: Assign time slots avoiding conflicts
- Register allocation: Compiler optimization
- Frequency assignment: Cell towers, wireless networks
- Map coloring: Geographic regions (4-color theorem)
- Sudoku solving: Constraint satisfaction
- Task scheduling: Parallel processing

Special Cases:
- Bipartite graph: Uses exactly 2 colors
- Complete graph K(n): Uses n colors
- Tree: Uses exactly 2 colors
- Cycle (even): Uses 2 colors
- Cycle (odd): Uses 3 colors

Examples:
  -- Color all vertices
  SELECT * FROM pdb_graph_coloring()
  ORDER BY color, node_id;

  -- Count vertices per color
  SELECT color, COUNT(*) AS vertex_count
  FROM pdb_graph_coloring()
  GROUP BY color
  ORDER BY color;

  -- Verify no adjacent vertices share color
  SELECT e.from_node, e.to_node,
         c1.color AS from_color, c2.color AS to_color
  FROM pdb_edges e
  JOIN pdb_graph_coloring() c1 ON e.from_node = c1.node_id
  JOIN pdb_graph_coloring() c2 ON e.to_node = c2.node_id
  WHERE c1.color = c2.color;  -- Should return 0 rows

  -- Schedule exams (students = nodes, conflicts = edges)
  SELECT color AS time_slot,
         array_agg(node_id ORDER BY node_id) AS exams
  FROM pdb_graph_coloring()
  GROUP BY color
  ORDER BY color;

Four Color Theorem:
- Every planar graph needs at most 4 colors
- Proved by Appel & Haken (1976) using computers
- One of most famous theorems in mathematics

Complexity: O(V+E) - Linear time greedy algorithm

References:
- Welsh & Powell (1967): Upper bound for chromatic number
- Brook (1941): Brook''s theorem on chromatic number
';

-- Chromatic Number
CREATE OR REPLACE FUNCTION pdb_chromatic_number(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_chromatic_number'
LANGUAGE C;

COMMENT ON FUNCTION pdb_chromatic_number(BIGINT[]) IS
'Estimate chromatic number (minimum colors needed) using greedy algorithm.

The chromatic number χ(G) is the minimum number of colors needed to color
vertices such that no adjacent vertices share the same color.

Finding the exact chromatic number is NP-complete. This function uses the
greedy Welsh-Powell algorithm to provide an upper bound.

Parameters:
  node_ids: Nodes to consider (NULL = all nodes) (INTEGER[])

Returns: INTEGER
  Estimated chromatic number (upper bound on true value)

Known Chromatic Numbers:
- Empty graph: χ(G) = 0
- Tree: χ(G) = 2
- Bipartite: χ(G) = 2
- Odd cycle: χ(G) = 3
- Even cycle: χ(G) = 2
- Complete K(n): χ(G) = n
- Planar graph: χ(G) ≤ 4 (Four Color Theorem)

Bounds:
- χ(G) ≥ ω(G) (clique number)
- χ(G) ≤ Δ(G) + 1 (maximum degree + 1)
- χ(G) ≤ Δ(G) for most graphs (Brook''s theorem)

Examples:
  SELECT pdb_chromatic_number() AS colors_needed;

  -- Compare with bipartite check
  SELECT
    pdb_chromatic_number() AS chromatic,
    CASE
      WHEN pdb_is_bipartite() THEN 2
      ELSE pdb_chromatic_number()
    END AS expected;

  -- Estimate scheduling complexity
  SELECT
    CASE
      WHEN pdb_chromatic_number() <= 3 THEN ''Easy to schedule''
      WHEN pdb_chromatic_number() <= 5 THEN ''Moderate scheduling''
      ELSE ''Complex scheduling needed''
    END AS scheduling_difficulty;

Applications:
- Estimate minimum time slots for exam scheduling
- Determine frequency requirements for cell network
- Assess compiler register pressure
- Evaluate map coloring complexity

Note: Result is upper bound; actual chromatic number may be lower.

Complexity: O(V+E)

References:
- Welsh & Powell (1967): Greedy coloring algorithm
- Appel & Haken (1976): Four Color Theorem proof
';

-- ============================================================================
-- CLIQUE DETECTION: Bron-Kerbosch Algorithm
-- ============================================================================

-- Find All Maximal Cliques
CREATE OR REPLACE FUNCTION pdb_find_cliques(
    node_ids BIGINT[] DEFAULT NULL,
    max_cliques INTEGER DEFAULT 10000
)
RETURNS TABLE (
    clique_id INTEGER,
    vertices BIGINT[]
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_find_cliques'
LANGUAGE C;

COMMENT ON FUNCTION pdb_find_cliques(BIGINT[], INTEGER) IS
'Find all maximal cliques using Bron-Kerbosch algorithm.

A clique is a subset of vertices where every pair is connected by an edge.
A maximal clique cannot be extended by adding more vertices.
The maximum clique is the largest clique in the graph.

Bron-Kerbosch Algorithm (1973):
- Classic recursive backtracking algorithm
- Enumerates all maximal cliques efficiently
- Uses pivot optimization to reduce branching
- Three sets: R (current clique), P (candidates), X (excluded)

Parameters:
  node_ids: Nodes to consider (NULL = all nodes) (INTEGER[])
  max_cliques: Maximum cliques to return (default 10000; a NOTICE says when
               the graph has more and the list is partial) (INTEGER)

Returns: TABLE
  clique_id: Unique identifier for each clique (1-indexed) (INTEGER)
  vertices: Array of node IDs in the clique (INTEGER[])

Clique Properties:
- Every pair of vertices is adjacent (complete subgraph)
- Maximal: Cannot add more vertices while staying a clique
- Not necessarily maximum (largest clique)

Applications:
- Social networks: Tightly-knit friend groups
- Bioinformatics: Protein complexes, gene clusters
- Recommendation: Product bundles, content clusters
- Network analysis: Dense community detection
- Market basket: Frequently co-purchased items

Examples:
  -- Find all maximal cliques
  SELECT * FROM pdb_find_cliques()
  ORDER BY array_length(vertices, 1) DESC, clique_id;

  -- Show clique sizes
  SELECT clique_id,
         array_length(vertices, 1) AS clique_size,
         vertices
  FROM pdb_find_cliques()
  ORDER BY clique_size DESC;

  -- Find largest cliques only
  SELECT * FROM pdb_find_cliques()
  WHERE array_length(vertices, 1) = (
    SELECT MAX(array_length(vertices, 1))
    FROM pdb_find_cliques()
  );

  -- Count cliques by size
  SELECT array_length(vertices, 1) AS clique_size,
         COUNT(*) AS count
  FROM pdb_find_cliques()
  GROUP BY clique_size
  ORDER BY clique_size DESC;

  -- Social network: Find friend groups where everyone knows everyone
  SELECT clique_id,
         array_length(vertices, 1) AS group_size,
         vertices AS friend_group
  FROM pdb_find_cliques()
  WHERE array_length(vertices, 1) >= 4  -- Groups of 4 or more
  ORDER BY group_size DESC;

Relationship to Graph Coloring:
- Chromatic number χ(G) ≥ ω(G) (clique number)
- Lower bound: Need at least ω(G) colors

Special Cases:
- Complete graph K(n): Single clique of size n
- Tree: Maximum clique size = 2 (edges only)
- Bipartite: Maximum clique size = 2

Complexity: O(3^(n/3)) worst case, fast in practice for sparse graphs

References:
- Bron & Kerbosch (1973): "Algorithm 457: finding all cliques"
- Tomita et al. (2006): Worst-case time complexity analysis
';

-- Maximum Clique Size (Clique Number)
CREATE OR REPLACE FUNCTION pdb_maximum_clique_size(
    node_ids BIGINT[] DEFAULT NULL
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_maximum_clique_size'
LANGUAGE C;

COMMENT ON FUNCTION pdb_maximum_clique_size(BIGINT[]) IS
'Find the clique number ω(G) - size of the largest clique.

The clique number ω(G) is the size of the maximum clique in graph G.
It provides a lower bound for the chromatic number: χ(G) ≥ ω(G).

Parameters:
  node_ids: Nodes to consider (NULL = all nodes) (INTEGER[])

Returns: INTEGER
  Size of maximum clique (clique number ω(G))

Clique Number Properties:
- ω(G) ≤ χ(G) (clique number ≤ chromatic number)
- Perfect graphs: ω(G) = χ(G) for all induced subgraphs
- Finding ω(G) is NP-complete

Known Clique Numbers:
- Complete K(n): ω(G) = n
- Tree: ω(G) = 2
- Cycle: ω(G) = 2
- Bipartite: ω(G) = 2
- Planar: ω(G) ≤ 4

Examples:
  SELECT pdb_maximum_clique_size() AS clique_number;

  -- Compare with chromatic number
  SELECT
    pdb_maximum_clique_size() AS clique_number,
    pdb_chromatic_number() AS chromatic_number,
    pdb_chromatic_number() >= pdb_maximum_clique_size() AS valid_bound;

  -- Detect dense communities
  SELECT
    CASE
      WHEN pdb_maximum_clique_size() >= 10 THEN ''Very dense network''
      WHEN pdb_maximum_clique_size() >= 5 THEN ''Moderately dense''
      ELSE ''Sparse network''
    END AS network_density;

  -- Social network: Maximum friend group size
  SELECT pdb_maximum_clique_size() AS max_friend_group_size;

Applications:
- Network density analysis
- Community detection (dense subgraphs)
- Lower bound for graph coloring
- Social network cohesion measurement

Note: Uses Bron-Kerbosch algorithm to find all maximal cliques.

Complexity: O(3^(n/3)) worst case

References:
- Bron & Kerbosch (1973): Clique enumeration algorithm
';

-- ============================================================================
-- MAXIMUM FLOW: Edmonds-Karp Algorithm
-- ============================================================================

-- Maximum Flow
CREATE OR REPLACE FUNCTION pdb_max_flow(
    source_id BIGINT,
    sink_id BIGINT
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_max_flow'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_max_flow(BIGINT, BIGINT) IS
'Compute maximum flow from source to sink using Edmonds-Karp algorithm.

The maximum flow problem finds the maximum amount of "flow" that can be sent
from a source vertex to a sink vertex through a network, respecting capacity
constraints on edges.

Edmonds-Karp Algorithm (1972):
- Specific implementation of Ford-Fulkerson method
- Uses BFS to find shortest augmenting paths
- Guarantees O(VE²) time complexity
- Repeatedly increases flow along augmenting paths

Parameters:
  source_id: Source vertex ID (INTEGER)
  sink_id: Sink vertex ID (INTEGER)

Returns: REAL
  Maximum flow value from source to sink

Edge Capacities:
- Uses edge ''weight'' column as capacity
- If weight is NULL, capacity defaults to 1.0
- Directed graph: flow follows edge direction

Flow Properties:
- Flow conservation: Flow in = Flow out (except source/sink)
- Capacity constraint: Flow on edge ≤ capacity
- Non-negativity: Flow ≥ 0 on all edges

Applications:
- Network routing: Maximum data throughput
- Bipartite matching: Maximum matching problem
- Task assignment: Assign workers to jobs optimally
- Supply chain: Optimal distribution of goods
- Airline scheduling: Crew assignment, flight routing
- Pipeline networks: Maximum oil/gas flow

Max-Flow Min-Cut Theorem:
- Maximum flow = Minimum cut capacity
- Fundamental theorem of network flows
- Cut separates source from sink

Examples:
  -- Find maximum throughput from node 1 to node 5
  SELECT pdb_max_flow(1, 5) AS max_throughput;

  -- Network capacity analysis
  SELECT
    source_id,
    sink_id,
    pdb_max_flow(source_id, sink_id) AS capacity
  FROM (VALUES (1,4), (2,5), (3,6)) AS pairs(source_id, sink_id);

  -- Compare different routes
  SELECT
    ''Route A'' AS route,
    pdb_max_flow(1, 10) AS max_flow
  UNION ALL
  SELECT
    ''Route B'' AS route,
    pdb_max_flow(2, 10) AS max_flow;

Real-World Examples:
- Internet: Maximum bandwidth from server to client
- Transportation: Maximum traffic flow through road network
- Water/Power: Maximum flow through distribution network
- Manufacturing: Maximum throughput in production line

Complexity: O(VE²)

References:
- Ford & Fulkerson (1956): "Maximal flow through a network"
- Edmonds & Karp (1972): "Theoretical improvements in algorithmic efficiency"
';

-- Minimum Cut
CREATE OR REPLACE FUNCTION pdb_min_cut(
    source_id BIGINT,
    sink_id BIGINT
)
RETURNS TABLE (
    from_node BIGINT,
    to_node BIGINT
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_min_cut'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_min_cut(BIGINT, BIGINT) IS
'Find minimum cut using max-flow min-cut theorem.

A cut is a partition of vertices into two sets (S, T) where source ∈ S and
sink ∈ T. The minimum cut has minimum total capacity of edges crossing from
S to T, and equals the maximum flow by the max-flow min-cut theorem.

Parameters:
  source_id: Source vertex ID (INTEGER)
  sink_id: Sink vertex ID (INTEGER)

Returns: TABLE
  from_node: Start vertex of cut edge (INTEGER)
  to_node: End vertex of cut edge (INTEGER)

Returns edges in the minimum cut (bottleneck edges).

Algorithm:
1. Compute maximum flow using Edmonds-Karp
2. Find vertices reachable from source in residual graph
3. Cut edges go from reachable to non-reachable vertices

Min-Cut Properties:
- Total capacity = Maximum flow value
- Removing cut edges disconnects source from sink
- Minimum over all possible cuts

Applications:
- Network reliability: Identify bottleneck edges
- Image segmentation: Separate foreground/background
- Community detection: Partition graph optimally
- Clustering: Divide data into groups
- Vulnerability analysis: Find critical connections

Examples:
  -- Find bottleneck edges
  SELECT * FROM pdb_min_cut(1, 5);

  -- Calculate cut capacity
  SELECT SUM(e.weight) AS cut_capacity
  FROM pdb_min_cut(1, 5) AS cut
  JOIN pdb_edges e
    ON e.from_node = cut.from_node
   AND e.to_node = cut.to_node;

  -- Verify max-flow min-cut theorem
  SELECT
    pdb_max_flow(1, 5) AS max_flow,
    (SELECT SUM(e.weight)
     FROM pdb_min_cut(1, 5) AS cut
     JOIN pdb_edges e ON e.from_node = cut.from_node
                     AND e.to_node = cut.to_node) AS min_cut_capacity,
    pdb_max_flow(1, 5) = (SELECT SUM(e.weight)
                          FROM pdb_min_cut(1, 5) AS cut
                          JOIN pdb_edges e ON e.from_node = cut.from_node
                                          AND e.to_node = cut.to_node) AS theorem_verified;

Use Cases:
- Network design: Strengthen weakest links
- Risk analysis: Identify single points of failure
- Optimization: Improve network capacity efficiently

Complexity: O(VE²) - same as max flow

References:
- Ford & Fulkerson (1956): Max-flow min-cut theorem
- Stoer & Wagner (1997): Simple min-cut algorithm
';

-- ============================================================================
-- A* Search Algorithm
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_astar_path(
    source_id BIGINT,
    target_id BIGINT
)
RETURNS TABLE(node_id BIGINT, step INTEGER, cost DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_astar_path'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_astar_path(BIGINT, BIGINT) IS
'Find shortest path from source to target using A* search algorithm.

A* extends Dijkstra''s algorithm with a heuristic function that estimates the
remaining distance to the goal, guiding the search toward the target and
typically visiting far fewer nodes.

Parameters:
  source_id: Source vertex ID
  target_id: Target vertex ID

Returns:
  SET OF (node_id, step, cost) - Path from source to target with cumulative cost.
  Returns empty set if no path exists.

Heuristic:
  If nodes have ''x'' and ''y'' numeric properties in their JSONB properties field,
  A* uses Euclidean distance as the heuristic. Otherwise, h=0 (Dijkstra behavior).
  The path is the shortest one when every node has coordinates (or the target
  has none) and every edge weight is at least the straight-line distance
  between its ends. With a lighter edge, or a node without coordinates beside
  one with them, A* can return a longer path than the shortest.

Examples:
  -- Find A* path from node 1 to node 10
  SELECT * FROM pdb_astar_path(1, 10);

  -- Use with spatial nodes for optimal heuristic-guided search
  INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (1, ''city'', ARRAY[''city''], ''{"x": 0, "y": 0, "name": "Start"}''),
    (2, ''city'', ARRAY[''city''], ''{"x": 5, "y": 3, "name": "End"}'');

Complexity: O((V + E) log V) worst case, typically much faster than Dijkstra.

References:
- Hart, Nilsson, Raphael (1968): A Formal Basis for Heuristic Determination
  of Minimum Cost Paths
';

CREATE OR REPLACE FUNCTION pdb_astar_distance(
    source_id BIGINT,
    target_id BIGINT
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_astar_distance'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_astar_distance(BIGINT, BIGINT) IS
'Find shortest distance from source to target using A* search algorithm.

Returns just the distance (not the full path) for efficiency.

Parameters:
  source_id: Source vertex ID
  target_id: Target vertex ID

Returns:
  DOUBLE PRECISION - Shortest distance, or NULL if no path exists.

Examples:
  SELECT pdb_astar_distance(1, 10) AS distance;

  -- Compare routes
  SELECT
    pdb_astar_distance(1, 5) AS route_a,
    pdb_astar_distance(1, 10) AS route_b;
';

-- ============================================================================
-- Bellman-Ford Shortest Path Algorithm
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_bellman_ford(
    source_id BIGINT,
    direction TEXT DEFAULT 'outgoing'
)
RETURNS TABLE(node_id BIGINT, distance DOUBLE PRECISION, predecessor BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_bellman_ford'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_bellman_ford(BIGINT, TEXT) IS
'Compute shortest paths from source using Bellman-Ford algorithm.

Unlike Dijkstra, Bellman-Ford supports negative edge weights and can detect
negative-weight cycles (it raises a WARNING and returns the distances it
reached). Slower than Dijkstra at O(V*E) but more general. A NULL weight
counts as 1.0.

Parameters:
  source_id: Source vertex ID
  direction: ''outgoing'' (or ''out''; the default) follows each edge from its from_node,
             ''incoming'' (or ''in'') against it, ''both'' either way, in
             any letter case; NULL returns no rows; any other value is an
             error.  Read both ways a negative edge is a negative cycle by
             itself, so ''both'' raises an error on a negative weight.

Returns:
  SET OF (node_id, distance, predecessor) - shortest distance and predecessor
  for path reconstruction. NULL distance means unreachable.

Examples:
  SELECT * FROM pdb_bellman_ford(1) ORDER BY distance;

  -- Find path via predecessors
  WITH RECURSIVE path AS (
    SELECT node_id, predecessor, distance
    FROM pdb_bellman_ford(1) WHERE node_id = 5
    UNION ALL
    SELECT bf.node_id, bf.predecessor, bf.distance
    FROM pdb_bellman_ford(1) bf JOIN path p ON bf.node_id = p.predecessor
  )
  SELECT * FROM path ORDER BY distance;
';

CREATE OR REPLACE FUNCTION pdb_has_negative_cycle(direction TEXT DEFAULT 'outgoing')
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_has_negative_cycle'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_has_negative_cycle(TEXT) IS
'Check if the graph contains a negative-weight cycle.

A negative-weight cycle is a cycle whose total edge weight is negative,
meaning shortest paths are undefined (can be made arbitrarily small).
Every component of the current graph is searched.

Parameters:
  direction: ''outgoing'' (or ''out''; the default) or ''incoming'' (or ''in'') read edges directed
             (both find the same cycles); ''both'' reads them undirected
             and raises an error on a negative weight.  Any letter case;
             NULL answers NULL; any other value is an error.

Returns:
  BOOLEAN - true if a negative-weight cycle exists.

Examples:
  SELECT pdb_has_negative_cycle() AS has_neg_cycle;
';

-- ============================================================================
-- Random Walk
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_random_walk(
    start_id BIGINT,
    walk_length INTEGER DEFAULT 10
)
RETURNS TABLE(step INTEGER, node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_random_walk'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_random_walk(BIGINT, INTEGER) IS
'Perform a random walk starting from a given node.

At each step, randomly selects a neighbor (using PostgreSQL random()).
Stops early if a dead-end node is reached.

Parameters:
  start_id: Starting vertex ID
  walk_length: Maximum number of steps (default 10, max 10000)

Returns:
  SET OF (step, node_id) - the walk sequence.

Examples:
  SELECT * FROM pdb_random_walk(1);
  SELECT * FROM pdb_random_walk(1, 20);  -- 20 steps
';

CREATE OR REPLACE FUNCTION pdb_random_walk_batch(
    start_id BIGINT,
    num_walks INTEGER DEFAULT 5,
    walk_length INTEGER DEFAULT 10
)
RETURNS TABLE(walk_id INTEGER, step INTEGER, node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_random_walk_batch'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_random_walk_batch(BIGINT, INTEGER, INTEGER) IS
'Perform multiple random walks from a starting node (Node2Vec-style).

Useful for generating training data for graph embeddings.

Parameters:
  start_id: Starting vertex ID
  num_walks: Number of walks (default 5, max 100)
  walk_length: Steps per walk (default 10, max 10000)

Returns:
  SET OF (walk_id, step, node_id) - all walks with IDs.

Examples:
  SELECT * FROM pdb_random_walk_batch(1, 3, 5);

  -- Count node visit frequency across walks
  SELECT node_id, COUNT(*) AS visits
  FROM pdb_random_walk_batch(1, 10, 20)
  GROUP BY node_id ORDER BY visits DESC;
';

-- ============================================================================
-- Cycle Detection
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_has_cycle(
    direction TEXT DEFAULT 'undirected'
)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_has_cycle'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_has_cycle(TEXT) IS
'Check if the graph contains a cycle.

Uses DFS coloring for directed graphs and Union-Find for undirected graphs.

Parameters:
  direction: ''directed'' or ''undirected'', in any letter case (default ''undirected''; NULL answers NULL); any other value is an error

Returns:
  BOOLEAN - true if a cycle exists.

Examples:
  SELECT pdb_has_cycle();
  SELECT pdb_has_cycle(''directed'');
';

CREATE OR REPLACE FUNCTION pdb_graph_girth()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_girth'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_girth() IS
'Compute the girth (length of shortest cycle) of the graph.

The girth is the minimum number of edges in any cycle. Returns NULL if acyclic.

Returns:
  INTEGER - Girth of the graph, or NULL if no cycles exist.

Examples:
  SELECT pdb_graph_girth() AS girth;
';

-- ============================================================================
-- Vertex Cover (2-Approximation)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_vertex_cover()
RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_vertex_cover'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_vertex_cover() IS
'Find an approximate minimum vertex cover using 2-approximation algorithm.

A vertex cover is a set of vertices where every edge has at least one endpoint
in the set. Uses maximal matching to guarantee at most 2x optimal size.

Returns:
  INTEGER[] - Array of vertex IDs in the cover, or NULL if no edges.

Examples:
  SELECT pdb_vertex_cover();
  SELECT unnest(pdb_vertex_cover()) AS node_id;
  SELECT array_length(pdb_vertex_cover(), 1) AS cover_size;
';

CREATE OR REPLACE FUNCTION pdb_vertex_cover_size()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_vertex_cover_size'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_vertex_cover_size() IS
'Returns the size of an approximate minimum vertex cover.

Examples:
  SELECT pdb_vertex_cover_size() AS cover_size;
';

-- ============================================================================
-- Per-Node Eccentricity
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_eccentricity(node_id BIGINT)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_eccentricity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_eccentricity(BIGINT) IS
'Compute the eccentricity of a vertex (max distance to any other vertex).
Returns NULL if the graph is disconnected from this node.

Parameters:
  node_id - vertex to compute eccentricity for.

Examples:
  SELECT pdb_eccentricity(1) AS ecc;
  SELECT n.node_id, pdb_eccentricity(n.node_id) AS ecc
    FROM pdb_nodes n ORDER BY ecc;
';

-- ============================================================================
-- Graph Summary Statistics
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_summary()
RETURNS TABLE(metric TEXT, value DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_summary'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_summary() IS
'Return comprehensive graph statistics as metric/value pairs.
Includes: node_count, edge_count, avg_degree, max_degree, min_degree,
density, connected_components, self_loops, isolated_nodes.

Examples:
  SELECT * FROM pdb_graph_summary();
  SELECT value FROM pdb_graph_summary() WHERE metric = ''density'';
';

CREATE OR REPLACE FUNCTION pdb_degree_distribution()
RETURNS TABLE(degree INTEGER, node_count INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_distribution'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_distribution() IS
'Return the degree distribution showing how many nodes have each degree.

Examples:
  SELECT * FROM pdb_degree_distribution() ORDER BY degree;
  SELECT degree, node_count FROM pdb_degree_distribution() WHERE degree > 5;
';

CREATE OR REPLACE FUNCTION pdb_degree_histogram()
RETURNS TABLE(node_id BIGINT, in_degree INTEGER, out_degree INTEGER, total_degree INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_histogram'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_histogram() IS
'Return the in-degree, out-degree, and total degree of every node.

Examples:
  SELECT * FROM pdb_degree_histogram() ORDER BY total_degree DESC;
  SELECT * FROM pdb_degree_histogram() WHERE in_degree != out_degree;
';

-- ============================================================================
-- Katz Centrality
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_katz_centrality(
    alpha DOUBLE PRECISION DEFAULT 0.1,
    beta DOUBLE PRECISION DEFAULT 1.0,
    max_iterations INTEGER DEFAULT 100,
    tolerance DOUBLE PRECISION DEFAULT 0.000001,
    direction TEXT DEFAULT 'outgoing'
)
RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION, rank INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_katz_centrality'
LANGUAGE C;

COMMENT ON FUNCTION pdb_katz_centrality(DOUBLE PRECISION, DOUBLE PRECISION, INTEGER, DOUBLE PRECISION, TEXT) IS
'Compute Katz centrality for all nodes. Measures influence based on all walks
with exponential attenuation. Alpha must be between 0 and 1.

Parameters:
  alpha - attenuation factor (default 0.1, smaller = more local)
  beta - bias constant (default 1.0)
  max_iterations - convergence limit (default 100)
  tolerance - convergence threshold (default 1e-6)
  direction - ''outgoing'' (or ''out''; the default, and what NULL means): a node is scored by the walks that end
              at it, following relationships from source to target;
              ''incoming'' (or ''in''): by the walks that start at it;
              ''both'': the graph read undirected.  Any letter case; any
              other value is an error.  A self-loop counts once.

Scores are divided by the largest; tied scores share a rank.

Examples:
  SELECT * FROM pdb_katz_centrality() ORDER BY rank;
  SELECT * FROM pdb_katz_centrality(0.05) ORDER BY score DESC LIMIT 10;
';

-- ============================================================================
-- Graph Condensation (DAG of SCCs)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_scc_members()
RETURNS TABLE(node_id BIGINT, scc_id INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_scc_members'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_scc_members() IS
'Return the strongly connected component membership of each node.
Uses Tarjan''s algorithm. Each node gets an scc_id grouping it with
other nodes in the same strongly connected component.

Examples:
  SELECT * FROM pdb_scc_members() ORDER BY scc_id, node_id;
  SELECT scc_id, COUNT(*) AS size FROM pdb_scc_members() GROUP BY scc_id ORDER BY size DESC;
';

CREATE OR REPLACE FUNCTION pdb_condensation_edges()
RETURNS TABLE(from_scc INTEGER, to_scc INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_condensation_edges'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_condensation_edges() IS
'Return the edges of the condensation DAG - the directed acyclic graph
formed by contracting each SCC into a single super-node. Useful for
dependency analysis and understanding the macro-structure of directed graphs.

Examples:
  SELECT * FROM pdb_condensation_edges();
  SELECT COUNT(*) AS num_dag_edges FROM pdb_condensation_edges();
';

-- ============================================================================
-- Traveling Salesman Problem (TSP) Approximation
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_tsp_tour(start_id BIGINT DEFAULT NULL)
RETURNS TABLE(step INTEGER, node_id BIGINT, cost DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_tsp_tour'
LANGUAGE C;

COMMENT ON FUNCTION pdb_tsp_tour(BIGINT) IS
'Find an approximate TSP tour using nearest-neighbor heuristic.
Tries all starting nodes (or specified start) and returns the best tour.
Returns NULL if no Hamiltonian cycle exists.

Parameters:
  start_id - optional starting node (tries all if not specified).

Examples:
  SELECT * FROM pdb_tsp_tour();
  SELECT * FROM pdb_tsp_tour(1);
  SELECT SUM(cost) AS total_cost FROM pdb_tsp_tour();
';

CREATE OR REPLACE FUNCTION pdb_tsp_cost()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_tsp_cost'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_tsp_cost() IS
'Return the cost of the best approximate TSP tour.
Returns NULL if no Hamiltonian cycle exists.

Examples:
  SELECT pdb_tsp_cost() AS tour_cost;
';

-- ============================================================================
-- Vehicle Routing Problem (VRP) - Clarke-Wright Savings Heuristic
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_vrp_routes(
    depot_id BIGINT,
    num_vehicles INTEGER DEFAULT 2,
    vehicle_capacity DOUBLE PRECISION DEFAULT 0.0
) RETURNS TABLE (
    vehicle_id INTEGER,
    route_step INTEGER,
    node_id BIGINT,
    cost DOUBLE PRECISION
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_vrp_routes'
LANGUAGE C;

COMMENT ON FUNCTION pdb_vrp_routes(BIGINT, INTEGER, DOUBLE PRECISION) IS
'Solve the Capacitated Vehicle Routing Problem using Clarke-Wright savings heuristic.
Assigns customer nodes to vehicle routes that minimize total travel cost.
Node demands are read from the "demand" property (default 1.0 per node).

Parameters:
  depot_id         - node ID of the depot/warehouse.
  num_vehicles     - number of vehicles (default 2).
  vehicle_capacity - max total demand per vehicle (default 0 = unlimited).

Examples:
  SELECT * FROM pdb_vrp_routes(1, 3);
  SELECT * FROM pdb_vrp_routes(1, 2, 10.0);
  SELECT vehicle_id, SUM(cost) FROM pdb_vrp_routes(1, 3) GROUP BY vehicle_id;
';

CREATE OR REPLACE FUNCTION pdb_vrp_cost(
    depot_id BIGINT,
    num_vehicles INTEGER DEFAULT 2,
    vehicle_capacity DOUBLE PRECISION DEFAULT 0.0
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_vrp_cost'
LANGUAGE C;

COMMENT ON FUNCTION pdb_vrp_cost(BIGINT, INTEGER, DOUBLE PRECISION) IS
'Return the total cost of the VRP solution using Clarke-Wright savings heuristic.
Returns NULL if no feasible solution exists.

Parameters:
  depot_id         - node ID of the depot/warehouse.
  num_vehicles     - number of vehicles (default 2).
  vehicle_capacity - max total demand per vehicle (default 0 = unlimited).

Examples:
  SELECT pdb_vrp_cost(1, 3) AS total_cost;
  SELECT pdb_vrp_cost(1, 2, 10.0) AS total_cost;
';

-- ============================================================================
-- HITS Algorithm (Hub/Authority Scores)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_hits(
    max_iterations INTEGER DEFAULT 100,
    tolerance DOUBLE PRECISION DEFAULT 0.000001
)
RETURNS TABLE(node_id BIGINT, hub_score DOUBLE PRECISION, authority_score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_hits'
LANGUAGE C;

COMMENT ON FUNCTION pdb_hits(INTEGER, DOUBLE PRECISION) IS
'Compute HITS hub and authority scores for all nodes.
Hubs point to good authorities; authorities are pointed to by good hubs.

Parameters:
  max_iterations - convergence limit (default 100)
  tolerance - convergence threshold (default 1e-6)

Examples:
  SELECT * FROM pdb_hits() ORDER BY authority_score DESC;
  SELECT * FROM pdb_hits() ORDER BY hub_score DESC LIMIT 10;
';

-- ============================================================================
-- Maximal Independent Set
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_independent_set()
RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_independent_set'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_independent_set() IS
'Find a maximal independent set using greedy algorithm (low-degree-first).
No two vertices in the set share an edge.

Examples:
  SELECT pdb_independent_set();
  SELECT unnest(pdb_independent_set()) AS node_id;
  SELECT array_length(pdb_independent_set(), 1) AS set_size;
';

CREATE OR REPLACE FUNCTION pdb_independent_set_size()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_independent_set_size'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_independent_set_size() IS
'Return the size of a maximal independent set.

Examples:
  SELECT pdb_independent_set_size();
';

-- ============================================================================
-- Widest Path (Bottleneck Shortest Path)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_widest_path(source_id BIGINT, target_id BIGINT)
RETURNS TABLE(step INTEGER, node_id BIGINT, width DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_widest_path'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_widest_path(BIGINT, BIGINT) IS
'Find the widest path (maximum bottleneck) between two nodes.
Maximizes the minimum edge weight along the path.

Parameters:
  source_id - starting vertex
  target_id - ending vertex

Examples:
  SELECT * FROM pdb_widest_path(1, 5);
';

CREATE OR REPLACE FUNCTION pdb_widest_path_width(source_id BIGINT, target_id BIGINT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_widest_path_width'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_widest_path_width(BIGINT, BIGINT) IS
'Return just the bottleneck width of the widest path between two nodes.
Returns NULL if no path exists.

Examples:
  SELECT pdb_widest_path_width(1, 5) AS bandwidth;
';

-- ============================================================================
-- Transitive Closure
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_transitive_closure()
RETURNS TABLE(from_node BIGINT, to_node BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_transitive_closure'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_transitive_closure() IS
'Compute the transitive closure of the directed graph using Warshall''s algorithm.
Returns all (from_node, to_node) pairs where from_node can reach to_node
via one or more directed edges. Self-loops are excluded.

Complexity: O(V^3) time and O(V^2) space.

Examples:
  SELECT * FROM pdb_transitive_closure();
  SELECT COUNT(*) FROM pdb_transitive_closure();
';

CREATE OR REPLACE FUNCTION pdb_can_reach(source_id BIGINT, target_id BIGINT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_can_reach'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_can_reach(BIGINT, BIGINT) IS
'Check if there is a directed path from source to target using BFS.
More efficient than computing the full transitive closure for single queries.

Complexity: O(V+E).

Examples:
  SELECT pdb_can_reach(1, 5);
';

-- ============================================================================
-- Bipartite Matching
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_bipartite_matching()
RETURNS TABLE(from_node BIGINT, to_node BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_bipartite_matching'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_bipartite_matching() IS
'Find a maximum bipartite matching using augmenting paths.
The graph must be bipartite (2-colorable), otherwise an error is raised.
Returns matched edge pairs (from_node in partition A, to_node in partition B).

Complexity: O(E * sqrt(V)).

Examples:
  SELECT * FROM pdb_bipartite_matching();
';

CREATE OR REPLACE FUNCTION pdb_bipartite_matching_size()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_bipartite_matching_size'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_bipartite_matching_size() IS
'Return the size of the maximum bipartite matching.
The graph must be bipartite, otherwise an error is raised.

Examples:
  SELECT pdb_bipartite_matching_size();
';

-- ============================================================================
-- Dominating Set
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_dominating_set()
RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dominating_set'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_dominating_set() IS
'Find a greedy minimum dominating set of the graph.
A dominating set S is a subset of vertices such that every vertex is either
in S or adjacent to at least one vertex in S.

Uses a greedy approximation with O(ln(max_degree + 1)) ratio.

Examples:
  SELECT pdb_dominating_set();
';

CREATE OR REPLACE FUNCTION pdb_dominating_set_size()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dominating_set_size'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_dominating_set_size() IS
'Return the size of the greedy dominating set.

Examples:
  SELECT pdb_dominating_set_size();
';

-- ============================================================================
-- Steiner Tree
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_steiner_tree(terminal_ids BIGINT[])
RETURNS TABLE(from_node BIGINT, to_node BIGINT, weight DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_steiner_tree'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_steiner_tree(BIGINT[]) IS
'Find a Steiner tree connecting the given terminal nodes using the
shortest-path heuristic. Returns edges of the tree with weights.

The Steiner tree is a minimum-weight subgraph connecting all terminals,
possibly using non-terminal (Steiner) nodes as intermediaries.

Approximation ratio: 2 * (1 - 1/L) where L = number of leaves.

Examples:
  SELECT * FROM pdb_steiner_tree(ARRAY[1, 5, 10]);
';

CREATE OR REPLACE FUNCTION pdb_steiner_tree_cost(terminal_ids BIGINT[])
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_steiner_tree_cost'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_steiner_tree_cost(BIGINT[]) IS
'Return the total cost of the Steiner tree connecting terminal nodes.

Examples:
  SELECT pdb_steiner_tree_cost(ARRAY[1, 5, 10]);
';

-- ============================================================================
-- Influence Maximization
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_influence_maximization(
    k INTEGER,
    probability DOUBLE PRECISION DEFAULT 0.1,
    simulations INTEGER DEFAULT 100
)
RETURNS TABLE(node_id BIGINT, influence DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_influence_maximization'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_influence_maximization(INTEGER, DOUBLE PRECISION, INTEGER) IS
'Find the k most influential nodes using the greedy algorithm with
Independent Cascade (IC) model and Monte Carlo simulation.

Provides a (1 - 1/e) ~= 0.63 approximation guarantee due to submodularity.

Parameters:
  k - number of seed nodes to select
  probability - propagation probability per edge (default 0.1)
  simulations - Monte Carlo runs per estimate (default 100)

Examples:
  SELECT * FROM pdb_influence_maximization(3);
  SELECT * FROM pdb_influence_maximization(5, 0.2, 200);
';

-- ============================================================================
-- Graph Similarity / Fingerprint
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_fingerprint()
RETURNS TABLE(metric TEXT, value DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_fingerprint'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_graph_fingerprint() IS
'Compute a structural fingerprint of the graph as key-value metrics.
Useful for comparing graph snapshots or detecting structural changes.

Metrics: node_count, edge_count, avg_degree, max_degree, min_degree,
density, degree_variance, degree_entropy, assortativity.

Examples:
  SELECT * FROM pdb_graph_fingerprint();
';

CREATE OR REPLACE FUNCTION pdb_degree_sequence()
RETURNS TABLE(node_id BIGINT, degree INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_sequence'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_degree_sequence() IS
'Return the degree sequence of the graph, sorted by degree descending.
Useful for graph comparison and isomorphism heuristics.

Examples:
  SELECT * FROM pdb_degree_sequence();
';

-- ============================================================================
-- Network Resilience
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_edge_connectivity()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_connectivity'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_edge_connectivity() IS
'Compute edge connectivity: minimum number of edges whose removal
disconnects the graph, with parallel and reciprocal relationships one
edge. Exact, for graphs of up to 4,096 nodes; a larger graph raises.
Returns 0 if graph is already disconnected.

Examples:
  SELECT pdb_edge_connectivity();
';

CREATE OR REPLACE FUNCTION pdb_network_robustness(threshold DOUBLE PRECISION DEFAULT 0.5)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_network_robustness'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_network_robustness(DOUBLE PRECISION) IS
'Compute network robustness under targeted attack (removing highest-degree
nodes first). Returns the fraction of nodes that must be removed to reduce
the largest connected component below the threshold fraction.
Higher values indicate more robust networks.

Parameters:
  threshold - fraction of original size (default 0.5)

Examples:
  SELECT pdb_network_robustness();
  SELECT pdb_network_robustness(0.25);
';

-- ============================================================================
-- Graph Partitioning
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_partition()
RETURNS TABLE(node_id BIGINT, partition INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_partition'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_graph_partition() IS
'Partition graph into two roughly equal groups minimizing edge cut
using the Kernighan-Lin heuristic. Returns each node with its
partition assignment (0 or 1).

Examples:
  SELECT * FROM pdb_graph_partition();
  SELECT partition, array_agg(node_id ORDER BY node_id) FROM pdb_graph_partition() GROUP BY partition;
';

CREATE OR REPLACE FUNCTION pdb_graph_partition_cut()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_partition_cut'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_graph_partition_cut() IS
'Return the edge cut value of the Kernighan-Lin balanced partition.
The cut is the number of edges between the two partitions.

Examples:
  SELECT pdb_graph_partition_cut();
';

-- ============================================================================
-- Spectral Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_algebraic_connectivity()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_algebraic_connectivity'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_algebraic_connectivity() IS
'Compute the algebraic connectivity (Fiedler value) of the graph.
This is the second-smallest eigenvalue of the graph Laplacian.
Returns 0 if the graph is disconnected. Higher values indicate
more robust connectivity.

Uses power iteration with deflation.

Examples:
  SELECT pdb_algebraic_connectivity();
';

CREATE OR REPLACE FUNCTION pdb_spectral_gap()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_spectral_gap'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_spectral_gap() IS
'Compute the spectral gap: ratio of algebraic connectivity to the
largest Laplacian eigenvalue. A larger gap indicates better expansion
and mixing properties. Range: 0 to 1.

Examples:
  SELECT pdb_spectral_gap();
';

CREATE OR REPLACE FUNCTION pdb_laplacian_spectrum()
RETURNS TABLE(index INTEGER, eigenvalue DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_laplacian_spectrum'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_laplacian_spectrum() IS
'Compute key eigenvalues of the graph Laplacian:
1. lambda_1 = 0 (trivial)
2. lambda_2 = algebraic connectivity (Fiedler value)
3. lambda_n = spectral radius (largest eigenvalue)

Examples:
  SELECT * FROM pdb_laplacian_spectrum();
';

-- ============================================================================
-- Average Path Length & Small World Metrics
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_avg_path_length()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_avg_path_length'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_avg_path_length() IS
'Compute the average shortest path length between all pairs of
reachable nodes using BFS. Unreachable pairs are excluded.

Complexity: O(V * (V + E)).

Examples:
  SELECT pdb_avg_path_length();
';

CREATE OR REPLACE FUNCTION pdb_global_efficiency()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_global_efficiency'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_global_efficiency() IS
'Compute global efficiency: the mean of 1/d(i,j) over all node pairs.
Handles disconnected graphs (unreachable pairs contribute 0).
Range: 0 (disconnected) to 1 (complete graph).

Examples:
  SELECT pdb_global_efficiency();
';

CREATE OR REPLACE FUNCTION pdb_small_world_metrics()
RETURNS TABLE(metric TEXT, value DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_small_world_metrics'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_small_world_metrics() IS
'Compute small-world characterization metrics:
- avg_path_length: mean shortest path
- avg_clustering: mean local clustering coefficient
- global_efficiency: harmonic mean of distances
- random_path_length: expected for equivalent random graph
- random_clustering: expected for equivalent random graph
- sigma: small-world coefficient (sigma > 1 = small-world)

Examples:
  SELECT * FROM pdb_small_world_metrics();
';

-- ============================================================================
-- SimRank
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_simrank(
    decay DOUBLE PRECISION DEFAULT 0.8,
    max_iterations INTEGER DEFAULT 10,
    threshold DOUBLE PRECISION DEFAULT 0.01
)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_simrank'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_simrank(DOUBLE PRECISION, INTEGER, DOUBLE PRECISION) IS
'Compute SimRank structural similarity between all pairs of nodes.
Two nodes are similar if their neighbors are similar (recursive definition).
Only returns pairs with similarity above the threshold.

Parameters:
  decay - decay factor, default 0.8 (range 0-1)
  max_iterations - convergence iterations, default 10
  threshold - minimum similarity to report, default 0.01

Examples:
  SELECT * FROM pdb_simrank();
  SELECT * FROM pdb_simrank(0.9, 20, 0.05);
';

CREATE OR REPLACE FUNCTION pdb_simrank_pair(
    node_a_id BIGINT,
    node_b_id BIGINT,
    decay DOUBLE PRECISION DEFAULT 0.8,
    max_iterations INTEGER DEFAULT 10
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_simrank_pair'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_simrank_pair(BIGINT, BIGINT, DOUBLE PRECISION, INTEGER) IS
'Compute SimRank similarity between two specific nodes.
Returns a value between 0 (no structural similarity) and 1 (identical structure).

Examples:
  SELECT pdb_simrank_pair(1, 5);
';

-- ============================================================================
-- Link Prediction
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_link_prediction(top_k INTEGER DEFAULT 10)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_link_prediction'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_link_prediction(INTEGER) IS
'Predict missing links using a composite scoring function combining:
Common Neighbors, Jaccard coefficient, Adamic-Adar index,
Resource Allocation, and Preferential Attachment.
Returns the top-k highest-scoring non-existing edges.

Parameters:
  top_k - number of predictions to return, 0 or more (default 10)

Examples:
  SELECT * FROM pdb_link_prediction(5);
';

CREATE OR REPLACE FUNCTION pdb_link_prediction_pair(
    node_a_id BIGINT,
    node_b_id BIGINT
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_link_prediction_pair'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_link_prediction_pair(BIGINT, BIGINT) IS
'Compute link prediction score for a specific pair of nodes.
Higher scores indicate a more likely missing connection.

Examples:
  SELECT pdb_link_prediction_pair(3, 7);
';

-- ============================================================================
-- Connected Components (Union-Find)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_connected_components()
RETURNS TABLE(node_id BIGINT, component_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_connected_components'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_connected_components() IS
'Find connected components using Union-Find (Disjoint Set Union).
Each node is assigned a component_id (the smallest node_id in its component).

Complexity: O(V + E * alpha(V)) where alpha is inverse Ackermann.

Examples:
  SELECT * FROM pdb_connected_components() ORDER BY component_id, node_id;
  SELECT component_id, COUNT(*) FROM pdb_connected_components() GROUP BY component_id;
';

CREATE OR REPLACE FUNCTION pdb_component_count()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_component_count'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_component_count() IS
'Return the number of connected components in the graph.

Examples:
  SELECT pdb_component_count();
';

CREATE OR REPLACE FUNCTION pdb_component_sizes()
RETURNS TABLE(component_id BIGINT, size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_component_sizes'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_component_sizes() IS
'Return the size of each connected component, sorted by size descending.

Examples:
  SELECT * FROM pdb_component_sizes();
';

-- ============================================================================
-- Modularity Score
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_modularity(
    node_ids BIGINT[],
    community_ids INTEGER[]
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_modularity'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_modularity(BIGINT[], INTEGER[]) IS
'Compute modularity score for a given community partition.
Q = sum_c [e_c/m - (a_c/2m)^2]. Range: -0.5 to ~1.0.
Values > 0.3 indicate good community structure.

Parameters:
  node_ids - array of node IDs
  community_ids - parallel array of community assignments

Examples:
  SELECT pdb_modularity(ARRAY[1,2,3,4], ARRAY[0,0,1,1]);
';

CREATE OR REPLACE FUNCTION pdb_modularity_components()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_modularity_components'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_modularity_components() IS
'Compute modularity using connected components as communities.
Useful as a baseline comparison for community detection algorithms.

Examples:
  SELECT pdb_modularity_components();
';

-- ============================================================================
-- K-Shortest Paths (Yen's Algorithm)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_k_shortest_paths(
    source_id BIGINT,
    target_id BIGINT,
    k INTEGER DEFAULT 3
)
RETURNS TABLE(path_id INTEGER, step INTEGER, node_id BIGINT, cost DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_k_shortest_paths'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_k_shortest_paths(BIGINT, BIGINT, INTEGER) IS
'Find the k shortest simple paths between two nodes using Yen''s algorithm.
Each path is loopless. Returns paths ordered by cost (shortest first).

Parameters:
  source_id - starting node
  target_id - ending node
  k - number of paths to find (default 3, max 100)

Examples:
  SELECT * FROM pdb_k_shortest_paths(1, 5);
  SELECT * FROM pdb_k_shortest_paths(1, 5, 5);
';

CREATE OR REPLACE FUNCTION pdb_k_shortest_distances(
    source_id BIGINT,
    target_id BIGINT,
    k INTEGER DEFAULT 3
)
RETURNS TABLE(path_id INTEGER, distance DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_k_shortest_distances'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_k_shortest_distances(BIGINT, BIGINT, INTEGER) IS
'Return just the distances of the k shortest paths (no path details).

Examples:
  SELECT * FROM pdb_k_shortest_distances(1, 5);
';

-- ============================================================================
-- Subgraph Extraction
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_induced_subgraph(node_ids BIGINT[])
RETURNS TABLE(from_node BIGINT, to_node BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_induced_subgraph'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_induced_subgraph(BIGINT[]) IS
'Extract the induced subgraph for a given set of nodes.
Returns all edges where both endpoints are in the specified set.

Parameters:
  node_ids - array of node IDs to include

Examples:
  SELECT * FROM pdb_induced_subgraph(ARRAY[1,2,3]);
';

CREATE OR REPLACE FUNCTION pdb_ego_graph(
    center_id BIGINT,
    radius INTEGER DEFAULT 1
)
RETURNS TABLE(from_node BIGINT, to_node BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_ego_graph'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_ego_graph(BIGINT, INTEGER) IS
'Extract the ego network (local neighborhood) of a node.
Returns all edges in the induced subgraph of nodes within the given
hop distance from the center node.

Parameters:
  center_id - center node
  radius - hop distance (default 1)

Examples:
  SELECT * FROM pdb_ego_graph(1);
  SELECT * FROM pdb_ego_graph(1, 2);  -- 2-hop neighborhood
';

CREATE OR REPLACE FUNCTION pdb_neighborhood_size(
    center_id BIGINT,
    radius INTEGER DEFAULT 1
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_neighborhood_size'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_neighborhood_size(BIGINT, INTEGER) IS
'Count nodes within a given hop distance from a node (including center).

Parameters:
  center_id - center node
  radius - hop distance (default 1)

Examples:
  SELECT pdb_neighborhood_size(1);
  SELECT pdb_neighborhood_size(1, 2);
';

-- ============================================================================
-- Incremental WCC
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_wcc_init()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_wcc_init'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_wcc_init() IS
'Initialize or reinitialize the persistent WCC state table (pdb_wcc_state).
Runs the full Union-Find algorithm and stores results. Subsequent changes
can be applied incrementally via pdb_wcc_add_node/pdb_wcc_add_edge.

Returns: number of nodes processed

Examples:
  SELECT pdb_wcc_init();
';

CREATE OR REPLACE FUNCTION pdb_wcc_add_node(node_id BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_wcc_add_node'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_wcc_add_node(BIGINT) IS
'Add a new node to the incremental WCC state. Starts in its own component.
No-op if node already exists.

Returns: component_id assigned

Examples:
  SELECT pdb_wcc_add_node(42);
';

CREATE OR REPLACE FUNCTION pdb_wcc_add_edge(from_node BIGINT, to_node BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_wcc_add_edge'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_wcc_add_edge(BIGINT, BIGINT) IS
'Register a new edge and merge components if endpoints are in different
components. Uses weighted-union: smaller component merges into larger.

Returns: resulting component_id

Examples:
  SELECT pdb_wcc_add_edge(1, 2);
';

CREATE OR REPLACE FUNCTION pdb_wcc_lookup(node_id BIGINT)
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_wcc_lookup'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_wcc_lookup(BIGINT) IS
'Look up the current component_id for a node in the incremental WCC state.

Returns: component_id (NULL if node not tracked)

Examples:
  SELECT pdb_wcc_lookup(1);
';

-- pdb_wcc_state is an inline SQL function reading the table, not a C SRF
-- running SPI_execute: that SRF's teardown corrupts plpgsql plan-cache
-- state, and a later plpgsql RETURN QUERY then either SIGSEGVs or hits a
-- flex scanner internal error.  test/sql/plexaridb_algorithms.sql covers it.
CREATE OR REPLACE FUNCTION pdb_wcc_state()
RETURNS TABLE(node_id BIGINT, component_id BIGINT)
LANGUAGE sql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT node_id, component_id FROM plexaridb.pdb_wcc_state ORDER BY node_id
$$;

COMMENT ON FUNCTION pdb_wcc_state() IS
'Return the full incremental WCC state (node_id, component_id).

Examples:
  SELECT * FROM pdb_wcc_state() ORDER BY component_id, node_id;
';

-- ============================================================================
-- Projected Graphs
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_project_subgraph(
    name TEXT,
    algorithm TEXT,
    component_id BIGINT
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_project_subgraph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_project_subgraph(TEXT, TEXT, BIGINT) IS
'Project a subgraph from community detection algorithm results.
Materializes a specific component/community into separate tables
(pdb_projected_<name>_nodes and pdb_projected_<name>_edges) for
further analysis.

Parameters:
  name - identifier for the projected subgraph: 1-43 letters, digits or
         underscores, folded to lower case as the table names are
  algorithm - community detection algorithm: wcc, scc, louvain, leiden, label_propagation
  component_id - which component/community to project

Returns: number of nodes in the projected subgraph

Examples:
  SELECT pdb_project_subgraph(''comp1'', ''wcc'', 1);
  SELECT * FROM pdb_projected_comp1_nodes;
  SELECT * FROM pdb_projected_comp1_edges;
  SELECT pdb_drop_subgraph(''comp1'');
';

CREATE OR REPLACE FUNCTION pdb_project_subgraph_from_nodes(
    name TEXT,
    node_ids BIGINT[]
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_project_subgraph_from_nodes'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_project_subgraph_from_nodes(TEXT, BIGINT[]) IS
'Project a subgraph from an explicit array of node IDs.
Creates pdb_projected_<name>_nodes and pdb_projected_<name>_edges tables
containing the specified nodes and all edges between them.

Parameters:
  name - identifier for the projected subgraph
  node_ids - array of node IDs to include

Returns: number of nodes in the projected subgraph

Examples:
  SELECT pdb_project_subgraph_from_nodes(''mycluster'', ARRAY[1,2,3,4]);
';

CREATE OR REPLACE FUNCTION pdb_drop_subgraph(name TEXT)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_drop_subgraph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_drop_subgraph(TEXT) IS
'Drop a projected subgraph (both nodes and edges tables).

Parameters:
  name - name of the projected subgraph to drop

Examples:
  SELECT pdb_drop_subgraph(''comp1'');
';

CREATE OR REPLACE FUNCTION pdb_subgraph_stats(name TEXT)
RETURNS TABLE(node_count INTEGER, edge_count INTEGER, density DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_subgraph_stats'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_subgraph_stats(TEXT) IS
'Return statistics for a projected subgraph: node count, edge count, and density.

Parameters:
  name - name of the projected subgraph

Examples:
  SELECT * FROM pdb_subgraph_stats(''comp1'');
';

-- ============================================================================
-- Degree Assortativity
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_degree_assortativity()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_assortativity'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_degree_assortativity() IS
'Compute the degree assortativity coefficient (Pearson correlation of degrees at edge endpoints).
Positive = assortative (high-degree nodes connect to high-degree), negative = disassortative.
Range: -1 to 1.

Examples:
  SELECT pdb_degree_assortativity();
';

CREATE OR REPLACE FUNCTION pdb_degree_correlation()
RETURNS TABLE(degree INTEGER, avg_neighbor_degree DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_degree_correlation'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_degree_correlation() IS
'Compute average neighbor degree for each degree class.
Shows the correlation pattern between node degree and neighbor degree.

Examples:
  SELECT * FROM pdb_degree_correlation() ORDER BY degree;
';

-- ============================================================================
-- Graph Complement
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_complement()
RETURNS TABLE(from_node BIGINT, to_node BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_complement'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_graph_complement() IS
'Return edges of the complement graph (edges NOT in the original graph).
A clique in G is an independent set in the complement, and vice versa.

Examples:
  SELECT * FROM pdb_graph_complement();
  SELECT COUNT(*) FROM pdb_graph_complement();
';

CREATE OR REPLACE FUNCTION pdb_complement_edge_count()
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_complement_edge_count'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_complement_edge_count() IS
'Return the number of edges in the complement graph.
Equals n*(n-1)/2 minus the number of undirected edges.

Examples:
  SELECT pdb_complement_edge_count();
';

CREATE OR REPLACE FUNCTION pdb_is_self_complementary()
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_is_self_complementary'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_is_self_complementary() IS
'Check if graph might be self-complementary (has exactly n*(n-1)/4 edges).
Uses necessary condition: edge count must equal half of maximum possible edges.

Examples:
  SELECT pdb_is_self_complementary();
';

-- ============================================================================
-- Centrality Ranking (Unified)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_centrality_ranking()
RETURNS TABLE(
    node_id BIGINT,
    degree_centrality DOUBLE PRECISION,
    closeness_centrality DOUBLE PRECISION,
    betweenness_centrality DOUBLE PRECISION,
    composite_score DOUBLE PRECISION,
    rank INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_centrality_ranking'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_centrality_ranking() IS
'Compute unified centrality ranking combining degree, closeness, and betweenness centrality.
The composite score is the normalized average of all three measures.

Examples:
  SELECT * FROM pdb_centrality_ranking() ORDER BY rank;
  SELECT * FROM pdb_centrality_ranking() WHERE rank <= 5;
';

CREATE OR REPLACE FUNCTION pdb_top_nodes(k INTEGER DEFAULT 10)
RETURNS TABLE(node_id BIGINT, degree INTEGER, rank INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_top_nodes'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_top_nodes(INTEGER) IS
'Get the top-k highest-degree nodes (fast degree-based ranking).

Parameters:
  k - number of nodes to return (default 10)

Examples:
  SELECT * FROM pdb_top_nodes();
  SELECT * FROM pdb_top_nodes(3);
';

-- ============================================================================
-- Graph Generators
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_generate_random_graph(
    n INTEGER,
    p DOUBLE PRECISION,
    seed INTEGER DEFAULT 42
)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_generate_random_graph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_generate_random_graph(INTEGER, DOUBLE PRECISION, INTEGER) IS
'Generate an Erdos-Renyi G(n,p) random graph. Clears existing graph data.
Each possible edge is created with independent probability p.

Parameters:
  n - number of nodes (1 to 100000)
  p - edge probability (0.0 to 1.0)
  seed - random seed for reproducibility (default 42)

Returns: number of edges created.

Examples:
  SELECT pdb_generate_random_graph(100, 0.1);
  SELECT pdb_generate_random_graph(50, 0.3, 123);
';

CREATE OR REPLACE FUNCTION pdb_generate_complete_graph(n INTEGER)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_generate_complete_graph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_generate_complete_graph(INTEGER) IS
'Generate a complete graph K_n (all n*(n-1)/2 edges). Clears existing graph.

Parameters:
  n - number of nodes (1 to 1000)

Examples:
  SELECT pdb_generate_complete_graph(10);
';

CREATE OR REPLACE FUNCTION pdb_generate_path_graph(n INTEGER)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_generate_path_graph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_generate_path_graph(INTEGER) IS
'Generate a path graph P_n (linear chain). Clears existing graph.

Parameters:
  n - number of nodes

Examples:
  SELECT pdb_generate_path_graph(10);
';

CREATE OR REPLACE FUNCTION pdb_generate_star_graph(n INTEGER)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_generate_star_graph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_generate_star_graph(INTEGER) IS
'Generate a star graph (node 1 connected to all others). Clears existing graph.

Parameters:
  n - total number of nodes

Examples:
  SELECT pdb_generate_star_graph(10);
';

CREATE OR REPLACE FUNCTION pdb_generate_cycle_graph(n INTEGER)
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_generate_cycle_graph'
LANGUAGE C STRICT VOLATILE;

COMMENT ON FUNCTION pdb_generate_cycle_graph(INTEGER) IS
'Generate a cycle graph C_n (closed loop). Clears existing graph.

Parameters:
  n - number of nodes (>= 3)

Examples:
  SELECT pdb_generate_cycle_graph(10);
';

-- ============================================================================
-- Random Walk with Restart / Personalized PageRank
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_random_walk_restart(
    source_id BIGINT,
    num_steps INTEGER DEFAULT 10000,
    restart_prob DOUBLE PRECISION DEFAULT 0.15,
    top_k INTEGER DEFAULT 10
)
RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_random_walk_restart'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_random_walk_restart(BIGINT, INTEGER, DOUBLE PRECISION, INTEGER) IS
'Simulate random walk with restart from a source node.
At each step, either move to a random neighbor or restart at source.
Returns visit frequencies as proximity/relevance scores.

Parameters:
  source_id - starting/restart node
  num_steps - simulation length (default 10000)
  restart_prob - probability of restarting (default 0.15)
  top_k - number of results (default 10)

Examples:
  SELECT * FROM pdb_random_walk_restart(1);
  SELECT * FROM pdb_random_walk_restart(1, 50000, 0.1, 20);
';

CREATE OR REPLACE FUNCTION pdb_personalized_pagerank(
    source_id BIGINT,
    damping DOUBLE PRECISION DEFAULT 0.85,
    max_iterations INTEGER DEFAULT 50,
    tolerance DOUBLE PRECISION DEFAULT 0.0001,
    top_k INTEGER DEFAULT 10
)
RETURNS TABLE(node_id BIGINT, score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_personalized_pagerank'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_personalized_pagerank(BIGINT, DOUBLE PRECISION, INTEGER, DOUBLE PRECISION, INTEGER) IS
'Compute Personalized PageRank via power iteration from a source node.
More accurate than random walk simulation. Equivalent to topic-sensitive PageRank.

Parameters:
  source_id - personalization source
  damping - damping factor (default 0.85)
  max_iterations - convergence limit (default 50)
  tolerance - convergence threshold (default 0.0001)
  top_k - number of results (default 10)

Examples:
  SELECT * FROM pdb_personalized_pagerank(1);
  SELECT * FROM pdb_personalized_pagerank(1, 0.9, 100, 0.00001, 20);
';

-- ============================================================================
-- Community Quality Metrics
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_conductance(community_ids BIGINT[])
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_conductance'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_conductance(BIGINT[]) IS
'Compute conductance of a node set as a community.
Conductance = cut(S, V\S) / min(vol(S), vol(V\S)).
Range: 0 (perfect community) to 1 (worst partition).
Lower is better.

Parameters:
  community_ids - array of node IDs forming the community

Examples:
  SELECT pdb_conductance(ARRAY[1,2,3]);
';

CREATE OR REPLACE FUNCTION pdb_normalized_cut(community_ids BIGINT[])
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_normalized_cut'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_normalized_cut(BIGINT[]) IS
'Compute normalized cut of a node set.
NCut = cut/vol(S) + cut/vol(V\S). Range: 0 to 2.
Lower is better. Used in spectral clustering.

Parameters:
  community_ids - array of node IDs forming the community

Examples:
  SELECT pdb_normalized_cut(ARRAY[1,2,3]);
';

CREATE OR REPLACE FUNCTION pdb_community_metrics(community_ids BIGINT[])
RETURNS TABLE(metric TEXT, value DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_community_metrics'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_community_metrics(BIGINT[]) IS
'Compute comprehensive community quality metrics for a node set:
conductance, normalized_cut, internal_density, cut_ratio,
internal_edges, external_edges, expansion.

Parameters:
  community_ids - array of node IDs forming the community

Examples:
  SELECT * FROM pdb_community_metrics(ARRAY[1,2,3]);
';

-- ============================================================================
-- Rich Club Coefficient
-- ============================================================================

CREATE FUNCTION pdb_rich_club_coefficient(k INTEGER)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_rich_club_coefficient'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_rich_club_coefficient(INTEGER) IS
'Compute the rich club coefficient phi(k) for degree threshold k.
phi(k) = 2 * E_>k / (N_>k * (N_>k - 1)) where N_>k = nodes with degree > k.
Returns NULL if fewer than 2 qualifying nodes.

Parameters:
  k - degree threshold

Examples:
  SELECT pdb_rich_club_coefficient(2);
  SELECT pdb_rich_club_coefficient(5);
';

CREATE FUNCTION pdb_rich_club_spectrum(
    OUT degree_threshold INTEGER,
    OUT num_nodes INTEGER,
    OUT num_edges INTEGER,
    OUT coefficient DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_rich_club_spectrum'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_rich_club_spectrum() IS
'Compute the rich club coefficient for all degree thresholds.
Returns (degree_threshold, num_nodes, num_edges, coefficient) for each k.

Examples:
  SELECT * FROM pdb_rich_club_spectrum();
';

-- ============================================================================
-- Structural Holes (Burt's Constraint)
-- ============================================================================

CREATE FUNCTION pdb_burt_constraint(node_id BIGINT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_burt_constraint'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_burt_constraint(BIGINT) IS
'Compute Burt''s constraint for a single node.
Low constraint = node bridges structural holes (broker position).
High constraint = node embedded in tight clique.

Parameters:
  node_id - the node to analyze

Examples:
  SELECT pdb_burt_constraint(1);
';

CREATE FUNCTION pdb_structural_holes(
    OUT node_id BIGINT,
    OUT constraint_val DOUBLE PRECISION,
    OUT effective_size DOUBLE PRECISION,
    OUT efficiency DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_structural_holes'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_structural_holes() IS
'Compute structural holes metrics for all nodes:
- constraint: Burt''s constraint (lower = more brokerage)
- effective_size: degree minus redundancy from neighbor interconnections
- efficiency: effective_size / degree

Examples:
  SELECT * FROM pdb_structural_holes() ORDER BY constraint_val;
';

-- ============================================================================
-- Graph Reciprocity
-- ============================================================================

CREATE FUNCTION pdb_reciprocity()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_reciprocity'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_reciprocity() IS
'Compute global reciprocity of the directed graph.
Fraction of edges that have a corresponding reverse edge.
Returns NULL if no edges.

Examples:
  SELECT pdb_reciprocity();
';

CREATE FUNCTION pdb_node_reciprocity(
    OUT node_id BIGINT,
    OUT out_edges INTEGER,
    OUT reciprocated_edges INTEGER,
    OUT reciprocity DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_reciprocity'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_node_reciprocity() IS
'Compute per-node reciprocity: fraction of each node''s out-edges that are reciprocated.

Examples:
  SELECT * FROM pdb_node_reciprocity();
';

CREATE FUNCTION pdb_dyad_census(
    OUT mutual INTEGER,
    OUT asymmetric_dyads INTEGER,
    OUT null_dyads BIGINT
) RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dyad_census'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_dyad_census() IS
'Count dyad types in directed graph: mutual (both directions), asymmetric (one direction), null (no edge).

Examples:
  SELECT * FROM pdb_dyad_census();
';

-- ============================================================================
-- Local Efficiency
-- ============================================================================

CREATE FUNCTION pdb_local_efficiency(
    OUT node_id BIGINT,
    OUT local_efficiency DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_local_efficiency'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_local_efficiency() IS
'Compute local efficiency for each node: global efficiency of the neighbor subgraph.
High local efficiency = robust local communication even if node fails.

Examples:
  SELECT * FROM pdb_local_efficiency();
';

CREATE FUNCTION pdb_avg_local_efficiency()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_avg_local_efficiency'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_avg_local_efficiency() IS
'Compute the average local efficiency across all nodes.

Examples:
  SELECT pdb_avg_local_efficiency();
';

CREATE FUNCTION pdb_node_vulnerability(
    OUT node_id BIGINT,
    OUT vulnerability DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_node_vulnerability'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_node_vulnerability() IS
'Compute vulnerability for each node: how much global efficiency drops when removed.
V(i) = (E_global - E_without_i) / E_global. High = critical node.

Examples:
  SELECT * FROM pdb_node_vulnerability() ORDER BY vulnerability DESC;
';

-- ============================================================================
-- Neighbor Overlap and Dice Coefficient
-- ============================================================================

CREATE FUNCTION pdb_overlap_coefficient(u BIGINT, v BIGINT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_overlap_coefficient'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_overlap_coefficient(BIGINT, BIGINT) IS
'Compute overlap coefficient between two nodes neighborhoods.
overlap = |N(u) ∩ N(v)| / min(|N(u)|, |N(v)|).
Returns NULL if either node has no neighbors.

Examples:
  SELECT pdb_overlap_coefficient(1, 2);
';

CREATE FUNCTION pdb_dice_coefficient(u BIGINT, v BIGINT)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_dice_coefficient'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_dice_coefficient(BIGINT, BIGINT) IS
'Compute Dice coefficient between two nodes neighborhoods.
dice = 2 * |N(u) ∩ N(v)| / (|N(u)| + |N(v)|).

Examples:
  SELECT pdb_dice_coefficient(1, 2);
';

CREATE FUNCTION pdb_neighborhood_similarity(
    OUT node_u BIGINT,
    OUT node_v BIGINT,
    OUT overlap DOUBLE PRECISION,
    OUT dice DOUBLE PRECISION,
    OUT hub_promoted DOUBLE PRECISION,
    OUT hub_depressed DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_neighborhood_similarity'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_neighborhood_similarity() IS
'Compute multiple neighborhood similarity metrics for all connected node pairs:
overlap, dice, hub_promoted, hub_depressed indices.

Examples:
  SELECT * FROM pdb_neighborhood_similarity();
';

-- ============================================================================
-- Graph Basic Metrics
-- ============================================================================

CREATE FUNCTION pdb_avg_degree()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_avg_degree'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_avg_degree() IS
'Compute average node degree = 2*|E| / |V|.

Examples:
  SELECT pdb_avg_degree();
';

CREATE FUNCTION pdb_graph_info(
    OUT metric TEXT,
    OUT value DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_info'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_graph_info() IS
'Return comprehensive graph information:
num_nodes, num_edges, num_undirected_edges, max_possible_edges, density, avg_degree.

Examples:
  SELECT * FROM pdb_graph_info();
';

-- ============================================================================
-- Graph Motif Counting
-- ============================================================================

CREATE FUNCTION pdb_motif_counts(
    OUT motif TEXT,
    OUT count BIGINT
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_motif_counts'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_motif_counts() IS
'Count standard graph motifs: nodes, edges, triangles, open triads, 3-stars, 4-cycles.
Motif profiles characterize network type (social, biological, technological).

Examples:
  SELECT * FROM pdb_motif_counts();
';

CREATE FUNCTION pdb_count_squares()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_count_squares'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_count_squares() IS
'Count the number of 4-cycles (squares) in the graph.

Examples:
  SELECT pdb_count_squares();
';

-- ============================================================================
-- Core-Periphery Detection
-- ============================================================================

CREATE FUNCTION pdb_core_periphery(
    OUT node_id BIGINT,
    OUT is_core INTEGER,
    OUT coreness DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_core_periphery'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_core_periphery() IS
'Classify nodes as core (1) or periphery (0) using degree-based optimization.
Coreness is a continuous score from 0 (peripheral) to 1 (most core).

Examples:
  SELECT * FROM pdb_core_periphery() ORDER BY coreness DESC;
  SELECT * FROM pdb_core_periphery() WHERE is_core = 1;
';

CREATE FUNCTION pdb_core_periphery_quality(
    OUT metric TEXT,
    OUT value DOUBLE PRECISION
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_core_periphery_quality'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_core_periphery_quality() IS
'Compute quality metrics for core-periphery structure:
core_size, core_density, periphery_density, fitness.

Examples:
  SELECT * FROM pdb_core_periphery_quality();
';

-- ============================================================================
-- Graph Isomorphism (Approximate)
-- ============================================================================

CREATE FUNCTION pdb_graph_hash()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_hash'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_graph_hash() IS
'Compute structural hash of the graph using degree sequence, triangle count.
Equal hashes = possibly isomorphic. Different hashes = definitely not isomorphic.

Examples:
  SELECT pdb_graph_hash();
';

CREATE FUNCTION pdb_weisfeiler_leman(iterations INTEGER DEFAULT 3,
    OUT node_id BIGINT,
    OUT wl_label BIGINT
) RETURNS SETOF RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_weisfeiler_leman'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_weisfeiler_leman(INTEGER) IS
'Compute Weisfeiler-Leman color refinement labels for each node.
Nodes with the same label are structurally equivalent (at the given depth).

Parameters:
  iterations - number of refinement rounds (default: 3, max: 10)

Examples:
  SELECT * FROM pdb_weisfeiler_leman();
  SELECT * FROM pdb_weisfeiler_leman(5);
';

-- ============================================================================
-- Graph Set Operations
-- ============================================================================

CREATE FUNCTION pdb_edge_jaccard(set_a BIGINT[], set_b BIGINT[])
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_edge_jaccard'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_edge_jaccard(BIGINT[], BIGINT[]) IS
'Compute Jaccard similarity between edge sets of two induced subgraphs.
Returns |E_A ∩ E_B| / |E_A ∪ E_B|.

Parameters:
  set_a - node IDs forming first subgraph
  set_b - node IDs forming second subgraph

Examples:
  SELECT pdb_edge_jaccard(ARRAY[1,2,3], ARRAY[2,3,4]);
';

CREATE FUNCTION pdb_graph_edit_distance(set_a BIGINT[], set_b BIGINT[])
RETURNS INTEGER
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_graph_edit_distance'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_graph_edit_distance(BIGINT[], BIGINT[]) IS
'Compute edge edit distance between two induced subgraphs.
Edit distance = edges in A but not B + edges in B but not A.

Parameters:
  set_a - node IDs forming first subgraph
  set_b - node IDs forming second subgraph

Examples:
  SELECT pdb_graph_edit_distance(ARRAY[1,2,3], ARRAY[2,3,4]);
';

-- ============================================================================
-- Clustering Comparison (NMI, Adjusted Rand Index)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_nmi(
    labels_a INTEGER[],
    labels_b INTEGER[]
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_nmi'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_nmi(INTEGER[], INTEGER[]) IS '
Normalized Mutual Information between two clustering assignments.
Returns value in [0, 1]. 1.0 = perfect agreement.

Parameters:
  labels_a - community labels for clustering A (one per node)
  labels_b - community labels for clustering B (one per node)
Both arrays must have the same length.

Examples:
  SELECT pdb_nmi(ARRAY[1,1,2,2], ARRAY[1,1,2,2]);  -- 1.0 (identical)
  SELECT pdb_nmi(ARRAY[1,1,2,2], ARRAY[2,2,1,1]);  -- 1.0 (same structure)
';

CREATE OR REPLACE FUNCTION pdb_adjusted_rand_index(
    labels_a INTEGER[],
    labels_b INTEGER[]
)
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_adjusted_rand_index'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_adjusted_rand_index(INTEGER[], INTEGER[]) IS '
Adjusted Rand Index between two clustering assignments.
1.0 = perfect agreement, 0.0 = random, can be negative.

Parameters:
  labels_a - community labels for clustering A (one per node)
  labels_b - community labels for clustering B (one per node)

Examples:
  SELECT pdb_adjusted_rand_index(ARRAY[1,1,2,2], ARRAY[1,1,2,2]);  -- 1.0
';

-- ============================================================================
-- Distance Distribution (Pairwise Distance Histogram, Hop Plot)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_distance_distribution(
    max_nodes INTEGER DEFAULT 500
)
RETURNS TABLE(distance INTEGER, pair_count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_distance_distribution'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_distance_distribution(INTEGER) IS '
Histogram of pairwise shortest path distances in the graph.
Returns (distance, pair_count) rows for each observed distance.

Parameters:
  max_nodes - limit computation to first N nodes (default 500)

Examples:
  SELECT * FROM pdb_distance_distribution();
  SELECT * FROM pdb_distance_distribution(100);
';

CREATE OR REPLACE FUNCTION pdb_hop_plot(
    max_nodes INTEGER DEFAULT 500
)
RETURNS TABLE(hops INTEGER, reachable_pairs BIGINT, fraction DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hop_plot'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_hop_plot(INTEGER) IS '
Cumulative reachability by number of hops.
Shows how many node pairs are reachable within d hops.

Parameters:
  max_nodes - limit computation to first N nodes (default 500)

Examples:
  SELECT * FROM pdb_hop_plot();
  SELECT * FROM pdb_hop_plot(100);
';

-- ============================================================================
-- Node Embedding (DeepWalk-style, Structural)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_node_embedding(
    walks_per_node INTEGER DEFAULT 10,
    walk_length INTEGER DEFAULT 5
)
RETURNS TABLE(node_id BIGINT, dim1 DOUBLE PRECISION, dim2 DOUBLE PRECISION,
              dim3 DOUBLE PRECISION, dim4 DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_node_embedding'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node_embedding(INTEGER, INTEGER) IS '
Compute 4D node embeddings using random walk co-occurrence (DeepWalk-style).
Nodes in similar structural positions get similar embeddings.

Parameters:
  walks_per_node - random walks per node (default 10, max 100)
  walk_length - steps per walk (default 5, max 20)

Examples:
  SELECT * FROM pdb_node_embedding();
  SELECT * FROM pdb_node_embedding(20, 10);
';

CREATE OR REPLACE FUNCTION pdb_structural_embedding()
RETURNS TABLE(node_id BIGINT, degree INTEGER, clustering DOUBLE PRECISION,
              avg_neighbor_degree DOUBLE PRECISION, triangle_count INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_structural_embedding'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_structural_embedding() IS '
Compute structural features per node for use as embeddings.
Returns degree, clustering coefficient, average neighbor degree, and triangle count.

Examples:
  SELECT * FROM pdb_structural_embedding();
';

-- ============================================================================
-- Graph Centralization (Freeman Centralization Indices)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_degree_centralization()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_degree_centralization'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_centralization() IS '
Freeman degree centralization index.
0 = all nodes equal degree, 1 = star graph (maximally centralized).

Examples:
  SELECT pdb_degree_centralization();
';

CREATE OR REPLACE FUNCTION pdb_centralization_report()
RETURNS TABLE(metric TEXT, value DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_centralization_report'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_centralization_report() IS '
Compute degree, closeness, and betweenness centralization in one call.
Returns (metric, value) rows for each centralization measure.

Examples:
  SELECT * FROM pdb_centralization_report();
';

-- ============================================================================
-- Network Flow Extensions (Min-Cost Flow, Flow Decomposition)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_min_cost_flow(
    source_id BIGINT,
    sink_id BIGINT,
    OUT total_flow INTEGER,
    OUT total_cost DOUBLE PRECISION
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_min_cost_flow'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_min_cost_flow(BIGINT, BIGINT) IS '
Compute minimum cost maximum flow using successive shortest paths.
Edge weights are used as costs, capacity is 1 per directed edge.

Parameters:
  source_id - source node
  sink_id - sink node

Examples:
  SELECT * FROM pdb_min_cost_flow(1, 4);
';

CREATE OR REPLACE FUNCTION pdb_flow_decomposition(
    source_id BIGINT,
    sink_id BIGINT
)
RETURNS TABLE(path_id INTEGER, flow_amount INTEGER, path_length INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_flow_decomposition'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_flow_decomposition(BIGINT, BIGINT) IS '
Decompose max-flow into individual source-to-sink paths.
Returns each path with its flow amount and length.

Parameters:
  source_id - source node
  sink_id - sink node

Examples:
  SELECT * FROM pdb_flow_decomposition(1, 4);
';

-- ============================================================================
-- Graph Polynomials (Characteristic Polynomial, Spanning Tree Count)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_characteristic_polynomial()
RETURNS TABLE(power INTEGER, coefficient DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_characteristic_polynomial'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_characteristic_polynomial() IS '
Compute the characteristic polynomial of the adjacency matrix.
Uses Faddeev-LeVerrier algorithm. Limited to graphs <= 100 nodes.
Returns (power, coefficient) from highest to lowest power.

Examples:
  SELECT * FROM pdb_characteristic_polynomial();
';

CREATE OR REPLACE FUNCTION pdb_spanning_tree_count()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_spanning_tree_count'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_spanning_tree_count() IS '
Count the number of spanning trees using Kirchhoff matrix tree theorem.
Exact: integer arithmetic. Limited to graphs <= 50 nodes; a count past
the bigint range is an error.

Examples:
  SELECT pdb_spanning_tree_count();
  -- K3 (triangle) has 3 spanning trees
  -- K4 (complete 4) has 16 spanning trees
';

-- ============================================================================
-- Influence Propagation (IC, LT, SIR models)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_independent_cascade(
    seeds BIGINT[],
    probability DOUBLE PRECISION DEFAULT 0.1,
    num_simulations INTEGER DEFAULT 100
)
RETURNS TABLE(node_id BIGINT, activation_probability DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_independent_cascade'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_independent_cascade(BIGINT[], DOUBLE PRECISION, INTEGER) IS '
Simulate Independent Cascade influence propagation model.
Each active node tries to activate each neighbor with given probability.

Parameters:
  seeds - initially active node IDs
  probability - activation probability per edge (default 0.1)
  num_simulations - Monte Carlo simulation count (default 100)

Examples:
  SELECT * FROM pdb_independent_cascade(ARRAY[1], 0.3, 1000);
';

CREATE OR REPLACE FUNCTION pdb_linear_threshold(
    seeds BIGINT[],
    num_simulations INTEGER DEFAULT 100
)
RETURNS TABLE(node_id BIGINT, activation_probability DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_linear_threshold'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_linear_threshold(BIGINT[], INTEGER) IS '
Simulate Linear Threshold influence propagation model.
Nodes activate when fraction of active neighbors exceeds random threshold.

Parameters:
  seeds - initially active node IDs
  num_simulations - Monte Carlo simulation count (default 100)

Examples:
  SELECT * FROM pdb_linear_threshold(ARRAY[1], 1000);
';

CREATE OR REPLACE FUNCTION pdb_sir_model(
    seeds BIGINT[],
    infection_rate DOUBLE PRECISION DEFAULT 0.3,
    recovery_rate DOUBLE PRECISION DEFAULT 0.1,
    max_steps INTEGER DEFAULT 100
)
RETURNS TABLE(step INTEGER, susceptible INTEGER, infected INTEGER, recovered INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_sir_model'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_sir_model(BIGINT[], DOUBLE PRECISION, DOUBLE PRECISION, INTEGER) IS '
Simulate SIR (Susceptible-Infected-Recovered) epidemic model.

Parameters:
  seeds - initially infected node IDs
  infection_rate - probability of infecting neighbor per step (default 0.3)
  recovery_rate - probability of recovering per step (default 0.1)
  max_steps - maximum simulation steps (default 100)

Examples:
  SELECT * FROM pdb_sir_model(ARRAY[1], 0.5, 0.2, 50);
';

-- ============================================================================
-- Graph Sampling (Random Node, Snowball)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_random_node_sample(
    sample_size INTEGER DEFAULT 10,
    seed INTEGER DEFAULT 42
)
RETURNS TABLE(from_node BIGINT, to_node BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_random_node_sample'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_random_node_sample(INTEGER, INTEGER) IS '
Sample k random nodes and return their induced subgraph edges.

Parameters:
  sample_size - number of nodes to sample (default 10)
  seed - random seed for reproducibility (default 42)

Examples:
  SELECT * FROM pdb_random_node_sample(5);
';

CREATE OR REPLACE FUNCTION pdb_snowball_sample(
    sample_size INTEGER DEFAULT 10
)
RETURNS SETOF BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_snowball_sample'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_snowball_sample(INTEGER) IS '
BFS-based snowball sampling from a random seed node.
Returns sampled node IDs.

Parameters:
  sample_size - target number of nodes (default 10)

Examples:
  SELECT * FROM pdb_snowball_sample(5);
';

-- ============================================================================
-- Node Similarity Matrix (All-Pairs Cosine, Role Similarity)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_cosine_similarity_matrix(
    threshold DOUBLE PRECISION DEFAULT 0.0
)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_cosine_similarity_matrix'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_cosine_similarity_matrix(DOUBLE PRECISION) IS '
Compute cosine similarity between adjacency vectors for all node pairs.
Only returns pairs above the threshold.

Parameters:
  threshold - minimum similarity to include (default 0.0)

Examples:
  SELECT * FROM pdb_cosine_similarity_matrix(0.5);
';

CREATE OR REPLACE FUNCTION pdb_role_similarity(
    threshold DOUBLE PRECISION DEFAULT 0.5
)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_role_similarity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_role_similarity(DOUBLE PRECISION) IS '
Compute role similarity between nodes based on structural features
(degree, clustering coefficient, avg neighbor degree).
Nodes with similar roles get high scores even if far apart.

Parameters:
  threshold - minimum similarity to include (default 0.5)

Examples:
  SELECT * FROM pdb_role_similarity(0.8);
';

-- ============================================================================
-- Graph Entropy (Degree Entropy, Von Neumann Entropy)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_degree_entropy()
RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_degree_entropy'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_entropy() IS '
Shannon entropy of the degree distribution.
H = -sum_k p(k) * log2(p(k)). Higher = more diverse degrees.

Examples:
  SELECT pdb_degree_entropy();
';

CREATE OR REPLACE FUNCTION pdb_graph_entropy(
    OUT degree_entropy DOUBLE PRECISION,
    OUT von_neumann_entropy DOUBLE PRECISION,
    OUT edge_entropy DOUBLE PRECISION
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_graph_entropy'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_entropy() IS '
Compute multiple entropy measures of the graph.
Returns degree entropy, Von Neumann entropy, and edge entropy.

Examples:
  SELECT * FROM pdb_graph_entropy();
';

-- ============================================================================
-- Network Signature (Degree Moments, Network Profile)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_degree_moments(
    OUT mean DOUBLE PRECISION,
    OUT variance DOUBLE PRECISION,
    OUT skewness DOUBLE PRECISION,
    OUT kurtosis DOUBLE PRECISION,
    OUT max_degree INTEGER,
    OUT min_degree INTEGER
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_degree_moments'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_moments() IS '
Statistical moments of the degree distribution.
Returns mean, variance, skewness, excess kurtosis, max and min degree.

Examples:
  SELECT * FROM pdb_degree_moments();
';

CREATE OR REPLACE FUNCTION pdb_network_profile()
RETURNS TABLE(metric TEXT, value DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_network_profile'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_network_profile() IS '
Comprehensive network profile: nodes, edges, density, avg_degree,
max_degree, triangles, avg_clustering, global_clustering, degree_entropy.

Examples:
  SELECT * FROM pdb_network_profile();
';

-- ============================================================================
-- Graph Sparsification
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_random_edge_sparsify(
    keep_probability DOUBLE PRECISION DEFAULT 0.5,
    seed INTEGER DEFAULT 42
)
RETURNS TABLE(from_node BIGINT, to_node BIGINT, weight DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_random_edge_sparsify'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_random_edge_sparsify(DOUBLE PRECISION, INTEGER) IS '
Random edge sparsification: keep each edge with given probability.
Reweights kept edges by 1/p to preserve expected cut values.

Parameters:
  keep_probability: probability of keeping each edge (0-1, default 0.5)
  seed: random seed (default 42)

Examples:
  SELECT * FROM pdb_random_edge_sparsify(0.5, 42);
  SELECT * FROM pdb_random_edge_sparsify(0.3);
';

CREATE OR REPLACE FUNCTION pdb_sparsification_quality(
    keep_probability DOUBLE PRECISION DEFAULT 0.5
)
RETURNS TABLE(metric TEXT, original DOUBLE PRECISION, sparsified_estimate DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_sparsification_quality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_sparsification_quality(DOUBLE PRECISION) IS '
Measure how well sparsification preserves graph properties.
Compares original metrics with estimated values after sparsification.

Reports: edges, avg_degree, density, triangles.

Examples:
  SELECT * FROM pdb_sparsification_quality(0.5);
';

-- ============================================================================
-- Percolation Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_bond_percolation(
    steps INTEGER DEFAULT 20,
    num_simulations INTEGER DEFAULT 10
)
RETURNS TABLE(probability DOUBLE PRECISION, avg_giant_component DOUBLE PRECISION, avg_fraction DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_bond_percolation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_bond_percolation(INTEGER, INTEGER) IS '
Bond percolation: simulate random edge removal.
At each probability step, keep each edge with probability p
and measure the largest connected component.

Parameters:
  steps: number of probability steps (default 20)
  num_simulations: Monte Carlo runs per step (default 10)

Examples:
  SELECT * FROM pdb_bond_percolation(10, 5);
';

CREATE OR REPLACE FUNCTION pdb_site_percolation(
    steps INTEGER DEFAULT 20,
    num_simulations INTEGER DEFAULT 10
)
RETURNS TABLE(probability DOUBLE PRECISION, avg_giant_component DOUBLE PRECISION, avg_fraction DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_site_percolation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_site_percolation(INTEGER, INTEGER) IS '
Site percolation: simulate random node removal.
At each probability step, keep each node with probability p
and measure the largest connected component.

Parameters:
  steps: number of probability steps (default 20)
  num_simulations: Monte Carlo runs per step (default 10)

Examples:
  SELECT * FROM pdb_site_percolation(10, 5);
';

CREATE OR REPLACE FUNCTION pdb_percolation_threshold(
    OUT bond_threshold DOUBLE PRECISION,
    OUT site_threshold DOUBLE PRECISION,
    OUT mean_degree DOUBLE PRECISION,
    OUT theoretical_bond_threshold DOUBLE PRECISION
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_percolation_threshold'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_percolation_threshold() IS '
Estimate percolation thresholds via binary search simulation.
Returns bond and site thresholds, mean degree, and theoretical
threshold based on Molloy-Reed criterion (1/<k>).

Examples:
  SELECT * FROM pdb_percolation_threshold();
';

-- ============================================================================
-- Graph Decomposition
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_tree_decomposition()
RETURNS TABLE(bag_id INTEGER, parent_bag INTEGER, node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_tree_decomposition'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_tree_decomposition() IS '
Compute a tree decomposition using greedy minimum-degree elimination.
Returns bags of nodes forming a tree (a forest on a disconnected graph):
every edge has both ends in some bag, and the bags holding any one node are
connected through parent_bag. parent_bag is 0 for a root.
Width of decomposition = max bag size - 1.

Examples:
  SELECT * FROM pdb_tree_decomposition();
  SELECT bag_id, count(*) as bag_size FROM pdb_tree_decomposition() GROUP BY bag_id;
';

CREATE OR REPLACE FUNCTION pdb_modular_decomposition()
RETURNS TABLE(node_id BIGINT, module_id INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_modular_decomposition'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_modular_decomposition() IS '
Identify modules: sets of nodes with identical neighborhoods.
Two nodes are in the same module if they have the same neighbors
(excluding each other).

Examples:
  SELECT * FROM pdb_modular_decomposition();
  SELECT module_id, count(*) FROM pdb_modular_decomposition() GROUP BY module_id;
';

-- ============================================================================
-- Graphlet Counting
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graphlet_degree_vector()
RETURNS TABLE(
    node_id BIGINT,
    orbit_0 INTEGER,
    orbit_1 INTEGER,
    orbit_2 INTEGER,
    orbit_3 INTEGER,
    orbit_4 INTEGER,
    orbit_5 INTEGER,
    orbit_6 INTEGER
)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_graphlet_degree_vector'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graphlet_degree_vector() IS '
Graphlet degree vector: count of each graphlet orbit per node.
orbit_0=edges, orbit_1=path_center, orbit_2=path_endpoint,
orbit_3=triangle, orbit_4=star_center, orbit_5=4path_endpoint,
orbit_6=4path_internal.

Examples:
  SELECT * FROM pdb_graphlet_degree_vector();
';

CREATE OR REPLACE FUNCTION pdb_graphlet_frequency()
RETURNS TABLE(graphlet_name TEXT, frequency BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_graphlet_frequency'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graphlet_frequency() IS '
Count frequency of each graphlet type (up to 4 nodes):
edge, 3-path, triangle, 4-path, 3-star, 4-cycle, tailed-triangle, 4-clique.

Examples:
  SELECT * FROM pdb_graphlet_frequency();
';

-- ============================================================================
-- Network Robustness Extended
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_targeted_attack(
    max_removals INTEGER DEFAULT 0
)
RETURNS TABLE(step INTEGER, removed_node BIGINT, largest_component INTEGER, num_components INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_targeted_attack'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_targeted_attack(INTEGER) IS '
Simulate targeted attack: sequentially remove highest-degree nodes.
Track largest connected component and number of components.

Parameters:
  max_removals: max nodes to remove (0 = all nodes)

Examples:
  SELECT * FROM pdb_targeted_attack();
  SELECT * FROM pdb_targeted_attack(5);
';

CREATE OR REPLACE FUNCTION pdb_fragmentation_curve()
RETURNS TABLE(fraction_removed DOUBLE PRECISION, giant_component_fraction DOUBLE PRECISION, r_index_cumulative DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_fragmentation_curve'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_fragmentation_curve() IS '
Compute network fragmentation curve under targeted attack.
Tracks giant component fraction as nodes are removed by degree.
R-index = area under the curve (higher = more robust).

Examples:
  SELECT * FROM pdb_fragmentation_curve();
';

-- ============================================================================
-- Graph Coarsening
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_heavy_edge_coarsen(
    target_ratio DOUBLE PRECISION DEFAULT 0.5
)
RETURNS TABLE(node_id BIGINT, coarse_id INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_heavy_edge_coarsen'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_heavy_edge_coarsen(DOUBLE PRECISION) IS '
Coarsen graph by heavy edge matching: greedily merge endpoints of
heaviest edges. Returns mapping of original nodes to coarse super-nodes.

Parameters:
  target_ratio: fraction of nodes to retain (default 0.5)

Examples:
  SELECT * FROM pdb_heavy_edge_coarsen(0.5);
  SELECT coarse_id, count(*) FROM pdb_heavy_edge_coarsen(0.5) GROUP BY coarse_id;
';

CREATE OR REPLACE FUNCTION pdb_coarsening_quality()
RETURNS TABLE(ratio DOUBLE PRECISION, coarse_nodes INTEGER, coarse_edges INTEGER, edge_preservation DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_coarsening_quality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_coarsening_quality() IS '
Evaluate coarsening quality at multiple ratios (0.2, 0.4, 0.6, 0.8, 1.0).
Reports coarse node/edge counts and edge preservation fraction.

Examples:
  SELECT * FROM pdb_coarsening_quality();
';

-- ============================================================================
-- Network Flow Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_edge_betweenness()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, betweenness DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_edge_betweenness'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_betweenness() IS '
Edge betweenness centrality: fraction of shortest paths passing
through each edge. Uses Brandes-adapted algorithm.

Examples:
  SELECT * FROM pdb_edge_betweenness() ORDER BY betweenness DESC;
';

CREATE OR REPLACE FUNCTION pdb_bottleneck_edges(
    top_k INTEGER DEFAULT 5
)
RETURNS TABLE(from_node BIGINT, to_node BIGINT, impact_score DOUBLE PRECISION, disconnects BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_bottleneck_edges'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_bottleneck_edges(INTEGER) IS '
Identify bottleneck edges whose removal most increases average
shortest path length or disconnects the graph.

Parameters:
  top_k: number of top bottleneck edges to return (default 5)

Examples:
  SELECT * FROM pdb_bottleneck_edges(3);
';

-- ============================================================================
-- Degree Sequence Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_degree_cdf()
RETURNS TABLE(degree INTEGER, node_count INTEGER, fraction DOUBLE PRECISION, cumulative_fraction DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_degree_cdf'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_degree_cdf() IS '
Degree CDF: histogram with probability density and cumulative distribution.
Extends basic degree distribution with fraction and CDF columns.

Examples:
  SELECT * FROM pdb_degree_cdf();
  SELECT degree, fraction FROM pdb_degree_cdf() WHERE fraction > 0.1;
';

CREATE OR REPLACE FUNCTION pdb_power_law_fit(
    OUT gamma DOUBLE PRECISION,
    OUT xmin INTEGER,
    OUT ks_statistic DOUBLE PRECISION,
    OUT is_power_law BOOLEAN
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_power_law_fit'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_power_law_fit() IS '
Test if degree distribution follows a power law P(k) ~ k^(-gamma).
Uses MLE for exponent and KS statistic for goodness of fit.

Examples:
  SELECT * FROM pdb_power_law_fit();
';

-- ============================================================================
-- Graph Symmetry
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_orbit_partition()
RETURNS TABLE(node_id BIGINT, orbit_id INTEGER, orbit_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_orbit_partition'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_orbit_partition() IS '
Compute automorphism orbit partition using color refinement.
Nodes in the same orbit are structurally equivalent.

Examples:
  SELECT * FROM pdb_orbit_partition();
  SELECT orbit_id, count(*) FROM pdb_orbit_partition() GROUP BY orbit_id;
';

CREATE OR REPLACE FUNCTION pdb_symmetry_measure(
    OUT num_orbits INTEGER,
    OUT max_orbit_size INTEGER,
    OUT symmetry_ratio DOUBLE PRECISION,
    OUT regularity DOUBLE PRECISION
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_symmetry_measure'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_symmetry_measure() IS '
Quantify graph symmetry. symmetry_ratio = n/orbits (higher = more symmetric).
regularity = 1.0 for vertex-transitive graphs (single orbit).

Examples:
  SELECT * FROM pdb_symmetry_measure();
';

-- ============================================================================
-- Graph Metrics Aggregation
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_graph_health()
RETURNS TABLE(metric TEXT, score DOUBLE PRECISION, description TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_graph_health'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_health() IS '
Composite health score: connectivity, efficiency, balance, clustering,
and weighted overall health. Scores range 0-1.

Examples:
  SELECT * FROM pdb_graph_health();
  SELECT score FROM pdb_graph_health() WHERE metric = ''overall_health'';
';

CREATE OR REPLACE FUNCTION pdb_connectivity_summary(
    OUT num_components INTEGER,
    OUT largest_component INTEGER,
    OUT smallest_component INTEGER,
    OUT avg_component_size DOUBLE PRECISION,
    OUT is_connected BOOLEAN
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_connectivity_summary'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_connectivity_summary() IS '
Summary of connected component properties in a single call.

Examples:
  SELECT * FROM pdb_connectivity_summary();
';

-- ============================================================================
-- Path Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_node_eccentricity()
RETURNS TABLE(node_id BIGINT, eccentricity INTEGER, is_center BOOLEAN, is_peripheral BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_node_eccentricity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node_eccentricity() IS '
Compute eccentricity (max shortest path distance) for each node.
Identifies center nodes (eccentricity = radius) and peripheral
nodes (eccentricity = diameter).

Examples:
  SELECT * FROM pdb_node_eccentricity();
  SELECT * FROM pdb_node_eccentricity() WHERE is_center;
';

CREATE OR REPLACE FUNCTION pdb_path_count(
    source_node BIGINT,
    max_length INTEGER DEFAULT 5
)
RETURNS TABLE(path_length INTEGER, num_walks BIGINT, reachable_nodes INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_path_count'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_path_count(BIGINT, INTEGER) IS '
Count walks of each length from source node using adjacency matrix power.
Counts total walks and reachable node count at each distance.

Parameters:
  source_node: starting node ID
  max_length: maximum walk length (default 5, max 20)

Examples:
  SELECT * FROM pdb_path_count(1);
  SELECT * FROM pdb_path_count(1, 10);
';

-- ============================================================================
-- Vertex Similarity Extended
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_dice_similarity(
    threshold DOUBLE PRECISION DEFAULT 0.0
)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_dice_similarity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_dice_similarity(DOUBLE PRECISION) IS '
Dice similarity: 2*|N(u)∩N(v)| / (|N(u)|+|N(v)|).
Harmonic mean of overlap fractions.

Examples:
  SELECT * FROM pdb_dice_similarity() ORDER BY similarity DESC;
  SELECT * FROM pdb_dice_similarity(0.5);
';

CREATE OR REPLACE FUNCTION pdb_hub_promoted_similarity(
    threshold DOUBLE PRECISION DEFAULT 0.0
)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hub_promoted_similarity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_hub_promoted_similarity(DOUBLE PRECISION) IS '
Hub Promoted Index: |N(u)∩N(v)| / min(|N(u)|, |N(v)|).
Promotes connections through hub nodes.

Examples:
  SELECT * FROM pdb_hub_promoted_similarity() ORDER BY similarity DESC;
';

-- ============================================================================
-- Edge Metrics
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_edge_embeddedness()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, common_neighbors INTEGER, embeddedness DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_edge_embeddedness'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_embeddedness() IS '
Edge embeddedness: fraction of union neighbors that are common.
High = strong tie (embedded in community).
Low = weak tie (bridge between communities).

Examples:
  SELECT * FROM pdb_edge_embeddedness() ORDER BY embeddedness;
';

CREATE OR REPLACE FUNCTION pdb_edge_clustering()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, triangles INTEGER, edge_clustering_coeff DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_edge_clustering'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_clustering() IS '
Edge clustering coefficient: triangle density around each edge.
ECC = (triangles + 1) / (min(deg_u - 1, deg_v - 1)).

Examples:
  SELECT * FROM pdb_edge_clustering() ORDER BY edge_clustering_coeff DESC;
';

-- ============================================================================
-- Biconnected Components
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_biconnected_components()
RETURNS TABLE(component_id INTEGER, from_node BIGINT, to_node BIGINT, component_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_biconnected_components'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_biconnected_components() IS '
Find all biconnected components using Tarjan algorithm.
Each edge is assigned to exactly one biconnected component.
A biconnected component is a maximal subgraph with no cut vertex.

Examples:
  SELECT * FROM pdb_biconnected_components() ORDER BY component_id;
';

CREATE OR REPLACE FUNCTION pdb_block_cut_tree()
RETURNS TABLE(tree_node_id INTEGER, node_type TEXT, original_id BIGINT, parent_tree_node INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_block_cut_tree'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_block_cut_tree() IS '
Construct the block-cut tree of the graph.
Block nodes represent biconnected components, cut nodes represent articulation points.
node_type is "block" or "cut_vertex".

Examples:
  SELECT * FROM pdb_block_cut_tree() ORDER BY tree_node_id;
';

-- ============================================================================
-- DAG Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_longest_path_dag(source_node BIGINT)
RETURNS TABLE(node_id BIGINT, longest_distance INTEGER, predecessor BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_longest_path_dag'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_longest_path_dag(BIGINT) IS '
Find longest path from source node in a DAG using topological sort + DP.
Useful for critical path analysis. Distance = -1 means unreachable.

Examples:
  SELECT * FROM pdb_longest_path_dag(1) WHERE longest_distance >= 0 ORDER BY longest_distance DESC;
';

CREATE OR REPLACE FUNCTION pdb_dag_levels()
RETURNS TABLE(node_id BIGINT, dag_level INTEGER, num_predecessors INTEGER, num_successors INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_dag_levels'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_dag_levels() IS '
Assign hierarchical levels to nodes in a DAG.
Level 0 = source nodes (no incoming edges).
Level k = max(predecessor levels) + 1.

Examples:
  SELECT * FROM pdb_dag_levels() ORDER BY dag_level, node_id;
';

-- ============================================================================
-- Article Rank
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_article_rank(damping DOUBLE PRECISION DEFAULT 0.85, max_iterations INTEGER DEFAULT 20, tolerance DOUBLE PRECISION DEFAULT 0.0000001, direction TEXT DEFAULT 'outgoing')
RETURNS TABLE(node_id BIGINT, article_rank DOUBLE PRECISION, ar_rank_position INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_article_rank'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_article_rank(DOUBLE PRECISION, INTEGER, DOUBLE PRECISION, TEXT) IS '
Article Rank: a PageRank variant that dampens the influence of nodes with few
relationships out.  A node passes its score along its relationships, divided
by its number of relationships out plus the average of that number, instead
of by that number alone.  Better for citation networks and sparse graphs.

direction: ''outgoing'' (or ''out''; the default) passes score from a
relationship''s source to its target, as Neo4j GDS does with its NATURAL
orientation; ''incoming'' (or ''in'') the other way; ''both'' reads the
graph undirected.  Any letter case; NULL returns no rows; any other value is
an error.  A self-loop counts once.
Ranks are positions 1..N by descending score, ties by ascending node id.

Examples:
  SELECT * FROM pdb_article_rank() ORDER BY ar_rank_position;
  SELECT * FROM pdb_article_rank(0.85, 50) ORDER BY article_rank DESC;
';

CREATE OR REPLACE FUNCTION pdb_article_rank_stream(min_rank DOUBLE PRECISION DEFAULT 0.0, damping DOUBLE PRECISION DEFAULT 0.85, direction TEXT DEFAULT 'outgoing')
RETURNS TABLE(node_id BIGINT, article_rank DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_article_rank_stream'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_article_rank_stream(DOUBLE PRECISION, DOUBLE PRECISION, TEXT) IS '
Streaming Article Rank: returns only nodes at or above the minimum rank.
direction is as for pdb_article_rank: ''outgoing'' (or ''out''; the
default), ''incoming'' (or ''in''), or ''both'', in any letter case; NULL
returns no rows; any other value is an error.

Examples:
  SELECT * FROM pdb_article_rank_stream(0.1) ORDER BY article_rank DESC;
';

-- ============================================================================
-- Node2Vec Random Walks
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_node2vec_walks(p DOUBLE PRECISION DEFAULT 1.0, q DOUBLE PRECISION DEFAULT 1.0, walk_length INTEGER DEFAULT 10, num_walks INTEGER DEFAULT 5, seed INTEGER DEFAULT 42)
RETURNS TABLE(walk_id INTEGER, step INTEGER, node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_node2vec_walks'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node2vec_walks(DOUBLE PRECISION, DOUBLE PRECISION, INTEGER, INTEGER, INTEGER) IS '
Generate Node2Vec biased random walks for graph embedding.
p controls return probability (low p = local/BFS-like).
q controls in-out bias (low q = DFS-like, high q = BFS-like).
p=1, q=1 gives standard DeepWalk (unbiased random walks).

Examples:
  SELECT * FROM pdb_node2vec_walks(1.0, 1.0, 10, 5) ORDER BY walk_id, step;
  SELECT * FROM pdb_node2vec_walks(0.5, 2.0) ORDER BY walk_id, step;
';

CREATE OR REPLACE FUNCTION pdb_node2vec_cooccurrence(p DOUBLE PRECISION DEFAULT 1.0, q DOUBLE PRECISION DEFAULT 1.0, window_size INTEGER DEFAULT 5)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, cooccurrence_count INTEGER, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_node2vec_cooccurrence'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node2vec_cooccurrence(DOUBLE PRECISION, DOUBLE PRECISION, INTEGER) IS '
Node2Vec co-occurrence: count how often node pairs appear together
in a sliding window over biased random walks.
Higher co-occurrence indicates structural similarity.

Examples:
  SELECT * FROM pdb_node2vec_cooccurrence(1.0, 1.0, 5) ORDER BY similarity DESC;
';

-- ============================================================================
-- KNN Graph Construction
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_knn_graph(k INTEGER DEFAULT 5)
RETURNS TABLE(node_id BIGINT, neighbor_id BIGINT, similarity DOUBLE PRECISION, knn_rank INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_knn_graph'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_knn_graph(INTEGER) IS '
K-Nearest Neighbors graph: for each node, find K most similar nodes
based on Jaccard similarity of neighbor sets.

Examples:
  SELECT * FROM pdb_knn_graph(3) ORDER BY node_id, knn_rank;
';

CREATE OR REPLACE FUNCTION pdb_filtered_knn(k INTEGER DEFAULT 5, min_similarity DOUBLE PRECISION DEFAULT 0.0)
RETURNS TABLE(node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION, is_mutual BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_filtered_knn'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_filtered_knn(INTEGER, DOUBLE PRECISION) IS '
Filtered KNN graph: unique pairs with similarity threshold.
is_mutual = true when both nodes have each other in top-K.

Examples:
  SELECT * FROM pdb_filtered_knn(3, 0.1) WHERE is_mutual ORDER BY similarity DESC;
';

-- ============================================================================
-- Chordal Graph Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_is_chordal()
RETURNS TABLE(is_chordal BOOLEAN, num_nodes INTEGER, num_edges INTEGER, max_clique_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_is_chordal'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_is_chordal() IS '
Test whether graph is chordal (every cycle of length >= 4 has a chord).
Chordal graphs allow polynomial-time solutions to many NP-hard problems.
Also reports the maximum clique size found via MCS.

Examples:
  SELECT * FROM pdb_is_chordal();
';

CREATE OR REPLACE FUNCTION pdb_perfect_elimination_ordering()
RETURNS TABLE(node_id BIGINT, elimination_order INTEGER, later_neighbors INTEGER, forms_clique BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_perfect_elimination_ordering'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_perfect_elimination_ordering() IS '
Compute perfect elimination ordering via Maximum Cardinality Search.
If all forms_clique values are true, the graph is chordal.

Examples:
  SELECT * FROM pdb_perfect_elimination_ordering() ORDER BY elimination_order;
';

-- ============================================================================
-- Graph Planarity
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_planarity_test()
RETURNS TABLE(is_planar BOOLEAN, num_nodes INTEGER, num_edges INTEGER, euler_bound INTEGER, reason TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_planarity_test'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_planarity_test() IS '
Test graph planarity using Euler bound and K5/K3,3 subgraph detection.
reason: passes_euler_bound, exceeds_euler_bound, contains_K5_subgraph, contains_K33_subgraph.

Examples:
  SELECT * FROM pdb_planarity_test();
';

CREATE OR REPLACE FUNCTION pdb_face_count()
RETURNS TABLE(num_faces INTEGER, num_components INTEGER, max_planar_edges INTEGER, is_maximal_planar BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_face_count'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_face_count() IS '
For planar graphs, compute face count using Euler formula (V - E + F = C + 1).
Also reports maximum possible edges for planarity.

Examples:
  SELECT * FROM pdb_face_count();
';

-- ============================================================================
-- Tree Recognition
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_is_tree()
RETURNS TABLE(is_tree BOOLEAN, is_forest BOOLEAN, num_nodes INTEGER, num_edges INTEGER, num_components INTEGER, num_trees_in_forest INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_is_tree'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_is_tree() IS '
Test whether graph is a tree (connected + acyclic) or forest (acyclic, possibly disconnected).
A tree has exactly V-1 edges and is connected.

Examples:
  SELECT * FROM pdb_is_tree();
';

CREATE OR REPLACE FUNCTION pdb_tree_properties()
RETURNS TABLE(node_id BIGINT, depth INTEGER, subtree_size INTEGER, is_leaf BOOLEAN, is_center BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_tree_properties'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_tree_properties() IS '
Compute tree-specific properties for each node.
depth = distance from tree center, subtree_size = descendants including self.
is_center = true for the center node(s) of the tree.

Examples:
  SELECT * FROM pdb_tree_properties() ORDER BY depth;
';

-- ============================================================================
-- Weighted Graph Utilities
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_node_strength()
RETURNS TABLE(node_id BIGINT, degree INTEGER, strength DOUBLE PRECISION, avg_weight DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_node_strength'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_node_strength() IS '
Compute node strength (sum of incident edge weights) for each node.
Strength is the weighted analog of degree.

Examples:
  SELECT * FROM pdb_node_strength() ORDER BY strength DESC;
';

CREATE OR REPLACE FUNCTION pdb_weighted_clustering()
RETURNS TABLE(node_id BIGINT, weighted_cc DOUBLE PRECISION, unweighted_cc DOUBLE PRECISION, strength DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_weighted_clustering'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_weighted_clustering() IS '
Weighted clustering coefficient (Barrat et al. 2004).
Extends standard clustering coefficient to account for edge weights.

Examples:
  SELECT * FROM pdb_weighted_clustering() ORDER BY weighted_cc DESC;
';

-- ============================================================================
-- Approximate Centrality
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_approx_betweenness(num_samples INTEGER DEFAULT 10, seed INTEGER DEFAULT 42)
RETURNS TABLE(node_id BIGINT, approx_betweenness DOUBLE PRECISION, sample_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_approx_betweenness'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_approx_betweenness(INTEGER, INTEGER) IS '
Approximate betweenness centrality via sampling.
Runs Brandes algorithm from random source subset, scales result.
Much faster than exact betweenness for large graphs.

Examples:
  SELECT * FROM pdb_approx_betweenness(20) ORDER BY approx_betweenness DESC;
';

CREATE OR REPLACE FUNCTION pdb_approx_closeness(num_samples INTEGER DEFAULT 10, seed INTEGER DEFAULT 42)
RETURNS TABLE(node_id BIGINT, approx_closeness DOUBLE PRECISION, avg_distance DOUBLE PRECISION, sample_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_approx_closeness'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_approx_closeness(INTEGER, INTEGER) IS '
Approximate closeness centrality via sampling.
BFS from random source subset, estimates average distance.

Examples:
  SELECT * FROM pdb_approx_closeness(20) ORDER BY approx_closeness DESC;
';

-- ============================================================================
-- Graph Matching (General)
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_max_matching()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, matching_order INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_max_matching'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_max_matching() IS '
Approximate maximum matching using greedy min-degree heuristic.
Returns matched edge pairs with no shared vertices.

Examples:
  SELECT * FROM pdb_max_matching() ORDER BY matching_order;
';

CREATE OR REPLACE FUNCTION pdb_matching_stats()
RETURNS TABLE(matching_size INTEGER, num_nodes INTEGER, coverage DOUBLE PRECISION, is_perfect BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_matching_stats'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_matching_stats() IS '
Statistics about the maximum matching.
Coverage = fraction of nodes matched. is_perfect = all nodes matched.

Examples:
  SELECT * FROM pdb_matching_stats();
';

-- ============================================================================
-- Overlapping Community Detection
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_overlap_communities(min_community_size INTEGER DEFAULT 3, expansion_threshold DOUBLE PRECISION DEFAULT 0.5)
RETURNS TABLE(node_id BIGINT, community_id INTEGER, membership_strength DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_overlap_communities'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_overlap_communities(INTEGER, DOUBLE PRECISION) IS '
Detect overlapping communities via local expansion.
Nodes can belong to multiple communities.
membership_strength = fraction of neighbors in same community.

Examples:
  SELECT * FROM pdb_overlap_communities(3, 0.5) ORDER BY community_id, node_id;
';

CREATE OR REPLACE FUNCTION pdb_overlap_analysis(min_community_size INTEGER DEFAULT 3)
RETURNS TABLE(node_id BIGINT, num_communities INTEGER, overlap_coefficient DOUBLE PRECISION, is_bridge_node BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_overlap_analysis'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_overlap_analysis(INTEGER) IS '
Analyze community overlap: how many communities each node belongs to.
Bridge nodes belong to multiple communities and connect different groups.

Examples:
  SELECT * FROM pdb_overlap_analysis() WHERE is_bridge_node ORDER BY num_communities DESC;
';

-- ============================================================================
-- Feedback Sets
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_feedback_vertex_set()
RETURNS TABLE(node_id BIGINT, removal_order INTEGER, remaining_cycles_estimate INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_feedback_vertex_set'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_feedback_vertex_set() IS '
Find an approximate minimum feedback vertex set (FVS).
The FVS is a set of vertices whose removal makes the graph acyclic.
Uses a greedy algorithm removing highest cycle-participation vertices first.

Examples:
  SELECT * FROM pdb_feedback_vertex_set() ORDER BY removal_order;
';

CREATE OR REPLACE FUNCTION pdb_feedback_arc_set()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, is_back_edge BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_feedback_arc_set'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_feedback_arc_set() IS '
Find an approximate minimum feedback arc set (FAS).
Uses the Eades heuristic to compute a vertex ordering that minimizes back edges.
Back edges are those going against the computed topological ordering.

Examples:
  SELECT * FROM pdb_feedback_arc_set() WHERE is_back_edge ORDER BY from_node;
';

-- ============================================================================
-- Vertex Connectivity
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_vertex_connectivity()
RETURNS TABLE(vertex_connectivity INTEGER, min_degree INTEGER, num_nodes INTEGER, is_complete BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_vertex_connectivity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_vertex_connectivity() IS '
Compute the vertex connectivity kappa(G) of the graph, exactly.
Vertex connectivity is the minimum number of vertices whose removal disconnects the graph
(n - 1 for a complete graph on n nodes, 0 for a disconnected one). It is found by
Even''s algorithm, a maximum flow per non-adjacent pair of nodes.
Also returns min_degree (an upper bound on kappa) and whether graph is complete.

Examples:
  SELECT * FROM pdb_vertex_connectivity();
';

CREATE OR REPLACE FUNCTION pdb_min_vertex_separator()
RETURNS TABLE(node_id BIGINT, separator_order INTEGER, component_after_removal INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_min_vertex_separator'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_min_vertex_separator() IS '
Find a minimum vertex separator — vertices whose individual removal disconnects the graph.
These are articulation points. component_after_removal = number of components after removing node.

Examples:
  SELECT * FROM pdb_min_vertex_separator() ORDER BY separator_order;
';

-- ============================================================================
-- Clique Percolation Method
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_clique_percolation(k INTEGER DEFAULT 3)
RETURNS TABLE(node_id BIGINT, community_id INTEGER, num_cliques_in INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_clique_percolation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_clique_percolation(INTEGER) IS '
Detect overlapping communities using k-clique percolation method.
Two k-cliques sharing k-1 nodes are adjacent; connected components of
adjacent k-cliques form communities. Nodes can belong to multiple communities.

Examples:
  SELECT * FROM pdb_clique_percolation(3) ORDER BY community_id, node_id;
';

CREATE OR REPLACE FUNCTION pdb_clique_membership(k INTEGER DEFAULT 3)
RETURNS TABLE(node_id BIGINT, num_communities INTEGER, num_cliques INTEGER, overlap_score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_clique_membership'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_clique_membership(INTEGER) IS '
Per-node summary of k-clique percolation membership.
Shows how many communities and cliques each node participates in.
overlap_score = fraction of total communities the node belongs to.

Examples:
  SELECT * FROM pdb_clique_membership(3) ORDER BY num_communities DESC;
';

-- ============================================================================
-- Network Motifs
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_motif_census(motif_size INTEGER DEFAULT 3)
RETURNS TABLE(motif_type INTEGER, motif_name TEXT, count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_motif_census'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_motif_census(INTEGER) IS '
Count occurrences of small subgraph motifs.
motif_size=3: triangles, open_triads, mutual_edge, asymmetric_edge.
motif_size=4: 4-path, 3-star, 4-cycle, diamond, 4-clique.

Examples:
  SELECT * FROM pdb_motif_census(3) ORDER BY count DESC;
  SELECT * FROM pdb_motif_census(4);
';

CREATE OR REPLACE FUNCTION pdb_motif_participation()
RETURNS TABLE(node_id BIGINT, triangles INTEGER, open_triads INTEGER, total_motifs INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_motif_participation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_motif_participation() IS '
Count per-node motif participation: how many triangles and open triads
each node participates in. Useful for identifying structurally important nodes.

Examples:
  SELECT * FROM pdb_motif_participation() ORDER BY total_motifs DESC;
';

-- ============================================================================
-- Edge Coloring
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_edge_coloring()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, color INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_edge_coloring'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_coloring() IS '
Assign colors to edges so no two adjacent edges share a color.
Uses greedy algorithm achieving at most max_degree + 1 colors (Vizing bound).

Examples:
  SELECT * FROM pdb_edge_coloring() ORDER BY color, from_node;
';

CREATE OR REPLACE FUNCTION pdb_chromatic_index()
RETURNS TABLE(chromatic_index INTEGER, max_degree INTEGER, num_edges INTEGER, is_class_one BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_chromatic_index'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_chromatic_index() IS '
Compute the chromatic index (edge chromatic number).
Class 1 graphs need exactly max_degree colors; Class 2 need max_degree + 1.

Examples:
  SELECT * FROM pdb_chromatic_index();
';

-- ============================================================================
-- Graph Kernels
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_wl_features(iterations INTEGER DEFAULT 3)
RETURNS TABLE(iteration INTEGER, label_hash INTEGER, count INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_wl_features'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_wl_features(INTEGER) IS '
Compute Weisfeiler-Lehman subtree kernel features.
Each iteration refines node labels using neighborhood aggregation.
The label histogram is a graph-level feature vector for ML tasks.

Examples:
  SELECT * FROM pdb_wl_features(3) ORDER BY iteration, count DESC;
';

CREATE OR REPLACE FUNCTION pdb_walk_kernel(max_length INTEGER DEFAULT 3)
RETURNS TABLE(node_id BIGINT, walk_length INTEGER, walk_count BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_walk_kernel'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_walk_kernel(INTEGER) IS '
Compute random walk kernel features per node.
Counts walks of each length starting from each node using matrix powers.

Examples:
  SELECT * FROM pdb_walk_kernel(5) ORDER BY node_id, walk_length;
';

-- ============================================================================
-- Temporal Graph Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_temporal_degree(num_buckets INTEGER DEFAULT 5)
RETURNS TABLE(node_id BIGINT, time_bucket INTEGER, degree_at_time INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_temporal_degree'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_temporal_degree(INTEGER) IS '
Track node degree evolution over time (edge arrival order).
Divides edge arrivals into time buckets and reports degree at each boundary.

Examples:
  SELECT * FROM pdb_temporal_degree(10) ORDER BY time_bucket, node_id;
';

CREATE OR REPLACE FUNCTION pdb_growth_analysis(num_buckets INTEGER DEFAULT 5)
RETURNS TABLE(time_bucket INTEGER, num_edges_cumulative INTEGER, num_active_nodes INTEGER, avg_degree DOUBLE PRECISION, density DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_growth_analysis'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_growth_analysis(INTEGER) IS '
Analyze graph growth patterns over time (edge arrival order).
Reports cumulative edge count, active nodes, average degree, and density at each time bucket.

Examples:
  SELECT * FROM pdb_growth_analysis(10) ORDER BY time_bucket;
';

-- ============================================================================
-- Hypergraph Operations
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_hyperedge_detect(min_size INTEGER DEFAULT 3)
RETURNS TABLE(hyperedge_id INTEGER, node_id BIGINT, hyperedge_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hyperedge_detect'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_hyperedge_detect(INTEGER) IS '
Detect hyperedges: every maximal clique of size >= min_size in the
undirected simple graph (direction and parallel relationships collapse,
self-relationships are ignored).  One row per member; hyperedge_id numbers
the cliques from 1 in the order found.  A min_size below 2 means 3; there
is no upper bound.

Examples:
  SELECT * FROM pdb_hyperedge_detect(3) ORDER BY hyperedge_id, node_id;
';

CREATE OR REPLACE FUNCTION pdb_hypergraph_degree(min_size INTEGER DEFAULT 3)
RETURNS TABLE(node_id BIGINT, hyperdegree INTEGER, max_hyperedge_size INTEGER, avg_hyperedge_size DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hypergraph_degree'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_hypergraph_degree(INTEGER) IS '
Compute hypergraph degree: for each node, how many of the hyperedges
pdb_hyperedge_detect(min_size) lists it in, with the largest and mean
hyperedge size.  Every node has a row; a node in none has degree 0.

Examples:
  SELECT * FROM pdb_hypergraph_degree(3) ORDER BY hyperdegree DESC;
';

-- ============================================================================
-- Extended Centrality Measures
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_decay_centrality(delta DOUBLE PRECISION DEFAULT 0.5)
RETURNS TABLE(node_id BIGINT, decay_centrality DOUBLE PRECISION, reachable_nodes INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_decay_centrality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_decay_centrality(DOUBLE PRECISION) IS '
Compute decay centrality: sum of delta^d(u,v) over all reachable nodes.
Higher delta (closer to 1) gives more weight to distant nodes.

Examples:
  SELECT * FROM pdb_decay_centrality(0.5) ORDER BY decay_centrality DESC;
';

CREATE OR REPLACE FUNCTION pdb_load_centrality()
RETURNS TABLE(node_id BIGINT, load_centrality DOUBLE PRECISION, num_paths_through BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_load_centrality'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_load_centrality() IS '
Compute load centrality (Goh et al.): from every source, each node sends one
unit of load back along its shortest paths, split evenly among its
shortest-path predecessors; a node''s score is the load passing through it,
divided by (n - 1)(n - 2), as NetworkX load_centrality() computes it.
Betweenness splits in proportion to path counts instead, so the two differ.

Examples:
  SELECT * FROM pdb_load_centrality() ORDER BY load_centrality DESC;
';

-- ============================================================================
-- Graph Compression / Summarization
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_structural_equivalence()
RETURNS TABLE(node_id BIGINT, equivalence_class INTEGER, class_size INTEGER, degree INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_structural_equivalence'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_structural_equivalence() IS '
Find structurally equivalent nodes (identical neighbor sets).
Nodes in the same class can be merged for graph compression.

Examples:
  SELECT * FROM pdb_structural_equivalence() ORDER BY equivalence_class, node_id;
';

CREATE OR REPLACE FUNCTION pdb_compression_stats()
RETURNS TABLE(num_nodes INTEGER, num_classes INTEGER, compression_ratio DOUBLE PRECISION, max_class_size INTEGER, avg_class_size DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_compression_stats'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_compression_stats() IS '
Compute graph compression statistics based on structural equivalence.
compression_ratio = num_classes / num_nodes (lower = more compressible).

Examples:
  SELECT * FROM pdb_compression_stats();
';

-- ============================================================================
-- Network Diffusion
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_heat_diffusion(source_node BIGINT, time_steps INTEGER DEFAULT 10)
RETURNS TABLE(node_id BIGINT, temperature DOUBLE PRECISION, time_step INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_heat_diffusion'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_heat_diffusion(BIGINT, INTEGER) IS '
Simulate heat diffusion from a source node.
Temperature represents signal intensity after diffusion.
Uses the graph Laplacian for discrete heat equation.

Examples:
  SELECT * FROM pdb_heat_diffusion(1, 20) ORDER BY temperature DESC;
';

CREATE OR REPLACE FUNCTION pdb_sir_simulation(source_node BIGINT, infection_rate DOUBLE PRECISION DEFAULT 0.3, recovery_rate DOUBLE PRECISION DEFAULT 0.1, seed INTEGER DEFAULT 42)
RETURNS TABLE(node_id BIGINT, final_state INTEGER, infection_time INTEGER, recovery_time INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_sir_simulation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_sir_simulation(BIGINT, DOUBLE PRECISION, DOUBLE PRECISION, INTEGER) IS '
Simulate SIR epidemic model starting from source_node.
final_state: 0=susceptible (never infected), 1=infected, 2=recovered.
infection_time/recovery_time: when state changed (-1 = never).

Examples:
  SELECT * FROM pdb_sir_simulation(1, 0.5, 0.1, 42) ORDER BY infection_time;
';

-- ============================================================================
-- Graph Transformations
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_line_graph()
RETURNS TABLE(edge_node_id INTEGER, from_original BIGINT, to_original BIGINT, line_degree INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_line_graph'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_line_graph() IS '
Compute the line graph L(G). Each edge becomes a node; two line-graph nodes
are adjacent if the original edges share an endpoint.

Examples:
  SELECT * FROM pdb_line_graph() ORDER BY edge_node_id;
';

CREATE OR REPLACE FUNCTION pdb_graph_power(k INTEGER DEFAULT 2)
RETURNS TABLE(node_id BIGINT, power_degree INTEGER, original_degree INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_graph_power'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_power(INTEGER) IS '
Compute G^k: nodes within distance k become adjacent.
power_degree = number of nodes within distance k.

Examples:
  SELECT * FROM pdb_graph_power(2) ORDER BY power_degree DESC;
';

-- ============================================================================
-- Spectral Clustering
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_fiedler_vector(max_iterations INTEGER DEFAULT 100)
RETURNS TABLE(node_id BIGINT, fiedler_value DOUBLE PRECISION, partition INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_fiedler_vector'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_fiedler_vector(INTEGER) IS '
Compute the Fiedler vector (second eigenvector of graph Laplacian).
Nodes are partitioned by sign of their Fiedler value.
The sign is fixed: the lowest node id''s value is negative. On a disconnected
graph the second eigenvalue is 0 and the vector separates the largest
component from the rest.

Examples:
  SELECT * FROM pdb_fiedler_vector(200) ORDER BY fiedler_value;
';

CREATE OR REPLACE FUNCTION pdb_spectral_partition(k INTEGER DEFAULT 2)
RETURNS TABLE(node_id BIGINT, partition_id INTEGER, cut_edges INTEGER, partition_size INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_spectral_partition'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_spectral_partition(INTEGER) IS '
Partition graph into k parts using spectral ordering.
Sorts nodes by Fiedler value and assigns to balanced partitions.
cut_edges = edges crossing partition boundaries.

Examples:
  SELECT * FROM pdb_spectral_partition(3) ORDER BY partition_id, node_id;
';

-- ============================================================================
-- Structural Feature Extraction
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_structural_features()
RETURNS TABLE(node_id BIGINT, degree INTEGER, clustering_coeff DOUBLE PRECISION,
              avg_neighbor_degree DOUBLE PRECISION, eccentricity INTEGER,
              closeness DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_structural_features'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_structural_features() IS '
Extract per-node structural features: degree, clustering coefficient,
average neighbor degree, eccentricity, and closeness centrality.
Useful as input features for graph machine learning models.

Examples:
  SELECT * FROM pdb_structural_features() ORDER BY node_id;
';

CREATE OR REPLACE FUNCTION pdb_graph_features()
RETURNS TABLE(num_nodes INTEGER, num_edges INTEGER, avg_degree DOUBLE PRECISION,
              density DOUBLE PRECISION, avg_clustering DOUBLE PRECISION,
              diameter INTEGER, avg_path_length DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_graph_features'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_graph_features() IS '
Compute graph-level summary features: node/edge counts, average degree,
density, average clustering coefficient, diameter, and average path length.

Examples:
  SELECT * FROM pdb_graph_features();
';

-- ============================================================================
-- Edge Prediction Scoring
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_edge_score(top_k INTEGER DEFAULT 10)
RETURNS TABLE(from_node BIGINT, to_node BIGINT, score DOUBLE PRECISION,
              common_neighbors INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_edge_score'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_edge_score(INTEGER) IS '
Compute link prediction scores for non-existing edges.
Combines common neighbors, Jaccard, Adamic-Adar, and preferential
attachment into a weighted score. Returns top-k potential edges.

Examples:
  SELECT * FROM pdb_edge_score(20) ORDER BY score DESC;
';

CREATE OR REPLACE FUNCTION pdb_triad_closure_score(top_k INTEGER DEFAULT 20)
RETURNS TABLE(node_u BIGINT, node_v_center BIGINT, node_w BIGINT,
              closure_score DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_triad_closure_score'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_triad_closure_score(INTEGER) IS '
For each open triad (path u-v-w where u,w not connected), compute
the probability of triad closure based on structural features.
Higher scores indicate more likely future connections.

Examples:
  SELECT * FROM pdb_triad_closure_score(10) ORDER BY closure_score DESC;
';

-- ============================================================================
-- Community Bridge Detection
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_inter_community_edges()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, from_community INTEGER,
              to_community INTEGER, bridge_weight DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_inter_community_edges'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_inter_community_edges() IS '
Detect edges connecting nodes in different communities (via label propagation).
bridge_weight is inversely proportional to community sizes.

Examples:
  SELECT * FROM pdb_inter_community_edges() ORDER BY bridge_weight DESC;
';

CREATE OR REPLACE FUNCTION pdb_bridge_nodes()
RETURNS TABLE(node_id BIGINT, num_communities INTEGER, bridge_score DOUBLE PRECISION,
              participation_coeff DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_bridge_nodes'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_bridge_nodes() IS '
Identify bridge nodes spanning multiple communities.
bridge_score = Shannon entropy of community distribution in neighborhood.
participation_coeff = 1 - sum((ki/k)^2), higher means more diverse connections.

Examples:
  SELECT * FROM pdb_bridge_nodes() ORDER BY participation_coeff DESC;
';

-- ============================================================================
-- Structural Role Extraction
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_role_features()
RETURNS TABLE(node_id BIGINT, degree INTEGER, local_edges INTEGER,
              egonet_density DOUBLE PRECISION, external_edges INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_role_features'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_role_features() IS '
Extract RolX-style structural features per node: degree, local edges
(among neighbors), egonet density, and external edges (leaving egonet).

Examples:
  SELECT * FROM pdb_role_features() ORDER BY node_id;
';

CREATE OR REPLACE FUNCTION pdb_role_assignment(num_roles INTEGER DEFAULT 3)
RETURNS TABLE(node_id BIGINT, role_id INTEGER, role_size INTEGER,
              feature_distance DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_role_assignment'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_role_assignment(INTEGER) IS '
Assign structural roles via k-means on feature vectors (degree, clustering,
avg neighbor degree). feature_distance = distance to role centroid.

Examples:
  SELECT * FROM pdb_role_assignment(4) ORDER BY role_id, node_id;
';

-- ============================================================================
-- Graph Wavelet Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_wavelet_coefficients(scale DOUBLE PRECISION DEFAULT 1.0)
RETURNS TABLE(node_id BIGINT, wavelet_value DOUBLE PRECISION, scale_used DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_wavelet_coefficients'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_wavelet_coefficients(DOUBLE PRECISION) IS '
Compute spectral graph wavelet coefficients at a given scale using
Chebyshev polynomial approximation of the heat kernel on the Laplacian.

Examples:
  SELECT * FROM pdb_wavelet_coefficients(0.5) ORDER BY wavelet_value DESC;
';

CREATE OR REPLACE FUNCTION pdb_wavelet_energy(num_scales INTEGER DEFAULT 5)
RETURNS TABLE(node_id BIGINT, total_energy DOUBLE PRECISION,
              dominant_scale DOUBLE PRECISION, num_scales_used INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_wavelet_energy'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_wavelet_energy(INTEGER) IS '
Compute wavelet energy per node across multiple logarithmic scales.
Identifies the dominant scale (resolution) for each node.

Examples:
  SELECT * FROM pdb_wavelet_energy(5) ORDER BY total_energy DESC;
';

-- ============================================================================
-- Persistent Homology
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_persistence_diagram()
RETURNS TABLE(feature_id INTEGER, birth DOUBLE PRECISION, death DOUBLE PRECISION,
              persistence DOUBLE PRECISION, dimension INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_persistence_diagram'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_persistence_diagram() IS '
Compute persistence diagram using edge-weight filtration.
Tracks birth/death of topological features (H0=components, H1=cycles).
death=-1 means infinite persistence (surviving feature).

Examples:
  SELECT * FROM pdb_persistence_diagram() ORDER BY persistence DESC;
';

CREATE OR REPLACE FUNCTION pdb_betti_numbers(num_thresholds INTEGER DEFAULT 5)
RETURNS TABLE(threshold DOUBLE PRECISION, beta_0 INTEGER, beta_1 INTEGER,
              euler_characteristic INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_betti_numbers'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_betti_numbers(INTEGER) IS '
Compute Betti numbers at multiple filtration thresholds.
beta_0 = connected components, beta_1 = independent cycles.
euler_characteristic = beta_0 - beta_1.

Examples:
  SELECT * FROM pdb_betti_numbers(10) ORDER BY threshold;
';

-- ============================================================================
-- Graph Boundary Detection
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_boundary_nodes()
RETURNS TABLE(node_id BIGINT, is_boundary INTEGER, boundary_witness BIGINT,
              max_distance INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_boundary_nodes'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_boundary_nodes() IS '
Identify graph boundary nodes: v is boundary if exists u such that
no neighbor of v is farther from u than v. Useful for periphery detection.

Examples:
  SELECT * FROM pdb_boundary_nodes() WHERE is_boundary = 1;
';

CREATE OR REPLACE FUNCTION pdb_periphery_analysis()
RETURNS TABLE(node_id BIGINT, eccentricity INTEGER, classification INTEGER,
              radius INTEGER, diameter INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_periphery_analysis'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_periphery_analysis() IS '
Classify nodes by eccentricity: 0=center (ecc=radius), 1=middle,
2=periphery (ecc=diameter). Reports graph radius and diameter.

Examples:
  SELECT * FROM pdb_periphery_analysis() ORDER BY eccentricity;
';

-- ============================================================================
-- Network Hierarchy Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_hierarchy_levels()
RETURNS TABLE(node_id BIGINT, hierarchy_level INTEGER, degree INTEGER,
              is_core INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hierarchy_levels'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_hierarchy_levels() IS '
Assign hierarchy levels via iterative leaf removal. Level 0 = leaves,
higher levels = deeper in hierarchy. is_core=1 for innermost level.

Examples:
  SELECT * FROM pdb_hierarchy_levels() ORDER BY hierarchy_level DESC;
';

CREATE OR REPLACE FUNCTION pdb_hierarchy_metrics()
RETURNS TABLE(num_levels INTEGER, hierarchy_index DOUBLE PRECISION,
              degree_variance DOUBLE PRECISION, gini_coefficient DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_hierarchy_metrics'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_hierarchy_metrics() IS '
Compute global hierarchy metrics: number of peeling levels, hierarchy index,
degree variance, and Gini coefficient of the degree distribution.

Examples:
  SELECT * FROM pdb_hierarchy_metrics();
';

-- ============================================================================
-- Embedding Quality Assessment
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_embedding_distortion()
RETURNS TABLE(node_id BIGINT, avg_distortion DOUBLE PRECISION,
              max_distortion DOUBLE PRECISION, stress_contribution DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_embedding_distortion'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_embedding_distortion() IS '
Measure per-node embedding distortion between graph distances and
spectral embedding distances. Lower distortion = better preservation.

Examples:
  SELECT * FROM pdb_embedding_distortion() ORDER BY avg_distortion DESC;
';

CREATE OR REPLACE FUNCTION pdb_neighborhood_preservation()
RETURNS TABLE(node_id BIGINT, precision_at_k DOUBLE PRECISION,
              recall_at_k DOUBLE PRECISION, degree INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_neighborhood_preservation'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_neighborhood_preservation() IS '
Measure how well graph neighborhoods are preserved in spectral embedding.
precision = fraction of graph k-NN in embedding k-NN (k=degree).

Examples:
  SELECT * FROM pdb_neighborhood_preservation() ORDER BY precision_at_k;
';

-- ============================================================================
-- Graph Diffusion Kernels
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_diffusion_distance(source_node BIGINT)
RETURNS TABLE(node_id BIGINT, diffusion_dist DOUBLE PRECISION,
              hop_distance INTEGER, ratio DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_diffusion_distance'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_diffusion_distance(BIGINT) IS '
Compute diffusion distance from source to all nodes via heat kernel.
Captures multi-path connectivity beyond shortest paths.

Examples:
  SELECT * FROM pdb_diffusion_distance(1) ORDER BY diffusion_dist;
';

CREATE OR REPLACE FUNCTION pdb_commute_time(source_node BIGINT)
RETURNS TABLE(node_id BIGINT, commute_time DOUBLE PRECISION,
              hitting_time_estimate DOUBLE PRECISION, resistance DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_commute_time'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_commute_time(BIGINT) IS '
Expected commute time (round-trip random walk) between the source and
each node: 2|E| times the effective resistance, computed exactly on the
source''s component. hitting_time_estimate is the expected number of
steps from the node to the source. A node the source does not reach
is NULL.

Examples:
  SELECT * FROM pdb_commute_time(1) ORDER BY commute_time;
';

-- ============================================================================
-- Neighborhood Diversity Analysis
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_neighborhood_diversity()
RETURNS TABLE(node_id BIGINT, degree INTEGER, degree_entropy DOUBLE PRECISION,
              structural_diversity DOUBLE PRECISION, degree_range INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_neighborhood_diversity'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_neighborhood_diversity() IS '
Compute per-node neighborhood diversity: degree entropy of neighbors,
structural diversity (variance of neighbor clustering coefficients),
and degree range among neighbors.

Examples:
  SELECT * FROM pdb_neighborhood_diversity() ORDER BY degree_entropy DESC;
';

CREATE OR REPLACE FUNCTION pdb_neighbor_mixing()
RETURNS TABLE(node_id BIGINT, degree INTEGER, avg_neighbor_degree DOUBLE PRECISION,
              local_assortativity DOUBLE PRECISION, mixing_pattern INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_neighbor_mixing'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_neighbor_mixing() IS '
Compute neighbor mixing patterns and local assortativity.
mixing_pattern: 1=assortative, -1=disassortative, 0=neutral.

Examples:
  SELECT * FROM pdb_neighbor_mixing() ORDER BY local_assortativity DESC;
';

-- ============================================================================
-- Graph Curvature
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_ollivier_ricci()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, ollivier_curvature DOUBLE PRECISION,
              edge_type INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_ollivier_ricci'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_ollivier_ricci() IS '
Compute Ollivier-Ricci curvature per edge. Positive curvature indicates
edges within clusters, negative indicates bridge edges between communities.
edge_type: -1=bridge, 0=neutral, 1=cluster.

Examples:
  SELECT * FROM pdb_ollivier_ricci() ORDER BY ollivier_curvature;
';

CREATE OR REPLACE FUNCTION pdb_forman_ricci()
RETURNS TABLE(from_node BIGINT, to_node BIGINT, forman_curvature DOUBLE PRECISION,
              triangles INTEGER)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_forman_ricci'
LANGUAGE C STRICT;

COMMENT ON FUNCTION pdb_forman_ricci() IS '
Compute Forman-Ricci curvature per edge: F(e) = 4 - deg(u) - deg(v) + 3*triangles.
Positive for edges in dense clusters, negative for bridge edges.

Examples:
  SELECT * FROM pdb_forman_ricci() ORDER BY forman_curvature;
';

-- ============================================================================
-- Algorithm Cost Estimator
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_estimate(algorithm_name TEXT)
RETURNS TABLE(algorithm TEXT, category TEXT, nodes BIGINT, edges BIGINT,
              estimated_memory TEXT, estimated_time TEXT, complexity TEXT,
              recommendation TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_estimate'
LANGUAGE C STRICT STABLE;

COMMENT ON FUNCTION pdb_estimate(TEXT) IS '
Estimate memory and time cost before running a graph algorithm.

Queries current graph size (node/edge counts) and predicts resource usage
based on the algorithm''s computational complexity class. Supports fuzzy
matching: case-insensitive, strips "pdb_" prefix, matches partial names.

Parameters:
  algorithm_name: Name of the algorithm (e.g., ''pagerank'', ''floyd_warshall'')

Returns single row with:
  algorithm        - Algorithm display name
  category         - Category (Traversal, Centrality, Community, etc.)
  nodes / edges    - Current graph size
  estimated_memory - Human-readable memory estimate
  estimated_time   - Time category (< 1 second, seconds, minutes, hours, days, infeasible)
  complexity       - Big-O notation for memory and time
  recommendation   - Warnings or alternative algorithm suggestions

Examples:
  SELECT * FROM pdb_estimate(''pagerank'');
  SELECT * FROM pdb_estimate(''floyd_warshall'');
  SELECT * FROM pdb_estimate(''pdb_betweenness_centrality'');
  SELECT * FROM pdb_estimate(''PAGE'');  -- fuzzy match
';

CREATE OR REPLACE FUNCTION pdb_estimate_all()
RETURNS TABLE(algorithm TEXT, category TEXT, estimated_memory TEXT,
              estimated_time TEXT, complexity TEXT, recommendation TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'plexaridb', 'pdb_estimate_all'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_estimate_all() IS '
Show estimated cost of every available algorithm for the current graph.

Queries current graph size and returns one row per unique algorithm with
memory/time estimates and recommendations. Useful for choosing the right
algorithm before running expensive computations.

Examples:
  SELECT * FROM pdb_estimate_all() ORDER BY category, algorithm;
  SELECT * FROM pdb_estimate_all() WHERE estimated_time = ''< 1 second'';
  SELECT * FROM pdb_estimate_all() WHERE recommendation != ''OK'' ORDER BY algorithm;
';

-- Version function
CREATE OR REPLACE FUNCTION pdb_version()
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_version'
LANGUAGE C STABLE STRICT;

-- Compares the version built into the loaded library with the version the
-- catalog records for the extension.  They differ after new files are
-- installed and the server restarted, until ALTER EXTENSION plexaridb
-- UPDATE has run in this database.
CREATE OR REPLACE FUNCTION pdb_check_version(
    OUT binary_version TEXT,
    OUT installed_version TEXT,
    OUT match BOOLEAN,
    OUT upgrade_sql TEXT
)
RETURNS RECORD
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_check_version'
LANGUAGE C STABLE;

COMMENT ON FUNCTION pdb_check_version() IS
'Compare the loaded library''s version with the extension version the catalog records. '
'Returns both, whether they match, and the statement that brings the catalog up to date. '
'Run it in each database after installing a new release and restarting.';

-- Memory cleanup: releases this session's Cypher plan cache and its
-- mapping of the graph store, which are re-created on next use.  The
-- delta is kept.  No algorithm caches graph data across calls, so no
-- answer depends on calling it.
CREATE OR REPLACE FUNCTION pdb_memory_cleanup()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_memory_cleanup'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_memory_cleanup() IS
'Release the session''s Cypher plan cache and its mapping of the graph
store; they are re-created on next use.  No algorithm keeps graph data
across calls, so no answer depends on calling this.';

-- Graph data prewarming: loads tables and indexes into shared buffers.
CREATE OR REPLACE FUNCTION pdb_prewarm()
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_prewarm'
LANGUAGE C STRICT;

-- Neighbors function (returns direct neighbors of a node)
CREATE OR REPLACE FUNCTION pdb_neighbors(
    node_id BIGINT,
    direction TEXT DEFAULT 'both'
) RETURNS TABLE (node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_neighbors'
LANGUAGE C;

COMMENT ON FUNCTION pdb_neighbors(BIGINT, TEXT) IS
'The nodes one relationship away from a node.

Parameters:
  node_id: the node
  direction: ''out'' (or ''outgoing''), ''in'' (or ''incoming''), or ''both'', in any letter case (default ''both''; NULL returns no rows); any other value is an error
';

-- ============================================================================

-- pdb_friends_within, the walk that the executor's fast path for an
-- undirected variable-length relationship of one type calls
-- (plexaridb.varexpand_csr_friends): the extension defines it, so the fast
-- path works after CREATE EXTENSION alone.
-- Planner support function for pdb_friends_within.
-- Must be created BEFORE the function that names it in SUPPORT.
-- internal-typed and returns internal, so it is not callable from SQL --
-- only the planner invokes it.
CREATE OR REPLACE FUNCTION pdb_friends_within_support(internal)
RETURNS internal
AS 'MODULE_PATHNAME', 'pdb_friends_within_support'
LANGUAGE C STRICT IMMUTABLE PARALLEL SAFE;

COMMENT ON FUNCTION pdb_friends_within_support(internal) IS
'Planner SUPPORT handler for pdb_friends_within: estimates result rows from
max_depth and the CSR degree statistics.  Not callable directly.';

-- Typed bidirectional BFS — set-returning, walks the graph store
-- filtered by edge_type. Designed as the fast path for queries that need
-- "all nodes reachable from N via :T*1..K edges", such as a
-- friends-of-friends pattern (p)-[:KNOWS*1..2]-(f). Excludes the starting
-- node from the result set,
-- mirroring Cypher's `(p)-[:T*1..K]-(other)` convention.
--
-- SUPPORT pdb_friends_within_support: the planner's default estimate for
-- a set-returning function is 1000 regardless of arguments, which is far
-- too low for a 2-hop walk over a social graph and far too HIGH at depth 1.
-- Under-estimating makes the planner treat the result as a single row and
-- choose a nested loop with a join filter that discards nearly every row
-- it builds.
--
-- The support function estimates from max_depth and the CSR's degree
-- statistics, so it is right at each depth rather than at one of them.
-- No single constant serves every depth: one sized for a deep walk
-- overestimates a shallow one, and the reverse.
--
-- NOTE there is deliberately no ROWS clause.  The support function returns
-- NULL when it cannot estimate (max_depth not a Const, or the CSR not
-- mapped in this backend), and the planner then falls back to prorows.
-- A ROWS clause here would silently change that fallback.
CREATE OR REPLACE FUNCTION pdb_friends_within(
    person_id BIGINT,
    max_depth INTEGER,
    edge_type TEXT
) RETURNS TABLE(node_id BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_friends_within'
LANGUAGE C STRICT
SUPPORT pdb_friends_within_support;

COMMENT ON FUNCTION pdb_friends_within(BIGINT, INTEGER, TEXT) IS
'Typed bidirectional BFS over the graph store.

Returns all node_ids reachable from person_id within max_depth hops
following edges of the given type (in either direction). Bidirectional
because the CSR stores both endpoints'' adjacency lists; this matches
Cypher''s undirected pattern operator `(p)-[:T*1..K]-(other)`.

Requires pdb_graph_store_build() to have populated the CSR. A pending
edge op at a walked node is read through the statement''s view, and a node
written since the build through the snapshot graph; the walk refuses when the
pending ops cannot be overlaid at all (a fold''s segments, a dropped
buffer, a read scope) or while row security restricts the caller (the
store applies no policy).
Excludes the starting node from results.

Parameters:
  person_id: starting node ID
  max_depth: maximum hop count (1..100)
  edge_type: edge type to follow (e.g. ''KNOWS'')

Example:
  SELECT pdb_graph_store_build();
  SELECT count(*) FROM pdb_friends_within(933, 2, ''KNOWS'');
';
