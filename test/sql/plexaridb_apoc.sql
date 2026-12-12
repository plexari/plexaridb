-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- PlexariDB APOC Compatibility Tests
-- Tests the APOC procedure implementations
-- ============================================================================

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- ============================================================================
-- Test: apoc.convert functions
-- ============================================================================

SELECT apoc_convert_tojson('{"name": "Alice"}'::jsonb);
SELECT apoc_convert_fromjsonmap('{"key": "value"}');
SELECT apoc_convert_fromjsonlist('[1, 2, 3]');

-- ============================================================================
-- Test: apoc.coll SQL functions
-- ============================================================================

SELECT apoc_coll_union('[1, 2, 3]'::jsonb, '[3, 4, 5]'::jsonb);
SELECT apoc_coll_intersection('[1, 2, 3]'::jsonb, '[2, 3, 4]'::jsonb);
SELECT apoc_coll_subtract('[1, 2, 3]'::jsonb, '[2, 3]'::jsonb);
SELECT apoc_coll_contains('[1, 2, 3]'::jsonb, '2'::jsonb);
SELECT apoc_coll_contains('[1, 2, 3]'::jsonb, '5'::jsonb);
SELECT apoc_coll_sum('[1, 2, 3, 4]'::jsonb);
SELECT apoc_coll_min('[3, 1, 4, 1, 5]'::jsonb);
SELECT apoc_coll_max('[3, 1, 4, 1, 5]'::jsonb);
SELECT apoc_coll_toset('[1, 2, 2, 3, 3, 3]'::jsonb);
SELECT apoc_coll_reverse('[1, 2, 3]'::jsonb);
SELECT apoc_coll_sorttext('["cherry", "apple", "banana"]'::jsonb);

-- ============================================================================
-- Test: apoc.coll.flatten (C implementation)
-- ============================================================================

SELECT apoc_coll_flatten('[[1, 2], [3, [4, 5]]]'::jsonb);
SELECT apoc_coll_flatten('[[1, 2], [3, [4, 5]]]'::jsonb, 1);
SELECT apoc_coll_flatten('[1, 2, 3]'::jsonb);

-- ============================================================================
-- Test: apoc.text functions
-- ============================================================================

SELECT apoc_text_join('["hello", "world"]'::jsonb, ' ');
SELECT apoc_text_join('["a", "b", "c"]'::jsonb, ', ');
SELECT apoc_text_replace('hello world', 'world', 'PlexariDB');
SELECT apoc_text_capitalize('hello world');
SELECT apoc_text_camelcase('hello world test');
SELECT apoc_text_snakecase('helloWorldTest');

-- ============================================================================
-- Test: apoc.create functions
-- ============================================================================

-- UUID should be 36 chars (8-4-4-4-12 format)
SELECT length(apoc_create_uuid()) = 36 AS uuid_valid;

-- ============================================================================
-- Test: apoc.map SQL functions
-- ============================================================================

SELECT apoc_map_merge('{"a": 1}'::jsonb, '{"b": 2}'::jsonb);
SELECT apoc_map_merge('{"a": 1}'::jsonb, '{"a": 2, "b": 3}'::jsonb);
SELECT apoc_map_removekeys('{"a": 1, "b": 2, "c": 3}'::jsonb, '["a", "c"]'::jsonb);
SELECT apoc_map_setkey('{"a": 1}'::jsonb, 'b', '2'::jsonb);

-- ============================================================================
-- Test: apoc.map C functions
-- ============================================================================

SELECT apoc_map_frompairs('[["name", "Alice"], ["age", 30]]'::jsonb);
SELECT apoc_map_fromlists('["a", "b", "c"]'::jsonb, '[1, 2, 3]'::jsonb);

-- ============================================================================
-- Test: apoc.math functions
-- ============================================================================

SELECT apoc_math_round(3.14159, 2);
SELECT apoc_math_round(3.14159);
SELECT apoc_math_maxlong();
SELECT apoc_math_minlong();

-- ============================================================================
-- Test: apoc.meta functions
-- ============================================================================

SELECT apoc_meta_type('"hello"'::jsonb);
SELECT apoc_meta_type('42'::jsonb);
SELECT apoc_meta_type('3.14'::jsonb);
SELECT apoc_meta_type('true'::jsonb);
SELECT apoc_meta_type('null'::jsonb);
SELECT apoc_meta_type('[1, 2]'::jsonb);
SELECT apoc_meta_type('{"a": 1}'::jsonb);

-- ============================================================================
-- Test: apoc.path functions (need test graph)
-- ============================================================================

