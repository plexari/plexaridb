-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- ==============================================================================
-- PlexariDB Graph Algorithms Regression Test
-- ==============================================================================
-- This test validates PlexariDB's advanced graph algorithms including PageRank,
-- centrality measures, community detection (Leiden/Louvain), and triangle counting.
-- ==============================================================================

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ==============================================================================
-- Test Graph Setup - Karate Club Network (Simplified)
-- ==============================================================================

SELECT 'Setting up Karate Club test graph' as test_description;

-- Create a simplified Karate Club network for testing
SELECT pdb_create_node(1, 'person', '{"name": "Node1", "community": 1}'::jsonb);
SELECT pdb_create_node(2, 'person', '{"name": "Node2", "community": 1}'::jsonb);
SELECT pdb_create_node(3, 'person', '{"name": "Node3", "community": 1}'::jsonb);
SELECT pdb_create_node(4, 'person', '{"name": "Node4", "community": 1}'::jsonb);
SELECT pdb_create_node(5, 'person', '{"name": "Node5", "community": 2}'::jsonb);
SELECT pdb_create_node(6, 'person', '{"name": "Node6", "community": 2}'::jsonb);
SELECT pdb_create_node(7, 'person', '{"name": "Node7", "community": 2}'::jsonb);
SELECT pdb_create_node(8, 'person', '{"name": "Node8", "community": 2}'::jsonb);

