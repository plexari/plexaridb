-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Cypher set operators - UNION, UNION ALL, EXCEPT, EXCEPT ALL, INTERSECT, INTERSECT ALL
-- Each operator works on whole queries and on graph data.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: UNION
-- ============================================================================

-- UNION DISTINCT: removes duplicates
SELECT * FROM pdb_cypher('RETURN 1 AS x UNION RETURN 1 AS x UNION RETURN 2 AS x');

-- UNION ALL: keeps duplicates
SELECT * FROM pdb_cypher('RETURN 1 AS x UNION ALL RETURN 1 AS x UNION ALL RETURN 2 AS x');

-- UNION with strings
SELECT * FROM pdb_cypher('RETURN "hello" AS s UNION RETURN "world" AS s UNION RETURN "hello" AS s');

-- UNION with multiple columns
SELECT * FROM pdb_cypher('RETURN 1 AS a, "x" AS b UNION RETURN 2 AS a, "y" AS b UNION RETURN 1 AS a, "x" AS b');

-- UNION with UNWIND: each branch binds its own x.
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x RETURN x UNION RETURN 2 AS x');

-- UNION DISTINCT deduplicates left side too: {1,1,2} UNION {2} = {1,2}
SELECT * FROM pdb_cypher('UNWIND [1, 1, 2] AS x RETURN x UNION UNWIND [2] AS x RETURN x');

-- ============================================================================
-- Section 2: EXCEPT (set difference, distinct)
-- ============================================================================

-- Basic EXCEPT: {1,2,3} - {2} = {1,3}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
EXCEPT
UNWIND [2] AS x RETURN x
');

-- EXCEPT with no overlap: {1,2,3} - {4,5} = {1,2,3}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
EXCEPT
UNWIND [4, 5] AS x RETURN x
');

