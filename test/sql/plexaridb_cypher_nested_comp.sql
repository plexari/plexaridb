-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_cypher_nested_comp.sql
-- Tests for: Nested list comprehensions, path variables, edge cases
-- Cypher nested comprehension and path variable edge cases

-- ============================================================================
-- Setup, safe to run twice.  It never drops the extension: dropping it
-- with CASCADE would remove the runtime modules' functions for every later
-- test.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
SET client_min_messages = warning;
-- Delete any earlier Person edges: the path output below shows edge ids
-- 1, 2 and 3.
DELETE FROM pdb_edges WHERE from_node IN (1, 2, 3) OR to_node IN (1, 2, 3);
DELETE FROM pdb_edges WHERE edge_type IN ('KNOWS','LIKES') AND from_node IN (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[])
   OR edge_type IN ('KNOWS','LIKES') AND to_node IN (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[]);
DELETE FROM pdb_node_graphs WHERE node_id IN (1, 2, 3);
DELETE FROM pdb_nodes WHERE node_id IN (1, 2, 3);
-- Restart the edge id sequence so the first pdb_create_edge call below
-- gets edge_id = 1, whatever earlier tests in a shared database drew.  The
-- node ids are explicit (1, 2, 3), and Cypher CREATE moves the node
-- sequence past them if needed.
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;
RESET client_min_messages;

-- Create test graph
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "age": 35}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(1, 3, 'LIKES', '{"weight": 0.8}'::jsonb);

-- ============================================================================
-- Section 1: Nested List Comprehensions
-- ============================================================================

-- 1a. Nested comprehension with different variables
SELECT pdb_cypher('RETURN [x IN [1,2] | [y IN [10,20] | x + y]] AS result');

-- 1b. Triple nesting
SELECT pdb_cypher('RETURN [x IN [1,2] | [y IN [10] | [z IN [100,200] | x + y + z]]] AS result');

-- 1c. Nested with WHERE filter
SELECT pdb_cypher('RETURN [x IN [1,2,3] | [y IN [1,2,3] WHERE y > x | y]] AS result');

-- ============================================================================
-- Section 2: Variable Shadowing in Comprehensions
-- ============================================================================

-- 2a. Inner variable shadows outer (should return inner values)
SELECT pdb_cypher('RETURN [x IN [1,2] | [x IN [10,20] | x]] AS result');

-- 2b. Shadowing does not affect outer iteration
SELECT pdb_cypher('WITH 100 AS base RETURN [x IN [1,2] | [x IN [10,20] | x + base]] AS result');

-- ============================================================================
-- Section 3: Quantified Predicates
-- ============================================================================

-- 3a. ANY
SELECT pdb_cypher('RETURN any(x IN [1,2,3] WHERE x > 2) AS result');

-- 3b. ALL
SELECT pdb_cypher('RETURN all(x IN [2,4,6] WHERE x % 2 = 0) AS result');

-- 3c. NONE
SELECT pdb_cypher('RETURN none(x IN [1,3,5] WHERE x % 2 = 0) AS result');

-- 3d. SINGLE
SELECT pdb_cypher('RETURN single(x IN [1,2,3] WHERE x = 2) AS result');

-- 3e. ANY with empty list
SELECT pdb_cypher('RETURN any(x IN [] WHERE x > 0) AS result');

-- 3f. ALL with empty list
SELECT pdb_cypher('RETURN all(x IN [] WHERE x > 0) AS result');

-- ============================================================================
-- Section 4: DISTINCT
-- ============================================================================

-- 4a. Basic DISTINCT deduplication
SELECT pdb_cypher('UNWIND [1,2,2,3,3,3] AS x RETURN DISTINCT x ORDER BY x');

-- 4b. DISTINCT with expressions
SELECT pdb_cypher('UNWIND [1,2,3,4,5,6] AS x RETURN DISTINCT x % 3 AS mod ORDER BY mod');

-- ============================================================================
-- Section 5: Named Path Variables
-- ============================================================================

-- 5a. Basic path variable
SELECT pdb_cypher('MATCH p = (a:Person)-[:KNOWS]->(b:Person) RETURN a.name, b.name, p ORDER BY a.name, b.name');

-- 5b. Path variable with nodes() function
SELECT pdb_cypher('MATCH p = (a:Person)-[:KNOWS]->(b:Person) RETURN [n IN nodes(p) | n.name] AS names ORDER BY a.name');