-- Create edges (simplified karate club structure)
SELECT pdb_create_edge(1, 2, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(1, 4, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(2, 4, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(3, 4, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(5, 6, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(5, 7, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(5, 8, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(6, 7, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(6, 8, 'knows', '{}'::jsonb);
SELECT pdb_create_edge(7, 8, 'knows', '{}'::jsonb);
-- Bridge between communities
SELECT pdb_create_edge(1, 5, 'knows', '{}'::jsonb);

SELECT 'Test graph created' as status;
SELECT COUNT(*) as node_count FROM pdb_nodes;
SELECT COUNT(*) as edge_count FROM pdb_edges;

-- Build the graph store over exactly this graph, so the whole-graph
-- algorithms below read it from a base that holds these nodes and edges
-- and nothing the DELETE above removed.
SELECT public.test_store_build();

-- ==============================================================================
-- PageRank Tests
-- ==============================================================================

-- Test 1: PageRank basic execution
SELECT 'PageRank basic execution' as test_description;
SELECT node_id, round(pagerank_score::numeric, 6) AS pagerank_score FROM pdb_pagerank(0.85, 10, 8) ORDER BY pagerank_score DESC, node_id;

-- Test 2: PageRank with different damping factor
SELECT 'PageRank with damping factor 0.5' as test_description;
SELECT node_id, round(pagerank_score::numeric, 6) AS pagerank_score FROM pdb_pagerank(0.5, 10, 8) ORDER BY pagerank_score DESC, node_id;

-- Test 3: PageRank with more iterations
SELECT 'PageRank with 20 iterations' as test_description;
SELECT node_id, round(pagerank_score::numeric, 6) AS pagerank_score FROM pdb_pagerank(0.85, 20, 8) ORDER BY pagerank_score DESC, node_id;

-- Test 4: PageRank on subset (top 4)
SELECT 'PageRank on node subset' as test_description;
SELECT node_id, round(pagerank_score::numeric, 6) AS pagerank_score FROM pdb_pagerank(0.85, 10, 4) ORDER BY pagerank_score DESC, node_id;

-- ==============================================================================
-- Degree Centrality Tests
-- ==============================================================================

-- Test 5: Degree centrality
SELECT 'Degree centrality' as test_description;
SELECT * FROM pdb_degree_centrality('both', 8) ORDER BY degree_score DESC, node_id ASC;

-- Test 6: Individual node degree
SELECT 'Individual node degrees' as test_description;
SELECT
    node_id,
    (SELECT COUNT(*) FROM pdb_edges WHERE from_node = n.node_id OR to_node = n.node_id) as degree
FROM pdb_nodes n
ORDER BY node_id;

-- ==============================================================================
-- Betweenness Centrality Tests
-- ==============================================================================

-- Test 7: Betweenness centrality
SELECT 'Betweenness centrality' as test_description;
SELECT * FROM pdb_betweenness_centrality(8);

-- Test 8: Betweenness top 2
SELECT 'Betweenness centrality top 2' as test_description;
SELECT * FROM pdb_betweenness_centrality(2);

-- ==============================================================================
-- Closeness Centrality Tests
-- ==============================================================================

-- Test 9: Closeness centrality
SELECT 'Closeness centrality' as test_description;
SELECT * FROM pdb_closeness_centrality(8);

-- ==============================================================================
-- Triangle Counting Tests
-- ==============================================================================

-- Test 15: Triangle count
SELECT 'Triangle counting' as test_description;
SELECT pdb_triangle_count(true) as triangle_count;

-- Test 16: Triangle count (directed)
SELECT 'Triangle count directed' as test_description;
SELECT pdb_triangle_count(false) as triangle_count_directed;

-- Test 16b: pdb_triangle_count_typed must agree with the global count when
-- there's only one edge type. Two K4 cliques + a bridge edge → 8 triangles.
-- Sorting an int32 neighbour array with a 64-bit comparison would collapse
-- the sorted-merge intersection and lose triangles.
SELECT 'Triangle count typed parity' as test_description;
SELECT public.test_store_build();  -- the store's base holds the current edges
SELECT pdb_triangle_count_typed('knows', true) as triangle_count_typed;

-- ==============================================================================
-- Clustering Coefficient Tests
-- ==============================================================================

-- Test 18: Clustering coefficient for all nodes
SELECT 'Clustering coefficient all nodes' as test_description;
SELECT * FROM pdb_clustering_coefficient(true, 8);

-- ==============================================================================
-- Algorithm Correctness Validation
-- ==============================================================================

-- Test 21: PageRank convergence check
SELECT 'PageRank convergence validation' as test_description;
SELECT
    (SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 100)) as iter_10,
    (SELECT COUNT(*) FROM pdb_pagerank(0.85, 20, 100)) as iter_20;

-- Test 22: Community detection consistency
SELECT 'Community detection consistency' as test_description;
SELECT 'Both algorithms should detect 2 communities' as note;

-- ==============================================================================
-- Community Detection Tests (run last - Leiden/Louvain affect global state)
-- ==============================================================================

-- Test 10: Leiden basic execution
SELECT 'Leiden community detection' as test_description;
SELECT * FROM pdb_leiden_communities(
    ARRAY[1,2,3,4,5,6,7,8]::bigint[],
    1.0,    -- resolution
    0.01,   -- tolerance
    10      -- max iterations
);

-- Test 11: Leiden with different resolution
SELECT 'Leiden with resolution 0.5' as test_description;
SELECT * FROM pdb_leiden_communities(
    ARRAY[1,2,3,4,5,6,7,8]::bigint[],
    0.5,
    0.01,
    10
);

-- Test 12: Leiden with higher resolution
SELECT 'Leiden with resolution 2.0' as test_description;
SELECT * FROM pdb_leiden_communities(
    ARRAY[1,2,3,4,5,6,7,8]::bigint[],
    2.0,
    0.01,
    10
);

-- Test 13: Louvain basic execution
SELECT 'Louvain community detection' as test_description;
SELECT * FROM pdb_louvain_communities(
    ARRAY[1,2,3,4,5,6,7,8]::bigint[],
    1.0,    -- resolution
    10      -- max iterations
);

-- Test 14: Louvain with different parameters
SELECT 'Louvain with resolution 0.5' as test_description;
SELECT * FROM pdb_louvain_communities(
    ARRAY[1,2,3,4,5,6,7,8]::bigint[],
    0.5,
    10
);

-- ==============================================================================
-- Final Summary
-- ==============================================================================

SELECT 'Algorithm test summary' as summary;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes) as total_nodes,
    (SELECT COUNT(*) FROM pdb_edges) as total_edges;

-- ==============================================================================
-- Connected components / Union-Find
-- ==============================================================================
-- The edges are pairs: [[a, b], ...].  1-2-5 and 3-4 are two components.
SELECT pdb_count_components('[[1, 2], [3, 4], [2, 5]]'::jsonb) AS components;
SELECT count(*) AS union_find_nodes, count(DISTINCT component_id) AS union_find_components
  FROM pdb_union_find('[[1, 2], [3, 4], [2, 5]]'::jsonb);

-- ==============================================================================
-- Iterative deepening DFS
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (88801, 'IddfsTest', '{"name": "A"}', ARRAY['IddfsTest']),
    (88802, 'IddfsTest', '{"name": "B"}', ARRAY['IddfsTest']),
    (88803, 'IddfsTest', '{"name": "C"}', ARRAY['IddfsTest']);
\set VERBOSITY terse
INSERT INTO pdb_edges(from_node, to_node, edge_type) VALUES (88801, 88802, 'IDDFS_LINK');
INSERT INTO pdb_edges(from_node, to_node, edge_type) VALUES (88802, 88803, 'IDDFS_LINK');
\set VERBOSITY default
SELECT count(*) AS iddfs_rows FROM pdb_iddfs(88801::bigint, 5);
SELECT pdb_iddfs_find(88801::bigint, 88803::bigint, 10) AS iddfs_find_result;
DELETE FROM pdb_edges WHERE edge_type = 'IDDFS_LINK';
DELETE FROM pdb_nodes WHERE node_type = 'IddfsTest';

-- ==============================================================================
-- Graph structural similarity
-- ==============================================================================
SELECT pdb_structural_similarity(1::bigint, 2::bigint) AS structural_sim;

-- ==============================================================================
-- Watts-Strogatz small-world graph generator
-- ==============================================================================
SELECT nodes_created FROM pdb_generate_watts_strogatz(10, 4, 0.0, 'WSTest', 'WS_EDGE', 42);
SELECT COUNT(*) AS ws_edges FROM pdb_edges WHERE edge_type = 'WS_EDGE';
DELETE FROM pdb_edges WHERE edge_type = 'WS_EDGE';
DELETE FROM pdb_nodes WHERE node_type = 'WSTest';

-- random node sampling
SELECT count(*) BETWEEN 1 AND 5 AS random_sample_within_5 FROM pdb_random_node_sample(5, 42);

-- snowball sampling
SELECT count(*) BETWEEN 1 AND 5 AS snowball_within_5 FROM pdb_snowball_sample(5);

-- random edge sparsification
SELECT count(*) <= (SELECT count(*) FROM pdb_edges) AS sparsify_within_edges FROM pdb_random_edge_sparsify(0.5, 42);

-- pick random nodes
SELECT count(*) AS pick_random_rows FROM pdb_pick_random_nodes(5);
-- The count asked for comes back every time while the graph has that many
-- nodes: a sample that keeps each row by chance can come back short.
SELECT count(*) FILTER (WHERE n <> 1) AS pick_random_short_of_one
  FROM (SELECT (SELECT count(*) FROM pdb_pick_random_nodes(1 + i * 0)) AS n
          FROM generate_series(1, 300) i) t;

-- sample nodes (BERNOULLI)
SELECT count(*) <= (SELECT count(*) FROM pdb_nodes) AS sample_within_nodes FROM pdb_sample_nodes_fast(10);

-- sample edges fast
SELECT count(*) <= (SELECT count(*) FROM pdb_edges) AS sample_within_edges FROM pdb_sample_edges_fast(10);

-- subgraph projection and components
SELECT count(*) AS components_rows FROM pdb_connected_components();
SELECT pdb_component_count() AS comp_count;

-- Incremental weakly connected components (WCC).  pdb_wcc_state() is a
-- LANGUAGE sql function that reads the pdb_wcc_state table directly.
SELECT pdb_wcc_init() AS wcc_init;
SELECT count(*) AS wcc_state_rows FROM pdb_wcc_state();
-- A component id above 2^31 is written whole when two components merge:
-- the two nodes end in the component of the smaller id.
SELECT pdb_wcc_add_edge(3000000000, 3000000001) AS kept_component;
SELECT pdb_wcc_lookup(3000000001) AS merged_into, pdb_wcc_lookup(3000000000) AS kept;

-- Leiden community detection
SELECT count(*) AS leiden_rows FROM pdb_leiden_state();

-- incremental PageRank
SELECT count(*) AS pr_state_rows FROM pdb_pagerank_state();

-- TSP and VRP
-- pdb_tsp_tour is not run by this test; the call would be:
-- SELECT count(*) AS tsp_rows FROM pdb_tsp_tour();

-- Barabasi-Albert graph generation
SELECT pdb_generate_ba_graph(10, 2) IS NOT NULL AS ba_graph_ok;

-- reservoir sampling
SELECT count(*) AS reservoir_nodes_rows FROM pdb_reservoir_sample_nodes(5);

-- k-hop neighbor sampling
SELECT count(*) AS k_hop_rows FROM pdb_k_hop_sample(ARRAY[1]::bigint[], 2);

-- Each hop expands from the nodes the hop before it returned (hop 1 from
-- the seeds).  Node 1 has four 'knows' neighbours and the limit is two,
-- so a frontier drawn from a second sample would start hop 2 elsewhere
-- in most of these runs.  The lateral is correlated with the run number
-- so it runs once per run.
SELECT bool_and(r.ok) AS k_hop_frontier_ok, bool_and(r.n > 0) AS k_hop_sampled
FROM generate_series(1, 40) AS run(i)
CROSS JOIN LATERAL (
    WITH s AS MATERIALIZED (
        SELECT * FROM pdb_k_hop_sample(ARRAY[1]::bigint[], 3, 2, 'knows')
        WHERE run.i > 0)
    SELECT count(*) AS n,
           bool_and(CASE WHEN s.hop = 1 THEN s.source_id = 1
                         ELSE EXISTS (SELECT 1 FROM s p
                                      WHERE p.hop = s.hop - 1
                                        AND p.neighbor_id = s.source_id)
                    END) AS ok
    FROM s) r;

-- all_simple_paths
SELECT count(*) AS simple_paths_rows FROM pdb_all_simple_paths(1, 2, 5);

-- lowest common ancestor
SELECT pdb_lowest_common_ancestor(1, 2) IS NOT NULL OR pdb_lowest_common_ancestor(1, 2) IS NULL AS lca_callable;

-- ====================================================================
-- Shortest path algorithm selection
-- S-T Dijkstra early termination, auto-selection, correctness.
-- ====================================================================

-- Setup: a weighted test graph
--   9001 --1.0-- 9002 --1.0-- 9003 --1.0-- 9004 --1.0-- 9005
--   |                                       ^
--   +---------------5.0--------------------+
INSERT INTO pdb_nodes (node_id, node_type, properties)
SELECT v.* FROM (VALUES
    (9001, 'T', '{}'::jsonb), (9002, 'T', '{}'::jsonb),
    (9003, 'T', '{}'::jsonb), (9004, 'T', '{}'::jsonb),
    (9005, 'T', '{}'::jsonb)) AS v (node_id, node_type, properties)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight) VALUES
    (9001, 9001, 9002, 'e', 1.0),
    (9002, 9002, 9003, 'e', 1.0),
    (9003, 9003, 9004, 'e', 1.0),
    (9004, 9001, 9004, 'e', 5.0),
    (9005, 9004, 9005, 'e', 1.0);

-- Dijkstra prefers cheap route
SELECT string_agg(node_id::text, ',' ORDER BY step) AS path FROM pdb_dijkstra_path(9001, 9004);

-- Correct total cost
SELECT max(distance) AS total_cost FROM pdb_dijkstra_path(9001, 9004);

-- Full path 9001->9005
SELECT string_agg(node_id::text, ',' ORDER BY step) AS path FROM pdb_dijkstra_path(9001, 9005);

-- Same-node trivial path
SELECT count(*) AS cnt FROM pdb_dijkstra_path(9001, 9001);

-- No path (outgoing only, 5 cannot reach 1)
SELECT count(*) AS cnt FROM pdb_dijkstra_path(9005, 9001, 'outgoing');

-- Step numbers sequential
SELECT string_agg(step::text, ',' ORDER BY step) AS steps FROM pdb_dijkstra_path(9001, 9005);

-- pdb_shortest_path_auto function exists
SELECT count(*) AS fn_exists FROM pg_proc WHERE proname = 'pdb_shortest_path_auto';

-- Cleanup of the weighted graph
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9001 AND 9005;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9001 AND 9005;

-- ====================================================================
-- Bidirectional Dijkstra for known-target weighted SP
-- ====================================================================

-- Setup: the same weighted graph again
INSERT INTO pdb_nodes (node_id, node_type, properties)
SELECT v.* FROM (VALUES
    (9001, 'T', '{}'::jsonb), (9002, 'T', '{}'::jsonb),
    (9003, 'T', '{}'::jsonb), (9004, 'T', '{}'::jsonb),
    (9005, 'T', '{}'::jsonb)) AS v (node_id, node_type, properties)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight) VALUES
    (9001, 9001, 9002, 'e', 1.0),
    (9002, 9002, 9003, 'e', 1.0),
    (9003, 9003, 9004, 'e', 1.0),
    (9004, 9001, 9004, 'e', 5.0),
    (9005, 9004, 9005, 'e', 1.0);

-- Bidirectional avoids expensive edge
SELECT string_agg(node_id::text, ',' ORDER BY step) AS path FROM pdb_dijkstra_bidirectional(9001, 9004);

-- Correct total cost
SELECT max(distance) AS total_cost FROM pdb_dijkstra_bidirectional(9001, 9004);

-- Full path 9001->9005
SELECT string_agg(node_id::text, ',' ORDER BY step) AS path FROM pdb_dijkstra_bidirectional(9001, 9005);

-- Same node returns 1 row
SELECT count(*) AS cnt FROM pdb_dijkstra_bidirectional(9001, 9001);

-- Cleanup of the weighted graph
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9001 AND 9005;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9001 AND 9005;

-- ====================================================================
-- Landmark-based shortest path index (ALT algorithm)
-- ====================================================================

-- Setup: a graph for the landmark index
INSERT INTO pdb_nodes (node_id, node_type, properties)
SELECT v.* FROM (VALUES
    (44001, 'L440', '{}'::jsonb), (44002, 'L440', '{}'::jsonb),
    (44003, 'L440', '{}'::jsonb), (44004, 'L440', '{}'::jsonb),
    (44005, 'L440', '{}'::jsonb)) AS v (node_id, node_type, properties)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight) VALUES
    (44001, 44001, 44002, 'L440E', 1.0),
    (44002, 44002, 44003, 'L440E', 1.0),
    (44003, 44003, 44004, 'L440E', 1.0),
    (44004, 44004, 44005, 'L440E', 1.0);

-- Build landmarks
SELECT pdb_sp_landmarks_build(3);

-- Landmark-based path query
SELECT count(*) AS landmark_rows FROM pdb_sp_landmarks_query(44001, 44005);

-- Cleanup of the landmark graph
DELETE FROM pdb_edges WHERE edge_id BETWEEN 44001 AND 44004;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 44001 AND 44005;

-- ====================================================================
-- Algorithm object capacity tracking
-- ====================================================================

-- pdb_check_algorithm_capacity function exists
SELECT count(*) >= 1 AS capacity_fn_exists FROM pg_proc WHERE proname = 'pdb_check_algorithm_capacity';

-- pdb_algorithm_capacity_report returns data
SELECT count(*) AS report_rows FROM pdb_algorithm_capacity_report();

-- Clean up
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ====================================================================
-- Maximal cliques (Bron-Kerbosch)
-- ====================================================================
-- A K4 (1-4), a triangle sharing node 4 (4, 5, 6), an edge (6, 7) with a
-- self-loop on 7, an isolated node (8) and a 4-cycle (9-12): each maximal
-- clique once, a self-loop no part of one, and an isolated node a maximal
-- clique of one (no node extends it).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'V387', ARRAY['V387'], '{}' FROM generate_series(1, 12) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT row_number() OVER (), a, b, 'V387R', '{}'
  FROM (VALUES (1, 2), (1, 3), (1, 4), (2, 3), (2, 4), (3, 4), (4, 5), (4, 6), (5, 6),
               (6, 7), (7, 7), (9, 10), (10, 11), (11, 12), (12, 9)) AS e(a, b);
SELECT array(SELECT v FROM unnest(vertices) AS v ORDER BY v) AS clique
  FROM pdb_find_cliques()
 ORDER BY 1;
SELECT pdb_maximum_clique_size() AS clique_number;
-- Over a subset of the nodes.
SELECT array(SELECT v FROM unnest(vertices) AS v ORDER BY v) AS clique
  FROM pdb_find_cliques(ARRAY[4, 5, 6, 7])
 ORDER BY 1;
DELETE FROM pdb_edges WHERE edge_type = 'V387R';
DELETE FROM pdb_nodes WHERE node_type = 'V387';

-- Twelve seeded graphs of 7 to 11 nodes, each in its own block of node
-- ids (seed * 100 + i), against a reference: every subset of a block's
-- nodes, as a bit mask, that is a clique no other node of the block
-- extends.  An isolated node is a maximal clique of one.  Each block's
-- relationships are a fixed function of the seed (about half the pairs),
-- with a self-loop in odd seeds and an isolated node in every third.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT s * 100 + i, 'V387', ARRAY['V387'], '{}'
  FROM generate_series(1, 12) AS s,
       generate_series(1, 7 + s % 5 + CASE WHEN s % 3 = 0 THEN 1 ELSE 0 END) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT row_number() OVER (), s * 100 + i, s * 100 + j, 'V387R', '{}'
  FROM generate_series(1, 12) AS s,
       generate_series(1, 7 + s % 5) AS i,
       generate_series(1, 7 + s % 5) AS j
 WHERE (i < j AND (i * 37 + j * 101 + s * 53) % 10 < 5)
    OR (i = j AND i = 1 AND s % 2 = 1);
-- The maximal cliques among a set of nodes, by enumeration.
CREATE FUNCTION pg_temp.v387_reference(ids int[]) RETURNS SETOF text
LANGUAGE sql AS $$
    WITH v AS (SELECT row_number() OVER (ORDER BY id)::int - 1 AS k, id
                 FROM unnest(ids) AS id),
    adj AS (SELECT a.k AS ka, b.k AS kb
              FROM pdb_edges e
              JOIN v a ON a.id = e.from_node
              JOIN v b ON b.id = e.to_node
             WHERE a.k <> b.k
            UNION
            SELECT b.k, a.k
              FROM pdb_edges e
              JOIN v a ON a.id = e.from_node
              JOIN v b ON b.id = e.to_node
             WHERE a.k <> b.k),
    masks AS (SELECT m FROM generate_series(1, (1 << cardinality(ids)) - 1) AS m),
    cliques AS (
        SELECT m FROM masks
         WHERE NOT EXISTS (
            SELECT 1 FROM v x, v y
             WHERE x.k < y.k AND (m >> x.k) & 1 = 1 AND (m >> y.k) & 1 = 1
               AND NOT EXISTS (SELECT 1 FROM adj WHERE ka = x.k AND kb = y.k)))
    SELECT array(SELECT id FROM v WHERE (m >> k) & 1 = 1 ORDER BY id)::text
      FROM cliques
     WHERE NOT EXISTS (
        SELECT 1 FROM v z
         WHERE (m >> z.k) & 1 = 0
           AND NOT EXISTS (
            SELECT 1 FROM v w
             WHERE (m >> w.k) & 1 = 1
               AND NOT EXISTS (SELECT 1 FROM adj WHERE ka = z.k AND kb = w.k)))
$$;
WITH blocks AS (
    SELECT s, array_agg(node_id::int ORDER BY node_id) AS ids
      FROM pdb_nodes, generate_series(1, 12) AS s
     WHERE node_type = 'V387' AND node_id / 100 = s
     GROUP BY s)
SELECT s AS seed, cardinality(ids) AS nodes,
       (SELECT count(*) FROM pg_temp.v387_reference(ids)) AS maximal_cliques,
       (SELECT string_agg(c, ' ' ORDER BY c)
          FROM (SELECT array(SELECT x FROM unnest(vertices) AS x ORDER BY x)::text AS c
                  FROM pdb_find_cliques(ids)) q)
       = (SELECT string_agg(c, ' ' ORDER BY c) FROM pg_temp.v387_reference(ids) AS c)
         AS same_as_reference,
       pdb_maximum_clique_size(ids)
       = (SELECT max(cardinality(c::int[])) FROM pg_temp.v387_reference(ids) AS c)
         AS same_clique_number
  FROM blocks
 ORDER BY s;
DELETE FROM pdb_edges WHERE edge_type = 'V387R';
DELETE FROM pdb_nodes WHERE node_type = 'V387';


-- Hyperedges are maximal cliques of any size: two disjoint 21-cliques give
-- two hyperedges of 21, each its own clique's members.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT b * 100 + i, 'V387', ARRAY['V387'], '{}'
  FROM generate_series(1, 2) AS b, generate_series(1, 21) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT row_number() OVER (), b * 100 + i, b * 100 + j, 'V387H', '{}'
  FROM generate_series(1, 2) AS b, generate_series(1, 21) AS i, generate_series(1, 21) AS j
 WHERE i < j;
SELECT hyperedge_size, count(*) AS members, count(DISTINCT node_id / 100) AS cliques_drawn_from
  FROM pdb_hyperedge_detect(21)
 GROUP BY hyperedge_id, hyperedge_size
 ORDER BY 1, 2, 3;
DELETE FROM pdb_edges WHERE edge_type = 'V387H';
DELETE FROM pdb_nodes WHERE node_type = 'V387';

-- ====================================================================
-- Clique enumerations answer from every clique, or say they could not
-- ====================================================================
-- A complete 9-partite graph with parts of 3 (nodes 1-27, part i % 9) has
-- 3^9 = 19,683 maximal cliques of 9; a K10 (101-110) beside it is the
-- largest clique.  The clique number is 10 whatever the number of smaller
-- maximal cliques; the listing stops at its max_cliques with a NOTICE; the
-- hyperedges are every maximal clique; each node of the 9-partite graph is
-- in C(8, 3) * 3^3 = 1,512 of its 10,206 4-cliques.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'V407', ARRAY['V407'], '{}'::jsonb FROM generate_series(1, 27) AS i
UNION ALL SELECT 100 + i, 'V407', ARRAY['V407'], '{}'::jsonb FROM generate_series(1, 10) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT row_number() OVER (), a, b, 'V407R', '{}' FROM (
  SELECT i AS a, j AS b FROM generate_series(1, 27) i, generate_series(1, 27) j
   WHERE i < j AND i % 9 <> j % 9
  UNION ALL
  SELECT 100 + i, 100 + j FROM generate_series(1, 10) i, generate_series(1, 10) j WHERE i < j) e;
SELECT pdb_maximum_clique_size() AS clique_number,
       pdb_maximum_clique_size(ARRAY(SELECT generate_series(1, 27))) AS clique_number_of_the_parts;
SELECT count(*) AS listed FROM pdb_find_cliques(NULL, 5);
SELECT count(*) AS maximal_cliques, max(cardinality(vertices)) AS largest
  FROM pdb_find_cliques(NULL, 100000);
SELECT count(DISTINCT hyperedge_id) AS hyperedges, max(hyperedge_size) AS largest
  FROM pdb_hyperedge_detect(9);
SELECT count(DISTINCT community_id) AS communities, sum(num_cliques_in) AS memberships,
       min(num_cliques_in) AS fewest, max(num_cliques_in) AS most
  FROM pdb_clique_percolation(4) WHERE node_id < 100;
DELETE FROM pdb_edges WHERE edge_type = 'V407R';
DELETE FROM pdb_nodes WHERE node_type = 'V407';
-- A triangle among five disjoint pairs: 3.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'V407', ARRAY['V407'], '{}'::jsonb FROM generate_series(1, 13) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT row_number() OVER (), a, b, 'V407R', '{}'
  FROM (VALUES (1, 2), (3, 4), (5, 6), (7, 8), (9, 10), (11, 12), (12, 13), (11, 13)) AS e(a, b);
SELECT pdb_maximum_clique_size() AS clique_number;
DELETE FROM pdb_edges WHERE edge_type = 'V407R';
DELETE FROM pdb_nodes WHERE node_type = 'V407';

-- ====================================================================
-- Hypergraph degree counts the hyperedges the detection lists
-- ====================================================================
-- A hyperedge is a maximal clique of the undirected simple graph with at
-- least min_size members.  pdb_hypergraph_degree(k) is, per node, the
-- grouped count of pdb_hyperedge_detect(k) with the largest and mean size;
-- every node has a row, degree 0 when it is in none.  The graph: cliques
-- of 3 to 7 and of 10 (1-3, 11-14, 21-25, 31-36, 41-47, 101-110); two
-- 5-cliques sharing 54 and 55; a 6-clique and a 4-clique sharing 65 and
-- 66; two triangles sharing 72-73; and no clique at all among 81-87: a
-- path, an isolated node, a self-relationship and a pair both ways and
-- twice over.  The 5-clique is written in both directions: direction
-- collapses.  Checked on the SQL path, then on the store path after a
-- build (no table scanned), then with only 81-87 left.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'HyperK', ARRAY['HyperK'], '{}'::jsonb
  FROM (SELECT generate_series(1, 3) UNION ALL SELECT generate_series(11, 14)
        UNION ALL SELECT generate_series(21, 25) UNION ALL SELECT generate_series(31, 36)
        UNION ALL SELECT generate_series(41, 47) UNION ALL SELECT generate_series(51, 58)
        UNION ALL SELECT generate_series(61, 68) UNION ALL SELECT generate_series(71, 74)
        UNION ALL SELECT generate_series(81, 87) UNION ALL SELECT generate_series(101, 110)) AS v(i);
SELECT count(pdb_create_edge(a, b, 'HyperR', '{}'::jsonb)) AS hyper_edges
  FROM (SELECT i AS a, j AS b
          FROM (VALUES (1, 3), (11, 14), (21, 25), (31, 36), (41, 47), (51, 55), (54, 58),
                       (61, 66), (65, 68), (101, 110)) AS c(lo, hi),
               generate_series(c.lo, c.hi) AS i, generate_series(c.lo, c.hi) AS j
         WHERE i < j AND NOT (c.lo = 54 AND i = 54 AND j = 55) AND NOT (c.lo = 65 AND i = 65 AND j = 66)
        UNION ALL SELECT j, i FROM generate_series(21, 25) AS i, generate_series(21, 25) AS j WHERE i < j
        UNION ALL VALUES (71, 72), (71, 73), (72, 73), (72, 74), (73, 74),
                         (81, 82), (82, 83), (85, 85), (86, 87), (87, 86), (86, 87)) AS e;
CREATE TEMP VIEW hyper_agree AS
SELECT k,
       (SELECT string_agg(node_id || ':' || hyperdegree || '/' || max_hyperedge_size || '/'
                          || round(avg_hyperedge_size::numeric, 2), ' ' ORDER BY node_id)
          FROM pdb_hypergraph_degree(k) WHERE hyperdegree > 0) AS degree,
       (SELECT string_agg(node_id || ':' || c || '/' || mx || '/' || round(av, 2), ' ' ORDER BY node_id)
          FROM (SELECT node_id, count(*) AS c, max(hyperedge_size) AS mx, avg(hyperedge_size) AS av
                  FROM pdb_hyperedge_detect(k) GROUP BY node_id) q) AS grouped_detect,
       (SELECT count(*) FROM pdb_hypergraph_degree(k) WHERE hyperdegree > 0) AS members,
       (SELECT sum(hyperdegree) FROM pdb_hypergraph_degree(k)) AS memberships,
       (SELECT string_agg(node_id::text, ',' ORDER BY node_id)
          FROM pdb_hypergraph_degree(k) WHERE hyperdegree > 1) AS in_two,
       (SELECT count(*) FROM pdb_hypergraph_degree(k)) AS degree_rows,
       (SELECT count(*) FROM pdb_hypergraph_degree(k)
         WHERE hyperdegree = 0 AND (max_hyperedge_size <> 0 OR avg_hyperedge_size <> 0)) AS zero_rows_with_sizes
  FROM generate_series(2, 11) AS k;
CREATE TEMP TABLE hyper_paths (path text, k int, degree text, grouped_detect text);
SELECT pdb_tam_node_scans() AS hyper_n0 \gset
INSERT INTO hyper_paths SELECT 'sql', k, degree, grouped_detect FROM hyper_agree;
SELECT pdb_tam_node_scans() - :hyper_n0 > 0 AS sql_path_scanned_nodes;
-- By hand: 2 adds the pairs 81-82, 82-83 and 86-87; 3 drops them; 4 the
-- triangles; 5 the 4-cliques; 6 the 5-cliques; 7 the 6-cliques; 8 the
-- 7-clique; 11 the 10-clique.
SELECT k, members, memberships, in_two,
       degree IS NOT DISTINCT FROM grouped_detect AS degree_is_grouped_detect,
       degree_rows = (SELECT count(*) FROM pdb_nodes) AS every_node, zero_rows_with_sizes
  FROM hyper_agree ORDER BY k;
SELECT public.test_store_build() IS NOT NULL AS hyper_built;
SELECT pdb_tam_node_scans() AS hyper_n0, pdb_tam_topology_scans() AS hyper_t0 \gset
INSERT INTO hyper_paths SELECT 'store', k, degree, grouped_detect FROM hyper_agree;
SELECT pdb_tam_node_scans() - :hyper_n0 AS store_path_node_scans,
       pdb_tam_topology_scans() - :hyper_t0 AS store_path_relationship_scans;
SELECT s.k, t.degree IS NOT DISTINCT FROM t.grouped_detect AS degree_is_grouped_detect,
       s.degree IS NOT DISTINCT FROM t.degree AND s.grouped_detect IS NOT DISTINCT FROM t.grouped_detect
           AS same_on_both_paths
  FROM hyper_paths s JOIN hyper_paths t ON t.k = s.k AND t.path = 'store'
 WHERE s.path = 'sql' ORDER BY s.k;
-- The minimum has no upper clamp: 11 lists nothing here, where the
-- largest clique is 10.
SELECT (SELECT count(*) FROM pdb_hyperedge_detect(10)) AS members_at_10,
       (SELECT count(*) FROM pdb_hyperedge_detect(11)) AS members_at_11,
       (SELECT count(*) FROM pdb_hypergraph_degree(11) WHERE hyperdegree > 0) AS degrees_at_11;
-- No clique: only 81-87 left; every degree 0, nothing detected.
DELETE FROM pdb_edges WHERE edge_type = 'HyperR' AND from_node NOT BETWEEN 81 AND 87;
DELETE FROM pdb_nodes WHERE node_type = 'HyperK' AND node_id NOT BETWEEN 81 AND 87;
SELECT k, members, memberships, degree, grouped_detect,
       degree_rows = (SELECT count(*) FROM pdb_nodes) AS every_node, zero_rows_with_sizes
  FROM hyper_agree WHERE k BETWEEN 3 AND 7 ORDER BY k;
DROP VIEW hyper_agree;
DROP TABLE hyper_paths;
DELETE FROM pdb_edges WHERE edge_type = 'HyperR';
DELETE FROM pdb_nodes WHERE node_type = 'HyperK';

-- ==============================================================================
-- Store and SQL paths agree (parity)
-- ==============================================================================
-- Every whole-graph function with a store path gives the same rows on its
-- SQL path: computed once with no store (the SQL path), once after a build
-- (the store path, no table scanned), compared to 6 decimals in the order
-- returned.  Semantics: PageRank on the GDS scale (score_0 = 1, score =
-- (1 - d) + d * sum of score(u) / outdeg(u) over relationships u -> v, no
-- redistribution from a node with no outgoing relationship); betweenness
-- (unnormalised Brandes) and closeness (reachable / sum of distances, 0
-- reaching none) over directed shortest paths; triangles and clustering
-- over the undirected simple graph (direction and parallel relationships
-- collapse, self-relationships ignored); equal scores by node id.
-- scripts/check-store-parity.sh holds every store fast path to a case here.
CREATE TEMP TABLE parity_start (start_node int);
INSERT INTO parity_start VALUES (10);
CREATE TEMP VIEW parity_rows AS
SELECT 'pdb_pagerank' AS fn,
       (SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 6), ' ' ORDER BY o)
          FROM pdb_pagerank(0.85, 20, 0) WITH ORDINALITY AS t(node_id, pagerank_score, o)) AS answer
UNION ALL
SELECT 'pdb_betweenness_centrality',
       (SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 6), ' ' ORDER BY o)
          FROM pdb_betweenness_centrality(0, 0) WITH ORDINALITY AS t(node_id, centrality_score, o))
