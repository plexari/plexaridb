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
-- PlexariDB Basic Functionality Regression Test
-- ==============================================================================
-- This test validates core PlexariDB functionality including extension loading,
-- node/edge creation, neighbor queries, statistics, and basic operations.
-- ==============================================================================

-- Check extension is properly loaded
SELECT extname, extversion FROM pg_extension WHERE extname = 'plexaridb';

-- Check version function
SELECT pdb_version();

-- ==============================================================================
-- Node Creation Tests
-- ==============================================================================

-- Clean slate for testing
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Test 1: Single node creation with simple properties
SELECT 'Single node creation' as test_description;
SELECT pdb_create_node(1, 'person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 1;

-- Test 2: Multiple node creation
SELECT 'Multiple node creation' as test_description;
SELECT pdb_create_node(2, 'person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'company', '{"name": "TechCorp", "employees": 100}'::jsonb);
SELECT pdb_create_node(5, 'company', '{"name": "DataCo", "employees": 50}'::jsonb);

SELECT COUNT(*) as total_nodes FROM pdb_nodes;

-- Test 3: Node creation with various property types
SELECT 'Node with complex properties' as test_description;
SELECT pdb_create_node(6, 'product',
    '{"name": "Widget", "price": 99.99, "in_stock": true, "tags": ["hardware", "tool"]}'::jsonb);
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 6;

-- Test 4: Node creation with nested JSON
SELECT 'Node with nested properties' as test_description;
SELECT pdb_create_node(7, 'location',
    '{"city": "San Francisco", "coordinates": {"lat": 37.7749, "lon": -122.4194}}'::jsonb);
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 7;

-- Test 5: Node creation with empty properties
SELECT 'Node with empty properties' as test_description;
SELECT pdb_create_node(8, 'empty_node', '{}'::jsonb);
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 8;

-- Test 6: Node creation with NULL property values
SELECT 'Node with NULL property values' as test_description;
SELECT pdb_create_node(9, 'partial', '{"name": "Test", "value": null}'::jsonb);
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 9;

-- Test 7: Batch node creation (10 nodes)
SELECT 'Batch node creation' as test_description;
SELECT pdb_create_node(10, 'user', '{"name": "User10", "score": 100}'::jsonb);
SELECT pdb_create_node(11, 'user', '{"name": "User11", "score": 110}'::jsonb);
SELECT pdb_create_node(12, 'user', '{"name": "User12", "score": 120}'::jsonb);
SELECT pdb_create_node(13, 'user', '{"name": "User13", "score": 130}'::jsonb);
SELECT pdb_create_node(14, 'user', '{"name": "User14", "score": 140}'::jsonb);
SELECT pdb_create_node(15, 'user', '{"name": "User15", "score": 150}'::jsonb);
SELECT pdb_create_node(16, 'user', '{"name": "User16", "score": 160}'::jsonb);
SELECT pdb_create_node(17, 'user', '{"name": "User17", "score": 170}'::jsonb);
SELECT pdb_create_node(18, 'user', '{"name": "User18", "score": 180}'::jsonb);
SELECT pdb_create_node(19, 'user', '{"name": "User19", "score": 190}'::jsonb);

SELECT COUNT(*) as batch_nodes FROM pdb_nodes WHERE node_type = 'user';

-- ==============================================================================
-- Edge Creation Tests
-- ==============================================================================

-- Test 8: Single edge creation
SELECT 'Single edge creation' as test_description;
SELECT pdb_create_edge(1, 2, 'knows', '{"since": "2020"}'::jsonb);
SELECT from_node, to_node, edge_type, properties FROM pdb_edges WHERE from_node = 1 AND to_node = 2;

-- Test 9: Multiple edge creation
SELECT 'Multiple edge creation' as test_description;
SELECT pdb_create_edge(1, 3, 'knows', '{"since": "2021"}'::jsonb);
SELECT pdb_create_edge(2, 3, 'knows', '{"since": "2019"}'::jsonb);
SELECT pdb_create_edge(1, 4, 'works_at', '{"role": "engineer", "since": "2018"}'::jsonb);
SELECT pdb_create_edge(2, 4, 'works_at', '{"role": "manager", "since": "2017"}'::jsonb);
SELECT pdb_create_edge(3, 5, 'works_at', '{"role": "developer", "since": "2022"}'::jsonb);

SELECT COUNT(*) as total_edges FROM pdb_edges;

-- Test 10: Edge creation with various property types
SELECT 'Edge with complex properties' as test_description;
SELECT pdb_create_edge(1, 6, 'purchased',
    '{"date": "2023-01-15", "price": 99.99, "quantity": 2, "shipped": true}'::jsonb);
SELECT from_node, to_node, edge_type, properties FROM pdb_edges WHERE from_node = 1 AND to_node = 6;

-- Test 11: Edge creation with empty properties
SELECT 'Edge with empty properties' as test_description;
SELECT pdb_create_edge(2, 6, 'viewed', '{}'::jsonb);
SELECT from_node, to_node, edge_type, properties FROM pdb_edges WHERE from_node = 2 AND to_node = 6;

-- Test 12: Self-loop edge
SELECT 'Self-loop edge creation' as test_description;
SELECT pdb_create_edge(7, 7, 'contains', '{"type": "self-reference"}'::jsonb);
SELECT from_node, to_node, edge_type FROM pdb_edges WHERE from_node = 7 AND to_node = 7;

-- Test 13: Bidirectional edges
SELECT 'Bidirectional edge creation' as test_description;
SELECT pdb_create_edge(10, 11, 'friends', '{"mutual": true}'::jsonb);
SELECT pdb_create_edge(11, 10, 'friends', '{"mutual": true}'::jsonb);
SELECT COUNT(*) as bidirectional_edges FROM pdb_edges
WHERE (from_node = 10 AND to_node = 11) OR (from_node = 11 AND to_node = 10);

-- Test 14: Multiple edges between same nodes (different edge types)
SELECT 'Multiple edges same nodes' as test_description;
SELECT pdb_create_edge(12, 13, 'follows', '{}'::jsonb);
SELECT pdb_create_edge(12, 13, 'mentioned', '{"context": "post"}'::jsonb);
SELECT COUNT(*) as same_node_edges FROM pdb_edges WHERE from_node = 12 AND to_node = 13;

-- ==============================================================================
-- Neighbor Query Tests (using pdb_neighbors function)
-- ==============================================================================

-- Test 15: Outgoing neighbors
SELECT 'Outgoing neighbors query' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(1, 'out') ORDER BY node_id) as neighbors_out;

-- Test 16: Incoming neighbors
SELECT 'Incoming neighbors query' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(3, 'in') ORDER BY node_id) as neighbors_in;

