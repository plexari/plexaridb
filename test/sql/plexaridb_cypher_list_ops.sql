-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- List Concatenation and Edge Cases
-- ==============================================================================
-- The sections check:
-- 1. List concatenation with the + operator ([1,2] + [3,4]).
-- 2. Appending a scalar to a list and prepending one with +.
-- 3. Concatenating nested lists keeps their structure.
-- 4. extract(), the deprecated form of a list comprehension.
-- 5. filter(), the deprecated form of a filtering comprehension.
-- 6. IN over the result of a list comprehension.
-- 7. Concatenating and transforming lists built by collect() over a match.
-- 8. + on numbers, strings, chains of lists and null.
-- 9. List slices, including open ends and negative indexes.
-- 10. List literals whose elements are expressions over a variable.
-- 11. Subscripting a map with a string key.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ==============================================================================
-- Section 1: Basic list concatenation
-- ==============================================================================

-- Two lists
SELECT pdb_cypher('RETURN [1,2] + [3,4] AS result');

-- Empty lists
SELECT pdb_cypher('RETURN [] + [] AS result');
SELECT pdb_cypher('RETURN [] + [1,2] AS result');
SELECT pdb_cypher('RETURN [1,2] + [] AS result');

-- String lists
SELECT pdb_cypher('RETURN ["a","b"] + ["c","d"] AS result');

-- Mixed type lists
SELECT pdb_cypher('RETURN [1, "two"] + [3, "four"] AS result');

-- ==============================================================================
-- Section 2: List + scalar and scalar + list
-- ==============================================================================

-- Append scalar to list
SELECT pdb_cypher('RETURN [1,2] + 3 AS result');

-- Prepend scalar to list
SELECT pdb_cypher('RETURN 0 + [1,2] AS result');

-- Append string to list
SELECT pdb_cypher('RETURN ["a","b"] + "c" AS result');

-- Prepend string to list
SELECT pdb_cypher('RETURN "z" + ["a","b"] AS result');

-- ==============================================================================
-- Section 3: Nested list concatenation preserves structure
-- ==============================================================================

-- Nested arrays stay nested
SELECT pdb_cypher('RETURN [[1,2]] + [[3,4]] AS result');

-- Mixed nesting
SELECT pdb_cypher('RETURN [[1,2], [3]] + [[4,5]] AS result');

-- Object lists
SELECT pdb_cypher('RETURN [{a:1}] + [{b:2}] AS result');

-- ==============================================================================
-- Section 4: extract() function (deprecated Cypher syntax)
-- ==============================================================================

-- Basic extract
SELECT pdb_cypher('WITH [1,2,3] AS nums RETURN extract(x IN nums | x * 2) AS result');

-- Extract with property access
SELECT pdb_cypher('WITH [{name: "Alice"}, {name: "Bob"}] AS people RETURN extract(p IN people | p.name) AS result');

-- Extract with expression
SELECT pdb_cypher('WITH [1,2,3,4,5] AS nums RETURN extract(x IN nums | x + 10) AS result');

-- ==============================================================================
-- Section 5: filter() function (deprecated Cypher syntax)
-- ==============================================================================

-- Basic filter
SELECT pdb_cypher('WITH [1,2,3,4,5] AS nums RETURN filter(x IN nums WHERE x > 3) AS result');

-- Filter with equality
SELECT pdb_cypher('WITH [1,2,3,2,1] AS nums RETURN filter(x IN nums WHERE x = 2) AS result');

-- Filter returns empty when no match
SELECT pdb_cypher('WITH [1,2,3] AS nums RETURN filter(x IN nums WHERE x > 10) AS result');

-- ==============================================================================
-- Section 6: IN operator over list comprehension
-- ==============================================================================

-- IN over comprehension
SELECT pdb_cypher('WITH [1,2,3] AS nums RETURN 2 IN [x IN nums | x] AS result');

-- IN over extract (deprecated)
SELECT pdb_cypher('WITH [{name: "Alice"}, {name: "Bob"}] AS people RETURN "Alice" IN extract(p IN people | p.name) AS result');

-- IN over expression comprehension
SELECT pdb_cypher('WITH [1,2,3,4,5] AS nums RETURN 6 IN [x IN nums | x * 2] AS result');

