-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test the schema introspection functions an MCP (Model Context Protocol)
-- server calls to describe the graph.

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Create test data
SELECT pdb_create_node(1001, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(1002, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(1003, 'Company', '{"name": "Acme", "industry": "Tech"}'::jsonb);
SELECT pdb_create_node(1004, 'City', '{"name": "Portland"}'::jsonb);
SELECT pdb_create_edge(1001, 1002, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1001, 1003, 'WORKS_AT', '{"role": "Engineer"}'::jsonb);
SELECT pdb_create_edge(1002, 1003, 'WORKS_AT', '{"role": "Designer"}'::jsonb);
SELECT pdb_create_edge(1001, 1004, 'LIVES_IN', '{}'::jsonb);

-- Test 1: pdb_schema_labels returns all labels with counts
SELECT * FROM pdb_schema_labels() ORDER BY label;

-- Test 2: pdb_schema_edge_types returns all edge types with counts
SELECT * FROM pdb_schema_edge_types() ORDER BY edge_type;

-- Test 3: pdb_schema_node_properties returns property keys per label
SELECT * FROM pdb_schema_node_properties() ORDER BY label, property_key;

-- Test 4: pdb_schema_edge_properties returns property keys per edge type
SELECT * FROM pdb_schema_edge_properties() ORDER BY edge_type, property_key;

-- Test 5: pdb_schema_info returns valid JSONB
SELECT jsonb_typeof(pdb_schema_info()) AS schema_type;

-- Test 6: pdb_schema_info contains correct counts
SELECT
    (pdb_schema_info()->>'node_count')::int AS node_count,
    (pdb_schema_info()->>'edge_count')::int AS edge_count;

-- Test 7: pdb_schema_info contains labels array
SELECT jsonb_array_length(pdb_schema_info()->'labels') AS label_count;

-- Test 8: pdb_schema_info contains edge_types array
SELECT jsonb_array_length(pdb_schema_info()->'edge_types') AS edge_type_count;

-- Test 9: pdb_list_algorithms returns more than 300 rows
SELECT COUNT(*) > 300 AS has_many_algorithms FROM pdb_list_algorithms();

-- Test 10: pdb_list_algorithms can filter
SELECT algorithm_name FROM pdb_list_algorithms()
WHERE algorithm_name LIKE '%pagerank%'
ORDER BY algorithm_name;

-- Test 11: The functions work on an empty graph
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT * FROM pdb_schema_labels();
SELECT jsonb_typeof(pdb_schema_info()) AS empty_schema_type;
SELECT (pdb_schema_info()->>'node_count')::int AS empty_node_count;