-- Test 17: Both direction neighbors
SELECT 'Bidirectional neighbors query' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(4, 'both') ORDER BY node_id) as neighbors_both;

-- Test 18: Neighbors of node with no edges
SELECT 'Neighbors of isolated node' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(8, 'out') ORDER BY node_id) as neighbors_out;

-- Test 19: Neighbors of node with only self-loop
SELECT 'Neighbors with self-loop' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(7, 'out') ORDER BY node_id) as neighbors_out;

-- ==============================================================================
-- Graph Statistics Tests
-- ==============================================================================

-- Test 20: Node count
SELECT 'Node count' as test_description;
SELECT COUNT(*) as node_count FROM pdb_nodes;

-- Test 21: Edge count
SELECT 'Edge count' as test_description;
SELECT COUNT(*) as edge_count FROM pdb_edges;

-- Test 22: Node degree statistics
SELECT 'Node degree statistics' as test_description;
SELECT
    node_id,
    (SELECT COUNT(*) FROM pdb_edges WHERE from_node = n.node_id) as out_degree,
    (SELECT COUNT(*) FROM pdb_edges WHERE to_node = n.node_id) as in_degree,
    (SELECT COUNT(*) FROM pdb_edges WHERE from_node = n.node_id OR to_node = n.node_id) as total_degree
FROM pdb_nodes n
WHERE node_id <= 5
ORDER BY node_id;

-- Test 23: Label distribution
SELECT 'Label distribution' as test_description;
SELECT node_type, COUNT(*) as count
FROM pdb_nodes
GROUP BY node_type
ORDER BY node_type;

-- Test 24: Edge type distribution
SELECT 'Edge type distribution' as test_description;
SELECT edge_type, COUNT(*) as count
FROM pdb_edges
GROUP BY edge_type
ORDER BY edge_type;

-- ==============================================================================
-- NULL Handling Tests
-- ==============================================================================

