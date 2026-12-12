-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: UNWIND after CALL{} consistency and UNWIND scalar handling
-- A CALL {} that writes keeps its writes whatever the UNWIND after it
-- produces; the cases follow ones reported against other engines
-- (Memgraph issue 872, AgensGraph issue 735)

-- ============================================================================
-- Setup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- ============================================================================
-- Section 1: UNWIND null should produce 0 rows (not 1 row with null)
-- ============================================================================

-- UNWIND null => 0 rows (null is not a list)
SELECT pdb_cypher('UNWIND null AS x RETURN x');

-- UNWIND [null] => 1 row (list with one null element)
SELECT pdb_cypher('UNWIND [null] AS x RETURN x');

-- ============================================================================
-- Section 2: UNWIND on non-list non-null values should error
-- (as in Neo4j: answering 0 rows would hide a query's mistake).
-- ============================================================================

-- UNWIND integer => error
SELECT pdb_cypher('UNWIND 42 AS x RETURN x');

-- UNWIND string => error
SELECT pdb_cypher('UNWIND "hello" AS x RETURN x');

-- UNWIND boolean => error
SELECT pdb_cypher('UNWIND true AS x RETURN x');

-- UNWIND false => error
SELECT pdb_cypher('UNWIND false AS x RETURN x');

-- UNWIND map => error (maps are not lists)
SELECT pdb_cypher('UNWIND {a: 1, b: 2} AS x RETURN x');

-- ============================================================================
-- Section 3: UNWIND of a list
-- ============================================================================

-- UNWIND normal list => 3 rows
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x ORDER BY x');

-- UNWIND empty list => 0 rows
SELECT pdb_cypher('UNWIND [] AS x RETURN x');

-- UNWIND list with mixed types => 3 rows
SELECT pdb_cypher('UNWIND [1, "two", true] AS x RETURN x');

-- UNWIND nested list => 2 rows (each element is a list)
SELECT pdb_cypher('UNWIND [[1, 2], [3, 4]] AS x RETURN x');

-- ============================================================================
-- Section 4: CALL{} then UNWIND consistency (memgraph#872)
-- ============================================================================

-- Setup: create some nodes
SELECT pdb_cypher('CREATE (a:CallTest {name: "Alice"}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:CallTest {name: "Bob"}) RETURN b.name');

-- Query 1: CALL with side effect + UNWIND + MATCH WHERE false
-- The CALL should execute (create a node), UNWIND + MATCH WHERE false produces 0 result rows,
-- but the CREATE side effect persists
SELECT pdb_cypher('
CALL { CREATE (n:Created {src: "q1"}) RETURN n }
UNWIND [0] AS x
MATCH (m:CallTest) WHERE false
DELETE m
RETURN count(m) AS deleted
');

-- Verify: one :Created node exists
SELECT pdb_cypher('MATCH (n:Created {src: "q1"}) RETURN count(n) AS cnt');

-- Query 2: Same without UNWIND - should be consistent
SELECT pdb_cypher('
CALL { CREATE (n:Created {src: "q2"}) RETURN n }
MATCH (m:CallTest) WHERE false
DELETE m
RETURN count(m) AS deleted
');

-- Verify: both :Created nodes exist
SELECT pdb_cypher('MATCH (n:Created) RETURN count(n) AS cnt');

-- ============================================================================
-- Section 5: UNWIND empty array after CALL (side effects persist)
-- ============================================================================

SELECT pdb_cypher('
CALL { CREATE (n:Created {src: "empty_unwind"}) RETURN n }
UNWIND [] AS nothing
RETURN nothing
');

-- Verify: the node was still created
SELECT pdb_cypher('MATCH (n:Created {src: "empty_unwind"}) RETURN count(n) AS cnt');

-- ============================================================================
-- Section 6: UNWIND feeds into CALL (each element triggers CALL)
-- ============================================================================

SELECT pdb_cypher('
UNWIND [10, 20, 30] AS x
CALL { WITH x CREATE (n:Numbered) SET n.val = x RETURN n }
RETURN x, n.val AS created_val
ORDER BY x
');

-- Verify: 3 numbered nodes created
SELECT pdb_cypher('MATCH (n:Numbered) RETURN n.val ORDER BY n.val');

-- ============================================================================
-- Section 7: UNWIND -> CALL -> filter to 0 rows (side effects persist)
-- ============================================================================

SELECT pdb_cypher('
UNWIND [100, 200] AS x
CALL { With x CREATE (n:Filtered) SET n.val = x RETURN n }
WITH x, n
MATCH (m) WHERE false
RETURN count(m) AS cnt
');

-- Verify: 2 filtered nodes created despite downstream filter
SELECT pdb_cypher('MATCH (n:Filtered) RETURN count(n) AS cnt');

-- ============================================================================
-- Section 8: OPTIONAL MATCH producing null, then UNWIND null property
-- ============================================================================

SELECT pdb_cypher('CREATE (a:WithItems {items: [10, 20, 30]}) RETURN a');

-- UNWIND non-null property -> 3 rows
SELECT pdb_cypher('
MATCH (a:WithItems)
WITH a, a.items AS items
UNWIND items AS x
RETURN x
ORDER BY x
');

-- UNWIND null from failed OPTIONAL MATCH -> 0 rows
SELECT pdb_cypher('
MATCH (a:WithItems)
OPTIONAL MATCH (a)-[:NOPE]->(b)
WITH a, b.items AS items
UNWIND items AS x
RETURN x
');

-- ============================================================================
-- Section 9: CALL with OPTIONAL MATCH inside on empty DB subset
-- ============================================================================

-- OPTIONAL MATCH inside CALL + UNWIND after (memgraph#872 exact pattern)
SELECT pdb_cypher('
CALL { OPTIONAL MATCH (q:NoExist) CREATE (m:FromOptional {v: 1}) RETURN m } // -- label-absent: a match that finds nothing
UNWIND [0] AS n
MATCH (x:NoExist) WHERE false // -- label-absent: a match that finds nothing
DELETE x
RETURN count(x) AS deleted
');

-- Same without UNWIND - must be consistent
SELECT pdb_cypher('
CALL { OPTIONAL MATCH (q:NoExist) CREATE (m:FromOptional {v: 2}) RETURN m } // -- label-absent: a match that finds nothing
MATCH (x:NoExist) WHERE false // -- label-absent: a match that finds nothing
DELETE x
RETURN count(x) AS deleted
');

-- Both should have created nodes
SELECT pdb_cypher('MATCH (n:FromOptional) RETURN n.v ORDER BY n.v');

-- ============================================================================
-- Section 10: Variable-length [*1..1] vs fixed-length edge consistency
-- ============================================================================

-- Setup graph for edge tests
SELECT pdb_cypher('CREATE (p:ENode {name: "P1"}), (q:ENode {name: "P2"}), (r:ENode {name: "P3"}), (p)-[:EEDGE]->(q), (q)-[:EEDGE]->(r) RETURN count(*)');

-- Fixed-length edge
SELECT pdb_cypher('
MATCH (a:ENode {name: "P1"})
WITH a
OPTIONAL MATCH (a)-[r:EEDGE]->(b)
RETURN a.name AS src, b.name AS dst
ORDER BY dst
');

-- Variable-length [*1..1] (should be equivalent to fixed)
SELECT pdb_cypher('
MATCH (a:ENode {name: "P1"})
WITH a
OPTIONAL MATCH (a)-[*1..1]->(b:ENode)
RETURN a.name AS src, b.name AS dst
ORDER BY dst
');

-- Chained OPTIONAL MATCH with fixed-length
SELECT pdb_cypher('
MATCH (a:ENode {name: "P1"})
WITH a
OPTIONAL MATCH (a)-[:EEDGE]->(b)
OPTIONAL MATCH (b)-[:EEDGE]->(c)
RETURN a.name, b.name AS mid, c.name AS end_node
');

-- Chained OPTIONAL MATCH with var-length [*1..1] + WITH
SELECT pdb_cypher('
MATCH (a:ENode {name: "P1"})
WITH a
OPTIONAL MATCH (a)-[*1..1]->(b:ENode)
WITH a, b
OPTIONAL MATCH (b)-[:EEDGE]->(c)
RETURN a.name, b.name AS mid, c.name AS end_node
');

-- ============================================================================
-- Cleanup
-- ============================================================================

SELECT pdb_cypher('MATCH (n:CallTest) DETACH DELETE n RETURN count(n)');
SELECT pdb_cypher('MATCH (n:Created) DETACH DELETE n RETURN count(n)');
SELECT pdb_cypher('MATCH (n:Numbered) DETACH DELETE n RETURN count(n)');
SELECT pdb_cypher('MATCH (n:Filtered) DETACH DELETE n RETURN count(n)');
SELECT pdb_cypher('MATCH (n:WithItems) DETACH DELETE n RETURN count(n)');
SELECT pdb_cypher('MATCH (n:FromOptional) DETACH DELETE n RETURN count(n)');
SELECT pdb_cypher('MATCH (n:ENode) DETACH DELETE n RETURN count(n)');
