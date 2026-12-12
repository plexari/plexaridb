-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression test: GQL Schema DDL
-- Tests: pdb_gql_create_graph_type, pdb_gql_create_property_graph,
--        pdb_gql_show_graph_types, pdb_gql_validate_graph,
--        pdb_gql_drop_graph_type
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Setup: Clean prior test data
-- ============================================================================
DELETE FROM pdb_graph_type_assignments WHERE graph_name LIKE 'test_gql_%';
DELETE FROM pdb_graph_types WHERE type_name LIKE 'test_gql_%';

-- ============================================================================
-- Section 1: pdb_gql_create_graph_type
-- ============================================================================

SELECT 'create_graph_type: basic creation' AS test;
SELECT pdb_gql_create_graph_type(
    'test_gql_social',
    '[{"label":"Person","properties":{"name":"string","age":"integer"}},
      {"label":"Company","properties":{"name":"string"}}]'::jsonb,
    '[{"type":"KNOWS","from":"Person","to":"Person"},
      {"type":"WORKS_AT","from":"Person","to":"Company"}]'::jsonb
);

SELECT 'create_graph_type: verify stored' AS test;
SELECT type_name, jsonb_array_length(node_types) AS n_nodes,
       jsonb_array_length(edge_types) AS n_edges
FROM pdb_graph_types WHERE type_name = 'test_gql_social';

SELECT 'create_graph_type: upsert updates existing' AS test;
SELECT pdb_gql_create_graph_type(
    'test_gql_social',
    '[{"label":"Person","properties":{"name":"string","age":"integer"}},
      {"label":"Company","properties":{"name":"string"}},
      {"label":"Project","properties":{"title":"string"}}]'::jsonb,
    '[{"type":"KNOWS","from":"Person","to":"Person"},
      {"type":"WORKS_AT","from":"Person","to":"Company"}]'::jsonb
);

SELECT jsonb_array_length(node_types) AS n_nodes
FROM pdb_graph_types WHERE type_name = 'test_gql_social';

SELECT 'create_graph_type: validation rejects missing label' AS test;
DO $$
BEGIN
    PERFORM pdb_gql_create_graph_type('test_gql_bad', '[{"nolabel": true}]'::jsonb);
    RAISE NOTICE 'ERROR: should have raised exception';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught expected error: %', SQLERRM;
END;
$$;

SELECT 'create_graph_type: validation rejects non-array node_types' AS test;
DO $$
BEGIN
    PERFORM pdb_gql_create_graph_type('test_gql_bad2', '{"not":"array"}'::jsonb);
    RAISE NOTICE 'ERROR: should have raised exception';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught expected error: %', SQLERRM;
END;
$$;

-- Reset to 2-node type for remaining tests
SELECT pdb_gql_create_graph_type(
    'test_gql_social',
    '[{"label":"Person","properties":{"name":"string","age":"integer"}},
      {"label":"Company","properties":{"name":"string"}}]'::jsonb,
    '[{"type":"KNOWS","from":"Person","to":"Person"},
      {"type":"WORKS_AT","from":"Person","to":"Company"}]'::jsonb
);

-- ============================================================================
-- Section 2: pdb_gql_create_property_graph
-- ============================================================================

SELECT 'create_property_graph: basic creation' AS test;
-- Mask the allocated graph_id (it depends on the ids the database drew
-- before) so the expected output is stable.
SELECT regexp_replace(
    pdb_gql_create_property_graph('test_gql_mygraph', 'test_gql_social'),
    'graph_id=[0-9]+', 'graph_id=N')
AS create_result;

SELECT 'create_property_graph: assignment recorded' AS test;
SELECT type_name FROM pdb_graph_type_assignments
WHERE graph_name = 'test_gql_mygraph';

SELECT 'create_property_graph: rejects nonexistent type' AS test;
DO $$
BEGIN
    PERFORM pdb_gql_create_property_graph('test_gql_bad', 'nonexistent_type_xyz');
    RAISE NOTICE 'ERROR: should have raised exception';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught expected error: %', SQLERRM;
END;
$$;

-- ============================================================================
-- Section 3: pdb_gql_show_graph_types
-- ============================================================================

SELECT 'show_graph_types: lists our type' AS test;
SELECT type_name, node_type_count, edge_type_count, graphs_using
FROM pdb_gql_show_graph_types()
WHERE type_name = 'test_gql_social';

