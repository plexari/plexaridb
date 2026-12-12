-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Null value handling correctness (openCypher three-valued logic)
-- Checks null handling in existence checks, comparisons and arithmetic.
--
-- Covers:
--   1. Mixed-type comparisons return null (not bool)
--   2. Predicate functions (any/all/none/single) three-valued logic
--   3. Arithmetic type safety (string operands return null)
--   4. WHERE clause null filtering
--   5. collect() aggregate null behavior

-- ============================================================================
-- Setup
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: Mixed-type comparisons return null per openCypher
-- ============================================================================

-- Number vs String: should be null (incompatible types)
SELECT pdb_cypher('RETURN 1 < "hello" AS r');
SELECT pdb_cypher('RETURN 42 > "abc" AS r');
SELECT pdb_cypher('RETURN 0 <= "zero" AS r');
SELECT pdb_cypher('RETURN 99 >= "x" AS r');

-- Boolean vs Number: should be null
SELECT pdb_cypher('RETURN true > 1 AS r');
SELECT pdb_cypher('RETURN false < 0 AS r');

-- String vs Boolean: should be null
SELECT pdb_cypher('RETURN "yes" > true AS r');

-- Same-type comparisons still work correctly
SELECT pdb_cypher('RETURN 1 < 5 AS r');
SELECT pdb_cypher('RETURN "abc" < "xyz" AS r');
SELECT pdb_cypher('RETURN true > false AS r');

-- NULL propagates through comparisons
SELECT pdb_cypher('RETURN null < 5 AS r');
SELECT pdb_cypher('RETURN null = null AS r');
SELECT pdb_cypher('RETURN null <> null AS r');

-- ============================================================================
-- Section 2: Predicate functions with three-valued logic
-- ============================================================================

-- all(): true when all match, null when some unknown, false when known fail
SELECT pdb_cypher('RETURN all(x IN [1, 2, 3] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN all(x IN [1, null, 3] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN all(x IN [1, -1, 3] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN all(x IN [] WHERE x > 0) AS r');

-- any(): true when at least one match, null when none match + unknown exists
SELECT pdb_cypher('RETURN any(x IN [1, 2, 3] WHERE x > 2) AS r');
SELECT pdb_cypher('RETURN any(x IN [null, null] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN any(x IN [null, 5] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN any(x IN [1, 2] WHERE x > 5) AS r');

-- none(): true when zero match + zero unknown, null when zero match + unknown
SELECT pdb_cypher('RETURN none(x IN [1, 2, 3] WHERE x > 5) AS r');
SELECT pdb_cypher('RETURN none(x IN [null, null] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN none(x IN [1, 2, 3] WHERE x > 2) AS r');

-- single(): true when exactly one match + zero unknown
SELECT pdb_cypher('RETURN single(x IN [1, 2, 3] WHERE x > 2) AS r');
SELECT pdb_cypher('RETURN single(x IN [null, 1] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN single(x IN [1, 2, 3] WHERE x > 0) AS r');
SELECT pdb_cypher('RETURN single(x IN [1, 2, 3] WHERE x > 5) AS r');

-- Predicate on null list returns null
SELECT pdb_cypher('RETURN any(x IN null WHERE x > 0) AS r');

-- ============================================================================
-- Section 3: Arithmetic type safety
-- ============================================================================

-- String in arithmetic: should return null
SELECT pdb_cypher('RETURN "abc" - 1 AS r');
SELECT pdb_cypher('RETURN "abc" * 3 AS r');
SELECT pdb_cypher('RETURN "abc" / 2 AS r');
SELECT pdb_cypher('RETURN "abc" % 2 AS r');
SELECT pdb_cypher('RETURN "abc" ^ 2 AS r');
SELECT pdb_cypher('RETURN 10 + "abc" AS r');

-- Numeric arithmetic still works correctly
SELECT pdb_cypher('RETURN 10 - 3 AS r');
SELECT pdb_cypher('RETURN 4 * 5 AS r');
-- INT / INT -> INT (Cypher / Java semantics, truncated toward zero).
SELECT pdb_cypher('RETURN 10 / 3 AS r');
-- Either side float -> float division.
SELECT pdb_cypher('RETURN 10.0 / 3 AS r');
SELECT pdb_cypher('RETURN 10 / 3.0 AS r');
-- Negative truncation toward zero.
SELECT pdb_cypher('RETURN -10 / 3 AS r');
SELECT pdb_cypher('RETURN 10 / 3 + 0.5 AS r');
SELECT pdb_cypher('RETURN 10 % 3 AS r');
SELECT pdb_cypher('RETURN 2 ^ 8 AS r');