UNION ALL
SELECT 'pdb_closeness_centrality',
       (SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 6), ' ' ORDER BY o)
          FROM pdb_closeness_centrality(0) WITH ORDINALITY AS t(node_id, centrality_score, o))
UNION ALL
SELECT 'pdb_triangle_count_typed', pdb_triangle_count_typed('P413R', true)::text
UNION ALL
SELECT 'pdb_node_triangle_count',
       (SELECT string_agg(node_id || ':' || triangle_count, ' ' ORDER BY o)
          FROM pdb_node_triangle_count(true, 0) WITH ORDINALITY AS t(node_id, triangle_count, o))
UNION ALL
SELECT 'pdb_clustering_coefficient',
       (SELECT string_agg(node_id || ':' || round(c::numeric, 6), ' ' ORDER BY o)
          FROM pdb_clustering_coefficient(true, 0) WITH ORDINALITY AS t(node_id, c, o))
UNION ALL
SELECT 'pdb_global_clustering_coefficient',
       round(pdb_global_clustering_coefficient(true)::numeric, 6)::text
UNION ALL
SELECT 'pdb_hyperedge_detect',
       (SELECT string_agg(hyperedge_id || ':' || node_id || ':' || hyperedge_size, ' ' ORDER BY o)
          FROM pdb_hyperedge_detect(2) WITH ORDINALITY AS t(hyperedge_id, node_id, hyperedge_size, o))
