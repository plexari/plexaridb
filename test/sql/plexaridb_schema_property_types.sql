-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Schema property type introspection
-- Tests pdb_schema_property_types() and pdb_graph_schema() functions

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: clear and create test data
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30, "active": true}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Movie', '{"title": "Matrix", "year": 1999, "rating": 8.7}'::jsonb);
SELECT pdb_create_node(4, 'Movie', '{"title": "Inception", "year": 2010, "rating": 8.8, "tags": ["sci-fi", "action"]}'::jsonb);

SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1, 3, 'WATCHED', '{"rating": 5, "date": "2024-01-01"}'::jsonb);
SELECT pdb_create_edge(2, 4, 'WATCHED', '{"rating": 4}'::jsonb);

-- ============================================================
-- Section 1: pdb_schema_property_types basic output
-- ============================================================
SELECT 'Section 1: property types' AS section;

SELECT entity_kind, entity_label, property_key, property_type, distinct_count
FROM pdb_schema_property_types()
WHERE entity_kind = 'node'
ORDER BY entity_label, property_key, property_type;

-- ============================================================
-- Section 2: Edge property types
-- ============================================================
SELECT 'Section 2: edge property types' AS section;

SELECT entity_kind, entity_label, property_key, property_type, distinct_count
FROM pdb_schema_property_types()
WHERE entity_kind = 'edge'
ORDER BY entity_label, property_key;

-- ============================================================
-- Section 3: Type inference correctness
-- ============================================================
SELECT 'Section 3: type inference' AS section;

-- Integer detection
SELECT property_type FROM pdb_schema_property_types()
WHERE entity_label = 'Person' AND property_key = 'age';

-- Float detection
SELECT property_type FROM pdb_schema_property_types()
WHERE entity_label = 'Movie' AND property_key = 'rating';

-- String detection
SELECT property_type FROM pdb_schema_property_types()
WHERE entity_label = 'Person' AND property_key = 'name';

-- Boolean detection
SELECT property_type FROM pdb_schema_property_types()
WHERE entity_label = 'Person' AND property_key = 'active';

-- Array detection
SELECT property_type FROM pdb_schema_property_types()
WHERE entity_label = 'Movie' AND property_key = 'tags';

-- ============================================================
-- Section 4: Cardinality (distinct_count)
-- ============================================================
SELECT 'Section 4: cardinality' AS section;

SELECT property_key, distinct_count, null_count
FROM pdb_schema_property_types()
WHERE entity_label = 'Person' AND property_key = 'age';

-- ============================================================
-- Section 5: pdb_graph_schema() combined output
-- ============================================================
SELECT 'Section 5: graph schema' AS section;

-- Check node_labels key exists and has entries
SELECT jsonb_array_length(pdb_graph_schema()->'node_labels') > 0 AS has_labels;

-- Check edge_types key exists
SELECT jsonb_array_length(pdb_graph_schema()->'edge_types') > 0 AS has_edge_types;

-- Check relationships key exists
SELECT jsonb_array_length(pdb_graph_schema()->'relationships') > 0 AS has_relationships;

-- ============================================================
-- Section 6: Schema shows correct label counts
-- ============================================================
SELECT 'Section 6: label counts' AS section;

SELECT elem->>'label' AS label, (elem->>'count')::int AS cnt
FROM jsonb_array_elements(pdb_graph_schema()->'node_labels') elem
ORDER BY label;

-- ============================================================
-- Section 7: Schema shows property types in node_labels
-- ============================================================
SELECT 'Section 7: property types in schema' AS section;

SELECT
    nl->>'label' AS label,
    prop->>'key' AS prop_key,
    prop->>'type' AS prop_type
FROM jsonb_array_elements(pdb_graph_schema()->'node_labels') nl,
     jsonb_array_elements(nl->'properties') prop
WHERE nl->>'label' = 'Person'
ORDER BY prop_key;

-- ============================================================
-- Section 8: Relationships in schema
-- ============================================================
SELECT 'Section 8: relationships' AS section;

SELECT
    r->>'source' AS source,
    r->>'edge' AS edge,
    r->>'target' AS target
FROM jsonb_array_elements(pdb_graph_schema()->'relationships') r
ORDER BY source, edge;

-- schema introspection functions
SELECT count(*) AS labels FROM pdb_schema_labels();
SELECT count(*) AS edge_types FROM pdb_schema_edge_types();
SELECT count(*) AS node_properties FROM pdb_schema_node_properties();
SELECT count(*) AS edge_properties FROM pdb_schema_edge_properties();
SELECT pdb_schema_info() IS NOT NULL AS schema_info_ok;

-- schema overview for edges
SELECT count(*) AS schema_edges FROM pdb_schema_edges();
SELECT pdb_schema() IS NOT NULL AS schema_ok;

-- rename operations
SELECT pdb_schema_changes_preview('rename_label'::text, 'Person'::text, 'Human'::text) IS NOT NULL AS preview_ok;

-- introspection functions
SELECT pdb_schema_info() IS NOT NULL AS introspect_ok;
SELECT pdb_schema_overview() IS NOT NULL AS overview_ok;
-- pdb_query_columns describes a SQL query's result columns.
SELECT column_name, column_type FROM pdb_query_columns('SELECT node_id, node_type FROM pdb_nodes');

-- schema prompt / summary
SELECT pdb_schema_summary() IS NOT NULL AS summary_ok;
SELECT pdb_schema_json() IS NOT NULL AS schema_json_ok;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
