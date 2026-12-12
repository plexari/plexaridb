-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests boolean constants in WHERE: AND true, OR false, NOT, XOR and NULL.
-- A constant operand that cannot change the answer (AND true, OR false)
-- leaves the rows unchanged; one that decides it (AND false, OR true)
-- decides it.  Memgraph issues 2244 and 1665 describe engines that got
-- these wrong.

-- ============================================================================
-- Setup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:Person {name: "Alice", age: 30, active: true}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:Person {name: "Bob", age: 25, active: false}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:Person {name: "Charlie", age: 35, active: true}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:Person {name: "Diana", age: 40, active: true}) RETURN d.name');

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"}) CREATE (a)-[:KNOWS {since: 2020}]->(b) RETURN a.name');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (c:Person {name: "Charlie"}) CREATE (a)-[:MANAGES {since: 2021}]->(c) RETURN a.name');
SELECT pdb_cypher('MATCH (c:Person {name: "Charlie"}), (d:Person {name: "Diana"}) CREATE (c)-[:REPORTS_TO {since: 2022}]->(d) RETURN c.name');

-- ============================================================================
-- Section 1: AND true tautology (must not change results)
-- ============================================================================

-- Baseline: age > 25 returns Alice (30), Charlie (35) and Diana (40).
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 RETURN n.name ORDER BY n.name');

-- AND true appended: the same rows.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 AND true RETURN n.name ORDER BY n.name');

-- AND true prepended: the same rows.
SELECT pdb_cypher('MATCH (n:Person) WHERE true AND n.age > 25 RETURN n.name ORDER BY n.name');

-- AND true chained twice: the same rows.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 AND true AND true RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 2: OR false tautology (must not change results)
-- ============================================================================

-- OR false appended: the same rows as the baseline.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 OR false RETURN n.name ORDER BY n.name');

-- OR false prepended: the same rows as the baseline.
SELECT pdb_cypher('MATCH (n:Person) WHERE false OR n.age > 25 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 3: AND false contradiction (must return empty)
-- ============================================================================

-- AND false: no rows.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 25 AND false RETURN n.name ORDER BY n.name');

-- false AND expr: no rows.
SELECT pdb_cypher('MATCH (n:Person) WHERE false AND n.age > 25 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 4: OR true absorber (must return all)
-- ============================================================================

-- OR true: every Person node.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.age > 100 OR true RETURN n.name ORDER BY n.name');

-- true OR expr: every Person node.
SELECT pdb_cypher('MATCH (n:Person) WHERE true OR n.age > 100 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 5: WHERE true / WHERE false standalone
-- ============================================================================

-- WHERE true returns every node.
SELECT pdb_cypher('MATCH (n:Person) WHERE true RETURN n.name ORDER BY n.name');

-- WHERE false returns none.
SELECT pdb_cypher('MATCH (n:Person) WHERE false RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 6: NOT with boolean literals
-- ============================================================================

-- NOT false is true, so every node matches.
SELECT pdb_cypher('MATCH (n:Person) WHERE NOT false RETURN n.name ORDER BY n.name');

-- NOT true is false, so no node matches.
SELECT pdb_cypher('MATCH (n:Person) WHERE NOT true RETURN n.name ORDER BY n.name');

-- NOT inside a compound condition: NOT (false) AND age > 25.
SELECT pdb_cypher('MATCH (n:Person) WHERE NOT false AND n.age > 25 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 7: XOR with boolean literals
-- ============================================================================

-- active XOR false equals active.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.active XOR false RETURN n.name ORDER BY n.name');

-- active XOR true equals NOT active.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.active XOR true RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 8: NULL three-valued logic with boolean constants
-- ============================================================================

-- NULL AND true is NULL, which WHERE treats as false.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.nonexistent AND true RETURN n.name ORDER BY n.name');

-- NULL OR false is NULL, which WHERE treats as false.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.nonexistent OR false RETURN n.name ORDER BY n.name');

-- NULL AND false is false whatever the NULL would be.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.nonexistent AND false RETURN n.name ORDER BY n.name');

-- NULL OR true is true whatever the NULL would be.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.nonexistent OR true RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 9: Boolean property comparisons with tautologies
-- ============================================================================

-- active = true AND true.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.active = true AND true RETURN n.name ORDER BY n.name');

-- A boolean property used directly as the condition, AND true.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.active AND true RETURN n.name ORDER BY n.name');

-- active <> false AND true.
SELECT pdb_cypher('MATCH (n:Person) WHERE n.active <> false AND true RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 10: Edge traversal with AND true / OR false
-- ============================================================================

-- Baseline: a one-hop relationship match.
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) WHERE a.age > 20 RETURN a.name, b.name');

-- The same with AND true.
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) WHERE a.age > 20 AND true RETURN a.name, b.name');

-- Baseline: a two-hop match.
SELECT pdb_cypher('MATCH (a:Person)-[]->(b)-[]->(c) WHERE a.name = "Alice" RETURN a.name, b.name, c.name');

-- The two-hop match with AND true.
SELECT pdb_cypher('MATCH (a:Person)-[]->(b)-[]->(c) WHERE a.name = "Alice" AND true RETURN a.name, b.name, c.name');

-- ============================================================================
-- Section 11: Complex nested boolean tautologies
-- ============================================================================

-- AND true nested in parentheses.
SELECT pdb_cypher('MATCH (n:Person) WHERE (n.age > 25 AND n.active = true) AND true RETURN n.name ORDER BY n.name');

-- OR false in both branches.
SELECT pdb_cypher('MATCH (n:Person) WHERE (n.age > 25 OR false) AND (n.active = true OR false) RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 12: WITH clause + WHERE with boolean tautologies
-- ============================================================================

-- WITH ... WHERE with AND true.
SELECT pdb_cypher('MATCH (n:Person) WITH n WHERE n.age > 30 AND true RETURN n.name ORDER BY n.name');

-- WITH ... WHERE without AND true, the baseline.
SELECT pdb_cypher('MATCH (n:Person) WITH n WHERE n.age > 30 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 13: OPTIONAL MATCH with AND true
-- ============================================================================

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}) OPTIONAL MATCH (a)-[r:KNOWS]->(b) WHERE b.age > 0 AND true RETURN a.name, b.name');

-- ============================================================================
-- Section 14: EXISTS subquery with AND true
-- ============================================================================

SELECT pdb_cypher('MATCH (n:Person) WHERE EXISTS { MATCH (n)-[:KNOWS]->() } AND true RETURN n.name ORDER BY n.name');

-- The baseline without AND true.
SELECT pdb_cypher('MATCH (n:Person) WHERE EXISTS { MATCH (n)-[:KNOWS]->() } RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 15: UNWIND with boolean tautologies
-- ============================================================================

SELECT pdb_cypher('UNWIND [1,2,3] AS x WITH x WHERE x > 1 AND true RETURN x ORDER BY x');

SELECT pdb_cypher('UNWIND [1,2,3] AS x WITH x WHERE true RETURN x ORDER BY x');

-- ============================================================================
-- Teardown
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