UNION ALL
SELECT 'pdb_hypergraph_degree',
       (SELECT string_agg(node_id || ':' || hyperdegree || '/' || max_hyperedge_size || '/'
                          || round(avg_hyperedge_size::numeric, 6), ' ' ORDER BY o)
          FROM pdb_hypergraph_degree(2) WITH ORDINALITY AS t(node_id, hyperdegree, max_hyperedge_size,
                                                             avg_hyperedge_size, o))
UNION ALL
SELECT 'pdb_graph_store_pagerank',
       (SELECT string_agg(node_id || ':' || round(pagerank::numeric, 6), ' ' ORDER BY o)
          FROM pdb_graph_store_pagerank(0.85, 20, 0) WITH ORDINALITY AS t(node_id, pagerank, o))
UNION ALL
SELECT 'pdb_graph_store_bfs',
       (SELECT array_agg(n ORDER BY n)::text FROM unnest(pdb_graph_store_bfs(
            (SELECT start_node FROM parity_start), 3)) AS n);
-- An independent PageRank: the formula above, iterated in PL/pgSQL --
-- exactly `iterations` steps, or fewer once no score moves by 0.0001.
CREATE FUNCTION pg_temp.parity_pagerank(d float8, iterations int)
RETURNS TABLE (node_id bigint, score float8) LANGUAGE plpgsql AS $$
DECLARE k int; moved float8;
BEGIN
    PERFORM set_config('client_min_messages', 'warning', true);
    DROP TABLE IF EXISTS pr_cur, pr_out;
    CREATE TEMP TABLE pr_cur AS SELECT n.node_id, 1.0::float8 AS score FROM pdb_nodes n;
    CREATE TEMP TABLE pr_out AS SELECT from_node, count(*) AS outdeg FROM pdb_edges GROUP BY from_node;
    FOR k IN 1 .. iterations LOOP
        CREATE TEMP TABLE pr_next AS
        SELECT n.node_id, (1 - d) + d * coalesce(sum(c.score / o.outdeg), 0) AS score
          FROM pdb_nodes n
          LEFT JOIN pdb_edges e ON e.to_node = n.node_id
          LEFT JOIN pr_cur c ON c.node_id = e.from_node
          LEFT JOIN pr_out o ON o.from_node = e.from_node
         GROUP BY n.node_id;
        SELECT max(abs(x.score - c.score)) INTO moved FROM pr_next x JOIN pr_cur c USING (node_id);
        DROP TABLE pr_cur;
        ALTER TABLE pr_next RENAME TO pr_cur;
        EXIT WHEN moved < 0.0001;
    END LOOP;
    RETURN QUERY SELECT c.node_id, c.score FROM pr_cur c;
