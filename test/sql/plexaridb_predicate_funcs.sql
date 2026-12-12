-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Test: openCypher predicate functions (any, all, none, single)
-- Verify predicate functions work correctly with three-valued
-- logic, empty lists, null lists, graph data, and WHERE clauses.
-- ============================================================================

-- ============================================================================
-- Setup
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: Basic any() predicate
-- ============================================================================
-- any() returns true if at least one element satisfies the predicate
SELECT pdb_cypher('RETURN any(x IN [1, 2, 3] WHERE x = 2) AS result');
-- any() returns false if no element satisfies
SELECT pdb_cypher('RETURN any(x IN [1, 2, 3] WHERE x > 5) AS result');
-- any() short-circuits on first match
SELECT pdb_cypher('RETURN any(x IN [10, 20, 30] WHERE x > 15) AS result');

-- ============================================================================
-- Section 2: Basic all() predicate
-- ============================================================================
-- all() returns true if every element satisfies
SELECT pdb_cypher('RETURN all(x IN [1, 2, 3] WHERE x > 0) AS result');
-- all() returns false if any element fails
SELECT pdb_cypher('RETURN all(x IN [1, 2, 3] WHERE x > 1) AS result');
-- all() short-circuits on first non-match
SELECT pdb_cypher('RETURN all(x IN [5, 1, 5] WHERE x > 3) AS result');

-- ============================================================================
-- Section 3: Basic none() predicate
-- ============================================================================
-- none() returns true if no element satisfies
SELECT pdb_cypher('RETURN none(x IN [1, 2, 3] WHERE x > 5) AS result');
-- none() returns false if any element satisfies
SELECT pdb_cypher('RETURN none(x IN [1, 2, 3] WHERE x = 2) AS result');

-- ============================================================================
-- Section 4: Basic single() predicate
-- ============================================================================
-- single() returns true if exactly one element satisfies
SELECT pdb_cypher('RETURN single(x IN [1, 2, 3] WHERE x = 2) AS result');
-- single() returns false if zero match
SELECT pdb_cypher('RETURN single(x IN [1, 2, 3] WHERE x > 5) AS result');
-- single() returns false if multiple match
SELECT pdb_cypher('RETURN single(x IN [1, 2, 3] WHERE x > 1) AS result');
-- single() returns false with duplicates
SELECT pdb_cypher('RETURN single(x IN [1, 1, 2, 3] WHERE x = 1) AS result');

-- ============================================================================
-- Section 5: Empty list behavior (vacuous truth)
-- ============================================================================
-- any([]) = false (no element can satisfy)
SELECT pdb_cypher('RETURN any(x IN [] WHERE x > 0) AS result');
-- all([]) = true (vacuously true per openCypher spec)
SELECT pdb_cypher('RETURN all(x IN [] WHERE x > 0) AS result');
-- none([]) = true (trivially, no element violates)
SELECT pdb_cypher('RETURN none(x IN [] WHERE x > 0) AS result');
-- single([]) = false (zero matches, not one)
SELECT pdb_cypher('RETURN single(x IN [] WHERE x > 0) AS result');

-- ============================================================================
-- Section 6: Null list behavior
-- ============================================================================
-- All predicates on null list return null
SELECT pdb_cypher('RETURN any(x IN null WHERE x > 0) AS result');
SELECT pdb_cypher('RETURN all(x IN null WHERE x > 0) AS result');
SELECT pdb_cypher('RETURN none(x IN null WHERE x > 0) AS result');
SELECT pdb_cypher('RETURN single(x IN null WHERE x > 0) AS result');

-- ============================================================================
-- Section 7: Three-valued logic (nulls in list)
-- ============================================================================
-- any(): true wins over null (one definite match)
SELECT pdb_cypher('RETURN any(x IN [1, null, 3] WHERE x > 2) AS result');
-- any(): null if no definite match but nulls present
SELECT pdb_cypher('RETURN any(x IN [1, null] WHERE x > 2) AS result');
-- all(): null if all non-null match but nulls present
SELECT pdb_cypher('RETURN all(x IN [1, null, 3] WHERE x > 0) AS result');
-- all(): false wins over null (definite non-match)
SELECT pdb_cypher('RETURN all(x IN [1, null, 3] WHERE x > 2) AS result');
-- none(): null if no definite match but nulls present
SELECT pdb_cypher('RETURN none(x IN [null, 2] WHERE x > 5) AS result');
-- none(): false wins over null (definite match found)
SELECT pdb_cypher('RETURN none(x IN [null, 2] WHERE x = 2) AS result');
-- single(): null if exactly one match + nulls (null could add another)
SELECT pdb_cypher('RETURN single(x IN [null, 2, 3] WHERE x = 2) AS result');
-- single(): false wins over null (two definite matches)
SELECT pdb_cypher('RETURN single(x IN [2, 2, null] WHERE x = 2) AS result');
-- single(): null if zero match + nulls (null could be the single)
SELECT pdb_cypher('RETURN single(x IN [null] WHERE x = 2) AS result');

