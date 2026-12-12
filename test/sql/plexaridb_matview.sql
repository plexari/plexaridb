-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- PlexariDB Materialized Graph Views Regression Test
-- ==============================================================================
-- Tests create, refresh, and drop of materialized graph views.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create test data
SELECT pdb_create_node(200, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(201, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(202, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_edge(200, 201, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(200, 202, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(201, 202, 'KNOWS', '{}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Create Materialized View Tests
-- ==============================================================================

-- Test 1: Create a materialized view
SELECT 'Create matview' AS test_description;
SELECT pdb_create_materialized_view(
    'person_names',
    'MATCH (p:Person) RETURN p.name AS name ORDER BY name'
);

-- Test 2: Verify backing table exists and has data
SELECT 'Verify matview data' AS test_description;
SELECT * FROM pdb_matview_person_names;

-- Test 3: Verify catalog entry
SELECT 'Verify catalog' AS test_description;
SELECT view_name, cypher_query FROM pdb_materialized_views
WHERE view_name = 'person_names';

-- ==============================================================================
-- Refresh Materialized View Tests
-- ==============================================================================

-- Test 4: Add more data
SET client_min_messages TO warning;
SELECT pdb_create_node(203, 'Person', '{"name": "Diana", "age": 28}'::jsonb);
RESET client_min_messages;

-- Test 5: Refresh the view
SELECT 'Refresh matview' AS test_description;
SELECT pdb_refresh_materialized_view('person_names');

-- Test 6: Verify refreshed data includes new person
SELECT 'Verify refreshed data' AS test_description;
SELECT * FROM pdb_matview_person_names;

-- ==============================================================================
-- Drop Materialized View Tests
-- ==============================================================================

-- Test 7: Drop the view
SELECT 'Drop matview' AS test_description;
SELECT pdb_drop_materialized_view('person_names');

-- Test 8: Verify catalog entry removed
SELECT 'Verify catalog cleared' AS test_description;
SELECT COUNT(*) AS remaining FROM pdb_materialized_views
WHERE view_name = 'person_names';

-- ==============================================================================
-- Cleanup
-- ==============================================================================

-- ==============================================================================
-- Listing functions: label hierarchy, materialized views, graph views
-- ==============================================================================

-- The hierarchy lists each declared parent and the grandparent it implies
SELECT pdb_label_extends('Employee', 'Person') AS employee_extends;
SELECT pdb_label_extends('Manager', 'Employee') AS manager_extends;
SELECT child_type, parent_type, depth FROM pdb_label_hierarchy_view();

-- The list of materialized graph views holds the one defined
SELECT pdb_create_materialized_view(
    'person_ages',
    'MATCH (p:Person) RETURN p.age AS age ORDER BY age'
);
SELECT view_name, query_count, refreshed_at IS NOT NULL AS refreshed
FROM pdb_list_materialized_views();
SELECT pdb_drop_materialized_view('person_ages');
SELECT count(*) AS matviews_after_drop FROM pdb_list_materialized_views();

-- The list of graph views holds the tracked view, fresh after its creation
SELECT pdb_create_graph_view('person_count_view',
    'SELECT count(*) AS n FROM plexaridb.pdb_nodes', '5 minutes', false) ->> 'status' AS graph_view_status;
SELECT view_name, auto_refresh, refresh_interval, stale FROM pdb_list_graph_views();
DROP MATERIALIZED VIEW plexaridb.person_count_view;
DELETE FROM pdb_graph_views WHERE view_name = 'person_count_view';

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
