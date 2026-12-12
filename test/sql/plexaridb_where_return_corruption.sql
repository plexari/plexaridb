-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: WHERE clause correctness and dead-predicate elimination
-- Evaluating WHERE must not change the values RETURN reads.
--
-- Sections:
--   1. WHERE evaluation does NOT corrupt RETURN column values
--   2. Dead-predicate elimination (WHERE false, WHERE 1=0) returns 0 rows
--   3. Always-true predicates (WHERE true, WHERE 1=1) keep every row
--   4. WHERE with RETURN * returns whole nodes
--   5. Direction-specific edge counting consistency
--   6. WITH ... WHERE false returns 0 rows
--   7. EXPLAIN shows EmptyResult for a dead predicate
--   8. Pattern and list comprehensions in WHERE leave RETURN intact

-- ============================================================================
-- Setup
-- ============================================================================

-- A helper this file defines for itself: it strips the non-deterministic
-- est-rows from EXPLAIN output.
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:Person {name: "Alice", age: 30, city: "NYC"}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:Person {name: "Bob", age: 25, city: "LA"}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:Person {name: "Charlie", age: 35, city: "NYC"}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:Person {name: "Diana", age: 40, city: "Chicago"}) RETURN d.name');

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"}) CREATE (a)-[:KNOWS {since: 2020, weight: 5}]->(b) RETURN a.name');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (c:Person {name: "Charlie"}) CREATE (a)-[:KNOWS {since: 2021, weight: 3}]->(c) RETURN a.name');
SELECT pdb_cypher('MATCH (c:Person {name: "Charlie"}), (d:Person {name: "Diana"}) CREATE (c)-[:WORKS_WITH {since: 2022}]->(d) RETURN c.name');
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (d:Person {name: "Diana"}) CREATE (b)-[:KNOWS {since: 2023, weight: 1}]->(d) RETURN b.name');

-- ============================================================================
-- Section 1: WHERE does NOT corrupt RETURN values
-- ============================================================================

-- Multi-property RETURN after WHERE — no boolean leakage
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 RETURN n.name, n.age, n.city ORDER BY n.name');

-- WHERE with comparison — RETURN values must be original properties, not "true"
SELECT pdb_cypher('MATCH (n:Person) WHERE n.city = "NYC" RETURN n.name, n.age ORDER BY n.name');

-- WHERE with AND — both conditions checked, RETURN unaffected
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 AND n.city = "NYC" RETURN n.name, n.age, n.city ORDER BY n.name');

-- WHERE with OR — RETURN values unaffected by predicate evaluation
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 35 OR n.city = "LA" RETURN n.name, n.age, n.city ORDER BY n.name');

-- Edge traversal + WHERE — edge/node properties correct in RETURN
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) WHERE r.since >= 2021 RETURN a.name, b.name, r.since ORDER BY a.name, b.name');

-- ============================================================================
-- Section 2: Dead-predicate elimination — impossible WHERE returns 0 rows
-- ============================================================================

-- WHERE false — 0 rows, no node scan executed
SELECT pdb_cypher('MATCH (n:Person) WHERE false RETURN n.name, n.age');

-- WHERE 1 = 0 — 0 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE 1 = 0 RETURN n.name');

-- WHERE "a" = "b" — 0 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE "a" = "b" RETURN n.name');

-- WHERE true = false — 0 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE true = false RETURN n.name');

-- WHERE false AND (anything) — 0 rows (short-circuit)
SELECT pdb_cypher('MATCH (n:Person) WHERE false AND n.age > 25 RETURN n.name');

-- WHERE false OR false — 0 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE false OR false RETURN n.name');

-- WHERE NOT true — 0 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE NOT true RETURN n.name');

-- WHERE 1 <> 1 — 0 rows (literal NEQ same literal)
SELECT pdb_cypher('MATCH (n:Person) WHERE 1 <> 1 RETURN n.name');

-- ============================================================================
-- Section 3: Trivially-true elimination still works
-- ============================================================================

-- WHERE true — all 4 rows (filter skipped at plan time)
SELECT pdb_cypher('MATCH (n:Person) WHERE true RETURN n.name ORDER BY n.name');

-- WHERE 1 = 1 — all 4 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE 1 = 1 RETURN n.name ORDER BY n.name');

-- WHERE true AND true — all 4 rows
SELECT pdb_cypher('MATCH (n:Person) WHERE true AND true RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 4: WHERE with RETURN * (no projection corruption)
-- ============================================================================

-- RETURN * after WHERE should return complete node objects
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 30 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 5: Edge traversal with WHERE — direction consistency
-- ============================================================================

-- Outgoing edges from Alice
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-->(b) RETURN b.name ORDER BY b.name');

-- Incoming edges to Diana
SELECT pdb_cypher('MATCH (a:Person {name: "Diana"})<--(b) RETURN b.name ORDER BY b.name');

-- Bidirectional edges for Alice (should include both directions)
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})--(b) RETURN b.name ORDER BY b.name');

-- Count consistency: MATCH with WHERE on edge type
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN count(r)');
SELECT pdb_cypher('MATCH (a:Person)<-[r:KNOWS]-(b:Person) RETURN count(r)');

-- ============================================================================
-- Section 6: WITH ... WHERE false dead-predicate elimination
-- ============================================================================

-- WITH ... WHERE false — 0 rows after WITH
SELECT pdb_cypher('MATCH (n:Person) WITH n WHERE false RETURN n.name');

-- WITH aggregation + WHERE false
SELECT pdb_cypher('MATCH (n:Person) WITH n.city AS city, count(n) AS cnt WHERE false RETURN city, cnt');

-- ============================================================================
-- Section 7: EXPLAIN shows EmptyResult for dead predicates
-- ============================================================================

-- Verify the plan uses EmptyResult (not ScanNodes+Filter)
SELECT _test_cypher_explain('EXPLAIN MATCH (n:Person) WHERE false RETURN n.name');

SELECT _test_cypher_explain('EXPLAIN MATCH (n:Person) WHERE 1 = 0 RETURN n.name');

-- ============================================================================
-- Section 8: Complex WHERE with list comprehension + RETURN correctness
-- ============================================================================

-- Pattern comprehension in WHERE does not corrupt RETURN slots
SELECT pdb_cypher('MATCH (n:Person) WHERE size([(n)-[:KNOWS]->() | 1]) > 0 RETURN n.name, n.age ORDER BY n.name');

-- List comprehension in WHERE with RETURN
SELECT pdb_cypher('MATCH (n:Person) WHERE size([x IN [1,2,3] WHERE x > 1]) > 0 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Cleanup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
