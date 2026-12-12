-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression test: GQL Functions & Expressions
-- Tests: pdb_gql_element_id, pdb_gql_value_type, pdb_gql_is_typed,
--        pdb_gql_label, pdb_gql_labels, pdb_gql_type,
--        pdb_gql_start_node, pdb_gql_end_node
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: pdb_gql_element_id
-- ============================================================================

SELECT 'element_id: extracts _id from node' AS test;
SELECT pdb_gql_element_id('{"_id": 42, "_labels": ["Person"]}'::jsonb) = 42 AS correct;

SELECT 'element_id: extracts node_id fallback' AS test;
SELECT pdb_gql_element_id('{"node_id": 99}'::jsonb) = 99 AS correct;

SELECT 'element_id: extracts edge_id fallback' AS test;
SELECT pdb_gql_element_id('{"edge_id": 77}'::jsonb) = 77 AS correct;

SELECT 'element_id: a map that is not a node or relationship is refused' AS test;
SELECT pdb_gql_element_id('{"name": "test"}'::jsonb);

-- ============================================================================
-- Section 2: pdb_gql_value_type
-- ============================================================================

SELECT 'value_type: STRING' AS test;
SELECT pdb_gql_value_type('"hello"'::jsonb) = 'STRING' AS correct;

SELECT 'value_type: INTEGER' AS test;
SELECT pdb_gql_value_type('42'::jsonb) = 'INTEGER' AS correct;

SELECT 'value_type: FLOAT' AS test;
SELECT pdb_gql_value_type('3.14'::jsonb) = 'FLOAT' AS correct;

SELECT 'value_type: BOOLEAN' AS test;
SELECT pdb_gql_value_type('true'::jsonb) = 'BOOLEAN' AS correct;

SELECT 'value_type: NULL' AS test;
SELECT pdb_gql_value_type('null'::jsonb) = 'NULL' AS correct;

SELECT 'value_type: LIST' AS test;
SELECT pdb_gql_value_type('[1,2,3]'::jsonb) = 'LIST' AS correct;

SELECT 'value_type: MAP' AS test;
SELECT pdb_gql_value_type('{"a":1}'::jsonb) = 'MAP' AS correct;

SELECT 'value_type: NODE (has _id and _labels)' AS test;
SELECT pdb_gql_value_type('{"_id":1,"_labels":["Person"]}'::jsonb) = 'NODE' AS correct;

SELECT 'value_type: EDGE (has _id, _type, _start, _end)' AS test;
SELECT pdb_gql_value_type('{"_id":5,"_type":"KNOWS","_start":1,"_end":2}'::jsonb) = 'EDGE' AS correct;

SELECT 'value_type: SQL NULL input' AS test;
SELECT pdb_gql_value_type(NULL) = 'NULL' AS correct;

-- ============================================================================
-- Section 3: pdb_gql_is_typed
-- ============================================================================

SELECT 'is_typed: string matches STRING' AS test;
SELECT pdb_gql_is_typed('"hello"'::jsonb, 'STRING') AS matches;

SELECT 'is_typed: integer matches INTEGER' AS test;
SELECT pdb_gql_is_typed('42'::jsonb, 'INTEGER') AS matches;

SELECT 'is_typed: case insensitive type name' AS test;
SELECT pdb_gql_is_typed('"hello"'::jsonb, 'string') AS matches;

SELECT 'is_typed: mismatch returns false' AS test;
SELECT NOT pdb_gql_is_typed('"hello"'::jsonb, 'INTEGER') AS no_match;

-- ============================================================================
-- Section 4: pdb_gql_label
-- ============================================================================

SELECT 'label: extracts from _labels array' AS test;
SELECT pdb_gql_label('{"_id":1,"_labels":["Person","Employee"]}'::jsonb) = 'Person' AS correct;

SELECT 'label: extracts from _label string' AS test;
SELECT pdb_gql_label('{"_id":1,"_label":"Company"}'::jsonb) = 'Company' AS correct;