-- NOT IN
SELECT pdb_cypher('WITH [1,2,3] AS nums RETURN NOT 4 IN [x IN nums | x] AS result');

-- ==============================================================================
-- Section 7: List concat with graph data
-- ==============================================================================

-- Create test data
SELECT pdb_create_node(400, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(401, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(402, 'Person', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_edge(400, 401, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(401, 402, 'KNOWS', '{}'::jsonb);

-- collect() + list literal
SELECT pdb_cypher('
  MATCH (p:Person)
  WITH p ORDER BY p.name
  WITH collect(p.name) AS names
  RETURN names + ["Unknown"] AS result
');

-- Two collect() results concatenated
SELECT pdb_cypher('
  MATCH (a:Person)-[:KNOWS]->(b:Person)
  WITH a, b ORDER BY a.name
  WITH collect(a.name) AS sources, collect(b.name) AS targets
  RETURN sources + targets AS all_names
');

-- extract on match results
SELECT pdb_cypher('
  MATCH (p:Person)
  WITH p ORDER BY p.name
  WITH collect(p) AS people
  RETURN extract(person IN people | person.name) AS names
');

-- filter on match results
SELECT pdb_cypher('
  MATCH (p:Person)
  WITH p ORDER BY p.name
  WITH collect(p.name) AS names
  RETURN filter(n IN names WHERE n = "Bob") AS result
');

-- ==============================================================================
-- Section 8: Edge cases and safety
-- ==============================================================================

-- Numeric addition still works
SELECT pdb_cypher('RETURN 1 + 2 AS result');

-- String concat still works
SELECT pdb_cypher('RETURN "hello" + " " + "world" AS result');

-- List concat is chainable
SELECT pdb_cypher('RETURN [1] + [2] + [3] AS result');

-- Null handling
SELECT pdb_cypher('RETURN [1,2] + null AS result');
SELECT pdb_cypher('RETURN null + [1,2] AS result');

-- ==============================================================================
-- Section 9: List slicing — [start..end], [..end], [start..], negative indexes
-- ==============================================================================

-- Half-open slice (includes start, excludes end)
SELECT pdb_cypher('RETURN [1,2,3,4,5][1..3] AS result');

-- Open-start slice (from beginning)
SELECT pdb_cypher('RETURN [1,2,3,4,5][..2] AS result');

-- Open-end slice (to end)
SELECT pdb_cypher('RETURN [1,2,3,4,5][3..] AS result');

-- Negative start (counts from back)
SELECT pdb_cypher('RETURN [1,2,3,4,5][(-2)..] AS result');

-- Negative end (excludes last n)
SELECT pdb_cypher('RETURN [1,2,3,4,5][..(-1)] AS result');

-- Empty slice (start >= end)
SELECT pdb_cypher('RETURN [1,2,3][3..1] AS result');

-- Slice over a list of objects
SELECT pdb_cypher('RETURN [{a:1}, {a:2}, {a:3}, {a:4}][1..3] AS result');

-- Slicing on a list-projecting variable still works
SELECT pdb_cypher('WITH [10,20,30,40,50] AS xs RETURN xs[1..4] AS slice');

-- ==============================================================================
-- Section 10: List elements that are arithmetic expressions starting with var
-- ==============================================================================
-- The parser reads an element such as `i*10` as one expression and does not
-- stop after the variable.

SELECT pdb_cypher('UNWIND [1,2,3] AS i WITH i, [i*10, i*20, i+1] AS xs UNWIND xs AS y RETURN i, y');

SELECT pdb_cypher('WITH 5 AS k RETURN [k, k+1, k*2] AS xs');

-- ==============================================================================
-- Section 11: String-keyed subscript on a map / node — m["key"]
-- ==============================================================================
-- m["key"] is equivalent to m.key, read through the same subscript
-- operator as a list index; the operator handles maps and nodes as well
-- as lists.  A missing key gives null.

SELECT pdb_cypher('WITH {x: 1, y: 2} AS m RETURN m["x"] AS r1, m["y"] AS r2, m["z"] AS r3');

-- Chained subscripts, m["a"]["b"], read two levels down.
SELECT pdb_cypher('WITH {a: {b: 42}} AS m RETURN m["a"]["b"] AS deep');

-- An integer subscript on a map returns null.
SELECT pdb_cypher('WITH {x: 1} AS m RETURN m[0] AS r');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