-- Create test graph
SELECT pdb_create_node(1, 'Person', '{"name": "Alice"}');
SELECT pdb_create_node(2, 'Person', '{"name": "Bob"}');
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie"}');
SELECT pdb_create_node(4, 'Company', '{"name": "ACME"}');
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}');
SELECT pdb_create_edge(2, 3, 'KNOWS', '{}');
SELECT pdb_create_edge(1, 4, 'WORKS_AT', '{}');

-- Path expansion from Alice, max depth 2
SELECT node_id FROM apoc_path_expand(1, '', '', 1, 2) ORDER BY node_id;

-- Path expansion with relationship filter
SELECT node_id FROM apoc_path_expand(1, 'KNOWS', '', 1, 2) ORDER BY node_id;

-- Config-based expansion
SELECT node_id FROM apoc_path_expandconfig(1, '{"maxLevel": 2}'::jsonb) ORDER BY node_id;

-- Subgraph nodes
SELECT node_id FROM apoc_path_subgraphnodes(1, '{"maxLevel": 2}'::jsonb) ORDER BY node_id;

-- ============================================================================
-- Test: apoc.do functions
-- ============================================================================

SELECT value FROM apoc_do_when(true, 'SELECT 42 AS result', 'SELECT 0 AS result');
SELECT value FROM apoc_do_when(false, 'SELECT 42 AS result', 'SELECT 0 AS result');

-- ============================================================================
-- Test: apoc.periodic functions
-- ============================================================================

SELECT batches, total FROM apoc_periodic_iterate(
    'SELECT node_id FROM pdb_nodes',
    'SELECT 1',
    '{"batchSize": 2}'::jsonb
);

-- ============================================================================
-- Test: apoc.algo functions (use existing test graph: 1-2-3, 1-4)
-- ============================================================================

-- Dijkstra: path from 1 to 3
SELECT jsonb_array_length(path) AS path_len, weight
FROM apoc_algo_dijkstra(1, 3);

-- Dijkstra with default weight
SELECT jsonb_array_length(path) AS path_len
FROM apoc_algo_dijkstrawithdefaultweight(1, 3);

-- A* path from 1 to 3
SELECT jsonb_array_length(path) AS path_len, weight
FROM apoc_algo_astar(1, 3);

-- Shortest path from 1 to 3
SELECT jsonb_array_length(path) AS path_len FROM apoc_algo_shortestpath(1, 3);

-- All simple paths from 1 to 3
SELECT jsonb_array_length(path) AS path_len FROM apoc_algo_allsimplepaths(1, 3, '', 3) LIMIT 1;

-- Cover: edges among nodes {1, 2, 3}
SELECT from_node, to_node FROM apoc_algo_cover(ARRAY[1,2,3]::bigint[]) ORDER BY from_node, to_node;

-- ============================================================================
-- Test: apoc.coll expansion
-- ============================================================================

SELECT apoc_coll_pairs('[1, 2, 3]'::jsonb);
SELECT apoc_coll_pairwithoffset('[1, 2, 3, 4]'::jsonb, 2);
SELECT apoc_coll_zip('[1, 2]'::jsonb, '["a", "b"]'::jsonb);
SELECT apoc_coll_frequencies('[1, 2, 2, 3, 3, 3]'::jsonb);
SELECT apoc_coll_occurrences('[1, 2, 2, 3]'::jsonb, '2'::jsonb);
SELECT apoc_coll_split('[1, 0, 2, 3, 0, 4]'::jsonb, '0'::jsonb);
SELECT apoc_coll_partition('[1, 2, 3, 4, 5]'::jsonb, 2);
SELECT apoc_coll_indexof('[10, 20, 30]'::jsonb, '20'::jsonb);
SELECT apoc_coll_indexof('[10, 20, 30]'::jsonb, '99'::jsonb);
SELECT apoc_coll_avg('[2, 4, 6]'::jsonb);
-- sample (bias-corrected) stdev, matching APOC: stddev_samp([2,4,6]) = 2.0
SELECT apoc_coll_stdev('[2, 4, 6]'::jsonb) BETWEEN 1.9 AND 2.1 AS stdev_ok;
SELECT jsonb_array_length(apoc_coll_shuffle('[1, 2, 3, 4, 5]'::jsonb)) = 5 AS shuffle_ok;
SELECT apoc_coll_randomitem('[10, 20, 30]'::jsonb) IN ('10'::jsonb, '20'::jsonb, '30'::jsonb) AS random_ok;
SELECT apoc_coll_disjunction('[1, 2, 3]'::jsonb, '[2, 3, 4]'::jsonb);
SELECT apoc_coll_containsall('[1, 2, 3]'::jsonb, '[1, 3]'::jsonb);
SELECT apoc_coll_containsall('[1, 2, 3]'::jsonb, '[1, 5]'::jsonb);
SELECT apoc_coll_sort('[3, 1, 2]'::jsonb);
SELECT apoc_coll_removeall('[1, 2, 3, 4]'::jsonb, '[2, 4]'::jsonb);
SELECT apoc_coll_containssorted('[1, 2, 3]'::jsonb, '2'::jsonb);