END $$;
CREATE TEMP TABLE parity_cases (graph text, fn text, sql_answer text, store_answer text);

-- Graph 1: nodes 10..14; 10->11, 11->12, 12->10, 12->13, 13->11, 13->14.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'P413', ARRAY['P413'] FROM generate_series(10, 14) AS i;
SELECT count(pdb_create_edge(a, b, 'P413R', '{}'::jsonb)) AS p413_graph1
  FROM (VALUES (10, 11), (11, 12), (12, 10), (12, 13), (13, 11), (13, 14)) AS v(a, b);
INSERT INTO parity_cases (graph, fn, sql_answer) SELECT 'graph 1', fn, answer FROM parity_rows;
SELECT public.test_store_build() IS NOT NULL AS p413_built;
SELECT pdb_tam_node_scans() AS p413_n0, pdb_tam_topology_scans() AS p413_t0 \gset
UPDATE parity_cases p SET store_answer = r.answer FROM parity_rows r
 WHERE p.graph = 'graph 1' AND p.fn = r.fn;
SELECT pdb_tam_node_scans() - :p413_n0 AS store_path_node_scans,
       pdb_tam_topology_scans() - :p413_t0 AS store_path_relationship_scans;
SELECT fn, sql_answer, sql_answer IS NOT DISTINCT FROM store_answer AS same_on_both_paths
  FROM parity_cases WHERE graph = 'graph 1' ORDER BY fn;