-- 5c. Path variable with relationships() function
SELECT pdb_cypher('MATCH p = (a:Person)-[:KNOWS]->(b:Person) RETURN [r IN relationships(p) | r.since] AS since_years ORDER BY a.name');

-- 5d. Path variable with different edge type
SELECT pdb_cypher('MATCH p = (a:Person)-[:LIKES]->(b:Person) RETURN a.name, b.name, relationships(p) AS rels');

-- 5e. Path without path variable still works
SELECT pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.name, b.name ORDER BY a.name, b.name');

-- ============================================================================
-- Section 6: Aggregate in Scalar Context (Error)
-- ============================================================================

-- 6a. count() in list comprehension should error
SELECT pdb_cypher('RETURN [x IN [1,2,3] | count(x)]');

-- 6b. sum() in scalar context should error
SELECT pdb_cypher('RETURN [x IN [1,2,3] | sum(x)]');

-- 6c. collect() in scalar context should error
SELECT pdb_cypher('RETURN [x IN [1,2,3] | collect(x)]');

-- ============================================================================
-- Section 7: Combined Edge Cases
-- ============================================================================

-- 7a. List comprehension with property access on collected graph data.
--     ORDER BY comes before the collect: a bare label scan has no defined
--     row order, and a build of the store can change it.  The
--     comprehension over collected graph data is the subject; the scan
--     order is not.
SELECT pdb_cypher('MATCH (n:Person) WITH n ORDER BY n.name WITH collect(n) AS people RETURN [x IN people | x.name] AS names');

-- 7b. Nested comprehension with UNWIND
SELECT pdb_cypher('UNWIND [[1,2],[3,4]] AS row RETURN [x IN row | x * 10] AS scaled');

-- 7c. Quantified predicate on graph data
SELECT pdb_cypher('MATCH (n:Person) WITH collect(n.age) AS ages RETURN all(a IN ages WHERE a > 20) AS all_adults');

-- 7d. CASE inside list comprehension
SELECT pdb_cypher('RETURN [x IN [1,2,3,4,5] | CASE WHEN x % 2 = 0 THEN ''even'' ELSE ''odd'' END] AS parity');

-- ============================================================================
-- Section 8: Single-Node Pattern Comprehension
-- ============================================================================

-- 8a. Basic single-node pattern comprehension
-- Sorted before asserting: a pattern comprehension walks an unordered
-- label scan, so the list's order is whatever the scan produced, and it
-- shifts when other writes or a store build change the scan.  The
-- comprehension's contents are the subject here, so the test sorts them.
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}) RETURN apoc.coll.sort([(p:Person) | p.name]) AS all_names');

-- 8b. Single-node pattern with WHERE filter
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}) RETURN apoc.coll.sort([(p:Person) WHERE p.age > 28 | p.name]) AS older');

-- 8c. Single-node pattern without label (all nodes)
SELECT pdb_cypher('RETURN apoc.coll.sort([(n) | n.name]) AS names');

-- ============================================================================
-- Section 9: CALL {} with OPTIONAL MATCH
-- ============================================================================

-- 9a. Correlated CALL {} with MATCH returns correct target
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}) CALL { WITH a MATCH (a)-[:KNOWS]->(b) RETURN b } RETURN a.name, b.name AS bname');

-- 9b. Correlated CALL {} with OPTIONAL MATCH, no match returns null
SELECT pdb_cypher('MATCH (a:Person {name: "Carol"}) CALL { WITH a OPTIONAL MATCH (a)-[:KNOWS]->(b) RETURN b } RETURN a.name, b');

-- 9c. Correlated CALL {} with aggregate
SELECT pdb_cypher('MATCH (a:Person) CALL { WITH a MATCH (a)-[:KNOWS]->(b) RETURN count(b) AS cnt } RETURN a.name AS name, cnt ORDER BY name');

-- ============================================================================
-- Cleanup, scoped to this file's rows.  It never drops the extension:
-- that would remove the loaded module functions for every later test.
-- ============================================================================
DELETE FROM pdb_edges WHERE from_node IN (1, 2, 3) OR to_node IN (1, 2, 3);
DELETE FROM pdb_nodes WHERE node_id IN (1, 2, 3);