-- Test 25: Query properties with NULL values
SELECT 'Query NULL properties' as test_description;
SELECT node_id, node_type, properties->>'name' as name, properties->>'value' as value
FROM pdb_nodes
WHERE node_id = 9;

-- Test 26: JSONB NULL vs missing key
SELECT 'JSONB NULL handling' as test_description;
SELECT
    node_id,
    properties ? 'value' as has_value_key,
    properties->>'value' as value_text
FROM pdb_nodes
WHERE node_id IN (1, 9);

-- ==============================================================================
-- Empty Graph Operations
-- ==============================================================================

-- Test 27: Operations on empty graph
SELECT 'Create empty test graph' as test_description;
DELETE FROM pdb_edges WHERE from_node >= 100;
DELETE FROM pdb_nodes WHERE node_id >= 100;

-- Create isolated node
SELECT pdb_create_node(100, 'isolated', '{}'::jsonb);

-- Test operations on isolated node
SELECT 'Operations on isolated node' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(100, 'out') ORDER BY node_id) as neighbors_out;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(100, 'in') ORDER BY node_id) as neighbors_in;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(100, 'both') ORDER BY node_id) as neighbors_both;

-- ==============================================================================
-- Boundary Value Tests
-- ==============================================================================

-- Test 28: Large node ID
SELECT 'Large node ID' as test_description;
SELECT pdb_create_node(2147483647, 'max_int', '{"note": "Maximum 32-bit integer"}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id = 2147483647;

-- Test 29: Empty string node_type
SELECT 'Empty string node_type' as test_description;
SELECT pdb_create_node(200, '', '{"note": "Empty node_type"}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id = 200;

-- Test 30: Very long property string
SELECT 'Long property string' as test_description;
SELECT pdb_create_node(201, 'longprop',
    ('{"description": "' || repeat('A', 1000) || '"}')::jsonb);
SELECT node_id, node_type, length(properties->>'description') as desc_length
FROM pdb_nodes WHERE node_id = 201;

-- Test 31: Unicode in properties
SELECT 'Unicode in properties' as test_description;
SELECT pdb_create_node(202, 'unicode',
    '{"name": "测试用户", "emoji": "🚀", "special": "Ñoño"}'::jsonb);
SELECT node_id, properties->>'name' as name, properties->>'emoji' as emoji
FROM pdb_nodes WHERE node_id = 202;

-- ==============================================================================
-- Property Query Tests
-- ==============================================================================

-- Test 32: Query by property value
SELECT 'Query by property' as test_description;
SELECT node_id, node_type, properties->>'name' as name
FROM pdb_nodes
WHERE properties->>'name' = 'Alice';

-- Test 33: Query by nested property
SELECT 'Query nested property' as test_description;
SELECT node_id, node_type, properties->'coordinates'->>'lat' as latitude
FROM pdb_nodes
WHERE properties ? 'coordinates';

-- Test 34: Query by property existence
SELECT 'Query property existence' as test_description;
SELECT node_id, node_type
FROM pdb_nodes
WHERE properties ? 'age'
ORDER BY node_id;

-- Test 35: Query numeric property
SELECT 'Query numeric property' as test_description;
SELECT node_id, node_type, (properties->>'score')::int as score
FROM pdb_nodes
WHERE properties ? 'score' AND (properties->>'score')::int > 150
ORDER BY node_id;

-- ==============================================================================
-- Edge Direction Tests
-- ==============================================================================

-- Test 36: Count outgoing edges
SELECT 'Count outgoing edges' as test_description;
SELECT from_node, COUNT(*) as out_count
FROM pdb_edges
WHERE from_node IN (1, 2, 3)
GROUP BY from_node
ORDER BY from_node;

-- Test 37: Count incoming edges
SELECT 'Count incoming edges' as test_description;
SELECT to_node, COUNT(*) as in_count
FROM pdb_edges
WHERE to_node IN (3, 4, 6)
GROUP BY to_node
ORDER BY to_node;

-- Test 38: Bidirectional edge check
SELECT 'Bidirectional edge check' as test_description;
SELECT e1.from_node, e1.to_node
FROM pdb_edges e1
WHERE EXISTS (
    SELECT 1 FROM pdb_edges e2
    WHERE e2.from_node = e1.to_node AND e2.to_node = e1.from_node
) AND e1.from_node < e1.to_node
ORDER BY e1.from_node, e1.to_node;

-- ==============================================================================
-- Graph Pattern Tests
-- ==============================================================================

-- Test 39: Triangle detection (simple)
SELECT 'Simple triangle detection' as test_description;
SELECT DISTINCT e1.from_node, e1.to_node, e2.to_node as third_node
FROM pdb_edges e1
JOIN pdb_edges e2 ON e1.to_node = e2.from_node
JOIN pdb_edges e3 ON e2.to_node = e3.from_node AND e3.to_node = e1.from_node
WHERE e1.from_node < e1.to_node AND e1.to_node < e2.to_node
LIMIT 5;

-- Test 40: Path length 2 (friend of friend)
SELECT 'Path length 2' as test_description;
SELECT DISTINCT e1.from_node as start_node, e2.to_node as end_node
FROM pdb_edges e1
JOIN pdb_edges e2 ON e1.to_node = e2.from_node
WHERE e1.from_node != e2.to_node
  AND e1.from_node IN (1, 2)
ORDER BY start_node, end_node
LIMIT 10;

-- ==============================================================================
-- Data Integrity Tests
-- ==============================================================================

-- Test 41: Verify no orphaned edges
SELECT 'Orphaned edge check' as test_description;
SELECT COUNT(*) as orphaned_edges
FROM pdb_edges e
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node)
   OR NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node);