-- The hand-computed answers: betweenness and closeness exact; PageRank as
-- the independent PL/pgSQL iteration gives it.
SELECT (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 1' AND fn = 'pdb_betweenness_centrality')
     = '12:6.000000 11:5.000000 13:3.500000 10:0.500000 14:0.000000' AS betweenness_by_hand,
       (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 1' AND fn = 'pdb_closeness_centrality')
     = '12:0.666667 13:0.571429 11:0.500000 10:0.400000 14:0.000000' AS closeness_by_hand,
       (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 1' AND fn = 'pdb_triangle_count_typed') = '2'
           AS triangles_by_hand,
       (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 1' AND fn = 'pdb_clustering_coefficient')
     = '10:1.000000 11:0.666667 12:0.666667 13:0.333333 14:0.000000' AS clustering_by_hand,
       (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 1' AND fn = 'pdb_global_clustering_coefficient')
     = '0.533333' AS global_clustering_by_hand,
       (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 1' AND fn = 'pdb_pagerank')
     = (SELECT string_agg(node_id || ':' || round(score::numeric, 6), ' ' ORDER BY score DESC, node_id)
          FROM pg_temp.parity_pagerank(0.85, 20)) AS pagerank_by_independent_iteration;

-- Graph 2: a pair both ways (20 <-> 21) in a triangle with 22, a dangling
-- end (22 -> 23), an isolated node (24), a self-relationship (25 -> 25,
-- 25 -> 20), parallel relationships (26 -> 27 twice).
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
UPDATE parity_start SET start_node = 20;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'P413', ARRAY['P413'] FROM generate_series(20, 27) AS i;
SELECT count(pdb_create_edge(a, b, 'P413R', '{}'::jsonb)) AS p413_graph2
  FROM (VALUES (20, 21), (21, 20), (21, 22), (22, 20), (22, 23), (25, 25), (25, 20),
               (26, 27), (26, 27)) AS v(a, b);
INSERT INTO parity_cases (graph, fn, sql_answer) SELECT 'graph 2', fn, answer FROM parity_rows;
SELECT public.test_store_build() IS NOT NULL AS p413_built;
SELECT pdb_tam_node_scans() AS p413_n0, pdb_tam_topology_scans() AS p413_t0 \gset
UPDATE parity_cases p SET store_answer = r.answer FROM parity_rows r
 WHERE p.graph = 'graph 2' AND p.fn = r.fn;
SELECT pdb_tam_node_scans() - :p413_n0 AS store_path_node_scans,
       pdb_tam_topology_scans() - :p413_t0 AS store_path_relationship_scans;
SELECT fn, sql_answer, sql_answer IS NOT DISTINCT FROM store_answer AS same_on_both_paths
  FROM parity_cases WHERE graph = 'graph 2' ORDER BY fn;
SELECT (SELECT sql_answer FROM parity_cases WHERE graph = 'graph 2' AND fn = 'pdb_pagerank')
     = (SELECT string_agg(node_id || ':' || round(score::numeric, 6), ' ' ORDER BY score DESC, node_id)
          FROM pg_temp.parity_pagerank(0.85, 20)) AS pagerank_by_independent_iteration;

-- max_iterations is honoured exactly on both paths, at any size: on 4000
-- nodes, 10 iterations give the independent iteration's 10 steps, and
-- differ from 5.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'P413', ARRAY['P413'] FROM generate_series(1, 4000) AS i;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT i, 1 + (i * 7 + 1) % 4000, 'P413R' FROM generate_series(1, 4000) AS i
UNION ALL
SELECT i, 1 + (i * 13 + 5) % 4000, 'P413R' FROM generate_series(1, 4000, 3) AS i;
CREATE TEMP TABLE pr_big (path text, iterations int, answer text);
INSERT INTO pr_big
SELECT 'sql', it, (SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 6), ' ' ORDER BY node_id)
                     FROM pdb_pagerank(0.85, it, 0))
  FROM unnest(ARRAY[5, 10]) AS it;
INSERT INTO pr_big
SELECT 'independent', it, (SELECT string_agg(node_id || ':' || round(score::numeric, 6), ' ' ORDER BY node_id)
                             FROM pg_temp.parity_pagerank(0.85, it))
  FROM unnest(ARRAY[5, 10]) AS it;
SELECT public.test_store_build() IS NOT NULL AS p413_big_built;
SELECT pdb_tam_node_scans() AS p413_n0 \gset
INSERT INTO pr_big
SELECT 'store', it, (SELECT string_agg(node_id || ':' || round(pagerank_score::numeric, 6), ' ' ORDER BY node_id)
                       FROM pdb_pagerank(0.85, it, 0))
  FROM unnest(ARRAY[5, 10]) AS it;
SELECT pdb_tam_node_scans() - :p413_n0 AS store_path_node_scans;
SELECT it AS iterations,
       (SELECT answer FROM pr_big WHERE path = 'sql' AND iterations = it)
     = (SELECT answer FROM pr_big WHERE path = 'independent' AND iterations = it) AS sql_as_independent,
       (SELECT answer FROM pr_big WHERE path = 'store' AND iterations = it)
     = (SELECT answer FROM pr_big WHERE path = 'independent' AND iterations = it) AS store_as_independent
  FROM unnest(ARRAY[5, 10]) AS it ORDER BY it;
SELECT (SELECT answer FROM pr_big WHERE path = 'sql' AND iterations = 10)
    <> (SELECT answer FROM pr_big WHERE path = 'sql' AND iterations = 5) AS ten_differs_from_five;
DROP TABLE pr_big;

-- A sampled betweenness picks its sources alike on both paths: the store's
-- sampler over the nodes in id order, the scores scaled by nodes / samples,
-- and the SQL path samples and scales the same way.  The SQL path is a named
-- graph holding the same nodes and relationships; the nodes go in out of id
-- order.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 9800000 + (g * 37) % 61, 'W512B', ARRAY['W512B'] FROM generate_series(1, 60) AS g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9800000 + g, 9800000 + (g * 37) % 61, 9800000 + (g * 37 + 11 + g % 5) % 61, 'W512B'
  FROM generate_series(1, 240) AS g
 WHERE (g * 37 + 11 + g % 5) % 61 <> 0 AND (g * 37) % 61 <> 0;
SELECT public.test_store_build() IS NOT NULL AS w512_built;
SELECT pdb_create_graph('w512all') > 1 AS w512_graph_created;
INSERT INTO pdb_node_graphs (node_id, graph_id)
SELECT node_id, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w512all') FROM pdb_nodes;
INSERT INTO pdb_edge_scope (edge_id, graph_id)
SELECT edge_id, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w512all') FROM pdb_edges_topology;
CREATE TEMP TABLE w512_bc (path text, samples int, answer text);
SELECT pdb_tam_topology_scans() AS w512_t0 \gset
INSERT INTO w512_bc
SELECT 'store', s, (SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 6), ' '
                                      ORDER BY centrality_score DESC, node_id)
                      FROM pdb_betweenness_centrality(8, s))
  FROM unnest(ARRAY[10, 0]) AS s;
SELECT pdb_tam_topology_scans() - :w512_t0 AS store_path_relationship_scans;
SET plexaridb.current_graph = 'w512all';
INSERT INTO w512_bc
SELECT 'sql', s, (SELECT string_agg(node_id || ':' || round(centrality_score::numeric, 6), ' '
                                    ORDER BY centrality_score DESC, node_id)
                    FROM pdb_betweenness_centrality(8, s))
  FROM unnest(ARRAY[10, 0]) AS s;
RESET plexaridb.current_graph;
SELECT s AS samples,
       (SELECT answer FROM w512_bc WHERE path = 'sql' AND samples = s)
     = (SELECT answer FROM w512_bc WHERE path = 'store' AND samples = s) AS same_on_both_paths
  FROM unnest(ARRAY[10, 0]) AS s ORDER BY s;
SELECT (SELECT answer FROM w512_bc WHERE path = 'sql' AND samples = 10)
    <> (SELECT answer FROM w512_bc WHERE path = 'sql' AND samples = 0) AS sampled_differs_from_full;
DROP TABLE w512_bc;
SELECT pdb_drop_graph('w512all', true) IS NOT NULL AS w512_graph_dropped;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'P413', ARRAY['P413'] FROM generate_series(20, 27) AS i;
SELECT count(pdb_create_edge(a, b, 'P413R', '{}'::jsonb)) AS p413_graph2_again
  FROM (VALUES (20, 21), (21, 20), (21, 22), (22, 20), (22, 23), (25, 25), (25, 20),
               (26, 27), (26, 27)) AS v(a, b);
SELECT public.test_store_build() IS NOT NULL AS p413_rebuilt;

-- The store-level functions after a write since the build answer for the
-- snapshot: the new node is there, as pdb_pagerank and the SQL BFS see it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (28, 'P413', ARRAY['P413']);
SELECT count(pdb_create_edge(20, 28, 'P413R', '{}'::jsonb)) AS p413_written;
SELECT (SELECT answer FROM parity_rows WHERE fn = 'pdb_graph_store_pagerank')
     = (SELECT answer FROM parity_rows WHERE fn = 'pdb_pagerank') AS store_pagerank_as_pdb_pagerank,
       28 = ANY (pdb_graph_store_bfs(20, 1)) AS store_bfs_sees_the_write,
       (SELECT array_agg(n ORDER BY n) FROM unnest(pdb_graph_store_bfs(20, 3)) n)
     = (SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(20, 3, 'both')) n) AS store_bfs_as_sql_bfs;
DROP VIEW parity_rows;
DROP TABLE parity_cases;
DROP TABLE parity_start;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- An array argument with a NULL element is refused: a NULL has no slot in
-- the array's data, so reading by the dimensions' count would run past it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'Q31', ARRAY['Q31'] FROM generate_series(31001, 31003) i;
SELECT * FROM pdb_eigenvector_centrality(ARRAY[31001, NULL, 31003]::bigint[]);
SELECT * FROM pdb_dijkstra(31001, ARRAY[31001, NULL]::bigint[]);
SELECT pdb_cosine_similarity(ARRAY[1, NULL, 3]::real[], ARRAY[1, 2, 3]::real[]);
SELECT round(pdb_cosine_similarity(ARRAY[1, 0]::real[], ARRAY[1, 0]::real[])::numeric, 6) AS cosine_without_nulls;
DELETE FROM pdb_nodes WHERE node_type = 'Q31';

-- The path search reaches past 1000 nodes: the target hangs off the
-- 1500th leaf of a star, which a fixed 1000-entry queue would drop.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'Q32', ARRAY['Q32'] FROM generate_series(32000, 33500) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (33999, 'Q32', ARRAY['Q32']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight)
SELECT 320000 + i, 32000, 32000 + i, 'Q32R', 1.0 FROM generate_series(1, 1500) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight)
VALUES (329999, 33500, 33999, 'Q32R', 1.0);
SELECT pdb_find_shortest_path(32000, 33999) AS past_a_thousand;

