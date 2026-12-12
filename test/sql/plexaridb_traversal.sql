-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- PlexariDB Graph Traversal Regression Test
-- ==============================================================================
-- This test validates PlexariDB's graph traversal algorithms including
-- breadth-first search (BFS), depth-first search (DFS), and shortest path with various graph structures and edge cases.
-- ==============================================================================

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ==============================================================================
-- Test Graph Setup - Social Network
-- ==============================================================================

SELECT 'Setting up test graph' as test_description;

-- Create a small social network graph
-- Layer 1: Central user
SELECT pdb_create_node(1, 'user', '{"name": "Alice", "layer": 1}'::jsonb);

-- Layer 2: Direct friends
SELECT pdb_create_node(2, 'user', '{"name": "Bob", "layer": 2}'::jsonb);
SELECT pdb_create_node(3, 'user', '{"name": "Charlie", "layer": 2}'::jsonb);
SELECT pdb_create_node(4, 'user', '{"name": "Diana", "layer": 2}'::jsonb);

-- Layer 3: Friends of friends
SELECT pdb_create_node(5, 'user', '{"name": "Eve", "layer": 3}'::jsonb);
SELECT pdb_create_node(6, 'user', '{"name": "Frank", "layer": 3}'::jsonb);
SELECT pdb_create_node(7, 'user', '{"name": "Grace", "layer": 3}'::jsonb);
SELECT pdb_create_node(8, 'user', '{"name": "Henry", "layer": 3}'::jsonb);

-- Layer 4: Extended network
SELECT pdb_create_node(9, 'user', '{"name": "Ivy", "layer": 4}'::jsonb);
SELECT pdb_create_node(10, 'user', '{"name": "Jack", "layer": 4}'::jsonb);

-- Create edges forming a structured network
-- Layer 1 -> Layer 2
SELECT pdb_create_edge(1, 2, 'knows', '{"strength": 0.9}'::jsonb);
SELECT pdb_create_edge(1, 3, 'knows', '{"strength": 0.8}'::jsonb);
SELECT pdb_create_edge(1, 4, 'knows', '{"strength": 0.85}'::jsonb);

-- Layer 2 -> Layer 3
SELECT pdb_create_edge(2, 5, 'knows', '{"strength": 0.7}'::jsonb);
SELECT pdb_create_edge(2, 6, 'knows', '{"strength": 0.6}'::jsonb);
SELECT pdb_create_edge(3, 7, 'knows', '{"strength": 0.75}'::jsonb);
SELECT pdb_create_edge(4, 8, 'knows', '{"strength": 0.65}'::jsonb);

-- Layer 3 -> Layer 4
SELECT pdb_create_edge(5, 9, 'knows', '{"strength": 0.5}'::jsonb);
SELECT pdb_create_edge(7, 10, 'knows', '{"strength": 0.55}'::jsonb);

-- Some cross-layer connections
SELECT pdb_create_edge(2, 7, 'knows', '{"strength": 0.4}'::jsonb);
SELECT pdb_create_edge(3, 8, 'knows', '{"strength": 0.45}'::jsonb);

-- Bidirectional friendship
SELECT pdb_create_edge(5, 6, 'knows', '{"strength": 0.8}'::jsonb);
SELECT pdb_create_edge(6, 5, 'knows', '{"strength": 0.8}'::jsonb);

SELECT 'Test graph created' as status;
SELECT COUNT(*) as node_count FROM pdb_nodes;
SELECT COUNT(*) as edge_count FROM pdb_edges;

-- ==============================================================================
-- BFS Traversal Tests
-- ==============================================================================

-- Test 1: BFS depth 1
SELECT 'BFS depth 1 from node 1' as test_description;
SELECT pdb_bfs_traversal(1, 1) as bfs_result;

-- Test 2: BFS depth 2
SELECT 'BFS depth 2 from node 1' as test_description;
SELECT pdb_bfs_traversal(1, 2) as bfs_result;

-- Test 3: BFS depth 3
SELECT 'BFS depth 3 from node 1' as test_description;
SELECT pdb_bfs_traversal(1, 3) as bfs_result;

-- Test 4: BFS depth 4 (full reachable graph)
SELECT 'BFS depth 4 from node 1' as test_description;
SELECT pdb_bfs_traversal(1, 4) as bfs_result;

