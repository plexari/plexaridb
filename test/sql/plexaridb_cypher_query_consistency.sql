-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Query consistency - multi-label filtering and VarExpand predicate correctness
-- Pairs of queries that must produce the same results do

-- ============================================================================
-- Setup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Build test graph:
-- Alice(Person) -KNOWS-> Bob(Person) -WORKS_AT-> Acme(Company) -LOCATED_IN-> NYC(City)
SELECT * FROM pdb_cypher('
    CREATE (a:Person {name: "Alice", age: 30})-[:KNOWS]->(b:Person {name: "Bob", age: 25}),
           (b)-[:WORKS_AT]->(c:Company {name: "Acme"}),
           (c)-[:LOCATED_IN]->(d:City {name: "NYC"})
    RETURN a._id, b._id, c._id, d._id
');

-- ============================================================================
-- Section 1: Multi-label on ScanNodes
-- ============================================================================

-- (n:Person:Company) checks every label, not only the first: a node must
-- carry all of them, so no Person node is returned
SELECT '--- 1a: Multi-label (impossible combo) ---';
SELECT * FROM pdb_cypher('MATCH (n:Person:Company) RETURN n.name');

SELECT '--- 1b: Reversed label order ---';
SELECT * FROM pdb_cypher('MATCH (n:Company:Person) RETURN n.name');

SELECT '--- 1c: Same label twice (valid, redundant) ---';
SELECT * FROM pdb_cypher('MATCH (n:Person:Person) RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 2: Multi-label on Expand destination
-- ============================================================================

SELECT '--- 2a: Expand with multi-label dst ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:WORKS_AT]->(b:Company:Person) RETURN a.name, b.name');

SELECT '--- 2b: Reversed ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:WORKS_AT]->(b:Person:Company) RETURN a.name, b.name');

SELECT '--- 2c: Single label (should work) ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:WORKS_AT]->(b:Company) RETURN a.name, b.name');

-- ============================================================================
-- Section 3: Multi-label on VarExpand destination
-- ============================================================================

SELECT '--- 3a: VarExpand with multi-label dst ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..3]->(b:Company:Person) RETURN a.name, b.name');

SELECT '--- 3b: Reversed ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..3]->(b:Person:Company) RETURN a.name, b.name');

-- ============================================================================
-- Section 4: VarExpand WHERE does not filter intermediate nodes
-- ============================================================================

-- WHERE b.name = "Acme" and a label on b test only the nodes a path ends
-- at, never the nodes it passes through: Alice reaches Acme through Bob,
-- whose name is not "Acme".

SELECT '--- 4a: VarExpand with WHERE (both should reach) ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..3]->(b) WHERE b.name = "Acme" RETURN a.name, b.name ORDER BY a.name');

SELECT '--- 4b: VarExpand with label (both should reach) ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..3]->(b:Company) RETURN a.name, b.name ORDER BY a.name');

SELECT '--- 4c: VarExpand 3 hops to City ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..4]->(b:City) RETURN a.name, b.name ORDER BY a.name');

-- ============================================================================
-- Section 5: Label-order consistency (same query, different label order)
-- ============================================================================

-- These pairs MUST produce identical results
SELECT '--- 5a: (n:Person:Company) ---';
SELECT * FROM pdb_cypher('MATCH (n:Person:Company) RETURN count(n)');

SELECT '--- 5b: (n:Company:Person) ---';
SELECT * FROM pdb_cypher('MATCH (n:Company:Person) RETURN count(n)');

-- ============================================================================
-- Section 6: Multi-MATCH consistency
-- ============================================================================

-- Single pattern vs split MATCH — should give same results
SELECT '--- 6a: Single MATCH ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person)-[:WORKS_AT]->(c:Company) WHERE a.age > b.age RETURN a.name, b.name, c.name');

SELECT '--- 6b: Two MATCHes ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) MATCH (b)-[:WORKS_AT]->(c:Company) WHERE a.age > b.age RETURN a.name, b.name, c.name');

SELECT '--- 6c: WHERE on first MATCH ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) WHERE a.age > b.age MATCH (b)-[:WORKS_AT]->(c:Company) RETURN a.name, b.name, c.name');

-- ============================================================================
-- Section 7: Multi-label in EXISTS/COUNT subqueries
-- ============================================================================

SELECT '--- 7a: EXISTS with multi-label ---';
SELECT * FROM pdb_cypher('MATCH (a:Person) WHERE EXISTS { MATCH (b:Person:Company) } RETURN a.name');

SELECT '--- 7b: COUNT with multi-label ---';
SELECT * FROM pdb_cypher('MATCH (a:Person) RETURN a.name, COUNT { MATCH (b:Person:Company) } AS cnt ORDER BY a.name');

-- ============================================================================
-- Section 8: VarExpand with WHERE and label combined
-- ============================================================================

SELECT '--- 8a: VarExpand with label + WHERE ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..3]->(b:Company) WHERE b.name = "Acme" RETURN a.name, b.name ORDER BY a.name');

SELECT '--- 8b: VarExpand without WHERE (for comparison) ---';
SELECT * FROM pdb_cypher('MATCH (a:Person)-[*1..3]->(b:Company) RETURN a.name, b.name ORDER BY a.name');

-- ============================================================================
-- Cleanup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