-- pdb_shortest_path_auto honours the direction: the BFS it delegates to
-- follows outgoing edges only, so another direction goes to Dijkstra.
SELECT algorithm, array_agg(node_id ORDER BY step) AS path
FROM pdb_shortest_path_auto(33999, 32000, 'both') GROUP BY algorithm;
SELECT algorithm, array_agg(node_id ORDER BY step) AS path
FROM pdb_shortest_path_auto(33999, 32000, 'incoming') GROUP BY algorithm;
SELECT count(*) AS outgoing_backwards FROM pdb_shortest_path_auto(33999, 32000, 'outgoing');
SELECT algorithm, array_agg(node_id ORDER BY step) AS path
FROM pdb_shortest_path_auto(32000, 33999, 'outgoing') GROUP BY algorithm;

-- Weighted, with coordinates at both ends: A* for 'both'.
UPDATE pdb_edges SET weight = 2.0 WHERE edge_id IN (321500, 329999);
UPDATE pdb_nodes SET properties = '{"x": 0, "y": 0}' WHERE node_id = 32000;
UPDATE pdb_nodes SET properties = '{"x": 1, "y": 1}' WHERE node_id = 33999;
SELECT algorithm, array_agg(node_id ORDER BY step) AS path, max(distance) AS cost
FROM pdb_shortest_path_auto(32000, 33999, 'both') GROUP BY algorithm;
DELETE FROM pdb_edges WHERE edge_type = 'Q32R';
DELETE FROM pdb_nodes WHERE node_type = 'Q32';

SELECT 'plexaridb_algorithms tests completed' as status;

-- Greedy matching and greedy edge coloring on graphs that reach their
-- bounds.  A matching can hold every edge when no two edges share a node,
-- so 200 separate edges give 200 pairs.  A greedy edge coloring of a
-- complete graph can need more than max_degree + 2 colors; pdb_chromatic_index
-- reports the same greedy count that pdb_edge_coloring's colors reach, and
-- no two edges that share a node get one color.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT count(*) AS bound_nodes FROM (SELECT pdb_create_node(g, 'BoundM', '{}'::jsonb) FROM generate_series(952001, 952400) g) s;
SELECT count(*) AS bound_edges FROM (SELECT pdb_create_edge(951999 + 2 * g, 952000 + 2 * g, 'BOUNDM', '{}'::jsonb) FROM generate_series(1, 200) g) s;
SELECT count(*) AS matched_pairs FROM pdb_max_matching();
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT count(*) AS bound_nodes FROM (SELECT pdb_create_node(g, 'BoundK', '{}'::jsonb) FROM generate_series(953001, 953020) g) s;
SELECT count(*) AS bound_edges FROM (SELECT pdb_create_edge(a, b, 'BOUNDK', '{}'::jsonb)
    FROM generate_series(953001, 953020) a, generate_series(953001, 953020) b WHERE a < b) s;
SELECT ci.chromatic_index = ec.max_color AS greedy_counts_agree,
       ec.max_color <= 2 * ci.max_degree - 1 AS within_greedy_bound
FROM pdb_chromatic_index() ci, (SELECT max(color) AS max_color FROM pdb_edge_coloring()) ec;
SELECT count(*) AS same_color_at_a_node
FROM pdb_edge_coloring() x JOIN pdb_edge_coloring() y
  ON x.color = y.color AND (x.from_node, x.to_node) < (y.from_node, y.to_node)
 AND (x.from_node IN (y.from_node, y.to_node) OR x.to_node IN (y.from_node, y.to_node));
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- A dense n-by-n matrix past the allocation limit is refused before the
-- work starts.  At 65,536 nodes an int n * n wraps to 0, which would
-- allocate a 0-byte chunk to write past; the size is computed in Size and
-- refused with the algorithm's name and the node count.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'Dense578', ARRAY['Dense578'], '{}'::jsonb FROM generate_series(578000001, 578065536) g;
SELECT count(*) AS dense_edges FROM (SELECT pdb_create_edge(578000001, 578000002, 'DENSE578', '{}'::jsonb)) s;
SELECT count(*) FROM pdb_dice_similarity();
SELECT count(*) FROM pdb_biconnected_components();
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Louvain and Leiden on small graphs with a known best partition.  Each
-- answer is written as its communities, members listed by their offset
-- from 591000, so the community numbering does not matter.  The expected
-- partitions are NetworkX's louvain_communities on the same graphs, which
-- reach the modularity optimum there:
--   two disjoint pairs           {0,1} {2,3}             (modularity 0.5)
--   two disjoint triangles       {4,5,6} {7,8,9}         (modularity 0.5)
--   a triangle and an isolated   {10,11,12} {13}
--   a pair alone                 {0,1}
--   a pair and two isolated      {0,1} {13} {14}
-- Leiden once returned singletons for a two-node community, and for any
-- graph with fewer edges than nodes.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 591000 + g, 'Comm591', ARRAY['Comm591'], '{}'::jsonb FROM generate_series(0, 14) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT 591000 + a, 591000 + b, 'COMM591'
FROM (VALUES (0, 1), (2, 3), (4, 5), (5, 6), (6, 4), (7, 8), (8, 9), (9, 7),
             (10, 11), (11, 12), (12, 10)) AS e(a, b);