-- ============================================================================
-- Test: apoc.text expansion
-- ============================================================================

SELECT apoc_text_lpad('42', 5, '0');
SELECT apoc_text_rpad('hi', 5, '.');
SELECT apoc_text_clean('  hello   world  ');
SELECT apoc_text_comparecleaned('Hello  World', '  hello world  ');
SELECT apoc_text_split('a,b,c', ',');
SELECT apoc_text_regexgroups('abc123def456', '([a-z]+)');
SELECT apoc_text_charat('hello', 1);
SELECT apoc_text_indexof('hello world', 'world');
SELECT apoc_text_isempty('');
SELECT apoc_text_isempty('hi');
SELECT apoc_text_bytes('hello');
SELECT length(apoc_text_random(10)) = 10 AS random_len_ok;
SELECT apoc_text_slug('Hello World!');
SELECT apoc_text_uppercamelcase('hello world test');
SELECT apoc_text_format('Hello %s, you are %s', '["World", "great"]'::jsonb);

-- ============================================================================
-- Test: apoc.map expansion
-- ============================================================================

SELECT apoc_map_fromvalues('["a", 1, "b", 2]'::jsonb);
SELECT apoc_map_sortedproperties('{"b": 2, "a": 1}'::jsonb);
SELECT apoc_map_values('{"a": 1, "b": 2}'::jsonb, '["b", "a"]');
SELECT apoc_map_keys('{"b": 2, "a": 1}'::jsonb);
SELECT apoc_map_clean('{"a": 1, "b": null, "c": 3}'::jsonb, '["c"]'::jsonb, '[null]'::jsonb);
SELECT apoc_map_groupby('[{"name": "Alice", "age": 30}, {"name": "Bob", "age": 25}]'::jsonb, 'name');
SELECT apoc_map_groupbymulti('[{"type": "A", "v": 1}, {"type": "A", "v": 2}, {"type": "B", "v": 3}]'::jsonb, 'type');

-- Test apoc.map.fromNodes (uses test graph still loaded)
SELECT apoc_map_fromnodes('Person', 'name') ? 'Alice' AS has_alice;

-- ============================================================================
-- Test: apoc.number functions
-- ============================================================================

SELECT apoc_number_parseint('42');
SELECT apoc_number_parsefloat('3.14');

-- ============================================================================
-- Test: apoc.node / apoc.rel functions
-- ============================================================================

SELECT apoc_node_labels(1);
SELECT apoc_node_degree(1);
SELECT apoc_node_degreein(2);
SELECT apoc_node_degreeout(1);
SELECT apoc_rel_type(1);

-- ============================================================================
-- Test: apoc.util functions
-- ============================================================================

SELECT apoc_util_md5('"hello"'::jsonb);
SELECT apoc_util_validate(false, 'should not raise');

-- validatePredicate formats its message as APOC does: %s and %d take the
-- parameters in order, a string parameter without its quotes.  One
-- definition serves it (021_apoc_text_util.sql): no other extension file
-- and no runtime module defines it again, so the format does not depend
-- on whether the modules are loaded.
SELECT apoc_util_validatepredicate(false, 'boom %d', '[42]') AS validate_false;
SELECT apoc_util_validatepredicate(true, 'boom %d and %s', '[42, "x"]');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- apoc.text.camelCase is lowerCamel; upperCamelCase is UpperCamel
SELECT apoc_text_camelcase('hello world test') AS lower_camel;
SELECT apoc_text_uppercamelcase('hello world test') AS upper_camel;

-- apoc_path_expand enforces '>' (outgoing) / '<' (incoming) prefixes
SELECT pdb_create_node(991101, 'ApocDirN', '{"name":"A"}'::jsonb);
SELECT pdb_create_node(991102, 'ApocDirN', '{"name":"B"}'::jsonb);
SELECT pdb_create_node(991103, 'ApocDirN', '{"name":"C"}'::jsonb);
SELECT pdb_create_edge(991101, 991102, 'APOCDIR_REL', '{}'::jsonb);
SELECT pdb_create_edge(991103, 991101, 'APOCDIR_REL', '{}'::jsonb);
SELECT node_id FROM apoc_path_expand(991101, '>APOCDIR_REL', NULL, 1, 2) ORDER BY node_id;
SELECT node_id FROM apoc_path_expand(991101, '<APOCDIR_REL', NULL, 1, 2) ORDER BY node_id;
SELECT node_id FROM apoc_path_expand(991101, 'APOCDIR_REL', NULL, 1, 2) ORDER BY node_id;
DELETE FROM pdb_edges WHERE edge_type = 'APOCDIR_REL';
DELETE FROM pdb_nodes WHERE node_type = 'ApocDirN';

