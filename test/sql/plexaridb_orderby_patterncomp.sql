-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression tests: ORDER BY Pattern Comprehension + values()
--
-- Tests pattern comprehension in ORDER BY, ORDER BY non-RETURN variables,
-- ORDER BY with SKIP/LIMIT, ascending and descending order, and the values()
-- function.
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Setup test data
-- ============================================================================
SELECT * FROM pdb_cypher('
  CREATE (a:OBPTest {name: "Alice", age: 30})-[:KNOWS]->(b:OBPTest {name: "Bob", age: 25}),
         (a)-[:KNOWS]->(c:OBPTest {name: "Charlie", age: 35}),
         (b)-[:KNOWS]->(c),
         (d:OBPTest {name: "Dave", age: 20})
  RETURN count(*) AS created
');

-- ============================================================================
-- 1. Pattern comprehension in ORDER BY sorts without crashing
-- ============================================================================

-- ORDER BY size of pattern comprehension
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name
  ORDER BY size([(n)-[:KNOWS]->() | 1]) DESC
');

-- ORDER BY pattern comprehension with WHERE filter
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name
  ORDER BY size([(n)-[:KNOWS]->(m) WHERE m.age > 25 | 1]) DESC
');

-- Pattern comprehension in both RETURN and ORDER BY
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name, [(n)-[:KNOWS]->(m) | m.name] AS friends
  ORDER BY size([(n)-[:KNOWS]->(m) | m.name]) DESC
');

-- ============================================================================
-- 2. ORDER BY on variables not in RETURN
-- ============================================================================

-- Sort by property not in RETURN
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name
  ORDER BY n.age
');

-- Sort descending by a property not in RETURN
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name
  ORDER BY n.age DESC
');

-- ============================================================================
-- 3. ORDER BY with SKIP and LIMIT
-- ============================================================================

-- SKIP + LIMIT
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name
  ORDER BY n.age
  SKIP 1 LIMIT 2
');

-- Just LIMIT
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name
  ORDER BY n.age
  LIMIT 2
');

-- ============================================================================
-- 4. labels() returned beside an ORDER BY on a property
-- ============================================================================
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest)
  RETURN n.name AS name, labels(n) AS lbls
  ORDER BY n.name
');

-- ============================================================================
-- 5. values() function
-- ============================================================================

-- Basic values()
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest {name: "Alice"})
  RETURN values(n) AS vals
');

-- keys() and values() together
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest {name: "Alice"})
  RETURN keys(n) AS ks, values(n) AS vals
');

-- values() on node with different properties
SELECT * FROM pdb_cypher('
  CREATE (n:OBPTest {x: 1, y: "hello", z: true})
  RETURN values(n) AS vals
');

-- values() on empty map
SELECT * FROM pdb_cypher('RETURN values({}) AS vals');

-- values(null) returns null
SELECT * FROM pdb_cypher('RETURN values(null) AS vals');

-- ============================================================================
-- 6. ORDER BY correctness checks
-- ============================================================================

-- Ascending (explicit ASC)
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest) WHERE n.age IS NOT NULL
  RETURN n.name AS name, n.age AS age
  ORDER BY n.age ASC
');

-- Descending
SELECT * FROM pdb_cypher('
  MATCH (n:OBPTest) WHERE n.age IS NOT NULL
  RETURN n.name AS name, n.age AS age
  ORDER BY n.age DESC
');

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT * FROM pdb_cypher('MATCH (n:OBPTest) DETACH DELETE n RETURN count(*) AS deleted');