CREATE TEMP TABLE comm591_case (name text, ids int[]);
INSERT INTO comm591_case VALUES
  ('two pairs', ARRAY[0, 1, 2, 3]),
  ('two triangles', ARRAY[4, 5, 6, 7, 8, 9]),
  ('triangle and isolated', ARRAY[10, 11, 12, 13]),
  ('pair alone', ARRAY[0, 1]),
  ('pair and two isolated', ARRAY[0, 1, 13, 14]);
SELECT c.name,
       (SELECT string_agg(m, ' ' ORDER BY m) FROM (
          SELECT '{' || string_agg((node_id - 591000)::text, ',' ORDER BY node_id) || '}' AS m
          FROM pdb_louvain_communities(ARRAY(SELECT 591000 + i FROM unnest(c.ids) i)::bigint[])
          GROUP BY community_id) s) AS louvain,
       (SELECT string_agg(m, ' ' ORDER BY m) FROM (
          SELECT '{' || string_agg((node_id - 591000)::text, ',' ORDER BY node_id) || '}' AS m
          FROM pdb_leiden_communities(ARRAY(SELECT 591000 + i FROM unnest(c.ids) i)::bigint[])
          GROUP BY community_id) s) AS leiden
FROM comm591_case c ORDER BY c.name;
-- The same graph through pdb_gds_run, over a projection of all fifteen
-- nodes: {0,1} {10,11,12} {13} {14} {2,3} {4,5,6} {7,8,9}.
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('comm591',
    '{"Comm591": {}}'::jsonb, '{"COMM591": {}}'::jsonb)) AS comm591_projected;
RESET client_min_messages;
SELECT a.algorithm,
       (SELECT string_agg(m, ' ' ORDER BY m) FROM (
          SELECT '{' || string_agg(((r->>'nodeId')::bigint - 591000)::text, ','
                                   ORDER BY (r->>'nodeId')::bigint) || '}' AS m
          FROM jsonb_array_elements(pdb_gds_run('comm591', a.algorithm, 'stream')->'results') r
          GROUP BY r->>'communityId') s) AS partition
FROM (VALUES ('louvain'), ('leiden')) AS a(algorithm) ORDER BY 1;
SELECT pdb_gds_graph_drop('comm591') IS NOT NULL AS comm591_dropped;
DELETE FROM pdb_edges WHERE edge_type = 'COMM591';
DELETE FROM pdb_nodes WHERE node_type = 'Comm591';
-- A node whose neighbours fill its row: in a triangle with a self-loop on its
-- last node, that node lists its two neighbours and itself, three entries in
-- a row of three.  The algorithms that keep each node's neighbours in a row
-- of n list a self-loop once (it was listed twice, writing past the row).
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 597000 + i, 'Row597', ARRAY['Row597'], '{}' FROM generate_series(1, 3) i;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
    (597001, 597002, 'ROW597'), (597002, 597003, 'ROW597'), (597003, 597001, 'ROW597'),
    (597003, 597003, 'ROW597');
SELECT string_agg(node_id - 597000 || '@' || step, ' ' ORDER BY walk_id, step) AS walks
  FROM pdb_node2vec_walks(1.0, 1.0, 4, 1, 7);
SELECT string_agg(component_id || ':' || (from_node - 597000) || '-' || (to_node - 597000), ' '
                  ORDER BY component_id, from_node, to_node) AS biconnected
  FROM pdb_biconnected_components();
SELECT count(*) AS block_cut_tree_rows FROM pdb_block_cut_tree();
SELECT count(*) AS overlap_rows FROM pdb_overlap_communities(2, 0.5);
SELECT * FROM pdb_is_tree();
DELETE FROM pdb_edges WHERE edge_type = 'ROW597';
DELETE FROM pdb_nodes WHERE node_type = 'Row597';

-- ============================================================================
-- Arguments and graphs at the edges of what an algorithm sizes its arrays for
-- ============================================================================
-- Each call below gives an algorithm a value or a graph that one of its
-- arrays was not sized for.  It answers, or refuses with an error; the server
-- goes on serving.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
-- No node at all: the quality of a core and periphery split is all zeros.
SELECT metric, value FROM pdb_core_periphery_quality() ORDER BY metric;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 598000 + i, 'Arg598', ARRAY['Arg598'], '{}' FROM generate_series(1, 4) i;
-- 1 -> 2 forty times over, each weighing nothing, 2 -> 3 once at the default
-- weight, and node 4 on its own.
INSERT INTO pdb_edges (from_node, to_node, edge_type, weight)
SELECT 598001, 598002, 'ARG598', 0::real FROM generate_series(1, 40) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (598002, 598003, 'ARG598');
-- A count of results is not negative.
SELECT count(*) FROM pdb_link_prediction(-1);
SELECT count(*) AS no_results_asked_for FROM pdb_link_prediction(0);
-- One of the two nodes has no neighbour: no overlap, and a coefficient of 0
-- (NetworkX has no Dice coefficient; 2 * |intersection| / (|N(u)| + |N(v)|)
-- with an empty intersection is 0 by its definition).
SELECT pdb_dice_coefficient(598001, 598004) AS dice_with_an_isolated_node,
       pdb_dice_coefficient(598004, 598001) AS dice_from_an_isolated_node;
-- Repeated relationships between two nodes are one step of a path: the
-- longest path from node 1 reaches node 2 in one step and node 3 in two
-- (NetworkX 3.6.1, dag_longest_path_length on the same MultiDiGraph: 2).
SELECT string_agg((node_id - 598000) || ':' || longest_distance, ' ' ORDER BY node_id) AS longest_paths
  FROM pdb_longest_path_dag(598001);
SELECT string_agg((node_id - 598000) || ':'  || dag_level, ' ' ORDER BY node_id) AS dag_levels
  FROM pdb_dag_levels();
-- Leiden over relationships that weigh nothing: every node is in exactly one
-- community.
SELECT count(*) AS rows, count(DISTINCT node_id) AS nodes
  FROM pdb_leiden_communities(ARRAY[598001, 598002, 598003, 598004]::bigint[]);
-- The iteration count is at least one, and one iteration answers.
SELECT count(*) FROM pdb_leiden_communities(ARRAY[598001, 598002]::bigint[], 1.0, 0.01, 0);
SELECT count(*) FROM pdb_leiden_communities(ARRAY[598001, 598002]::bigint[], 1.0, 0.01, -5);
SELECT count(*) FROM pdb_leiden_communities(ARRAY[598001, 598002]::bigint[], 1.0, 0.01, 2000000000);
SELECT count(*) AS rows, count(DISTINCT node_id) AS nodes
  FROM pdb_leiden_communities(ARRAY[598001, 598002, 598003, 598004]::bigint[], 1.0, 0.01, 1);
DELETE FROM pdb_edges WHERE edge_type = 'ARG598';
DELETE FROM pdb_nodes WHERE node_type = 'Arg598';
-- A relationship that leaves the current graph.  Four nodes in a line belong
-- to a named graph, and the last then leaves it; its relationship stays.
-- The approximate centralities read the three nodes left as a line of three:
-- the middle node lies on the one shortest path between the ends and is one
-- step from each (NetworkX 3.6.1 on path_graph(3): betweenness_centrality
-- with normalized=False 0, 1, 0; closeness_centrality 2/3, 1, 2/3).
SELECT pdb_create_graph('arg598_line') IS NOT NULL AS graph_created;
SET plexaridb.current_graph = 'arg598_line';
SELECT pdb_cypher('CREATE (:Line598 {k: 1})-[:LINE598]->(:Line598 {k: 2})-[:LINE598]->(:Line598 {k: 3})-[:LINE598]->(:Line598 {k: 4})') IS NOT NULL AS line_created;
DELETE FROM pdb_node_graphs
 WHERE node_id = (SELECT node_id FROM pdb_nodes WHERE node_type = 'Line598' AND properties->>'k' = '4');
SELECT string_agg((n.properties->>'k') || ':' || b.approx_betweenness, ' ' ORDER BY n.properties->>'k') AS betweenness
  FROM pdb_approx_betweenness(10, 42) b JOIN pdb_nodes n USING (node_id);
SELECT string_agg((n.properties->>'k') || ':' || round(c.approx_closeness::numeric, 6), ' ' ORDER BY n.properties->>'k') AS closeness
  FROM pdb_approx_closeness(10, 42) c JOIN pdb_nodes n USING (node_id);
RESET plexaridb.current_graph;
DELETE FROM pdb_edges WHERE edge_type = 'LINE598';
DELETE FROM pdb_nodes WHERE node_type = 'Line598';