-- ============================================================================
-- Section 8: Graph data with predicates in WHERE
-- ============================================================================
-- Setup test nodes with list properties
SELECT pdb_cypher('CREATE (a:PredFunc276 {name: "Alice", scores: [85, 90, 78], tags: ["dev", "lead"]}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:PredFunc276 {name: "Bob", scores: [60, 55, 70], tags: ["dev"]}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:PredFunc276 {name: "Charlie", scores: [95, 88, 92], tags: ["dev", "mgr", "lead"]}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:PredFunc276 {name: "Diana", scores: [40, 50, 45], tags: ["intern"]}) RETURN d.name');

-- WHERE with all(): all scores above 80
SELECT pdb_cypher('MATCH (n:PredFunc276) WHERE all(s IN n.scores WHERE s >= 80) RETURN n.name ORDER BY n.name');
-- WHERE with any(): any score above 90
SELECT pdb_cypher('MATCH (n:PredFunc276) WHERE any(s IN n.scores WHERE s > 90) RETURN n.name ORDER BY n.name');
-- WHERE with none(): none below 50
SELECT pdb_cypher('MATCH (n:PredFunc276) WHERE none(s IN n.scores WHERE s < 50) RETURN n.name ORDER BY n.name');
-- WHERE with single(): exactly one tag
SELECT pdb_cypher('MATCH (n:PredFunc276) WHERE single(t IN n.tags WHERE t = t) RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 9: Predicates on collected lists
-- ============================================================================
SELECT pdb_cypher('MATCH (n:PredFunc276) WITH collect(n.name) AS names RETURN all(n IN names WHERE n <> "nobody") AS result');
SELECT pdb_cypher('MATCH (n:PredFunc276) WITH collect(n.name) AS names RETURN any(n IN names WHERE n = "Alice") AS result');

-- ============================================================================
-- Section 10: Nested predicate functions
-- ============================================================================
SELECT pdb_cypher('RETURN any(x IN [1,2,3] WHERE all(y IN [x, x+1] WHERE y > 0)) AS result');
SELECT pdb_cypher('RETURN all(x IN [1,2,3] WHERE any(y IN [0, x, x+1] WHERE y = x)) AS result');

-- ============================================================================
-- Section 11: Predicates with complex expressions
-- ============================================================================
-- String predicates
SELECT pdb_cypher('RETURN any(x IN ["hello", "world"] WHERE x STARTS WITH "hel") AS result');
-- Numeric predicates with arithmetic
SELECT pdb_cypher('RETURN all(x IN [2, 4, 6] WHERE x % 2 = 0) AS result');
-- Mixed types in list (null from comparison)
SELECT pdb_cypher('RETURN any(x IN [1, "two", 3] WHERE x > 2) AS result');

-- ============================================================================
-- Section 12: Predicates without WHERE clause (all elements pass)
-- ============================================================================
SELECT pdb_cypher('RETURN any(x IN [1, 2, 3]) AS result');
SELECT pdb_cypher('RETURN all(x IN [1, 2, 3]) AS result');
SELECT pdb_cypher('RETURN none(x IN [1, 2, 3]) AS result');
SELECT pdb_cypher('RETURN single(x IN [42]) AS result');
SELECT pdb_cypher('RETURN any(x IN []) AS result');
SELECT pdb_cypher('RETURN all(x IN []) AS result');

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_cypher('MATCH (n:PredFunc276) DETACH DELETE n RETURN count(n)');

-- ============================================================================
-- List-construct names parse at any casing, and every casing shares
-- the evaluator's three-valued semantics.  FILTER is also a GQL clause
-- keyword, so the parser must still read FILTER(x IN ...) as the list
-- construct at every casing.
-- ============================================================================
SELECT pdb_cypher('RETURN ANY(x IN [1,2] WHERE x > 1) AS u, any(x IN [1,2] WHERE x > 1) AS l, AnY(x IN [1,2] WHERE x > 1) AS m');
SELECT pdb_cypher('RETURN NONE(x IN [1] WHERE x > 5) AS u, none(x IN [1] WHERE x > 5) AS l');
SELECT pdb_cypher('RETURN SINGLE(x IN [1,2] WHERE x = 2) AS u, single(x IN [1,2] WHERE x = 2) AS l');
SELECT pdb_cypher('RETURN REDUCE(s = 0, x IN [1,2,3] | s + x) AS u, reduce(s = 0, x IN [1,2,3] | s + x) AS l');
SELECT pdb_cypher('RETURN EXTRACT(x IN [1,2] | x * 2) AS u, extract(x IN [1,2] | x * 2) AS l');
SELECT pdb_cypher('RETURN FILTER(x IN [1,2,3] WHERE x > 1) AS u, filter(x IN [1,2,3] WHERE x > 1) AS l');
-- the three-valued truth table every casing shares
SELECT pdb_cypher('RETURN any(x IN [1, null] WHERE x > 5) AS a, none(x IN [1, null] WHERE x > 5) AS b, any(x IN [null, 9] WHERE x > 5) AS c');
SELECT pdb_cypher('RETURN single(x IN [9, null] WHERE x > 5) AS d, single(x IN [9, 10] WHERE x > 5) AS e, all(x IN [] WHERE x > 5) AS f, any(x IN [] WHERE x > 5) AS g');
SELECT pdb_cypher('RETURN ALL(x IN [1, null] WHERE x > 0) AS h, NONE(x IN [] WHERE x > 5) AS i, SINGLE(x IN [] WHERE x > 5) AS j');
