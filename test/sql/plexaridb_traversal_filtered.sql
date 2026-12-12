-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression Test: graph traversal filtered by node label per depth
-- ============================================================================
-- Tests: pdb_bfs_filtered, pdb_dfs_filtered, pdb_dijkstra_jsonb_weight
-- ============================================================================

-- Setup: a graph of four node types, with these edges (each edge's cost
-- property equals its weight):
--
--   Alice(Person) --KNOWS-->    Bob(Person)    Bob   --LIVES_IN--> NYC(City)
--   Alice         --WORKS_AT--> Acme(Company)  Bob   --KNOWS-->    Carol
--   Alice         --LIKES-->    Jazz(Genre)    Acme  --EMPLOYS-->  Carol(Person)
--   Carol         --LIVES_IN--> LA(City)       Carol --WORKS_AT--> BigCo(Company)
--   BigCo         --EMPLOYS-->  Dave(Person)   Dave  --LIVES_IN--> SF(City)
--
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

INSERT INTO pdb_nodes (node_id, node_type, properties) VALUES
  (1,  'Person',  '{"name":"Alice"}'),
  (2,  'Person',  '{"name":"Bob"}'),
  (3,  'Company', '{"name":"Acme"}'),
  (4,  'City',    '{"name":"NYC"}'),
  (5,  'Person',  '{"name":"Carol"}'),
  (6,  'Genre',   '{"name":"Jazz"}'),
  (7,  'City',    '{"name":"LA"}'),
  (8,  'Company', '{"name":"BigCo"}'),
  (9,  'Person',  '{"name":"Dave"}'),
  (10, 'City',    '{"name":"SF"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight, properties) VALUES
  (1,  1, 2,  'KNOWS',    2.5, '{"cost": 2.5}'),
  (2,  1, 3,  'WORKS_AT', 1.0, '{"cost": 1.0}'),
  (3,  2, 4,  'LIVES_IN', 3.0, '{"cost": 3.0}'),
  (4,  3, 5,  'EMPLOYS',  0.5, '{"cost": 0.5}'),
  (5,  2, 5,  'KNOWS',    4.0, '{"cost": 4.0}'),
  (6,  1, 6,  'LIKES',    1.0, '{"cost": 1.0}'),
  (7,  5, 7,  'LIVES_IN', 2.0, '{"cost": 2.0}'),
  (8,  5, 8,  'WORKS_AT', 1.5, '{"cost": 1.5, "meta": {"travel_time": 0.75}}'),
  (9,  8, 9,  'EMPLOYS',  1.0, '{"cost": 1.0}'),
  (10, 9, 10, 'LIVES_IN', 0.5, '{"cost": 0.5}');

-- ============================================================================
-- Section 1: pdb_bfs_filtered - Basic BFS without filter
-- ============================================================================

-- Test 1: BFS without filter (all nodes reachable from Alice)
SELECT '-- Test 1: BFS no filter' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 5) ORDER BY depth, node_id;

-- Test 2: BFS with max_depth = 1 (direct neighbors only)
SELECT '-- Test 2: BFS depth 1' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 1) ORDER BY depth, node_id;

-- ============================================================================
-- Section 2: pdb_bfs_filtered - Depth-aware label filtering
-- ============================================================================

-- Test 3: Only Person nodes at depth 1
SELECT '-- Test 3: BFS Person at depth 1' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 3,
  '{"1": ["Person"]}') ORDER BY depth, node_id;

-- Test 4: Person at depth 1, City at depth 2
SELECT '-- Test 4: BFS Person->City' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 2,
  '{"1": ["Person"], "2": ["City"]}') ORDER BY depth, node_id;

-- Test 5: Company at all depths (wildcard)
SELECT '-- Test 5: BFS Company wildcard' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 3,
  '{"*": ["Company"]}') ORDER BY depth, node_id;

-- Test 6: Multiple labels at same depth
SELECT '-- Test 6: BFS Person+Company at depth 1' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 2,
  '{"1": ["Person", "Company"]}') ORDER BY depth, node_id;

-- Test 7: Wildcard with specific depth override
SELECT '-- Test 7: BFS wildcard + depth 1 Person' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 3,
  '{"1": ["Person"], "*": ["City"]}') ORDER BY depth, node_id;

-- ============================================================================
-- Section 3: pdb_bfs_filtered - Direction options
-- ============================================================================

-- Test 8: Bidirectional BFS
SELECT '-- Test 8: BFS bidirectional' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(5, 2, NULL, 'both')
  ORDER BY depth, node_id;

-- Test 9: Incoming direction
SELECT '-- Test 9: BFS incoming' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(5, 2, NULL, 'incoming')
  ORDER BY depth, node_id;

