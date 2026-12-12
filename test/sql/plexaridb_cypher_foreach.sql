-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_cypher_foreach.sql - Tests for FOREACH clause
--
-- Tests FOREACH (variable IN list | update_clauses) with CREATE, SET,
-- DELETE and MERGE in its body, and nested FOREACH.  Tests 6 and 7 cover
-- a CASE in SET and OPTIONAL MATCH with WHERE, outside any FOREACH.

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE IF EXISTS pdb_node_id_seq RESTART WITH 1;

-- Helper: replaces each row estimate in the EXPLAIN output with N, so the
-- output does not depend on table statistics.  Each test runs in its own
-- database, so this file defines the helper it uses.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Create initial data
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);

-- ============================================================
-- Test 1: FOREACH with CREATE - create nodes from a list
-- ============================================================
SELECT * FROM pdb_cypher(
    'FOREACH (name IN ["Charlie", "Diana", "Eve"] |
       CREATE (:Person {name: name})
     )
     RETURN "done" AS status',
    NULL);

-- Verify nodes were created
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) RETURN p.name ORDER BY p.name',
    NULL);

-- ============================================================
-- Test 2: FOREACH with SET - update property for each element
-- ============================================================
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) WHERE p.name IN ["Alice", "Bob"]
     WITH collect(p) AS people
     FOREACH (n IN people |
       SET n.verified = true
     )
     RETURN "done" AS status',
    NULL);

-- Verify SET was applied
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) WHERE p.verified = true
     RETURN p.name ORDER BY p.name',
    NULL);

-- ============================================================
-- Test 3: FOREACH with DELETE - delete nodes from collected list
-- ============================================================
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) WHERE p.name IN ["Charlie", "Diana"]
     WITH collect(p) AS people
     FOREACH (n IN people | DETACH DELETE n)
     RETURN "done" AS status',
    NULL);

-- Verify nodes were deleted
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) RETURN p.name ORDER BY p.name',
    NULL);

-- ============================================================
-- Test 4: FOREACH with MERGE - find-or-create from list
-- ============================================================
SELECT * FROM pdb_cypher(
    'FOREACH (name IN ["Alice", "Frank", "Grace"] |
       MERGE (:Person {name: name})
     )
     RETURN "done" AS status',
    NULL);

-- Verify: Alice not duplicated, Frank and Grace created
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) RETURN p.name ORDER BY p.name',
    NULL);

-- ============================================================
-- Test 5: Nested FOREACH - outer variable visible in inner
-- ============================================================
SELECT * FROM pdb_cypher(
    'FOREACH (x IN [1, 2] |
       FOREACH (y IN [10, 20] |
         CREATE (:Cell {x: x, y: y})
       )
     )
     RETURN "done" AS status',
    NULL);

-- Verify: 4 cells with correct x,y combinations
SELECT * FROM pdb_cypher(
    'MATCH (c:Cell) RETURN c.x, c.y ORDER BY c.x, c.y',
    NULL);

-- ============================================================
-- Test 6: CASE expression in SET clause
-- ============================================================
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) WHERE p.age IS NOT NULL
     SET p.category = CASE WHEN p.age >= 30 THEN "senior" ELSE "junior" END
     RETURN p.name, p.category ORDER BY p.name',
    NULL);

-- ============================================================
-- Test 7: OPTIONAL MATCH + WHERE filtering
-- ============================================================
SELECT * FROM pdb_cypher(
    'MATCH (p:Person) WHERE p.name = "Alice"
     OPTIONAL MATCH (p)-[:KNOWS]->(friend:Person)
     RETURN p.name, friend.name ORDER BY p.name',
    NULL);

-- ============================================================
-- Test 8: Parse check for FOREACH
-- ============================================================
SELECT * FROM pdb_cypher_parse(
    'FOREACH (x IN [1,2,3] | CREATE (:Tag {val: x}))');

-- ============================================================
-- Test 9: Explain check for FOREACH
-- ============================================================
SELECT _test_explain(
    'FOREACH (x IN [1,2,3] | CREATE (:Tag {val: x}))');