-- Test 5: BFS from different starting node
SELECT 'BFS depth 2 from node 2' as test_description;
SELECT pdb_bfs_traversal(2, 2) as bfs_result;

-- Test 6: BFS from leaf node
SELECT 'BFS depth 2 from node 9' as test_description;
SELECT pdb_bfs_traversal(9, 2) as bfs_result;

-- Test 7: BFS depth 0 (only starting node)
SELECT 'BFS depth 0 from node 1' as test_description;
SELECT pdb_bfs_traversal(1, 0) as bfs_result;

-- Test 8: BFS with very large depth
SELECT 'BFS depth 100 from node 1' as test_description;
SELECT pdb_bfs_traversal(1, 100) as bfs_result;

-- ==============================================================================
-- DFS Traversal Tests
-- ==============================================================================

-- Test 9: DFS depth 1
SELECT 'DFS depth 1 from node 1' as test_description;
SELECT pdb_dfs_traversal(1, 1) as dfs_result;

-- Test 10: DFS depth 2
SELECT 'DFS depth 2 from node 1' as test_description;
SELECT pdb_dfs_traversal(1, 2) as dfs_result;

-- Test 11: DFS depth 3
SELECT 'DFS depth 3 from node 1' as test_description;
SELECT pdb_dfs_traversal(1, 3) as dfs_result;

-- Test 12: DFS depth 4
SELECT 'DFS depth 4 from node 1' as test_description;
SELECT pdb_dfs_traversal(1, 4) as dfs_result;

-- Test 13: DFS from different starting node
SELECT 'DFS depth 2 from node 3' as test_description;
SELECT pdb_dfs_traversal(3, 2) as dfs_result;

-- Test 14: DFS from leaf node
SELECT 'DFS depth 2 from node 10' as test_description;
SELECT pdb_dfs_traversal(10, 2) as dfs_result;

-- Test 15: DFS depth 0
SELECT 'DFS depth 0 from node 1' as test_description;
SELECT pdb_dfs_traversal(1, 0) as dfs_result;

-- ==============================================================================
-- Shortest Path Tests
-- ==============================================================================

-- Test 16: Shortest path - direct connection
SELECT 'Shortest path: 1 -> 2 (direct)' as test_description;
SELECT pdb_find_shortest_path(1, 2) as path_result;

-- Test 17: Shortest path - 2 hops
SELECT 'Shortest path: 1 -> 5 (2 hops)' as test_description;
SELECT pdb_find_shortest_path(1, 5) as path_result;

-- Test 18: Shortest path - 3 hops
SELECT 'Shortest path: 1 -> 9 (3 hops)' as test_description;
SELECT pdb_find_shortest_path(1, 9) as path_result;

-- Test 19: Shortest path - same node
SELECT 'Shortest path: 1 -> 1 (same)' as test_description;
SELECT pdb_find_shortest_path(1, 1) as path_result;

-- Test 20: Shortest path - reverse direction
SELECT 'Shortest path: 9 -> 1 (reverse)' as test_description;
SELECT pdb_find_shortest_path(9, 1) as path_result;

-- Test 21: Shortest path with multiple routes
SELECT 'Shortest path: 1 -> 7 (multiple routes)' as test_description;
SELECT pdb_find_shortest_path(1, 7) as path_result;

-- ==============================================================================
-- Edge Cases - Isolated Node
-- ==============================================================================

SELECT 'Creating isolated node' as test_description;
SELECT pdb_create_node(100, 'isolated', '{"name": "Isolated"}'::jsonb);

-- Test 22: BFS from isolated node
SELECT 'BFS from isolated node' as test_description;
SELECT pdb_bfs_traversal(100, 5) as bfs_isolated;

-- Test 23: DFS from isolated node
SELECT 'DFS from isolated node' as test_description;
SELECT pdb_dfs_traversal(100, 5) as dfs_isolated;

-- Test 24: Shortest path to isolated node
SELECT 'Shortest path to isolated node' as test_description;
SELECT pdb_find_shortest_path(1, 100) as path_to_isolated;

-- Test 25: Shortest path from isolated node
SELECT 'Shortest path from isolated node' as test_description;
SELECT pdb_find_shortest_path(100, 1) as path_from_isolated;

-- ==============================================================================
-- Edge Cases - Cyclic Graph
-- ==============================================================================