-- Test 42: Verify unique node IDs
SELECT 'Unique node ID check' as test_description;
SELECT node_id, COUNT(*) as duplicate_count
FROM pdb_nodes
GROUP BY node_id
HAVING COUNT(*) > 1;

-- ==============================================================================
-- Final Summary
-- ==============================================================================

SELECT 'Test Summary' as summary;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes) as total_nodes,
    (SELECT COUNT(*) FROM pdb_edges) as total_edges,
    (SELECT COUNT(DISTINCT node_type) FROM pdb_nodes) as unique_node_labels,
    (SELECT COUNT(DISTINCT edge_type) FROM pdb_edges) as unique_edge_labels;

-- mutation statistics
SELECT 'Mutation Statistics (feature_483)' AS section;
SELECT jsonb_typeof(pdb_cypher_with_stats('CREATE (n:MutStats483 {name: "statstest"})')) AS stats_type;
SELECT (pdb_cypher_with_stats('CREATE (n:MutStats483 {name: "alice"})'))->>'nodes_created' AS nodes_created;
SELECT (pdb_cypher_with_stats('MATCH (n:MutStats483 {name: "nonexistent_xyz"}) DELETE n'))->>'total_mutations' AS zero_mutations;

-- graph_counts returns JSONB
SELECT jsonb_typeof(pdb_graph_counts()) AS graph_counts_type;
SELECT (pdb_graph_counts()->>'nodes')::bigint = (SELECT count(*) FROM pdb_nodes) AS nodes_field_counts_nodes;

-- batch with stats
SELECT jsonb_typeof(pdb_cypher_batch_with_stats(ARRAY[
  'CREATE (n:MutStats483 {name: "b1"})',
  'CREATE (n:MutStats483 {name: "b2"})'
])) AS batch_type;

SELECT * FROM pdb_cypher('MATCH (n:MutStats483) DETACH DELETE n RETURN count(*) AS deleted');

-- cursor-based streaming
SELECT 'Cursor API (feature_592)' AS section;
SELECT * FROM pdb_cypher('CREATE (n:Cursor592 {v: "a"})');
SELECT * FROM pdb_cypher('CREATE (n:Cursor592 {v: "b"})');
SELECT * FROM pdb_cypher('CREATE (n:Cursor592 {v: "c"})');

BEGIN;
SELECT pdb_cypher_cursor_open('regtest_c1', 'MATCH (n:Cursor592) RETURN n.v ORDER BY n.v');
SELECT count(*) AS fetch2 FROM pdb_cypher_cursor_fetch('regtest_c1', 2);
SELECT count(*) AS fetch_rest FROM pdb_cypher_cursor_fetch('regtest_c1', 10);
SELECT pdb_cypher_cursor_close('regtest_c1');
COMMIT;

SELECT * FROM pdb_cypher('MATCH (n:Cursor592) DETACH DELETE n RETURN count(*) AS deleted');

-- Clean up the test data
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_basic tests completed' as status;
