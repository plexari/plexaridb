-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Cypher conveniences the parser and functions accept
--
-- Tests trailing commas, toString with a precision, the toDate and
-- toDateTime aliases, STARTS WITH / ENDS WITH, // comments, MERGE's ON
-- CREATE and ON MATCH, and multiple labels.
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- 1. Trailing commas in map literals
-- ============================================================================

-- Basic trailing comma in map
SELECT * FROM pdb_cypher('RETURN {a: 1, b: 2,} AS m');

-- Single-entry map with trailing comma
SELECT * FROM pdb_cypher('RETURN {x: 42,} AS m');

-- Nested map with trailing comma
SELECT * FROM pdb_cypher('RETURN {outer: {inner: 1,},} AS m');

-- A map without a trailing comma, for comparison
SELECT * FROM pdb_cypher('RETURN {a: 1, b: 2} AS m');

-- ============================================================================
-- 2. Trailing commas in list literals
-- ============================================================================

-- Basic trailing comma in list
SELECT * FROM pdb_cypher('RETURN [1, 2, 3,] AS lst');

-- Single-element list with trailing comma
SELECT * FROM pdb_cypher('RETURN [42,] AS lst');

-- Nested list with trailing comma
SELECT * FROM pdb_cypher('RETURN [[1, 2,], [3,],] AS lst');

-- A list without a trailing comma, for comparison
SELECT * FROM pdb_cypher('RETURN [1, 2, 3] AS lst');

-- ============================================================================
-- 3. Trailing commas in node pattern properties
-- ============================================================================

-- CREATE with trailing comma in properties
SELECT * FROM pdb_cypher('CREATE (n:TrailingTest {name: "tc1", val: 10,}) RETURN n.name AS name, n.val AS val');

-- MATCH with trailing comma in inline properties
SELECT * FROM pdb_cypher('MATCH (n:TrailingTest {name: "tc1",}) RETURN n.val AS val');

-- ============================================================================
-- 4. toString with precision
-- ============================================================================

-- Basic precision formatting
SELECT * FROM pdb_cypher('RETURN toString(3.14159, 2) AS r');

-- Zero decimal places
SELECT * FROM pdb_cypher('RETURN toString(3.14159, 0) AS r');

-- High precision
SELECT * FROM pdb_cypher('RETURN toString(1.0/3.0, 6) AS r');

-- toString without a precision
SELECT * FROM pdb_cypher('RETURN toString(42) AS r');

-- toString of a string returns it unchanged
SELECT * FROM pdb_cypher('RETURN toString("hello") AS r');

-- ============================================================================
-- 5. toDate / toDateTime aliases for date() and datetime()
-- ============================================================================

-- toDate() alias
SELECT * FROM pdb_cypher('RETURN toDate("2024-06-15") AS d');

-- toDateTime() alias
SELECT * FROM pdb_cypher('RETURN toDateTime("2024-06-15T14:30:00") AS dt');

-- date() itself
SELECT * FROM pdb_cypher('RETURN date("2024-06-15") AS d');

-- datetime() itself
SELECT * FROM pdb_cypher('RETURN datetime("2024-06-15T14:30:00") AS dt');

-- ============================================================================
-- 6. STARTS WITH / ENDS WITH
-- ============================================================================

-- Basic STARTS WITH
SELECT * FROM pdb_cypher('RETURN "PostgreSQL" STARTS WITH "Post" AS r');

-- STARTS WITH false case
SELECT * FROM pdb_cypher('RETURN "PostgreSQL" STARTS WITH "SQL" AS r');

-- Basic ENDS WITH
SELECT * FROM pdb_cypher('RETURN "PostgreSQL" ENDS WITH "SQL" AS r');

-- ENDS WITH false case
SELECT * FROM pdb_cypher('RETURN "PostgreSQL" ENDS WITH "Post" AS r');

-- STARTS WITH in WHERE clause
SELECT * FROM pdb_cypher('
  CREATE (a:SW {name: "Alice"}), (b:SW {name: "Bob"}), (c:SW {name: "Alicia"})
  RETURN count(*) AS created
');
SELECT * FROM pdb_cypher('
  MATCH (n:SW) WHERE n.name STARTS WITH "Ali"
  RETURN n.name AS name ORDER BY name
');

-- ENDS WITH in WHERE clause
SELECT * FROM pdb_cypher('
  MATCH (n:SW) WHERE n.name ENDS WITH "ce"
  RETURN n.name AS name ORDER BY name
');

-- ============================================================================
-- 7. Cypher single-line comments (//)
-- ============================================================================

-- Comment at start of query
SELECT * FROM pdb_cypher('
// This query returns 1
RETURN 1 AS x
');

-- Comment after RETURN
SELECT * FROM pdb_cypher('
RETURN 42 AS x // the answer
');

-- Multiple comment lines
SELECT * FROM pdb_cypher('
// Line 1
// Line 2
RETURN "ok" AS status // done
');

-- ============================================================================
-- 8. MERGE runs ON CREATE SET or ON MATCH SET
-- ============================================================================

-- MERGE with ON CREATE SET
SELECT * FROM pdb_cypher('
  MERGE (n:MergeTest {name: "Dave"})
  ON CREATE SET n.created = true
  ON MATCH SET n.updated = true
  RETURN n.name AS name, n.created AS created
');

-- The same MERGE again finds the node and runs ON MATCH SET
SELECT * FROM pdb_cypher('
  MERGE (n:MergeTest {name: "Dave"})
  ON CREATE SET n.created = true
  ON MATCH SET n.updated = true
  RETURN n.name AS name, n.updated AS updated
');

-- ============================================================================
-- 9. Multiple labels
-- ============================================================================

-- CREATE with multiple labels
SELECT * FROM pdb_cypher('CREATE (n:Person:Employee {name: "Multi"}) RETURN labels(n) AS lbls');

-- MATCH with multiple labels
SELECT * FROM pdb_cypher('
  MATCH (n:Person:Employee {name: "Multi"})
  RETURN n.name AS name
');

-- ============================================================================
-- 10. More // comment, trailing comma and ENDS WITH cases, then cleanup
-- ============================================================================
-- Cypher // comments
SELECT * FROM pdb_cypher('
// comment at start
RETURN 1 AS x
');

SELECT * FROM pdb_cypher('
RETURN 42 AS x // inline comment
');

-- nested trailing commas in maps
SELECT * FROM pdb_cypher('RETURN {outer: {inner: 1,},} AS m');

-- nested trailing commas in lists
SELECT * FROM pdb_cypher('RETURN [[1, 2,], [3,],] AS lst');

-- ENDS WITH in WHERE clause
SELECT * FROM pdb_cypher('
  MATCH (n:SW) WHERE n.name ENDS WITH "ce"
  RETURN n.name AS name
');

SELECT * FROM pdb_cypher('MATCH (n:TrailingTest) DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:SW) DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:MergeTest) DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Person:Employee {name: "Multi"}) DELETE n RETURN count(*) AS deleted');
