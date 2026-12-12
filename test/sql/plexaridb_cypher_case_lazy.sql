-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load the extension.
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- CASE WHEN evaluates lazily: it short-circuits at the first match
-- ==============================================================================
-- Neo4j evaluates every CASE WHEN branch eagerly (Neo4j issue 12905).
-- PlexariDB short-circuits: only the matching THEN branch is evaluated.
-- ==============================================================================

SET client_min_messages TO warning;

-- Start from empty graph tables.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create the test data.
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 0}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: Searched CASE — first matching branch wins
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN CASE WHEN true THEN "first" WHEN true THEN "second" ELSE "else" END AS result');

-- ==============================================================================
-- Test 2: Searched CASE — ELSE when no WHEN matches
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN CASE WHEN false THEN "a" WHEN false THEN "b" ELSE "fallback" END AS result');

-- ==============================================================================
-- Test 3: Searched CASE — with no ELSE and no match the result is null
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN CASE WHEN false THEN "never" END AS result');

-- ==============================================================================
-- Test 4: Short-circuit — matched WHEN evaluates THEN, skips ELSE
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person {name: "Alice"}) RETURN CASE WHEN p.age > 0 THEN 100 / p.age ELSE -1 END AS result');

-- ==============================================================================
-- Test 5: Short-circuit — ELSE branch not evaluated when WHEN matches
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person {name: "Alice"}) RETURN CASE WHEN true THEN p.name ELSE 1/0 END AS result');

-- ==============================================================================
-- Test 6: Simple CASE — first matching value
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN CASE 1 WHEN 1 THEN "one" WHEN 2 THEN "two" ELSE "other" END AS result');

-- ==============================================================================
-- Test 7: Simple CASE — property-based matching
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name, CASE p.name WHEN "Alice" THEN "A" WHEN "Bob" THEN "B" ELSE "?" END AS initial ORDER BY p.name');

-- ==============================================================================
-- Test 8: Nested CASE expressions
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN CASE WHEN true THEN CASE WHEN false THEN "inner-a" ELSE "inner-b" END ELSE "outer" END AS result');

-- ==============================================================================
-- Test 9: Simple CASE compares its operand with each WHEN value by equality
-- ==============================================================================
-- A WHEN with several values matches when the operand equals one of them;
-- a WHEN with one value -- a list included -- when it equals that value.
-- Null equals nothing.  Each query returns its answer beside the one it
-- must give, as a literal and from a node property, with and without a
-- multi-value WHEN in the same CASE.
SELECT count(*) AS v409_seeded FROM pdb_cypher('UNWIND [1, 3, null] AS v CREATE (:V409 {v: v})');
SELECT count(*) AS v409_seeded_lists FROM pdb_cypher('CREATE (:V409 {v: [1, 2]}), (:V409 {v: [[1]]})');
CREATE TEMP TABLE v409_case (n int, q text, want text);
INSERT INTO v409_case VALUES
 (1, $c$RETURN CASE 1 WHEN [1, 2] THEN 'in' WHEN 3, 4 THEN 'multi' ELSE 'else' END AS r$c$, '{"r": "else"}'),
 (2, $c$RETURN CASE [1, 2] WHEN [1, 2] THEN 'eq' WHEN 3, 4 THEN 'multi' ELSE 'else' END AS r$c$, '{"r": "eq"}'),
 (3, $c$RETURN CASE [1, 2] WHEN [1, 2] THEN 'eq' ELSE 'else' END AS r$c$, '{"r": "eq"}'),
 (4, $c$RETURN CASE 1 WHEN [1, 2] THEN 'in' ELSE 'else' END AS r$c$, '{"r": "else"}'),
 (5, $c$RETURN CASE 3 WHEN [1, 2] THEN 'in' WHEN 3, 4 THEN 'multi' ELSE 'else' END AS r$c$, '{"r": "multi"}'),
 (6, $c$RETURN CASE [1, 2] WHEN 0, [1, 2] THEN 'multi' ELSE 'else' END AS r$c$, '{"r": "multi"}'),
 (7, $c$RETURN CASE [[1]] WHEN [[1]] THEN 'nested' WHEN 1, 2 THEN 'm' ELSE 'else' END AS r$c$, '{"r": "nested"}'),
 (8, $c$RETURN CASE null WHEN null THEN 'null' WHEN 1, 2 THEN 'm' ELSE 'else' END AS r$c$, '{"r": "else"}'),
 (9, $c$RETURN CASE null WHEN null THEN 'null' ELSE 'else' END AS r$c$, '{"r": "else"}'),
 (10, $c$RETURN CASE 1 WHEN null, 1 THEN 'm' ELSE 'else' END AS r$c$, '{"r": "m"}'),
 (11, $c$RETURN CASE 1 WHEN null THEN 'n' WHEN 2, 3 THEN 'm' ELSE 'else' END AS r$c$, '{"r": "else"}'),
 (12, $c$RETURN CASE {a: 1} WHEN {a: 1} THEN 'map' WHEN 1, 2 THEN 'm' ELSE 'else' END AS r$c$, '{"r": "map"}'),
 (13, $c$RETURN CASE 1 WHEN 1.0 THEN 'num' WHEN 2, 3 THEN 'm' ELSE 'else' END AS r$c$, '{"r": "num"}'),
 (14, $c$UNWIND [1, [1, 2], 3, null] AS x RETURN CASE x WHEN [1, 2] THEN 'list' WHEN 3, 1 THEN 'multi' ELSE 'else' END AS r$c$,
      '{"r": "multi"} {"r": "list"} {"r": "multi"} {"r": "else"}'),
 (15, $c$MATCH (n:V409) RETURN CASE n.v WHEN [1, 2] THEN 'list' WHEN 3, 1 THEN 'multi' WHEN [[1]] THEN 'nested' ELSE 'else' END AS r ORDER BY r$c$,
      '{"r": "else"} {"r": "list"} {"r": "multi"} {"r": "multi"} {"r": "nested"}'),
 (16, $c$MATCH (n:V409) WITH n WHERE CASE n.v WHEN [1, 2] THEN true WHEN 0, 9 THEN true ELSE false END RETURN n.v AS v$c$, '{"v": [1, 2]}');
SELECT n, (SELECT string_agg(x::text, ' ') FROM pdb_cypher(q) x) AS answer,
       (SELECT string_agg(x::text, ' ') FROM pdb_cypher(q) x) = want AS right_answer
  FROM v409_case ORDER BY n;
DROP TABLE v409_case;
SELECT count(*) AS v409_cleanup FROM pdb_cypher('MATCH (n:V409) DELETE n');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