SELECT 'Creating cyclic graph' as test_description;
SELECT pdb_create_node(200, 'cycle', '{"name": "A"}'::jsonb);
SELECT pdb_create_node(201, 'cycle', '{"name": "B"}'::jsonb);
SELECT pdb_create_node(202, 'cycle', '{"name": "C"}'::jsonb);
SELECT pdb_create_node(203, 'cycle', '{"name": "D"}'::jsonb);

-- Create a cycle: 200 -> 201 -> 202 -> 203 -> 200
SELECT pdb_create_edge(200, 201, 'next', '{}'::jsonb);
SELECT pdb_create_edge(201, 202, 'next', '{}'::jsonb);
SELECT pdb_create_edge(202, 203, 'next', '{}'::jsonb);
SELECT pdb_create_edge(203, 200, 'next', '{}'::jsonb);

-- Test 26: BFS on cyclic graph
SELECT 'BFS on cyclic graph' as test_description;
SELECT pdb_bfs_traversal(200, 5) as bfs_cycle;

-- Test 27: DFS on cyclic graph
SELECT 'DFS on cyclic graph' as test_description;
SELECT pdb_dfs_traversal(200, 5) as dfs_cycle;

-- Test 28: Shortest path in cycle
SELECT 'Shortest path in cycle: 200 -> 202' as test_description;
SELECT pdb_find_shortest_path(200, 202) as path_in_cycle;

-- Test 29: Shortest path in cycle (longer route)
SELECT 'Shortest path in cycle: 200 -> 203' as test_description;
SELECT pdb_find_shortest_path(200, 203) as path_in_cycle_long;

-- ==============================================================================
-- Edge Cases - Self Loop
-- ==============================================================================

SELECT 'Creating self-loop node' as test_description;
SELECT pdb_create_node(300, 'selfloop', '{"name": "Self"}'::jsonb);
SELECT pdb_create_edge(300, 300, 'self', '{}'::jsonb);

-- Test 30: BFS with self-loop
SELECT 'BFS with self-loop' as test_description;
SELECT pdb_bfs_traversal(300, 3) as bfs_selfloop;

-- Test 31: DFS with self-loop
SELECT 'DFS with self-loop' as test_description;
SELECT pdb_dfs_traversal(300, 3) as dfs_selfloop;

-- Test 32: Shortest path with self-loop
SELECT 'Shortest path with self-loop: 300 -> 300' as test_description;
SELECT pdb_find_shortest_path(300, 300) as path_selfloop;

-- ==============================================================================
-- Edge Cases - Dense Subgraph
-- ==============================================================================

SELECT 'Creating dense subgraph' as test_description;
SELECT pdb_create_node(400, 'dense', '{"name": "D1"}'::jsonb);
SELECT pdb_create_node(401, 'dense', '{"name": "D2"}'::jsonb);
SELECT pdb_create_node(402, 'dense', '{"name": "D3"}'::jsonb);
SELECT pdb_create_node(403, 'dense', '{"name": "D4"}'::jsonb);