-- ============================================================================
-- Section 4: pdb_bfs_filtered - Edge type filtering
-- ============================================================================

-- Test 10: Only follow KNOWS edges
SELECT '-- Test 10: BFS KNOWS edges only' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 3, NULL, 'outgoing', ARRAY['KNOWS'])
  ORDER BY depth, node_id;

-- Test 11: KNOWS + WORKS_AT edges
SELECT '-- Test 11: BFS KNOWS+WORKS_AT' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 3, NULL, 'outgoing', ARRAY['KNOWS', 'WORKS_AT'])
  ORDER BY depth, node_id;

-- ============================================================================
-- Section 5: pdb_bfs_filtered - Combined vertex + edge filtering
-- ============================================================================

-- Test 12: Person at depth 1 via KNOWS edges only
SELECT '-- Test 12: BFS Person@1 via KNOWS' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 2,
  '{"1": ["Person"]}', 'outgoing', ARRAY['KNOWS'])
  ORDER BY depth, node_id;

-- ============================================================================
-- Section 6: pdb_dfs_filtered - DFS with filtering
-- ============================================================================

-- Test 13: DFS without filter
SELECT '-- Test 13: DFS no filter' AS test;
SELECT node_id, depth, labels FROM pdb_dfs_filtered(1, 3) ORDER BY depth, node_id;

-- Test 14: DFS with Person at depth 1
SELECT '-- Test 14: DFS Person at depth 1' AS test;
SELECT node_id, depth, labels FROM pdb_dfs_filtered(1, 3,
  '{"1": ["Person"]}') ORDER BY depth, node_id;

-- Test 15: DFS bidirectional
SELECT '-- Test 15: DFS bidirectional' AS test;
SELECT node_id, depth, labels FROM pdb_dfs_filtered(5, 2, NULL, 'both')
  ORDER BY depth, node_id;

-- ============================================================================
-- Section 7: pdb_dijkstra_jsonb_weight - JSONB weight extraction
-- ============================================================================

-- Test 16: Use 'cost' property as weight
SELECT '-- Test 16: Dijkstra JSONB cost' AS test;
SELECT node_id, distance, predecessor FROM pdb_dijkstra_jsonb_weight(1, 'cost')
  WHERE distance < 999 ORDER BY distance;

-- Test 17: Use default weight column
SELECT '-- Test 17: Dijkstra weight column' AS test;
SELECT node_id, distance, predecessor FROM pdb_dijkstra_jsonb_weight(1, 'weight')
  WHERE distance < 999 ORDER BY distance;

-- Test 18: Nested JSONB path (meta.travel_time)
SELECT '-- Test 18: Dijkstra nested path' AS test;
SELECT node_id, distance, predecessor FROM pdb_dijkstra_jsonb_weight(5, 'meta.travel_time')
  WHERE distance < 999 ORDER BY distance;

-- Test 19: Dijkstra outgoing direction only
SELECT '-- Test 19: Dijkstra outgoing' AS test;
SELECT node_id, distance, predecessor FROM pdb_dijkstra_jsonb_weight(1, 'cost', NULL, 'outgoing')
  WHERE distance < 999 ORDER BY distance;

-- ============================================================================
-- Section 8: Edge deduplication audit
-- ============================================================================

-- Test 20: Multi-edges between same pair (verify no duplicate visits)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight) VALUES
  (11, 1, 2, 'FRIEND_OF', 1.0);

SELECT '-- Test 20: Multi-edge dedup BFS' AS test;
SELECT count(*) AS unique_nodes FROM pdb_bfs_filtered(1, 1);

-- Test 21: Bidirectional multi-edge dedup
SELECT '-- Test 21: Bidirectional multi-edge dedup' AS test;
SELECT count(*) AS unique_nodes FROM pdb_bfs_filtered(2, 1, NULL, 'both');

-- Cleanup multi-edge
DELETE FROM pdb_edges WHERE edge_id = 11;

-- ============================================================================
-- Section 9: Edge cases
-- ============================================================================

-- Test 22: Non-existent start node
SELECT '-- Test 22: Non-existent node' AS test;
SELECT count(*) FROM pdb_bfs_filtered(999, 3);

-- Test 23: Empty vertex_collections (same as NULL)
SELECT '-- Test 23: Empty vertex_collections' AS test;
SELECT count(*) FROM pdb_bfs_filtered(1, 1, '{}');

-- Test 24: Filter that excludes all neighbors
SELECT '-- Test 24: Excluding filter' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 2,
  '{"1": ["NonexistentLabel"]}') ORDER BY depth, node_id;

-- Test 25: depth 0 (start node only)
SELECT '-- Test 25: Depth 0' AS test;
SELECT node_id, depth, labels FROM pdb_bfs_filtered(1, 0) ORDER BY node_id;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