-- apoc.util.sleep(duration) takes milliseconds, as APOC's does: 200 sleeps
-- at least 200 ms and well under 2 s.  A build that read the duration as
-- seconds would sleep a thousand times longer; the statement timeout cuts
-- it off here.
SET statement_timeout = '10s';
SELECT clock_timestamp() AS w260_t0 \gset
SELECT count(*) AS w260_rows FROM pdb_cypher($Q$CALL apoc.util.sleep(200)$Q$);
SELECT clock_timestamp() - :'w260_t0'::timestamptz >= interval '200 milliseconds' AS w260_slept_200ms,
       clock_timestamp() - :'w260_t0'::timestamptz < interval '2 seconds' AS w260_under_2s;
RESET statement_timeout;

-- ============================================================================
-- The collection functions compare elements as Cypher does
-- ============================================================================
-- Every apoc.coll.* and apoc.map.* function that tests elements for
-- equality, on both surfaces: the Cypher call (the C implementation for
-- the ones the evaluator holds, else the bridge) and the SQL function
-- given the same values.  A membership test matches an element when
-- Cypher's = is true: 1 and 1.0 match at any depth of a list or map, '1'
-- and 1 do not, a null matches nothing, and a null value answers null.  A
-- set operation keeps the first of each value under DISTINCT's
-- equivalence, null being one value.  `oracle`, where given, is the
-- Cypher expression the answer must equal (as text, so 1 and 1.0 count
-- apart in the answer).  scripts/check-apoc-equality.sh holds every such
-- function to a case here.
CREATE TEMP TABLE coll_eq (n serial, fn text, args text, oracle text);
INSERT INTO coll_eq (fn, args, oracle) VALUES
  ('apoc.coll.contains', '[1, 2], 1.0', '1.0 IN [1, 2]'),
  ('apoc.coll.contains', '[1.0, 2], 1', '1 IN [1.0, 2]'),
  ('apoc.coll.contains', '[[1], [2]], [1.0]', '[1.0] IN [[1], [2]]'),
  ('apoc.coll.contains', '[{a: 1}], {a: 1.0}', '{a: 1.0} IN [{a: 1}]'),
  ('apoc.coll.contains', '["1"], 1', '1 IN ["1"]'),
  ('apoc.coll.contains', '[null, 1], 2', NULL),
  ('apoc.coll.contains', '[null, 1], null', 'null IN [null, 1]'),
  ('apoc.coll.containsSorted', '[1, 2, 3], 2.0', '2.0 IN [1, 2, 3]'),
  ('apoc.coll.containsSorted', '[[1], [2]], [2.0]', '[2.0] IN [[1], [2]]'),
  ('apoc.coll.containsAll', '[1, 2], [1.0, 2.0]', 'all(v IN [1.0, 2.0] WHERE v IN [1, 2])'),
  ('apoc.coll.containsAll', '[[1]], [[1.0]]', 'all(v IN [[1.0]] WHERE v IN [[1]])'),
  ('apoc.coll.containsAll', '[1, 2], [2.0, 3]', 'all(v IN [2.0, 3] WHERE v IN [1, 2])'),
  ('apoc.coll.containsAll', '[1, null], [null]', NULL),
  ('apoc.coll.containsAllSorted', '[1, 2, 3], [2.0, 3.0]', 'all(v IN [2.0, 3.0] WHERE v IN [1, 2, 3])'),
  ('apoc.coll.containsAllSorted', '[1, 2], [1, null]', NULL),
  ('apoc.coll.indexOf', '[1, 2], 2.0', '[i IN range(0, 1) WHERE [1, 2][i] = 2.0][0]'),
  ('apoc.coll.indexOf', '[[1], [2]], [2.0]', '[i IN range(0, 1) WHERE [[1], [2]][i] = [2.0]][0]'),
  ('apoc.coll.indexOf', '[{a: 1}], {a: 1.0}', '0'),
  ('apoc.coll.indexOf', '["2", 2], 2.0', '1'),
  ('apoc.coll.indexOf', '[null, 1], 1', '1'),
  ('apoc.coll.indexOf', '[null, 1], null', 'null'),
  ('apoc.coll.occurrences', '[1, 1.0, 2], 1', 'size([x IN [1, 1.0, 2] WHERE x = 1])'),
  ('apoc.coll.occurrences', '[[1], [1.0], [2]], [1]', 'size([x IN [[1], [1.0], [2]] WHERE x = [1]])'),
  ('apoc.coll.occurrences', '[null, null], null', 'null'),
  ('apoc.coll.split', '[1, 2, 1.0, 3], 1', NULL),
  ('apoc.coll.split', '[[1], 2, [1.0], 3], [1]', NULL),
  ('apoc.coll.removeAll', '[1, 2, 3], [1.0]', '[x IN [1, 2, 3] WHERE NOT x IN [1.0]]'),
  ('apoc.coll.removeAll', '[[1], [2]], [[1.0]]', '[x IN [[1], [2]] WHERE NOT x IN [[1.0]]]'),
  ('apoc.coll.removeAll', '[null, 1, null], [null]', NULL),
  ('apoc.coll.union', '[1, 2], [1.0, 3]',
   'reduce(s = [], x IN [1, 2] + [1.0, 3] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.union', '[[1]], [[1.0]]',
   'reduce(s = [], x IN [[1]] + [[1.0]] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.union', '[{a: 1}], [{a: 1.0}]',
   'reduce(s = [], x IN [{a: 1}] + [{a: 1.0}] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.union', '[3, 1], [2, 3.0]',
   'reduce(s = [], x IN [3, 1] + [2, 3.0] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.union', '[null], [null, 1]', NULL),
  ('apoc.coll.intersection', '[1, 2], [1.0]', '[x IN [1, 2] WHERE x IN [1.0]]'),
  ('apoc.coll.intersection', '[{a: 1}], [{a: 1.0}]', '[x IN [{a: 1}] WHERE x IN [{a: 1.0}]]'),
  ('apoc.coll.intersection', '[1, 1.0, 2], [1, 2.0]', '[1, 2]'),
  ('apoc.coll.intersection', '[null, 1], [null]', NULL),
  ('apoc.coll.subtract', '[1, 2], [1.0]', '[x IN [1, 2] WHERE NOT x IN [1.0]]'),
  ('apoc.coll.subtract', '[[1], [2]], [[1.0]]', '[x IN [[1], [2]] WHERE NOT x IN [[1.0]]]'),
  ('apoc.coll.subtract', '[1, 1.0, 2], [3]', '[1, 2]'),
  ('apoc.coll.subtract', '[null, 1], [null]', NULL),
  ('apoc.coll.disjunction', '[1, 2], [1.0, 3]', '[2, 3]'),
  ('apoc.coll.disjunction', '[[1], [2]], [[1.0]]', '[[2]]'),
  ('apoc.coll.toSet', '[1, 1.0, 2]',
   'reduce(s = [], x IN [1, 1.0, 2] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.toSet', '[1.0, 1]',
   'reduce(s = [], x IN [1.0, 1] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.toSet', '[[1], [1.0], {a: 1}, {a: 1.0}]',
   'reduce(s = [], x IN [[1], [1.0], {a: 1}, {a: 1.0}] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.toSet', '[3, 1, 3.0]',
   'reduce(s = [], x IN [3, 1, 3.0] | CASE WHEN x IN s THEN s ELSE s + [x] END)'),
  ('apoc.coll.toSet', '[null, null, 1]', NULL),
  ('apoc.coll.duplicates', '[1, 1.0, 2]', '[1]'),
  ('apoc.coll.duplicates', '[[1], [1.0], [2]]', '[[1]]'),
  ('apoc.coll.duplicates', '[null, 1, null]', NULL),
  ('apoc.coll.duplicatesWithCount', '[1, 1.0, 2]', '[{item: 1, count: 2}]'),
  ('apoc.coll.duplicatesWithCount', '[{a: 1}, {a: 1.0}]', '[{item: {a: 1}, count: 2}]'),
  ('apoc.coll.frequencies', '[1, 1.0, 2]', '[{item: 1, count: 2}, {item: 2, count: 1}]'),
  ('apoc.coll.frequencies', '[[1], [1.0]]', '[{item: [1], count: 2}]'),
  ('apoc.coll.frequenciesAsMap', '[1, 1.0, 2]', '{`1`: 2, `2`: 1}'),
  ('apoc.coll.different', '[1, 1.0]', 'false'),
  ('apoc.coll.different', '[[1], [1.0]]', 'false'),
  ('apoc.coll.different', '[1, "1"]', 'true'),
  ('apoc.coll.containsDuplicates', '[1, 1.0]', 'true'),
  ('apoc.coll.containsDuplicates', '[{a: 1}, {a: 1.0}]', 'true'),
  ('apoc.coll.containsDuplicates', '[1, "1"]', 'false'),
  ('apoc.coll.isEqualCollection', '[1, 2], [2.0, 1]', 'true'),
  ('apoc.coll.isEqualCollection', '[[1]], [[1.0]]', 'true'),
  ('apoc.coll.isEqualCollection', '[1, 1, 2], [1, 2, 2.0]', 'false'),
  ('apoc.coll.dropDuplicateNeighbors', '[1, 1.0, 2, 1]', '[1, 2, 1]'),
  ('apoc.coll.dropDuplicateNeighbors', '[[1], [1.0]]', '[[1]]'),
  ('apoc.map.clean', '{a: 1, b: 2}, [], [1.0]', '{b: 2}'),
  ('apoc.map.clean', '{a: [1], b: 2}, [], [[1.0]]', '{b: 2}');