-- Create complete graph (all-to-all connections)
SELECT pdb_create_edge(400, 401, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(400, 402, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(400, 403, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(401, 400, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(401, 402, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(401, 403, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(402, 400, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(402, 401, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(402, 403, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(403, 400, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(403, 401, 'connected', '{}'::jsonb);
SELECT pdb_create_edge(403, 402, 'connected', '{}'::jsonb);

-- Test 33: BFS in dense subgraph: the start first, then every node it
-- reaches (all at depth 1 here, in no defined order)
SELECT 'BFS in dense subgraph' as test_description;
SELECT b[1] AS bfs_start,
       cardinality(b) = 4 AND b @> ARRAY[401, 402, 403]::bigint[] AS bfs_reaches_each_once
  FROM (SELECT pdb_bfs_traversal(400, 2) AS b) s;

-- Test 34: DFS in dense subgraph
SELECT 'DFS in dense subgraph' as test_description;
SELECT pdb_dfs_traversal(400, 2) as dfs_dense;

-- Test 35: Shortest path in dense graph
SELECT 'Shortest path in dense graph: 400 -> 403' as test_description;
SELECT pdb_find_shortest_path(400, 403) as path_dense;

-- ==============================================================================
-- Edge Cases - Linear Chain
-- ==============================================================================

SELECT 'Creating linear chain' as test_description;
SELECT pdb_create_node(500, 'chain', '{"name": "L1"}'::jsonb);
SELECT pdb_create_node(501, 'chain', '{"name": "L2"}'::jsonb);
SELECT pdb_create_node(502, 'chain', '{"name": "L3"}'::jsonb);
SELECT pdb_create_node(503, 'chain', '{"name": "L4"}'::jsonb);
SELECT pdb_create_node(504, 'chain', '{"name": "L5"}'::jsonb);

-- Create linear chain: 500 -> 501 -> 502 -> 503 -> 504
SELECT pdb_create_edge(500, 501, 'next', '{}'::jsonb);
SELECT pdb_create_edge(501, 502, 'next', '{}'::jsonb);
SELECT pdb_create_edge(502, 503, 'next', '{}'::jsonb);
SELECT pdb_create_edge(503, 504, 'next', '{}'::jsonb);

-- Test 36: BFS along chain
SELECT 'BFS along chain from start' as test_description;
SELECT pdb_bfs_traversal(500, 5) as bfs_chain;

-- Test 37: DFS along chain
SELECT 'DFS along chain from start' as test_description;
SELECT pdb_dfs_traversal(500, 5) as dfs_chain;

-- Test 38: Shortest path along chain
SELECT 'Shortest path along chain: 500 -> 504' as test_description;
SELECT pdb_find_shortest_path(500, 504) as path_chain;

-- Test 39: BFS from middle of chain
SELECT 'BFS from middle of chain' as test_description;
SELECT pdb_bfs_traversal(502, 3) as bfs_chain_mid;

-- Test 40: Shortest path from end to start (no path)
SELECT 'Shortest path reverse chain: 504 -> 500' as test_description;
SELECT pdb_find_shortest_path(504, 500) as path_chain_reverse;

-- ==============================================================================
-- Edge Cases - Bidirectional Connections
-- ==============================================================================

SELECT 'Creating bidirectional graph' as test_description;
SELECT pdb_create_node(600, 'bidir', '{"name": "B1"}'::jsonb);
SELECT pdb_create_node(601, 'bidir', '{"name": "B2"}'::jsonb);
SELECT pdb_create_node(602, 'bidir', '{"name": "B3"}'::jsonb);

-- Create bidirectional edges
SELECT pdb_create_edge(600, 601, 'mutual', '{}'::jsonb);
SELECT pdb_create_edge(601, 600, 'mutual', '{}'::jsonb);
SELECT pdb_create_edge(601, 602, 'mutual', '{}'::jsonb);
SELECT pdb_create_edge(602, 601, 'mutual', '{}'::jsonb);

-- Test 41: BFS with bidirectional edges
SELECT 'BFS with bidirectional edges' as test_description;
SELECT pdb_bfs_traversal(600, 3) as bfs_bidir;

-- Test 42: Shortest path with bidirectional edges
SELECT 'Shortest path bidirectional: 600 -> 602' as test_description;
SELECT pdb_find_shortest_path(600, 602) as path_bidir_forward;

-- Test 43: Shortest path bidirectional reverse
SELECT 'Shortest path bidirectional: 602 -> 600' as test_description;
SELECT pdb_find_shortest_path(602, 600) as path_bidir_reverse;

-- ==============================================================================
-- Whole-graph traversals (results only; nothing is timed)
-- ==============================================================================

-- Test 44: BFS over the whole original graph
SELECT 'BFS performance test' as test_description;
SELECT array_length(pdb_bfs_traversal(1, 10), 1) as bfs_nodes_found;

-- Test 45: DFS over the whole original graph
SELECT 'DFS performance test' as test_description;
SELECT array_length(pdb_dfs_traversal(1, 10), 1) as dfs_nodes_found;

-- Test 46: Multiple shortest path queries
SELECT 'Multiple shortest path queries' as test_description;
SELECT pdb_find_shortest_path(1, 2) as path1;
SELECT pdb_find_shortest_path(1, 5) as path2;
SELECT pdb_find_shortest_path(1, 9) as path3;

-- ==============================================================================
-- Traversal Result Validation
-- ==============================================================================

-- Test 47: Verify BFS finds all reachable nodes
SELECT 'BFS reachability check' as test_description;
SELECT
    (SELECT COUNT(DISTINCT node_id) FROM pdb_nodes WHERE node_id BETWEEN 1 AND 10) as total_nodes,
    array_length(pdb_bfs_traversal(1, 10), 1) as bfs_found;

-- Test 48: Verify DFS finds all reachable nodes
SELECT 'DFS reachability check' as test_description;
SELECT
    (SELECT COUNT(DISTINCT node_id) FROM pdb_nodes WHERE node_id BETWEEN 1 AND 10) as total_nodes,
    array_length(pdb_dfs_traversal(1, 10), 1) as dfs_found;

-- ==============================================================================
-- Final Summary
-- ==============================================================================

SELECT 'Traversal test summary' as summary;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes) as total_nodes,
    (SELECT COUNT(*) FROM pdb_edges) as total_edges;

-- ==============================================================================
-- Sampling and tail functions
-- ==============================================================================
SELECT count(*) AS sample_nodes_rows FROM pdb_sample_nodes(5);
SELECT count(*) AS sample_edges_rows FROM pdb_sample_edges(5);
SELECT count(*) AS tail_nodes_rows FROM pdb_tail_nodes(5);
SELECT count(*) AS tail_edges_rows FROM pdb_tail_edges(5);

-- ==============================================================================
-- Sort nodes function
-- ==============================================================================
SELECT properties->>'name' AS sort_asc FROM pdb_sort_nodes('user', 'name', 'ASC', NULL, 3);
SELECT properties->>'name' AS sort_desc FROM pdb_sort_nodes('user', 'name', 'DESC', NULL, 3);
SELECT properties->>'name' AS sort_nulls_first FROM pdb_sort_nodes('user', 'name', 'ASC', 'FIRST', 3);

-- ==============================================================================
-- Undirected edge functions
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (98001, 'UndirTest', '{"name": "A"}', ARRAY['UndirTest']),
    (98002, 'UndirTest', '{"name": "B"}', ARRAY['UndirTest']);
SELECT pdb_create_undirected_edge('UNDIR_LINK'::text, 98001::bigint, 98002::bigint, '{}'::jsonb) > 0 AS undir_edge_ok;
SELECT pdb_is_undirected('UNDIR_LINK') AS is_undir;
SELECT count(*) AS undir_types_rows FROM pdb_list_undirected_types();
SELECT count(*) AS neighbors_rows FROM pdb_neighbors_undirected(98001, 'UNDIR_LINK');
DELETE FROM pdb_edges WHERE edge_type = 'UNDIR_LINK';
DELETE FROM pdb_nodes WHERE node_type = 'UndirTest';

-- ==============================================================================
-- Batch/limited delete functions
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (98101, 'DelTest', '{}', ARRAY['DelTest']),
    (98102, 'DelTest', '{}', ARRAY['DelTest']),
    (98103, 'DelTest', '{}', ARRAY['DelTest']);
SELECT pdb_delete_nodes_limited('DelTest'::text) AS deleted_limited;
DELETE FROM pdb_nodes WHERE node_type = 'DelTest';

-- ==============================================================================
-- Bulk delete by type/range
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (98201, 'BulkDel', '{}', ARRAY['BulkDel']),
    (98202, 'BulkDel', '{}', ARRAY['BulkDel']);
SELECT pdb_delete_nodes_by_type('BulkDel') AS bulk_deleted;

-- ==============================================================================
-- Node splice/detach functions
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (98301, 'SpliceTest', '{}', ARRAY['SpliceTest']),
    (98302, 'SpliceTest', '{}', ARRAY['SpliceTest']),
    (98303, 'SpliceTest', '{}', ARRAY['SpliceTest']);
\set VERBOSITY terse
INSERT INTO pdb_edges(from_node, to_node, edge_type) VALUES (98301, 98302, 'SPLICE_LINK');
INSERT INTO pdb_edges(from_node, to_node, edge_type) VALUES (98302, 98303, 'SPLICE_LINK');
\set VERBOSITY default
SELECT pdb_detach_node(98302) AS detached;
DELETE FROM pdb_edges WHERE edge_type = 'SPLICE_LINK';
DELETE FROM pdb_nodes WHERE node_type = 'SpliceTest';

-- Clean up
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_traversal tests completed' as status;
