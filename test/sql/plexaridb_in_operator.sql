-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Regression test: the IN-list operator with a label's property index.
--
-- Tests that the Cypher planner correctly pushes IN-list predicates into
-- GIN-indexable @> containment checks and generates correct SQL for _id IN.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ============================================================
-- Setup: create test nodes with varied properties
-- ============================================================
SELECT pdb_create_node(80001, 'In273', '{"name": "Alice", "age": 30, "city": "Berlin"}'::jsonb);
SELECT pdb_create_node(80002, 'In273', '{"name": "Bob", "age": 25, "city": "Boston"}'::jsonb);
SELECT pdb_create_node(80003, 'In273', '{"name": "Charlie", "age": 35, "city": "Chicago"}'::jsonb);
SELECT pdb_create_node(80004, 'In273', '{"name": "Diana", "age": 28, "city": "Denver"}'::jsonb);
SELECT pdb_create_node(80005, 'In273', '{"name": "Eve", "age": 40, "city": "Edinburgh"}'::jsonb);

-- Create edges with properties
SELECT pdb_create_edge(80001, 80002, 'KNOWS', '{"since": 2020, "strength": 0.8}'::jsonb);
SELECT pdb_create_edge(80001, 80003, 'KNOWS', '{"since": 2018, "strength": 0.5}'::jsonb);
SELECT pdb_create_edge(80002, 80004, 'WORKS_WITH', '{"project": "Alpha", "year": 2021}'::jsonb);
SELECT pdb_create_edge(80003, 80004, 'WORKS_WITH', '{"project": "Beta", "year": 2022}'::jsonb);
SELECT pdb_create_edge(80004, 80005, 'KNOWS', '{"since": 2019, "strength": 0.9}'::jsonb);

-- ============================================================
-- 1. IN-list on string property (GIN @> containment)
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n.name IN ["Alice", "Charlie", "Eve"] RETURN n.name ORDER BY n.name');

-- ============================================================
-- 2. IN-list on numeric property
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n.age IN [25, 35, 40] RETURN n.name, n.age ORDER BY n.name');

-- ============================================================
-- 3. IN-list on _id (the filter must be applied, not dropped)
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n._id IN [80001, 80003, 80005] RETURN n.name ORDER BY n.name');

-- ============================================================
-- 4. IN-list combined with other WHERE condition (compound filter)
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n.name IN ["Alice", "Bob", "Diana", "Eve"] AND n.age > 28 RETURN n.name, n.age ORDER BY n.name');

-- ============================================================
-- 5. Empty IN-list (should return 0 rows)
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n.name IN [] RETURN n.name');

-- ============================================================
-- 6. IN-list on edge property in traversal
-- ============================================================
SELECT pdb_cypher('MATCH (a:In273)-[r:KNOWS]->(b:In273) WHERE r.since IN [2018, 2019] RETURN a.name, b.name ORDER BY a.name, b.name');

-- ============================================================
-- 7. IN-list on destination node property in traversal
-- ============================================================
SELECT pdb_cypher('MATCH (a:In273)-[:KNOWS]->(b:In273) WHERE b.name IN ["Bob", "Eve"] RETURN a.name, b.name ORDER BY b.name');

-- ============================================================
-- 8. IN-list on edge numeric property
-- ============================================================
SELECT pdb_cypher('MATCH (a:In273)-[r:WORKS_WITH]->(b:In273) WHERE r.year IN [2021, 2022] RETURN a.name, r.project ORDER BY r.project');

-- ============================================================
-- 9. EXPLAIN shows pushdown for property IN-list
-- ============================================================
SELECT pdb_cypher('EXPLAIN MATCH (n:In273) WHERE n.name IN ["Alice", "Bob"] RETURN n.name');

-- ============================================================
-- 10. EXPLAIN shows pushdown for _id IN-list
-- ============================================================
SELECT pdb_cypher('EXPLAIN MATCH (n:In273) WHERE n._id IN [80001, 80002] RETURN n.name');

-- ============================================================
-- 11. Single-element IN-list (degenerate case)
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n.name IN ["Alice"] RETURN n.name');

-- ============================================================
-- 12. IN-list on city property (verify different property names work)
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n.city IN ["Berlin", "Denver", "Edinburgh"] RETURN n.name, n.city ORDER BY n.name');