SELECT 'show_graph_types: node_labels array correct' AS test;
SELECT 'Person' = ANY(node_labels) AS has_person,
       'Company' = ANY(node_labels) AS has_company
FROM pdb_gql_show_graph_types()
WHERE type_name = 'test_gql_social';

-- ============================================================================
-- Section 4: pdb_gql_validate_graph
-- ============================================================================

-- Insert conforming data into the test graph
DO $$
DECLARE v_gid INT;
BEGIN
    SELECT graph_id INTO v_gid FROM pdb_graphs WHERE graph_name = 'test_gql_mygraph';
    PERFORM pdb_create_node(3001, 'Person', '{"name":"Val","age":28}'::jsonb);
    PERFORM pdb_create_node(3002, 'Company', '{"name":"ValCorp"}'::jsonb);
    PERFORM pdb_create_edge(3001, 3002, 'WORKS_AT', '{}'::jsonb);
END;
$$;

SELECT 'validate_graph: conforming graph passes' AS test;
SELECT (pdb_gql_validate_graph('test_gql_mygraph', 'test_gql_social')->>'valid')::boolean AS valid;

SELECT 'validate_graph: violation_count is zero for conforming graph' AS test;
SELECT (pdb_gql_validate_graph('test_gql_mygraph', 'test_gql_social')->>'violation_count')::int AS violations;

SELECT 'validate_graph: missing KNOWS edge produces warning' AS test;
SELECT jsonb_array_length(result->'violations') > 0 AS has_violations
FROM (SELECT pdb_gql_validate_graph('test_gql_mygraph', 'test_gql_social') AS result) t;

-- Add a Person node missing required "age" property to trigger violation
INSERT INTO pdb_nodes (node_id, graph_id, node_type, properties)
SELECT 3003, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'test_gql_mygraph'),
       'Person', '{"name":"NoAge"}'::jsonb
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = 3003);

SELECT 'validate_graph: missing property detected' AS test;
SELECT EXISTS (
    SELECT 1 FROM jsonb_array_elements(
        pdb_gql_validate_graph('test_gql_mygraph', 'test_gql_social')->'violations'
    ) v WHERE v->>'type' = 'missing_property'
) AS found_violation;

-- ============================================================================
-- Section 5: pdb_gql_drop_graph_type
-- ============================================================================

SELECT 'drop_graph_type: cannot drop type in use' AS test;
DO $$
BEGIN
    PERFORM pdb_gql_drop_graph_type('test_gql_social');
    RAISE NOTICE 'ERROR: should have raised exception';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught expected error: %', SQLERRM;
END;
$$;

-- Create a standalone type and drop it
SELECT pdb_gql_create_graph_type('test_gql_disposable', '[]'::jsonb, '[]'::jsonb);

SELECT 'drop_graph_type: drops unused type' AS test;
SELECT pdb_gql_drop_graph_type('test_gql_disposable');

SELECT 'drop_graph_type: verify removed' AS test;
SELECT count(*) = 0 AS removed
FROM pdb_graph_types WHERE type_name = 'test_gql_disposable';

-- GQL create property graph and validate
SELECT type_name, node_type_count, edge_type_count, graphs_using
  FROM pdb_gql_show_graph_types() ORDER BY type_name;

-- type checking functions
SELECT pdb_is_string('"hello"'::jsonb) AS is_string;
SELECT pdb_is_numeric('42'::jsonb) AS is_numeric;
SELECT pdb_is_boolean('true'::jsonb) AS is_boolean;
SELECT pdb_is_list('[1,2,3]'::jsonb) AS is_list;
SELECT pdb_is_map('{"a": 1}'::jsonb) AS is_map;

-- ============================================================================
-- Cleanup
-- ============================================================================
-- The named graph goes too: while pdb_graphs holds a second graph, the
-- fast paths that assume a single graph (the junction path, and the store
-- reads for chains and degree counts) do not run in this database.
SELECT pdb_drop_graph('test_gql_mygraph');
DELETE FROM pdb_edges WHERE from_node IN (3001, 3002, 3003)
   OR to_node IN (3001, 3002, 3003);
DELETE FROM pdb_nodes WHERE node_id IN (3001, 3002, 3003);
DELETE FROM pdb_edges WHERE from_node IN (3001, 3002, 3003) OR to_node IN (3001, 3002, 3003);
DELETE FROM pdb_graph_type_assignments WHERE graph_name LIKE 'test_gql_%';
DELETE FROM pdb_graph_types WHERE type_name LIKE 'test_gql_%';