-- String + String concatenation still works
SELECT pdb_cypher('RETURN "hello" + " " + "world" AS r');

-- Unary minus on string returns null
SELECT pdb_cypher('RETURN -"abc" AS r');

-- ============================================================================
-- Section 4: WHERE clause null filtering with mixed-type properties
-- ============================================================================

SELECT pdb_cypher('CREATE (a:NullTest275 {name: "Alice", score: 85}) RETURN a.name');
SELECT pdb_cypher('CREATE (a:NullTest275 {name: "Bob", score: "high"}) RETURN a.name');
SELECT pdb_cypher('CREATE (a:NullTest275 {name: "Charlie"}) RETURN a.name');
SELECT pdb_cypher('CREATE (a:NullTest275 {name: "Diana", score: 92}) RETURN a.name');

-- Only Alice and Diana have numeric scores > 50
SELECT pdb_cypher('MATCH (n:NullTest275) WHERE n.score > 50 RETURN n.name ORDER BY n.name');

-- Bob has string score (comparison returns null, filtered out)
-- Charlie has no score (null, filtered out)
SELECT pdb_cypher('MATCH (n:NullTest275) WHERE n.score < 90 RETURN n.name ORDER BY n.name');

-- NOT with null comparison
SELECT pdb_cypher('MATCH (n:NullTest275) WHERE NOT n.score > 90 RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 5: collect() aggregate null behavior
-- ============================================================================

-- collect() drops nulls (correct per openCypher spec)
SELECT pdb_cypher('UNWIND [1, null, 3, null, 5] AS x RETURN collect(x) AS r');

-- collect() with all nulls returns empty list
SELECT pdb_cypher('UNWIND [null, null, null] AS x RETURN collect(x) AS r');

-- ============================================================================
-- Section 6: ORDER BY with mixed types (total ordering still works)
-- ============================================================================
SELECT pdb_cypher('MATCH (n:NullTest275) RETURN n.name, n.score ORDER BY n.score');

-- ============================================================================
-- Section 7: More null cases: null properties, NOT IN, typed filters and
-- OPTIONAL MATCH
-- ============================================================================

-- Null literal properties in CREATE/MERGE
SELECT pdb_cypher('MERGE (n {name: null}) RETURN n.name AS name');
SELECT pdb_cypher('CREATE (n:NullTest518 {x: 42}) SET n.x = null RETURN n.x AS x, labels(n) AS labels');

-- IN and NOT IN, with the null names filtered out first: two of the
-- three named nodes are in the list, the third is not, and the unnamed
-- one is in neither answer.
SELECT pdb_cypher('CREATE (:T775 {name: "t775_Alice"}), (:T775 {name: "t775_Bob"}), (:T775 {name: "t775_Carol"}), (:T775)');
SELECT pdb_cypher('MATCH (n:T775) WHERE n.name IN ["t775_Alice", "t775_Bob"] RETURN count(n) AS cnt');
SELECT pdb_cypher('
  MATCH (n:T775) WHERE n.name IS NOT NULL AND NOT n.name IN ["t775_Alice", "t775_Bob"] RETURN count(n) AS cnt
');

-- Type coercion in WHERE filters
SELECT pdb_cypher('CREATE (:T788 {name: "Alice", age: 30}), (:T788 {name: "Bob", age: 25}), (:T788 {name: "Carol", age: 35})');
SELECT pdb_cypher('MATCH (n:T788) WHERE n.name = ''Alice'' RETURN n.name');
SELECT pdb_cypher('MATCH (n:T788) WHERE n.age > 28 RETURN n.name ORDER BY n.name');

-- An OPTIONAL MATCH that finds nothing: Alice has no :NOPE edge, so m is
-- null and the row still comes back (with no Alice there would be no row)
SELECT pdb_cypher('CREATE (:OM808 {name:"Alice"})') IS NOT NULL AS om808_alice;
SELECT pdb_cypher('
  MATCH (n:OM808 {name:"Alice"}) OPTIONAL MATCH (n)-[:NOPE]->(m) RETURN CASE WHEN m IS NOT NULL THEN m.name ELSE "missing" END AS result
');
SELECT pdb_cypher('MATCH (n:OM808 {name:"Alice"}) OPTIONAL MATCH (n)-[:NOPE]->(m) RETURN type(null) AS t, id(m) AS mid');
SELECT pdb_cypher('MATCH (n:OM808) DETACH DELETE n') IS NOT NULL AS om808_gone;

-- Cleanup NullTest518
SELECT pdb_cypher('MATCH (n:NullTest518) DETACH DELETE n');

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_cypher('MATCH (n:NullTest275) DETACH DELETE n RETURN count(n)');