-- ============================================================
-- 13. IN-list on _id with single element
-- ============================================================
SELECT pdb_cypher('MATCH (n:In273) WHERE n._id IN [80002] RETURN n.name');

-- ============================================================
-- Cleanup
-- ============================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 80001 AND 80005 OR to_node BETWEEN 80001 AND 80005;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 80001 AND 80005;

-- ====================================================================
-- IN-list containment optimization (@> operator)
-- Cypher IN predicates and equality use GIN-indexable @> containment.
-- ====================================================================

-- Setup: In192 nodes
SELECT pdb_create_node(19201, 'In192', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(19202, 'In192', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(19203, 'In192', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(19204, 'In192', '{"name": "Diana", "age": 28}'::jsonb);

-- IN-list with strings
SELECT pdb_cypher('MATCH (p:In192) WHERE p.name IN ["Alice", "Charlie"] RETURN p.name ORDER BY p.name');

-- IN-list with integers
SELECT pdb_cypher('MATCH (p:In192) WHERE p.age IN [25, 35] RETURN p.name ORDER BY p.name');

-- Empty IN-list returns no results
SELECT pdb_cypher('MATCH (p:In192) WHERE p.name IN [] RETURN count(p)');

-- String equality
SELECT pdb_cypher('MATCH (p:In192) WHERE p.name = "Diana" RETURN p.name');

-- Inequality operators still work
SELECT pdb_cypher('MATCH (p:In192) WHERE p.age > 30 RETURN p.name ORDER BY p.name');

-- EXPLAIN shows pushdown for IN-list
SELECT result->>'plan' LIKE '%pushdown%' AS has_pushdown
FROM pdb_cypher('EXPLAIN MATCH (p:In192) WHERE p.name IN ["Alice", "Bob"] RETURN p.name') AS result;

-- Single-element IN-list
SELECT pdb_cypher('MATCH (p:In192) WHERE p.name IN ["Alice"] RETURN p.age');

-- Cleanup: In192 nodes
DELETE FROM pdb_nodes WHERE node_id BETWEEN 19201 AND 19204;

-- ====================================================================
-- IN query index usage on properties and IDs
-- ====================================================================

-- Setup: In528 nodes and edges
SELECT pdb_create_node(52801, 'In528', '{"name": "Alice", "city": "NYC"}'::jsonb);
SELECT pdb_create_node(52802, 'In528', '{"name": "Bob", "city": "LA"}'::jsonb);
SELECT pdb_create_node(52803, 'In528', '{"name": "Carol", "city": "NYC"}'::jsonb);
SELECT pdb_create_node(52804, 'In528', '{"name": "Dave", "city": "Chicago"}'::jsonb);
SELECT pdb_create_edge(52801, 52802, 'IN528K', '{"type": "friend"}'::jsonb);
SELECT pdb_create_edge(52802, 52803, 'IN528K', '{"type": "colleague"}'::jsonb);

-- Property IN-list on ScanNodes
SELECT pdb_cypher('MATCH (n:In528) WHERE n.city IN ["NYC", "Chicago"] RETURN n.name ORDER BY n.name');

-- EXPLAIN shows pushdown for property IN-list
SELECT _test_explain('MATCH (n:In528) WHERE n.city IN ["NYC", "LA"] RETURN n.name')
    LIKE '%pushdown%' AS in_pushdown;

-- _id IN-list
SELECT pdb_cypher('MATCH (n:In528) WHERE n._id IN [52801, 52804] RETURN n.name ORDER BY n.name');

-- Edge property IN-list
SELECT pdb_cypher('MATCH (a:In528)-[r:IN528K]->(b:In528) WHERE r.type IN ["friend"] RETURN a.name, b.name');

-- IN-list on Expand destination
SELECT pdb_cypher('MATCH (a:In528)-[:IN528K]->(b:In528) WHERE b.city IN ["NYC", "LA"] RETURN a.name, b.name ORDER BY b.name');

-- Cleanup: In528 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 52801 AND 52804;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 52801 AND 52804;

-- ============================================================================
-- A membership test against a list carried through the rows
-- ============================================================================
-- The large-list IN path (16 elements and more) sorts the list for a
-- binary search, and memoises the sorted array per list value, so a list
-- carried through many rows is sorted once rather than once a row.  The
-- assertions are on behaviour: the count, the ternary null rule on the
-- memoised path, and a list that changes from row to row.
SELECT pdb_cypher('UNWIND range(1, 305) AS i WITH collect(i * 7) AS l
                   UNWIND range(1, 70000) AS x WITH l, x WHERE x IN l RETURN count(*) AS hits');
-- A null element: a miss is unknown (filtered out), a hit is still true.
SELECT pdb_cypher('WITH [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, null] AS l
                   UNWIND range(1, 20) AS x
                   RETURN sum(CASE WHEN x IN l THEN 1 ELSE 0 END) AS hits,
                          sum(CASE WHEN (x IN l) IS NULL THEN 1 ELSE 0 END) AS unknown');
-- The list differs per row: each row tests against its own.
SELECT pdb_cypher('UNWIND [range(1, 20), range(21, 40), range(41, 60)] AS l
                   UNWIND range(1, 60) AS x WITH l, x WHERE x IN l
                   RETURN count(*) AS hits, count(DISTINCT l) AS lists');

-- ============================================================================
-- IN answers as `=` against each element, whatever the list's length.  A
-- list of 16 or more is answered from sorted keys (plexaridb.in_list_memo)
-- that are equal exactly when `=` is: 1, 1.0 and 1e2 compare by value, a
-- string never equals a number, a map or a list goes element by element
-- with its nulls three-valued.  Each form at 15, 16 and 100 elements, with
-- the memo on and off: the answers agree, and every answer is Cypher's.
-- ============================================================================
CREATE TEMP TABLE in398_form (f text, q text);
INSERT INTO in398_form
SELECT f, format(q, n) FROM (VALUES
  ('int in floats',        'RETURN 1 IN [1.0] + range(2, %s) AS r'),
  ('float in ints',        'RETURN toFloat(%s) IN range(1, %1$s) AS r'),
  ('exponent',             'RETURN 1e0 IN [1] + range(2, %s) AS r'),
  ('map member numbers',   'RETURN {a: 1} IN [{a: 1.0}] + range(2, %s) AS r'),
  ('nested list numbers',  'RETURN [1, [2]] IN [[1.0, [2.0]]] + range(2, %s) AS r'),
  ('string is no number',  'RETURN 1 IN [''1''] + range(2, %s) AS r'),
  ('bool is no number',    'RETURN true IN [1] + range(2, %s) AS r'),
  ('map null member',      'RETURN {a: null} IN [{a: null}] + range(2, %s) AS r'),
  ('list null element',    'RETURN [null] IN [[null]] + range(2, %s) AS r'),
  ('null element, miss',   'RETURN 1 IN [null] + range(2, %s) AS r'),
  ('null element, hit',    'RETURN 2 IN [null] + range(2, %s) AS r'),
  ('null left side',       'RETURN null IN range(1, %s) AS r'),
  ('mixed list',           'RETURN 3 IN [1.5, 2.5, 3.0, ''x'', null, {a: 1}, [1]] + range(40, 32 + %s) AS r'),
  ('WHERE floats',         'UNWIND [1, 2, 3] AS x WITH x WHERE toFloat(x) IN range(1, %s) RETURN count(*) AS r'),
  ('WHERE ints',           'UNWIND [1.0, 2.0, 99.0] AS x WITH x WHERE x IN range(1, %s) RETURN count(*) AS r'),
  ('comprehension',        'RETURN size([x IN [1.0, 2.0, 3.0] WHERE x IN range(1, %s)]) AS r'),
  ('collected list',       'UNWIND range(1, %s) AS i WITH collect(toFloat(i)) AS l UNWIND [1, 7, 500] AS x RETURN collect(x IN l) AS r'),
  ('NaN equals nothing',   'RETURN 0.0 / 0.0 IN [0.0 / 0.0] + range(2, %s) AS r')
) AS t(f, q), (VALUES (15), (16), (100)) AS len(n);

CREATE TEMP TABLE in398_run (memo text, f text, q text, r text);
SET plexaridb.in_list_memo = on;
INSERT INTO in398_run SELECT 'on', f, q, (SELECT string_agg(coalesce(x->>'r', 'null'), ',') FROM pdb_cypher(q) x) FROM in398_form;
SET plexaridb.in_list_memo = off;
INSERT INTO in398_run SELECT 'off', f, q, (SELECT string_agg(coalesce(x->>'r', 'null'), ',') FROM pdb_cypher(q) x) FROM in398_form;
RESET plexaridb.in_list_memo;

-- the answers by form and length (one row a form when the lengths agree)
SELECT f, string_agg(DISTINCT r, ' / ') AS answers, count(*) AS runs
FROM in398_run GROUP BY f ORDER BY f COLLATE "C";
-- the memo against element-by-element comparison: no difference
SELECT a.q, a.r AS memo_on, b.r AS memo_off
FROM in398_run a JOIN in398_run b ON a.q = b.q AND a.memo = 'on' AND b.memo = 'off'
WHERE a.r IS DISTINCT FROM b.r;

-- Property values: IN in WHERE over stored integers, floats, strings and
-- lists, `x IN n.arr` (a value in a list property), unbuilt and built.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (939001, 'IN398', ARRAY['IN398'], '{"i": 1, "k": 1, "arr": [1.0, 2]}'),
 (939002, 'IN398', ARRAY['IN398'], '{"i": 2, "k": 2.0, "arr": [[1, 2]]}'),
 (939003, 'IN398', ARRAY['IN398'], '{"i": 3, "k": 3, "arr": [{"a": 1, "b": 2}]}'),
 (939004, 'IN398', ARRAY['IN398'], '{"i": 4, "k": "1", "arr": ["x", null]}'),
 (939005, 'IN398', ARRAY['IN398'], '{"i": 5, "arr": [100], "m": {"a": null}}'),
 (939006, 'IN398', ARRAY['IN398'], '{"i": 6, "k": 2.5, "arr": [1e2]}'),
 (939007, 'IN398', ARRAY['IN398'], '{"i": 7, "k": 100, "arr": []}');
CREATE TEMP TABLE in398_prop (f text, q text);
INSERT INTO in398_prop VALUES
 ('short floats',     'MATCH (n:IN398) WHERE n.k IN [1.0, 2, 3.0] RETURN n.i AS r'),
 ('long floats',      'MATCH (n:IN398) WHERE n.k IN [1.0, 2, 3.0, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53] RETURN n.i AS r'),
 ('exponent',         'MATCH (n:IN398) WHERE n.k IN [1e2, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54] RETURN n.i AS r'),
 ('string',           'MATCH (n:IN398) WHERE n.k IN [''1''] RETURN n.i AS r'),
 ('toFloat in range', 'MATCH (n:IN398) WHERE toFloat(n.k) IN range(1, 20) RETURN n.i AS r'),
 ('value in list',    'MATCH (n:IN398) WHERE 100.0 IN n.arr RETURN n.i AS r'),
 ('list in list',     'MATCH (n:IN398) WHERE [1] IN n.arr RETURN n.i AS r'),
 ('map in list',      'MATCH (n:IN398) WHERE {a: 1} IN n.arr RETURN n.i AS r'),
 ('not in, nulls',    'MATCH (n:IN398) WHERE NOT (''1'' IN n.arr) RETURN n.i AS r'),
 ('map null member',  'MATCH (n:IN398) WHERE n.m IN [{a: null}] RETURN n.i AS r'),
 ('ids',              'MATCH (n:IN398) WHERE id(n) IN [939001.0, 939002] RETURN n.i AS r'),
 ('_id floats',       'MATCH (n:IN398) WHERE n._id IN [939001.0, 939002, 939003.5, ''939004''] RETURN n.i AS r');
SELECT 'unbuilt' AS way, f, (SELECT coalesce(string_agg(x->>'r', ',' ORDER BY (x->>'r')::int), 'none') FROM pdb_cypher(q) x) AS r
FROM in398_prop ORDER BY f COLLATE "C";
SELECT public.test_store_build() IS NOT NULL AS in398_built;
SELECT 'built' AS way, f, (SELECT coalesce(string_agg(x->>'r', ',' ORDER BY (x->>'r')::int), 'none') FROM pdb_cypher(q) x) AS r
FROM in398_prop ORDER BY f COLLATE "C";
DROP TABLE in398_form, in398_run, in398_prop;
DELETE FROM pdb_nodes WHERE node_type = 'IN398';