-- The SQL function, given the values the Cypher arguments evaluate to.
CREATE FUNCTION pg_temp.coll_eq_sql(fn text, args text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
    vals jsonb;
    answer jsonb;
BEGIN
    SELECT r -> 'a' INTO vals FROM pdb_cypher('RETURN [' || args || '] AS a') AS r;
    EXECUTE format('SELECT to_jsonb(plexaridb.%I(%s))', replace(lower(fn), '.', '_'),
                   (SELECT string_agg(quote_literal(v::text) || '::jsonb', ', ' ORDER BY o)
                      FROM jsonb_array_elements(vals) WITH ORDINALITY AS t(v, o)))
       INTO answer;
    RETURN coalesce(answer, 'null'::jsonb);
END $$;
CREATE TEMP TABLE coll_eq_answers AS
SELECT n, fn, args,
       (SELECT r -> 'r' FROM pdb_cypher('RETURN ' || fn || '(' || args || ') AS r') AS r) AS cypher,
       pg_temp.coll_eq_sql(fn, args) AS sql,
       CASE WHEN oracle IS NOT NULL THEN
           (SELECT r -> 'r' FROM pdb_cypher('RETURN ' || oracle || ' AS r') AS r) END AS oracle
  FROM coll_eq;
SELECT replace(fn, 'apoc.', '') AS fn, args, cypher AS answer,
       cypher::text = sql::text AS same_on_both_surfaces,
       CASE WHEN oracle IS NOT NULL THEN cypher::text = oracle::text END AS as_cypher
  FROM coll_eq_answers ORDER BY n;
-- A toSet over more than 1,024 distinct values keeps each once.
SELECT r -> 'r' AS distinct_of_1100_twice
  FROM pdb_cypher('RETURN size(apoc.coll.toSet(range(1, 1100) + range(1, 1100))) AS r') AS r;
SELECT jsonb_array_length(apoc_coll_toset(to_jsonb(array_cat(a, a)))) AS sql_distinct_of_1100_twice
  FROM (SELECT array_agg(i) AS a FROM generate_series(1, 1100) AS i) s;
DROP TABLE coll_eq_answers;
DROP TABLE coll_eq;

-- ============================================================================
-- An APOC function the Cypher evaluator holds answers as its SQL function does
-- ============================================================================
-- The evaluator answers some apoc.* calls in C (cypher_func.c); each of those
-- has a SQL function of the same name too.  The two forms run the same case
-- here and must agree (to_jsonb of the SQL answer against the Cypher value),
-- on mixed-case text, strings that sort apart by code point and by a
-- locale, and a regex with groups.  scripts/check-apoc-two-forms.sh holds
-- every such pair to a case here.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (930001, 'W530TwoForms', ARRAY['W530TwoForms', 'W530Extra'], '{"k": 1}'),
    (930002, 'W530TwoForms', ARRAY['W530TwoForms'], '{"k": 2}');
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
    (930001, 930002, 'W530TF'), (930002, 930001, 'W530TF'), (930001, 930001, 'W530TF');
CREATE TEMP TABLE two_forms (n serial, fn text, cypher text, sql text);
INSERT INTO two_forms (fn, cypher, sql) VALUES
  ('apoc.coll.avg', 'RETURN apoc.coll.avg([1, 2, 4]) AS v', $$apoc_coll_avg('[1, 2, 4]')$$),
  ('apoc.coll.contains', 'RETURN apoc.coll.contains([1, "a"], "a") AS v', $$apoc_coll_contains('[1, "a"]', '"a"')$$),
  ('apoc.coll.flatten', 'RETURN apoc.coll.flatten([1, [2, [3]], 4]) AS v', $$apoc_coll_flatten('[1, [2, [3]], 4]', 1)$$),
  ('apoc.coll.indexOf', 'RETURN apoc.coll.indexOf([5, 6, 7], 9) AS v', $$apoc_coll_indexof('[5, 6, 7]', '9')$$),
  ('apoc.coll.intersection', 'RETURN apoc.coll.intersection([1, 2, 3, 2], [2, 3, 4]) AS v',
   $$apoc_coll_intersection('[1, 2, 3, 2]', '[2, 3, 4]')$$),
  ('apoc.coll.max', 'RETURN apoc.coll.max([3, 9, 1]) AS v', $$apoc_coll_max('[3, 9, 1]')$$),
  ('apoc.coll.min', 'RETURN apoc.coll.min([3, 9, 1]) AS v', $$apoc_coll_min('[3, 9, 1]')$$),
  ('apoc.coll.reverse', 'RETURN apoc.coll.reverse([1, "b", 3]) AS v', $$apoc_coll_reverse('[1, "b", 3]')$$),
  ('apoc.coll.sort', 'RETURN apoc.coll.sort([3, 1, 2]) AS v', $$apoc_coll_sort('[3, 1, 2]')$$),
  ('apoc.coll.sort', 'RETURN apoc.coll.sort(["b", "a", "C", "é"]) AS v', $$apoc_coll_sort('["b", "a", "C", "é"]')$$),
  ('apoc.coll.subtract', 'RETURN apoc.coll.subtract([1, 2, 3, 2], [2]) AS v', $$apoc_coll_subtract('[1, 2, 3, 2]', '[2]')$$),
  ('apoc.coll.sum', 'RETURN apoc.coll.sum([1, 2, 3.5]) AS v', $$apoc_coll_sum('[1, 2, 3.5]')$$),
  ('apoc.coll.toSet', 'RETURN apoc.coll.toSet([1, 2, 1, 3, 2]) AS v', $$apoc_coll_toset('[1, 2, 1, 3, 2]')$$),
  ('apoc.coll.union', 'RETURN apoc.coll.union([1, 2], [2, 3]) AS v', $$apoc_coll_union('[1, 2]', '[2, 3]')$$),
  ('apoc.coll.zip', 'RETURN apoc.coll.zip([1, 2], ["a", "b"]) AS v', $$apoc_coll_zip('[1, 2]', '["a", "b"]')$$),
  ('apoc.convert.fromJsonList', 'RETURN apoc.convert.fromJsonList("[1, 2, \"x\"]") AS v',
   $$apoc_convert_fromjsonlist('[1, 2, "x"]')$$),
  ('apoc.convert.fromJsonMap', 'RETURN apoc.convert.fromJsonMap("{\"a\": 1}") AS v', $$apoc_convert_fromjsonmap('{"a": 1}')$$),
  ('apoc.convert.toJson', 'RETURN apoc.convert.toJson({a: 1, b: [1, 2]}) AS v', $$apoc_convert_tojson('{"a": 1, "b": [1, 2]}')$$),
  ('apoc.map.fromPairs', 'RETURN apoc.map.fromPairs([["a", 1], ["b", 2]]) AS v', $$apoc_map_frompairs('[["a", 1], ["b", 2]]')$$),
  ('apoc.map.merge', 'RETURN apoc.map.merge({a: 1, b: 2}, {b: 3, c: 4}) AS v', $$apoc_map_merge('{"a": 1, "b": 2}', '{"b": 3, "c": 4}')$$),
  ('apoc.map.values', 'RETURN apoc.map.values({a: 1, b: "x"}) AS v', $$apoc_map_values('{"a": 1, "b": "x"}')$$),
  ('apoc.map.values', 'RETURN apoc.map.values({a: 1, b: "x"}, ["b", "z", "a"]) AS v',
   $$apoc_map_values('{"a": 1, "b": "x"}', '["b", "z", "a"]')$$),
  ('apoc.map.values', 'RETURN apoc.map.values({a: 1, b: "x"}, ["b", "z", "a"], true) AS v',
   $$apoc_map_values('{"a": 1, "b": "x"}', '["b", "z", "a"]', true)$$),
  ('apoc.map.values', 'RETURN apoc.map.values({a: 1, b: "x"}, ["b", "z"], false) AS v',
   $$apoc_map_values('{"a": 1, "b": "x"}', '["b", "z"]', false)$$),
  ('apoc.map.values', 'RETURN apoc.map.values({a: 1}, []) AS v', $$apoc_map_values('{"a": 1}', '[]')$$),
  ('apoc.node.degree', 'MATCH (a:W530TwoForms {k: 1}) RETURN apoc.node.degree(a) AS v', 'apoc_node_degree(930001)'),
  ('apoc.node.degree.in', 'MATCH (a:W530TwoForms {k: 1}) RETURN apoc.node.degree.in(a) AS v', 'apoc_node_degree_in(930001)'),
  ('apoc.node.degreeIn', 'MATCH (a:W530TwoForms {k: 1}) RETURN apoc.node.degreeIn(a) AS v', 'apoc_node_degreein(930001)'),
  ('apoc.node.degree.out', 'MATCH (a:W530TwoForms {k: 1}) RETURN apoc.node.degree.out(a) AS v', 'apoc_node_degree_out(930001)'),
  ('apoc.node.degreeOut', 'MATCH (a:W530TwoForms {k: 1}) RETURN apoc.node.degreeOut(a) AS v', 'apoc_node_degreeout(930001)'),
  ('apoc.node.labels', 'MATCH (a:W530TwoForms {k: 1}) RETURN apoc.node.labels(a) AS v', 'apoc_node_labels(930001)'),
  ('apoc.rel.startNode', 'MATCH (:W530TwoForms {k: 1})-[r:W530TF]->(:W530TwoForms {k: 2}) RETURN apoc.rel.startNode(r) AS v',
   $$apoc_rel_startnode((SELECT edge_id FROM pdb_edges WHERE edge_type = 'W530TF' AND from_node = 930001 AND to_node = 930002))$$),
  ('apoc.rel.endNode', 'MATCH (:W530TwoForms {k: 1})-[r:W530TF]->(:W530TwoForms {k: 2}) RETURN apoc.rel.endNode(r) AS v',
   $$apoc_rel_endnode((SELECT edge_id FROM pdb_edges WHERE edge_type = 'W530TF' AND from_node = 930001 AND to_node = 930002))$$),
  ('apoc.text.capitalize', 'RETURN apoc.text.capitalize("hELLO wORLD") AS v', $$apoc_text_capitalize('hELLO wORLD')$$),
  ('apoc.text.capitalize', 'RETURN apoc.text.capitalize("élan") AS v', $$apoc_text_capitalize('élan')$$),
  ('apoc.text.capitalize', 'RETURN apoc.text.capitalize("") AS v', $$apoc_text_capitalize('')$$),
  ('apoc.text.indexOf', 'RETURN apoc.text.indexOf("hello", "l") AS v', $$apoc_text_indexof('hello', 'l')$$),
  ('apoc.text.join', 'RETURN apoc.text.join(["a", "b", "c"], "-") AS v', $$apoc_text_join('["a", "b", "c"]', '-')$$),
  ('apoc.text.lpad', 'RETURN apoc.text.lpad("7", 3, "0") AS v', $$apoc_text_lpad('7', 3, '0')$$),
  ('apoc.text.rpad', 'RETURN apoc.text.rpad("7", 3, "x") AS v', $$apoc_text_rpad('7', 3, 'x')$$),
  ('apoc.text.regexGroups', 'RETURN apoc.text.regexGroups("a1b22", "([a-z])([0-9]+)") AS v',
   $$apoc_text_regexgroups('a1b22', '([a-z])([0-9]+)')$$),
  ('apoc.text.regexGroups', 'RETURN apoc.text.regexGroups("a1b22", "[0-9]+") AS v', $$apoc_text_regexgroups('a1b22', '[0-9]+')$$),
  ('apoc.text.replace', 'RETURN apoc.text.replace("a-b-c", "-", "+") AS v', $$apoc_text_replace('a-b-c', '-', '+')$$);
CREATE FUNCTION pg_temp.two_forms_sql(expr text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE answer jsonb;
BEGIN
    EXECUTE 'SELECT to_jsonb(plexaridb.' || expr || ')' INTO answer;
    RETURN coalesce(answer, 'null'::jsonb);
END $$;
SELECT replace(t.fn, 'apoc.', '') AS fn, c.r -> 'v' AS cypher_answer,
       c.r -> 'v' = pg_temp.two_forms_sql(t.sql) AS same_in_sql
  FROM two_forms t, LATERAL (SELECT r FROM pdb_cypher(t.cypher) AS r) c
 ORDER BY t.n;
DROP TABLE two_forms;
DELETE FROM pdb_edges WHERE edge_type = 'W530TF';
DELETE FROM pdb_nodes WHERE node_type = 'W530TwoForms';
