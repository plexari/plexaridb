-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Composite WHERE condition optimization
-- Verifies that multiple equality conditions on JSONB properties
-- are merged into a single GIN-indexable @> containment check.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: replaces the estimated row counts in EXPLAIN output with N, so
-- the output does not depend on table statistics.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Setup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30, "city": "NYC", "active": true}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25, "city": "LA", "active": true}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35, "city": "NYC", "active": false}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Diana", "age": 30, "city": "NYC", "active": true}'::jsonb);
SELECT pdb_create_node(5, 'Employee', '{"name": "Eve", "age": 28, "dept": "Eng"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019}'::jsonb);

-- ============================================================
-- Section 1: Two equality conditions (string + numeric)
-- ============================================================
SELECT 'Section 1: two equality conditions' AS section;

-- Should match Alice and Diana (name is string eq, age is numeric eq)
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.city = ''NYC'' AND n.age = 30 RETURN n.name ORDER BY n.name');

-- ============================================================
-- Section 2: Three equality conditions
-- ============================================================
SELECT 'Section 2: three equality conditions' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.city = ''NYC'' AND n.age = 30 AND n.active = true RETURN n.name');

-- ============================================================
-- Section 3: Mixed equality + inequality
-- ============================================================
SELECT 'Section 3: mixed equality + inequality' AS section;

-- Equality on city, inequality on age
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.city = ''NYC'' AND n.age > 28 RETURN n.name ORDER BY n.name');

-- ============================================================
-- Section 4: Single equality (no merge, fallback)
-- ============================================================
SELECT 'Section 4: single equality fallback' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.city = ''NYC'' RETURN n.name ORDER BY n.name');

-- ============================================================
-- Section 5: Multiple labels
-- ============================================================
SELECT 'Section 5: multiple labels' AS section;

SELECT pdb_create_node(6, 'Person', '{"name": "Frank", "age": 40, "city": "NYC"}'::jsonb);
-- Add Employee label too
UPDATE pdb_nodes SET node_labels = ARRAY['Person', 'Employee'] WHERE node_id = 6;

SELECT * FROM pdb_cypher('MATCH (n:Person:Employee) RETURN n.name');

-- ============================================================
-- Section 6: Equality conditions with Expand
-- ============================================================
SELECT 'Section 6: equality with expand' AS section;

SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) WHERE b.city = ''NYC'' AND b.active = false RETURN b.name');

-- ============================================================
-- Section 7: Count with composite WHERE
-- ============================================================
SELECT 'Section 7: count with composite' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.city = ''NYC'' AND n.active = true RETURN count(n)');

-- ============================================================
-- Section 8: Boolean + string equality merge
-- ============================================================
SELECT 'Section 8: boolean + string merge' AS section;

SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.active = true AND n.city = ''LA'' RETURN n.name');

-- ====================================================================
-- Predicate simplification (IN+EQ, IN+IN, EQ+EQ)
-- Redundant predicates on the same property are simplified before pushdown.
-- ====================================================================

-- Setup: four PS670 nodes
SELECT pdb_create_node(67001, 'PS670', '{"name": "Alice", "age": 30, "dept": "Eng"}'::jsonb);
SELECT pdb_create_node(67002, 'PS670', '{"name": "Bob", "age": 25, "dept": "Sales"}'::jsonb);
SELECT pdb_create_node(67003, 'PS670', '{"name": "Charlie", "age": 35, "dept": "Eng"}'::jsonb);
SELECT pdb_create_node(67004, 'PS670', '{"name": "Diana", "age": 28, "dept": "HR"}'::jsonb);

-- IN + EQ: intersection
SELECT pdb_cypher('MATCH (n:PS670) WHERE n.name IN ["Alice", "Bob", "Charlie"] AND n.name = "Alice" RETURN n.name');

-- IN + IN: intersection
SELECT pdb_cypher('MATCH (n:PS670) WHERE n.name IN ["Alice", "Bob"] AND n.name IN ["Bob", "Charlie"] RETURN n.name');

-- EQ + EQ same value: should still return result
SELECT pdb_cypher('MATCH (n:PS670) WHERE n.name = "Alice" AND n.name = "Alice" RETURN n.name');

-- EQ + EQ different values: contradiction = empty result
SELECT pdb_cypher('MATCH (n:PS670) WHERE n.name = "Alice" AND n.name = "Bob" RETURN n.name');

-- Complex combined: IN + range
SELECT pdb_cypher('MATCH (n:PS670) WHERE n.name IN ["Alice", "Bob", "Charlie"] AND n.age > 28 RETURN n.name ORDER BY n.name');

-- EXPLAIN shows the simplified predicate pushed down into the SQL
SELECT _test_explain('MATCH (n:PS670) WHERE n.name IN ["Alice", "Bob"] AND n.name = "Alice" RETURN n.name')
    LIKE '%pushdown%' AS simplified_pushdown;

-- Cleanup: the PS670 nodes
DELETE FROM pdb_nodes WHERE node_id BETWEEN 67001 AND 67004;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