-- ============================================================
-- A write is seen by the rest of the statement, through every variable
-- bound to what it wrote: after a FOREACH body (each iteration reading the
-- last's), after a CALL body (unit, returning, IN TRANSACTIONS), and
-- through another variable bound to the same node or relationship.  The
-- statements' answers are followed by the rows pdb_nodes and pdb_edges
-- hold afterwards, which must agree with them.
-- ============================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W396R';
DELETE FROM pdb_nodes WHERE node_type IN ('W396', 'W396X');
RESET client_min_messages;
SELECT count(*) AS seeded FROM pdb_cypher('UNWIND range(1, 4) AS i CREATE (:W396 {i: i, k: i})');
SELECT count(*) AS seeded_rel FROM pdb_cypher('MATCH (a:W396 {i: 3}), (b:W396 {i: 4}) CREATE (a)-[:W396R {w: 1}]->(b)');
CREATE TABLE w396_cases (n int, name text, q text);
INSERT INTO w396_cases VALUES
    (1, 'FOREACH: SET +=', 'MATCH (b:W396 {i: 1}) FOREACH (x IN [1] | SET b += {x: 7}) RETURN keys(b) AS k, b.x AS x'),
    (2, 'FOREACH: SET a property, read by WITH', 'MATCH (b:W396 {i: 1}) FOREACH (x IN [1] | SET b.y = 8) WITH b RETURN b.y AS y'),
    (3, 'FOREACH: SET a label', 'MATCH (b:W396 {i: 1}) FOREACH (x IN [1] | SET b:W396L) RETURN labels(b) AS l'),
    (4, 'FOREACH: REMOVE', 'MATCH (b:W396 {i: 2}) FOREACH (x IN [1] | REMOVE b.k) RETURN b.k AS k, keys(b) AS ks'),
    (5, 'FOREACH: SET a relationship', 'MATCH (:W396 {i: 3})-[r:W396R]->() FOREACH (x IN [1] | SET r.q = 1) RETURN r.q AS q'),
    (6, 'FOREACH: nested', 'MATCH (b:W396 {i: 2}) FOREACH (x IN [1] | FOREACH (y IN [2] | SET b.nn = y)) RETURN b.nn AS nn'),
    (7, 'FOREACH: each iteration reads the last', 'MATCH (b:W396 {i: 2}) FOREACH (x IN [1, 2] | SET b.acc = coalesce(b.acc, 0) + x) RETURN b.acc AS acc'),
    (8, 'FOREACH: through the list it walks', 'MATCH (b:W396 {i: 3}) FOREACH (n IN [b] | SET n.fl = 1) RETURN b.fl AS fl'),
    (9, 'FOREACH: a later MATCH', 'MATCH (b:W396 {i: 3}) FOREACH (x IN [1] | SET b.lm = 1) WITH b MATCH (c:W396 {i: 3}) RETURN c.lm AS lm'),
    (10, 'CALL: unit', 'MATCH (b:W396 {i: 4}) CALL { WITH b SET b.u = 1 } RETURN b.u AS u'),
    (11, 'CALL: returning another value', 'MATCH (b:W396 {i: 4}) CALL { WITH b SET b.v = 2 RETURN 1 AS one } RETURN b.v AS v, one'),
    (12, 'CALL: IN TRANSACTIONS', 'MATCH (b:W396 {i: 4}) CALL { WITH b SET b.w = 3 } IN TRANSACTIONS RETURN b.w AS w'),
    (13, 'CALL: a label through the body', 'MATCH (b:W396 {i: 4}) CALL { WITH b SET b:W396C } RETURN labels(b) AS l'),
    (14, 'SET through another variable', 'MATCH (a:W396 {i: 1}), (b:W396) WHERE id(b) = id(a) SET a.al = 1 RETURN b.al AS b_al, a.al AS a_al'),
    (15, 'SET through a WITH alias', 'MATCH (a:W396 {i: 1}) WITH a, a AS b SET a.al2 = 2 RETURN b.al2 AS b_al2'),
    (16, 'REMOVE through another variable', 'MATCH (a:W396 {i: 2}), (b:W396) WHERE id(b) = id(a) REMOVE a.nn RETURN b.nn AS b_nn'),
    (17, 'a label through another variable', 'MATCH (a:W396 {i: 2}), (b:W396) WHERE id(b) = id(a) SET a:W396M RETURN labels(b) AS l'),
    (18, 'MERGE ON MATCH through another variable', 'MATCH (a:W396 {i: 3}), (b:W396), (c:W396 {i: 4}) WHERE id(b) = id(a) MERGE (a)-[:W396R]->(c) ON MATCH SET a.mal = 1 RETURN b.mal AS b_mal');
SELECT n, name, (SELECT string_agg(x::text, ', ') FROM pdb_cypher(q) x) AS answer
  FROM w396_cases ORDER BY n;
SELECT (properties->>'i')::int AS i, properties - 'i' AS stored, node_labels AS labels
  FROM pdb_nodes WHERE node_type = 'W396' ORDER BY 1;
SELECT properties AS stored_rel FROM pdb_edges WHERE edge_type = 'W396R';
DROP TABLE w396_cases;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W396R';
DELETE FROM pdb_nodes WHERE node_type IN ('W396', 'W396X');
RESET client_min_messages;

-- Cleanup