-- EXCEPT removes all matching: {1,1,2,3} - {1} = {2,3} (EXCEPT is distinct)
SELECT * FROM pdb_cypher('
UNWIND [1, 1, 2, 3] AS x RETURN x
EXCEPT
UNWIND [1] AS x RETURN x
');

-- EXCEPT with full overlap: {1,2} - {1,2,3} = {} (empty)
SELECT * FROM pdb_cypher('
UNWIND [1, 2] AS x RETURN x
EXCEPT
UNWIND [1, 2, 3] AS x RETURN x
');

-- EXCEPT with empty right: {1,2} - {} = {1,2}
SELECT * FROM pdb_cypher('
UNWIND [1, 2] AS x RETURN x
EXCEPT
UNWIND [] AS x RETURN x
');

-- EXCEPT with strings
SELECT * FROM pdb_cypher('
UNWIND ["Alice", "Bob", "Charlie"] AS name RETURN name
EXCEPT
UNWIND ["Bob"] AS name RETURN name
');

-- ============================================================================
-- Section 3: EXCEPT ALL (multiset difference)
-- ============================================================================

-- EXCEPT ALL: {1,1,2} - {1} = {1,2} (removes only one occurrence)
SELECT * FROM pdb_cypher('
UNWIND [1, 1, 2] AS x RETURN x
EXCEPT ALL
UNWIND [1] AS x RETURN x
');

-- EXCEPT ALL: {1,1,1,2,2,3} - {1,2,2} = {1,1,3}
SELECT * FROM pdb_cypher('
UNWIND [1, 1, 1, 2, 2, 3] AS x RETURN x
EXCEPT ALL
UNWIND [1, 2, 2] AS x RETURN x
');

-- EXCEPT ALL with no matches: {1,2,3} - {4,5} = {1,2,3}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
EXCEPT ALL
UNWIND [4, 5] AS x RETURN x
');

-- ============================================================================
-- Section 4: INTERSECT (set intersection, distinct)
-- ============================================================================

-- Basic INTERSECT: {1,2,3} intersect {2,3,4} = {2,3}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
INTERSECT
UNWIND [2, 3, 4] AS x RETURN x
');

-- INTERSECT with no overlap: {1,2} intersect {3,4} = {} (empty)
SELECT * FROM pdb_cypher('
UNWIND [1, 2] AS x RETURN x
INTERSECT
UNWIND [3, 4] AS x RETURN x
');

-- INTERSECT deduplicates: {1,1,2,2,3} intersect {1,2} = {1,2}
SELECT * FROM pdb_cypher('
UNWIND [1, 1, 2, 2, 3] AS x RETURN x
INTERSECT
UNWIND [1, 2] AS x RETURN x
');

-- INTERSECT with full overlap: {1,2,3} intersect {1,2,3} = {1,2,3}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
INTERSECT
UNWIND [1, 2, 3] AS x RETURN x
');

-- INTERSECT with strings
SELECT * FROM pdb_cypher('
UNWIND ["Alice", "Bob", "Charlie"] AS name RETURN name
INTERSECT
UNWIND ["Bob", "Charlie", "Diana"] AS name RETURN name
');

-- ============================================================================
-- Section 5: INTERSECT ALL (multiset intersection)
-- ============================================================================

-- INTERSECT ALL: {1,1,2} intersect {1,2,2} = {1,2} (min count per value)
SELECT * FROM pdb_cypher('
UNWIND [1, 1, 2] AS x RETURN x
INTERSECT ALL
UNWIND [1, 2, 2] AS x RETURN x
');

-- INTERSECT ALL: {1,1,1,2,2} intersect {1,1,2,2,2} = {1,1,2,2}
SELECT * FROM pdb_cypher('
UNWIND [1, 1, 1, 2, 2] AS x RETURN x
INTERSECT ALL
UNWIND [1, 1, 2, 2, 2] AS x RETURN x
');

-- INTERSECT ALL with no overlap: {1,2} intersect {3,4} = {} (empty)
SELECT * FROM pdb_cypher('
UNWIND [1, 2] AS x RETURN x
INTERSECT ALL
UNWIND [3, 4] AS x RETURN x
');

-- ============================================================================
-- Section 6: Chained set operations (left-associative)
-- ============================================================================

-- Chain: UNION then EXCEPT
-- ({1} UNION ALL {2} UNION ALL {3}) EXCEPT {2} = {1,3}
SELECT * FROM pdb_cypher('
RETURN 1 AS x UNION ALL RETURN 2 AS x UNION ALL RETURN 3 AS x
EXCEPT
RETURN 2 AS x
');

-- Chain: INTERSECT then UNION
-- ({1,2,3} INTERSECT {2,3,4}) UNION {5} = {2,3,5}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
INTERSECT
UNWIND [2, 3, 4] AS x RETURN x
UNION
RETURN 5 AS x
');

-- Chain: EXCEPT then UNION
-- ({1,2,3} EXCEPT {3}) UNION {4} = {1,2,4}
SELECT * FROM pdb_cypher('
UNWIND [1, 2, 3] AS x RETURN x
EXCEPT
UNWIND [3] AS x RETURN x
UNION
RETURN 4 AS x
');

-- ============================================================================
-- Section 7: Set operations with graph data
-- ============================================================================

-- Setup test data
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:Person {name: "Alice", dept: "Engineering"})');
SELECT pdb_cypher('CREATE (b:Person {name: "Bob", dept: "Engineering"})');
SELECT pdb_cypher('CREATE (c:Person {name: "Charlie", dept: "Sales"})');
SELECT pdb_cypher('CREATE (d:Person {name: "Diana", dept: "Engineering"})');
SELECT pdb_cypher('CREATE (e:Person {name: "Eve", dept: "Sales"})');

-- People in Engineering EXCEPT people named Alice
SELECT * FROM pdb_cypher('
MATCH (n:Person {dept: "Engineering"}) RETURN n.name AS name ORDER BY name
EXCEPT
MATCH (n:Person {name: "Alice"}) RETURN n.name AS name
');

-- People in Engineering INTERSECT people in Sales (should be empty)
SELECT * FROM pdb_cypher('
MATCH (n:Person {dept: "Engineering"}) RETURN n.name AS name
INTERSECT
MATCH (n:Person {dept: "Sales"}) RETURN n.name AS name
');

-- All people EXCEPT Sales people
SELECT * FROM pdb_cypher('
MATCH (n:Person) RETURN n.name AS name ORDER BY name
EXCEPT
MATCH (n:Person {dept: "Sales"}) RETURN n.name AS name
');

-- ============================================================================
-- Section 8: Edge cases
-- ============================================================================

-- EXCEPT with NULL values: {null, 1} - {null} = {1}
SELECT * FROM pdb_cypher('
UNWIND [null, 1] AS x RETURN x
EXCEPT
UNWIND [null] AS x RETURN x
');

-- INTERSECT with NULL values: {null, 1} intersect {null, 2} = {null}
SELECT * FROM pdb_cypher('
UNWIND [null, 1] AS x RETURN x
INTERSECT
UNWIND [null, 2] AS x RETURN x
');

-- Single-row EXCEPT (identity)
SELECT * FROM pdb_cypher('
RETURN 42 AS x
EXCEPT
RETURN 43 AS x
');

-- EXCEPT resulting in empty set
SELECT * FROM pdb_cypher('
RETURN 42 AS x
EXCEPT
RETURN 42 AS x
');

-- Mixed types: numbers and strings
SELECT * FROM pdb_cypher('
UNWIND [1, "a", 2, "b"] AS x RETURN x
EXCEPT
UNWIND ["a", 3] AS x RETURN x
');

-- EXCEPT with NULL handling
SELECT * FROM pdb_cypher('UNWIND [null, 1] AS x RETURN x EXCEPT UNWIND [null] AS x RETURN x');

-- INTERSECT with NULL
SELECT * FROM pdb_cypher('UNWIND [null, 1] AS x RETURN x INTERSECT UNWIND [null, 2] AS x RETURN x');

-- EXCEPT self = empty
SELECT * FROM pdb_cypher('RETURN 42 AS x EXCEPT RETURN 42 AS x');

-- EXCEPT ALL multiset (removes one occurrence)
SELECT count(*) AS cnt FROM pdb_cypher('UNWIND [1, 1, 2] AS x RETURN x EXCEPT ALL UNWIND [1] AS x RETURN x');

-- INTERSECT ALL complex (min count per value)
SELECT count(*) AS cnt FROM pdb_cypher('UNWIND [1, 1, 1, 2, 2] AS x RETURN x INTERSECT ALL UNWIND [1, 1, 2, 2, 2] AS x RETURN x');

-- EXCEPT no overlap preserves all
SELECT count(*) AS cnt FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x EXCEPT UNWIND [4, 5] AS x RETURN x');

-- graph-level EXCEPT
SELECT * FROM pdb_cypher('CREATE (a:SetOp52 {name: "Alice", dept: "Eng"})');
SELECT * FROM pdb_cypher('CREATE (b:SetOp52 {name: "Bob", dept: "Eng"})');
SELECT * FROM pdb_cypher('CREATE (c:SetOp52 {name: "Charlie", dept: "Sales"})');

SELECT * FROM pdb_cypher('
  MATCH (n:SetOp52 {dept: "Eng"}) RETURN n.name AS name
  EXCEPT
  MATCH (n:SetOp52 {name: "Alice"}) RETURN n.name AS name
');

-- graph-level INTERSECT disjoint = empty
SELECT * FROM pdb_cypher('
  MATCH (n:SetOp52 {dept: "Eng"}) RETURN n.name AS name
  INTERSECT
  MATCH (n:SetOp52 {dept: "Sales"}) RETURN n.name AS name
');

-- chained set operations
SELECT count(*) AS cnt FROM pdb_cypher('
  UNWIND [1, 2, 3] AS x RETURN x
  INTERSECT
  UNWIND [2, 3, 4] AS x RETURN x
  UNION
  RETURN 5 AS x
');

SELECT * FROM pdb_cypher('MATCH (n:SetOp52) DETACH DELETE n RETURN count(*) AS deleted');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
