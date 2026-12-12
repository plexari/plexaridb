-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load the extension.
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- Simple queries that crashed other Cypher engines run here without a
-- crash
-- ==============================================================================
-- The cases come from Memgraph issue 3080, AgensGraph issue 611 and
-- NebulaGraph issue 6138:
-- 1. Empty and null lists in nested list comprehensions
-- 2. IS NULL and IS NOT NULL on literals that cannot be null
-- 3. OPTIONAL MATCH as the first clause, with no matches
-- 4. DELETE without DETACH on a node with edges
-- 5. The same variable used for a node and a relationship (an analyzer
--    error)
-- 6. Degenerate combined queries, and 7. cases other engines reported
-- ==============================================================================

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;

-- ==============================================================================
-- Section 1: empty and null lists in list comprehensions
-- ==============================================================================

-- 1a. An empty list in a list comprehension.
SELECT pdb_cypher('
  WITH [] AS emptyList
  RETURN [x IN emptyList | x + 1] AS result
');

-- 1b. A null list in a list comprehension returns an empty list, without
-- a crash.
SELECT pdb_cypher('
  WITH null AS items
  RETURN [x IN items | x + 1] AS result
');

-- 1c. A nested list comprehension with an empty outer list.
SELECT pdb_cypher('
  WITH [] AS items
  RETURN [x IN items | [y IN [1,2,3] | x + y]] AS nested
');

-- 1d. A list comprehension that filters out nulls.
SELECT pdb_cypher('
  WITH [1, null, 3] AS items
  RETURN [x IN items WHERE x IS NOT NULL | x * 2] AS result
');

-- 1e. A triple-nested list comprehension.
SELECT pdb_cypher('
  WITH [1, 2] AS a
  RETURN [x IN a | [y IN a | [z IN a | x + y + z]]] AS deep
');

-- 1f. UNWIND of an empty list, with a list comprehension.
SELECT pdb_cypher('
  UNWIND [] AS x
  RETURN [y IN [x] | y + 1] AS result
');

-- 1g. UNWIND null.
SELECT pdb_cypher('UNWIND null AS x RETURN x');

-- ==============================================================================
-- Section 2: IS NULL and IS NOT NULL on literals that cannot be null
-- ==============================================================================

-- 2a. An integer IS NULL.
SELECT pdb_cypher('
  RETURN 1 IS NULL AS a, null IS NULL AS b, null IS NOT NULL AS c
');

-- 2b. Literals of other types.
SELECT pdb_cypher('
  RETURN
    1 IS NULL AS intNull,
    "str" IS NULL AS strNull,
    true IS NULL AS boolNull,
    [1,2] IS NULL AS listNull,
    1 IS NOT NULL AS intNotNull
');

-- 2c. WHERE with a literal IS NULL returns no rows, not an error.
SELECT pdb_cypher('
  WITH 1 AS x
  WHERE x IS NULL
  RETURN x
');

-- 2d. Null arithmetic in WHERE.
SELECT pdb_cypher('
  WITH null AS x
  WHERE x + 1 > 0
  RETURN x
');

-- ==============================================================================
-- Section 3: OPTIONAL MATCH as the first clause
-- ==============================================================================

-- 3a. OPTIONAL MATCH on a missing label returns 1 row holding null.
SELECT pdb_cypher('
  OPTIONAL MATCH (n:ZZZNonExistent) // -- label-absent: an OPTIONAL MATCH that finds nothing
  RETURN n AS nd
');

-- 3b. OPTIONAL MATCH with a property read on the null.
SELECT pdb_cypher('
  OPTIONAL MATCH (n:ZZZNonExistent) // -- label-absent: an OPTIONAL MATCH that finds nothing
  RETURN n.name AS name
');

-- Data for 3c.
SET client_min_messages TO warning;
SELECT pdb_create_node(100, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(101, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_edge(100, 101, 'KNOWS', '{}'::jsonb);
RESET client_min_messages;

-- 3c. OPTIONAL MATCH over existing data returns the matched rows.
SELECT pdb_cypher('
  OPTIONAL MATCH (n:Person)
  RETURN n.name ORDER BY n.name
');

-- 3d. A regular MATCH followed by OPTIONAL MATCH.
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})
  OPTIONAL MATCH (a)-[:NOPE]->(b)
  RETURN a.name AS aname, b AS bnd
');

-- ==============================================================================
-- Section 4: DELETE without DETACH on a node with edges
-- ==============================================================================

-- 4a. DELETE without DETACH on a connected node raises an error.
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})
  DELETE a
  RETURN a.name
');

-- 4b. DETACH DELETE removes the node and its edges.
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})
  DETACH DELETE a
  RETURN a.name
');

-- 4c. DELETE on an isolated node succeeds.
SET client_min_messages TO warning;
SELECT pdb_create_node(200, 'Alone', '{"name": "lonely"}'::jsonb);
RESET client_min_messages;

SELECT pdb_cypher('
  MATCH (n:Alone)
  DELETE n
  RETURN n.name
');

-- 4d. DELETE of an edge, not a node.
SET client_min_messages TO warning;
SELECT pdb_create_node(300, 'X', '{"v": 1}'::jsonb);
SELECT pdb_create_node(301, 'X', '{"v": 2}'::jsonb);
SELECT pdb_create_edge(300, 301, 'R', '{}'::jsonb);
RESET client_min_messages;

SELECT pdb_cypher('
  MATCH (a:X)-[r:R]->(b:X)
  DELETE r
  RETURN a.v, b.v
');

-- ==============================================================================
-- Section 5: the same variable for a node and a relationship
-- ==============================================================================

-- 5a. A node variable reused as a relationship is an analyzer error.
SELECT pdb_cypher('
  MATCH (n:Person)-[n:KNOWS]->(m)
  RETURN n
');

-- 5b. A relationship variable reused as a node is an analyzer error.
SELECT pdb_cypher('
  MATCH (a)-[r:KNOWS]->(r:Person)
  RETURN r
');

-- ==============================================================================
-- Section 6: degenerate combined queries run without a crash
-- ==============================================================================

-- 6a. CREATE and DELETE of a self-loop in the same query.
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type = 'SELF';
DELETE FROM pdb_nodes WHERE node_type = 'SelfRef';
RESET client_min_messages;

SELECT pdb_cypher('
  CREATE (a:SelfRef {v: 1})
  CREATE (a)-[:SELF]->(a)
  DETACH DELETE a
  RETURN 1 AS done
');

-- 6b. A property read on a null variable.
SELECT pdb_cypher('
  WITH null AS n
  RETURN n.name AS name
');

-- 6c. A large list comprehension (1000 elements).
SELECT length(pdb_cypher('
  WITH range(1, 1000) AS big
  RETURN [x IN big | x * x] AS squares
')::text) > 100 AS large_result;

-- ==============================================================================
-- Section 7: shapes other engines reported as crashes or wrong answers
-- ==============================================================================

-- A self-loop pattern (e)-[r]->(e) matches (AgensGraph issue 500).
SELECT pdb_cypher('MATCH (e)-[r]->(e) WHERE e.name = ''C'' RETURN e.name');

-- An anonymous pattern inside EXISTS (NebulaGraph issue 6135).
SELECT pdb_cypher('MATCH (a) WHERE EXISTS { (a)--() } RETURN a');

-- STARTS WITH and ENDS WITH an empty string (NebulaGraph issue 6115):
-- every string starts and ends with it, a missing text is null, so two of
-- the three words count.
SELECT pdb_cypher('CREATE (:Word {text: "go"}), (:Word {text: ""}), (:Word)');
SELECT pdb_cypher('MATCH (w:Word) WHERE w.text STARTS WITH '''' RETURN count(w)');
SELECT pdb_cypher('MATCH (w:Word) WHERE w.text ENDS WITH '''' RETURN count(w)');

-- A parameter where a property key belongs is a parse error, and a deeply
-- nested condition runs: each gives a whole error or a whole answer.
SELECT pdb_cypher('MATCH (n) WHERE n.$longprop = 1 RETURN n');
SELECT pdb_cypher('MATCH (n) WHERE ((((n.x = 1 AND n.y = 2) OR n.z = 3) AND n.w = 4) OR n.v = 5) RETURN n');

-- CASE WHEN over the null an OPTIONAL MATCH returns (Memgraph issue 2117).
SELECT pdb_cypher('OPTIONAL MATCH (n:NonExistent) RETURN CASE WHEN n IS NULL THEN "none" ELSE n.name END');  -- label-absent: an OPTIONAL MATCH that finds nothing
SELECT pdb_cypher('RETURN CASE WHEN null THEN "yes" ELSE "no" END');

-- The smallest 64-bit integer compares equal to itself.
SELECT pdb_cypher('RETURN -9223372036854775808 = -9223372036854775808 AS eq');

-- The smallest 64-bit integer, and subtracting 1 from it, which overflows.
SELECT pdb_cypher('RETURN -9223372036854775808 AS minval');
SELECT pdb_cypher('RETURN -9223372036854775808 - 1 AS underflow');
-- Integer arithmetic is exact past 2^53 (a double names a neighbouring
-- integer there), in a literal, through a variable and from a stored
-- property; each overflow raises; a float operand keeps float arithmetic.
SELECT pdb_cypher('RETURN 9007199254740993 + 2 AS a, 9007199254740993 % 10 AS b, -9007199254740993 AS c');
SELECT pdb_cypher('UNWIND [9007199254740993] AS x RETURN x + 2 AS a, x - 2 AS b, x * 1 AS c, x / 3 AS d, x % 10 AS e, -x AS f, abs(-x) AS g');
SELECT pdb_cypher('UNWIND [9007199254740993, 2] AS x RETURN sum(x) AS s');
SELECT pdb_cypher('RETURN sum([9007199254740993, 2]) AS s');
SELECT pdb_cypher('CREATE (n:W562Big {v: 9007199254740993}) RETURN n.v + 2 AS a');
SELECT pdb_cypher('MATCH (n:W562Big) RETURN n.v - 2 AS a, n.v % 10 AS b');
SELECT pdb_cypher('MATCH (n:W562Big) DETACH DELETE n');
SELECT pdb_cypher('RETURN 7 / 2 AS a, -7 / 2 AS b, 7 % 3 AS c, -7 % 3 AS d, 7 % -3 AS e');
SELECT pdb_cypher('WITH -9223372036854775808 AS x RETURN x % -1 AS a');
SELECT pdb_cypher('RETURN 1.0 + 2 AS a, 7.0 / 2 AS b, 2 ^ 3 AS c, sum([1.0, 2.0]) AS d');
SELECT pdb_cypher('WITH 9223372036854775807 AS x RETURN x + 1.0 > 0 AS a');
SELECT pdb_cypher('RETURN 9223372036854775807 + 1 AS a');
SELECT pdb_cypher('WITH 9223372036854775807 AS x RETURN x + 1 AS a');
SELECT pdb_cypher('WITH -9223372036854775808 AS x RETURN x - 1 AS a');
SELECT pdb_cypher('RETURN 4611686018427387904 * 2 AS a');
SELECT pdb_cypher('WITH -9223372036854775808 AS x RETURN -x AS a');
SELECT pdb_cypher('WITH -9223372036854775808 AS x RETURN abs(x) AS a');
SELECT pdb_cypher('WITH -9223372036854775808 AS x RETURN x / -1 AS a');
SELECT pdb_cypher('RETURN --9223372036854775808 AS a');
SELECT pdb_cypher('UNWIND [9223372036854775807, 1] AS x RETURN sum(x) AS s');
SELECT pdb_cypher('RETURN sum([9223372036854775807, 1]) AS s');
SELECT pdb_cypher('WITH 1 AS x RETURN x / 0 AS a');
-- A string's integer is read exactly; another number truncates toward
-- zero; a string that names no number is null.  A number outside 64 bits
-- converts as Neo4j's does: the nearest bound, NaN 0 (toInteger,
-- toIntegerOrNull and toIntegerList alike).  A string naming a number
-- outside 64 bits has no integer: toInteger and the cast raise the
-- overflow, toIntegerOrNull answers null.
SELECT pdb_cypher('RETURN toInteger(''9007199254740993'') AS a, toInteger('' 42 '') AS b, toInteger(''3.9'') AS c, toInteger(''x'') AS d, toInteger(-3.9) AS e, toInteger(9.2e18) AS f');
SELECT pdb_cypher('RETURN toIntegerOrNull(''99999999999999999999'') AS a, toIntegerOrNull(1e19) AS b, toIntegerOrNull(''1e30'') AS c, toIntegerOrNull(0.0/0.0) AS d');
SELECT pdb_cypher('RETURN toInteger(1e19) AS a, toInteger(-1e19) AS b, toInteger(9.3e18) AS c, toInteger(0.0/0.0) AS d');
SELECT pdb_cypher('WITH 1e19 AS x, -1e19 AS y RETURN toInteger(x) AS a, toInteger(y) AS b');
SELECT pdb_cypher('RETURN toIntegerList([1e19, 0.0/0.0, ''1e19'', 2.7, -1e19]) AS a');
SELECT pdb_cypher('RETURN toInteger(''NaN'') AS a, toInteger(''1.5'') AS b, toIntegerOrNull(''1e19'') AS c');
SELECT pdb_cypher('RETURN toInteger(''-1e19'') AS a');
SELECT pdb_cypher('RETURN toInteger(''1e30'') AS a');
SELECT pdb_cypher('RETURN toInteger(''99999999999999999999'') AS a');
SELECT pdb_cypher('RETURN 1e19::int AS a');

-- collect() over a list containing nulls skips the nulls.
SELECT pdb_cypher('UNWIND [1, null, 3] AS x RETURN collect(x) AS c');

-- A comparison with null is null, so neither CASE nor WHERE takes it as
-- true.
SELECT pdb_cypher('RETURN CASE WHEN null < 1 THEN "yes" ELSE "no" END AS result');
SELECT pdb_cypher('UNWIND [1,2,3] AS x WITH x WHERE null < 1 RETURN count(x)');

-- id(n) IN an empty list, and id(n) = null, match nothing without an error.
SELECT pdb_cypher('CREATE (:ID807 {name: "a"}), (:EID829 {name: "b"}), (:A801 {val: 1})');
SELECT pdb_cypher('MATCH (n:ID807) WHERE id(n) IN [] RETURN count(n)');
SELECT pdb_cypher('MATCH (n:ID807) WHERE id(n) = null RETURN count(n)');

-- The same empty id list under collect().
SELECT pdb_cypher('MATCH (n:EID829) WHERE id(n) IN [] RETURN collect(n.name) AS names');

-- IN with an empty list matches nothing.
SELECT pdb_cypher('MATCH (n:A801) WHERE n.val IN [] RETURN count(n)');

-- DELETE of a label with no nodes, returning a computed count.
SELECT pdb_cypher('MATCH (n:CompTest) DELETE n RETURN count(*) AS deleted');  -- label-absent: a label with no nodes

-- DETACH DELETE of a label with no nodes returns a count of 0.
SELECT pdb_cypher('MATCH (n:AG16B) DETACH DELETE n RETURN count(n) AS deleted');  -- label-absent: a label with no nodes
SELECT pdb_cypher('MATCH (n) WHERE n:Word OR n:ID807 OR n:EID829 OR n:A801 DETACH DELETE n');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