SELECT 'label: a map that is not a node is refused' AS test;
SELECT pdb_gql_label('{"name":"test"}'::jsonb);

-- ============================================================================
-- Section 5: pdb_gql_labels
-- ============================================================================

SELECT 'labels: returns all labels' AS test;
SELECT pdb_gql_labels('{"_id":1,"_labels":["Person","Employee"]}'::jsonb)
    = ARRAY['Person','Employee'] AS correct;

SELECT 'labels: single _label becomes array' AS test;
SELECT pdb_gql_labels('{"_id":1,"_label":"Company"}'::jsonb) = ARRAY['Company'] AS correct;

SELECT 'labels: a node without labels has none' AS test;
SELECT pdb_gql_labels('{"_id":1}'::jsonb) = '{}'::text[] AS empty;

SELECT 'labels: a map that is not a node is refused' AS test;
SELECT pdb_gql_labels('{"name":"test"}'::jsonb);

-- ============================================================================
-- Section 6: pdb_gql_type
-- ============================================================================

SELECT 'type: extracts _type from edge' AS test;
SELECT pdb_gql_type('{"_id":5,"_type":"KNOWS","_start":1,"_end":2}'::jsonb) = 'KNOWS' AS correct;

SELECT 'type: extracts edge_type fallback' AS test;
SELECT pdb_gql_type('{"edge_type":"WORKS_AT"}'::jsonb) = 'WORKS_AT' AS correct;

SELECT 'type: a map that is not a relationship is refused' AS test;
SELECT pdb_gql_type('{"name":"test"}'::jsonb);

-- ============================================================================
-- Section 7: pdb_gql_start_node / pdb_gql_end_node
-- ============================================================================

SELECT 'start_node: extracts _start' AS test;
SELECT pdb_gql_start_node('{"_id":5,"_type":"KNOWS","_start":10,"_end":20}'::jsonb) = 10 AS correct;

SELECT 'start_node: extracts from_node fallback' AS test;
SELECT pdb_gql_start_node('{"from_node":15}'::jsonb) = 15 AS correct;

SELECT 'end_node: extracts _end' AS test;
SELECT pdb_gql_end_node('{"_id":5,"_type":"KNOWS","_start":10,"_end":20}'::jsonb) = 20 AS correct;

SELECT 'end_node: extracts to_node fallback' AS test;
SELECT pdb_gql_end_node('{"to_node":25}'::jsonb) = 25 AS correct;

SELECT 'start_node: a map that is not a relationship is refused' AS test;
SELECT pdb_gql_start_node('{"name":"test"}'::jsonb);

SELECT 'end_node: a map that is not a relationship is refused' AS test;
SELECT pdb_gql_end_node('{"name":"test"}'::jsonb);

-- The GQL functions print their values for a node, an edge and a scalar.
SELECT pdb_gql_element_id('{"_id": 42}'::jsonb) AS element_id;
SELECT pdb_gql_type('{"_type": "KNOWS"}'::jsonb) AS gql_type;
SELECT pdb_gql_value_type('"hello"'::jsonb) AS value_type;
SELECT pdb_gql_is_typed('{"_id": 1, "labels": ["Person"]}'::jsonb, 'Person') AS is_person;
-- "labels" is not the key a node carries its labels under ("_labels"), so
-- the map is refused rather than answered as a node with none.
SELECT pdb_gql_labels('{"labels": ["Person", "Employee"]}'::jsonb) AS gql_labels;
-- The entity check the accessors share: a map with an id passes, anything
-- else is refused naming the argument.
SELECT _pdb_require_gql_entity('{"_id": 1}'::jsonb, 'e', ARRAY[]::text[])::text = '' AS entity_passes;
\set VERBOSITY terse
SELECT _pdb_require_gql_entity('[1]'::jsonb, 'e', ARRAY[]::text[]);
\set VERBOSITY default
