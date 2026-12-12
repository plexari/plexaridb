-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ==============================================================================
-- PlexariDB Data Types Regression Test
-- ==============================================================================
-- This test validates PlexariDB's data type handling through the node and edge
-- tables, including JSONB properties and various column types.
-- ==============================================================================

-- Clean slate
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_type LIKE 'V220%')
                         OR to_node   IN (SELECT node_id FROM pdb_nodes WHERE node_type LIKE 'V220%');
DELETE FROM pdb_nodes WHERE node_type LIKE 'V220%';

-- ==============================================================================
-- Node Type and Schema Tests
-- ==============================================================================

-- Test 1: Verify pdb_nodes table structure
SELECT 'pdb_nodes table structure' as test_description;
SELECT column_name, data_type FROM information_schema.columns
WHERE table_name = 'pdb_nodes' AND table_schema = 'public' ORDER BY ordinal_position;

-- Test 2: Verify pdb_edges table structure
SELECT 'pdb_edges table structure' as test_description;
SELECT column_name, data_type FROM information_schema.columns
WHERE table_name = 'pdb_edges' AND table_schema = 'public' ORDER BY ordinal_position;

-- ==============================================================================
-- Node Creation and Type Storage Tests
-- ==============================================================================

-- Test 3: Create nodes and verify type storage
SELECT 'Node creation and type storage' as test_description;
SELECT pdb_create_node(1000, 'V220type_test', '{"test": "value"}'::jsonb);
SELECT pdb_create_node(1001, 'V220type_test', '{"test": "value2"}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id IN (1000, 1001) ORDER BY node_id;

-- Test 4: Create edges and verify type storage
SELECT 'Edge creation and type storage' as test_description;
SELECT pdb_create_edge(1000, 1001, 'type_edge', '{"weight": 1.0}'::jsonb);
SELECT from_node, to_node, edge_type FROM pdb_edges WHERE from_node = 1000;

-- ==============================================================================
-- Property Type Integration Tests
-- ==============================================================================

-- Test 5: Store and retrieve various JSONB types
SELECT 'JSONB string property' as test_description;
SELECT pdb_create_node(2000, 'V220jsonb_test', '{"string": "hello"}'::jsonb);
SELECT properties->>'string' as string_val FROM pdb_nodes WHERE node_id = 2000;

-- Test 6: JSONB numeric property
SELECT 'JSONB numeric property' as test_description;
SELECT pdb_create_node(2001, 'V220jsonb_test', '{"number": 42}'::jsonb);
SELECT (properties->>'number')::int as number_val FROM pdb_nodes WHERE node_id = 2001;

-- Test 7: JSONB boolean property
SELECT 'JSONB boolean property' as test_description;
SELECT pdb_create_node(2002, 'V220jsonb_test', '{"flag": true}'::jsonb);
SELECT (properties->>'flag')::boolean as bool_val FROM pdb_nodes WHERE node_id = 2002;

-- Test 8: JSONB array property
SELECT 'JSONB array property' as test_description;
SELECT pdb_create_node(2003, 'V220jsonb_test', '{"tags": ["a", "b", "c"]}'::jsonb);
SELECT properties->'tags' as array_val FROM pdb_nodes WHERE node_id = 2003;

-- Test 9: JSONB nested object property
SELECT 'JSONB nested object property' as test_description;
SELECT pdb_create_node(2004, 'V220jsonb_test', '{"nested": {"key": "value"}}'::jsonb);
SELECT properties->'V220nested'->>'key' as nested_val FROM pdb_nodes WHERE node_id = 2004;

-- Test 10: JSONB null value
SELECT 'JSONB null value' as test_description;
SELECT pdb_create_node(2005, 'V220jsonb_test', '{"nullval": null}'::jsonb);
SELECT properties->'nullval' as null_check FROM pdb_nodes WHERE node_id = 2005;

-- ==============================================================================
-- Node Type Label Tests
-- ==============================================================================

-- Test 11: Various node type labels
SELECT 'Various node type labels' as test_description;
SELECT pdb_create_node(3000, 'V220person', '{}'::jsonb);
SELECT pdb_create_node(3001, 'V220company', '{}'::jsonb);
SELECT pdb_create_node(3002, 'V220product', '{}'::jsonb);
SELECT pdb_create_node(3003, 'V220location', '{}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id BETWEEN 3000 AND 3003 ORDER BY node_id;

-- Test 12: Empty node type
SELECT 'Empty node type' as test_description;
SELECT pdb_create_node(3010, '', '{}'::jsonb);
SELECT node_id, node_type, length(node_type) as label_length FROM pdb_nodes WHERE node_id = 3010;

-- Test 13: Special characters in node type
SELECT 'Special characters in node type' as test_description;
SELECT pdb_create_node(3011, 'test-label_type.v1', '{}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id = 3011;

-- ==============================================================================
-- Edge Type Label Tests
-- ==============================================================================

-- Test 14: Various edge type labels
SELECT 'Various edge type labels' as test_description;
SELECT pdb_create_edge(3000, 3001, 'works_at', '{}'::jsonb);
SELECT pdb_create_edge(3001, 3002, 'produces', '{}'::jsonb);
SELECT pdb_create_edge(3002, 3003, 'located_in', '{}'::jsonb);
SELECT from_node, to_node, edge_type FROM pdb_edges
WHERE from_node IN (3000, 3001, 3002) ORDER BY from_node;

-- Test 15: Self-loop edge
SELECT 'Self-loop edge' as test_description;
SELECT pdb_create_edge(3000, 3000, 'self_ref', '{}'::jsonb);
SELECT from_node, to_node, edge_type FROM pdb_edges WHERE from_node = 3000 AND to_node = 3000;

-- ==============================================================================
-- Property Boundary Tests
-- ==============================================================================

-- Test 16: Large JSONB property
SELECT 'Large JSONB property' as test_description;
SELECT pdb_create_node(4000, 'V220large_prop', ('{"data": "' || repeat('X', 1000) || '"}')::jsonb);
SELECT node_id, length(properties::text) as prop_size FROM pdb_nodes WHERE node_id = 4000;

-- Test 17: Deeply nested JSONB
SELECT 'Deeply nested JSONB' as test_description;
SELECT pdb_create_node(4001, 'V220nested', '{"l1": {"l2": {"l3": {"l4": {"l5": "deep"}}}}}'::jsonb);
SELECT properties->'l1'->'l2'->'l3'->'l4'->>'l5' as deep_value FROM pdb_nodes WHERE node_id = 4001;

-- Test 18: JSONB with array
SELECT 'JSONB with large array' as test_description;
SELECT pdb_create_node(4002, 'V220array', '{"items": [1,2,3,4,5,6,7,8,9,10]}'::jsonb);
SELECT jsonb_array_length(properties->'items') as array_size FROM pdb_nodes WHERE node_id = 4002;

-- Test 19: Unicode handling
SELECT 'Unicode handling' as test_description;
SELECT pdb_create_node(4003, 'V220unicode', '{"name": "テスト", "emoji": "🚀🎯💻"}'::jsonb);
SELECT node_id, properties->>'name' as name, properties->>'emoji' as emoji FROM pdb_nodes WHERE node_id = 4003;

-- ==============================================================================
-- Edge Property Tests
-- ==============================================================================

-- Test 20: Edge with JSONB properties
SELECT 'Edge with JSONB properties' as test_description;
SELECT pdb_create_edge(3000, 3001, 'weighted', '{"weight": 1.5, "label": "strong"}'::jsonb);
SELECT from_node, to_node, edge_type, properties FROM pdb_edges
WHERE from_node = 3000 AND to_node = 3001 AND edge_type = 'weighted';

-- ==============================================================================
-- NULL Handling Tests
-- ==============================================================================

-- Test 21: JSONB with null values
SELECT 'JSONB NULL handling' as test_description;
SELECT pdb_create_node(5000, 'V220null_test', '{"a": null, "b": 1}'::jsonb);
SELECT
    properties ? 'a' as has_a,
    properties->>'a' as a_val,
    properties ? 'b' as has_b,
    (properties->>'b')::int as b_val
FROM pdb_nodes WHERE node_id = 5000;

-- Test 22: Empty JSONB object
SELECT 'Empty JSONB object' as test_description;
SELECT pdb_create_node(5001, 'V220empty_props', '{}'::jsonb);
SELECT node_id, properties = '{}'::jsonb as is_empty FROM pdb_nodes WHERE node_id = 5001;

-- ==============================================================================
-- Type definition and validation
-- ==============================================================================
SELECT pdb_type_define('TestTypeDef', '{"name": "text", "age": "integer"}'::jsonb) AS type_defined;
SELECT count(*) FILTER (WHERE type_name = 'TestTypeDef') AS listed FROM pdb_type_list();
SELECT pdb_type_validate(1::bigint, 'Person'::text) AS valid_props;
SELECT count(*) FILTER (WHERE type_name = 'TestTypeDef') AS defined FROM pdb_type_definitions();
SELECT pdb_type_drop('TestTypeDef') AS type_dropped;

-- ==============================================================================
-- UUID functions
-- ==============================================================================
SELECT length(gen_random_uuid()::text) > 0 AS uuid_gen_ok;
SELECT pdb_uuid_valid(gen_random_uuid()::text) AS uuid_valid;
SELECT pdb_uuid_to_json(gen_random_uuid()::text) IS NOT NULL AS uuid_json_ok;

-- ==============================================================================
-- UUIDv7 functions
-- ==============================================================================
SELECT length(pdb_uuidv7()::text) > 0 AS uuidv7_ok;
SELECT count(*) = 5 AS uuidv7_batch_ok FROM pdb_uuidv7_batch(5);

-- ==============================================================================
-- Array utility functions
-- ==============================================================================
SELECT pdb_ensure_array('hello'::jsonb);
SELECT pdb_is_empty_array('[]'::jsonb);
SELECT pdb_is_empty_array('[1]'::jsonb);

-- ==============================================================================
-- Ordered array operations
-- ==============================================================================
SELECT pdb_array_union_ordered(ARRAY[1,2,3], ARRAY[2,3,4]);
SELECT pdb_array_intersect_ordered(ARRAY['a','b','c']::text[], ARRAY['b','c','d']::text[]);
SELECT pdb_array_subtract_ordered(ARRAY['a','b','c']::text[], ARRAY['b']::text[]);
SELECT pdb_array_unique_ordered(ARRAY[3,1,2,1,3]);

-- ==============================================================================
-- Final Cleanup
-- ==============================================================================

DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_type LIKE 'V220%')
                         OR to_node   IN (SELECT node_id FROM pdb_nodes WHERE node_type LIKE 'V220%');
DELETE FROM pdb_nodes WHERE node_type LIKE 'V220%';

SELECT 'plexaridb_types tests completed' as status;

-- ==============================================================================
-- A scalar Cypher builds -- a property it reads, an integer, a string or a
-- null it returns -- is written directly in jsonb's raw-scalar layout, and
-- a property access asks whether its base is a duration by looking the keys
-- up in place.  The values must be the ones a jsonb parse of the same text
-- gives: numerics of several sizes and scales, strings empty, long and
-- non-ASCII, nulls, booleans, nested values (which keep the parse state),
-- and the duration accessors, on a node holding a property named days
-- too.  The label W263N and the ids 92630xx belong to this section.
-- ==============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W263N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9263001, 'W263N', ARRAY['W263N'],
       '{"i": 0, "neg": -7, "big": 9007199254740993,
         "huge": 123456789012345678901234567890, "dec": 2.50, "tiny": 0.000001,
         "sci": 1.5e300, "s": "", "u": "café ✓ 中文",
         "esc": "a\"b\\c\nd", "t": true, "f": false, "nul": null,
         "list": [1, "two", [3]], "map": {"k": {"m": [true, null]}},
         "days": 5, "hours": 2}'::jsonb || jsonb_build_object('long', repeat('x', 300));
RESET client_min_messages;
SELECT r FROM pdb_cypher($Q$MATCH (n:W263N)
                         RETURN n.i AS i, n.neg AS neg, n.big AS big, n.huge AS huge,
                                n.dec AS dec, n.tiny AS tiny, n.sci AS sci, n.s AS s,
                                n.u AS u, n.esc AS esc, n.t AS t, n.f AS f, n.nul AS nul,
                                n.missing AS missing, n.list AS list, n.map AS map,
                                size(n.long) AS long_len$Q$) r;
-- the duration accessors: on durations, on a map, and on a node holding days
SELECT r FROM pdb_cypher($Q$WITH duration('P1Y2M3DT4H5M6S') AS d
                         RETURN d.years AS years, d.months AS months, d.days AS days,
                                d.hours AS hours, d.minutes AS minutes, d.seconds AS seconds$Q$) r;
SELECT r FROM pdb_cypher($Q$MATCH (n:W263N)
                         RETURN n.days AS days, n.hours AS hours, n.seconds AS seconds,
                                n.minutes AS minutes$Q$) r;
SELECT r FROM pdb_cypher($Q$WITH {days: 1, k: 'v'} AS m RETURN m.days AS days, m.k AS k, m.seconds AS seconds$Q$) r;
-- integers and strings Cypher builds
SELECT r FROM pdb_cypher($Q$RETURN 1 + 2 AS sum, toInteger('42') AS int, -9007199254740993 AS neg_big,
                                'ab' + 'cd' AS concat, toString(12) AS str, size([1, 2, 3]) AS n,
                                null AS nothing$Q$) r;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W263N';
SELECT public.test_store_build() IS NOT NULL AS w263_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- The numbers passed between Cypher's steps.  A float's text is %.15g,
-- %.16g or %.17g, the shortest of those that reads back exactly, with
-- ".0" added when that shows no point.  Below 2^53, away from a power of
-- two, on a normal double, where both give the same text, it is built
-- from the float's shortest exact digits rather than by printing and
-- parsing back.  A numeric read as a double is answered from a memo of
-- the ones just written or read, and a built-in function is looked up by name once for its expression and then
-- called directly.  plexaridb.jsonb_direct_verify compares every float's
-- text with the print-and-parse loop, every memo answer with
-- numeric_float8, and every direct call with the lookup by name, raising
-- on any difference; pdb_expand_cache_stats() counts them as
-- number_memo_hits, float_texts_direct and direct_function_calls.
-- ============================================================================
SET plexaridb.jsonb_direct_verify = on;
-- The texts of: a whole number, the shortest digits, 16 and 17 digits, the %g switch to an
-- exponent, a tie printf rounds to even, a value above 2^53 whose 13-digit
-- text reads back on a tie, a power of two whose interval is lopsided, a
-- subnormal, the largest double, NaN, negative zero, infinity (null)
SELECT r FROM pdb_cypher($Q$RETURN 1.0 AS whole, 0.1 AS tenth, 3.14 AS pi2, 0.1 + 0.2 AS sum17,
                                1234567890123456.0 AS sixteen, 2.0 / 3.0 AS third,
                                0.0001 AS fixed_small, 0.00001 AS exp_small, 1e14 AS fixed_big,
                                1e15 AS exp_big, 123456789012345.125 AS tie_even,
                                2883296787337.0 * 1.0e5 AS above_2_53,
                                2.0 ^ -956.0 AS power_of_two, 5e-324 AS subnormal,
                                1.7976931348623157e308 AS largest, 0.0 / 0.0 AS nan,
                                -0.0 AS neg_zero, 1.0 / 0.0 AS inf, -2.5e-8 AS neg_exp$Q$) r;
-- Integer and float arithmetic converting milliseconds to minutes over
-- 1,000 rows gives the same integers, with every step checked
SELECT pdb_expand_cache_stats() AS w265_s0 \gset
SELECT sum((r->>'m')::int) AS w265_minutes, count(*) AS w265_rows
  FROM pdb_cypher($Q$UNWIND range(1, 1000) AS i
                     RETURN toInteger(floor(toFloat(i * 61000 - 1000) / 1000.0) / 60.0) AS m$Q$) r;
SELECT pdb_expand_cache_stats() AS w265_s1 \gset
SELECT (:'w265_s1'::jsonb->>'direct_function_calls')::bigint
         - (:'w265_s0'::jsonb->>'direct_function_calls')::bigint AS w265_direct_calls,
       (:'w265_s1'::jsonb->>'float_texts_direct')::bigint
         - (:'w265_s0'::jsonb->>'float_texts_direct')::bigint > 2000 AS w265_floats_direct,
       (:'w265_s1'::jsonb->>'number_memo_hits')::bigint
         - (:'w265_s0'::jsonb->>'number_memo_hits')::bigint > 2000 AS w265_memo_hits;
RESET plexaridb.jsonb_direct_verify;

-- A whole float the SQL modules write into JSONB reads back as FLOAT in
-- Cypher: each value is handed to Cypher as a parameter and named by
-- valueType.  PostgreSQL's own JSON builders write a whole double as an
-- integer (3, not 3.0); the modules write every float through
-- _pdb_float_jsonb (a whole row through _pdb_row_jsonb).
CREATE FUNCTION pg_temp.vt(v jsonb) RETURNS text LANGUAGE sql AS
$$ SELECT pdb_cypher('RETURN valueType($v) AS t', jsonb_build_object('v', v))->>'t' $$;
-- the helpers themselves, for a double, a real, arrays and a row
SELECT pg_temp.vt(_pdb_float_jsonb(3::float8)) AS f8, pg_temp.vt(_pdb_float_jsonb(3::real)) AS f4,
       pg_temp.vt(_pdb_float_jsonb(ARRAY[1, 2]::float8[])) AS f8_list,
       pg_temp.vt(_pdb_row_jsonb(r) -> 'f') AS row_col
  FROM (SELECT 2::float8 AS f, 1 AS i) r;
SELECT _pdb_float_jsonb(ARRAY[[1, 0.5], [NULL, 1e20]]::float8[]) AS nested,
       _pdb_float_jsonb(0.1::real) AS real_digits,
       _pdb_row_jsonb(r) AS row_object
  FROM (SELECT 2::float8 AS f, 2.5::real AS r4, 1 AS i, 'x'::text AS t, ARRAY[1, 2]::real[] AS ra,
               NULL::float8 AS n) r;
-- what the helper writes is what the Cypher engine writes for the float
SELECT _pdb_float_jsonb(x)::text = (pdb_cypher('RETURN toFloat($x) AS f',
                                               jsonb_build_object('x', x::numeric))->'f')::text AS same_text
  FROM unnest(ARRAY[0, 1, -3, 0.5, 1e15, 1e16, 2e20, 1e-7, 123456.789]::float8[]) x;
-- apoc collections and atomic updates
SELECT pdb_cypher('RETURN valueType(apoc.coll.runningTotal([1.5, 0.5])[1]) AS t')->>'t' AS running_total;
SELECT pdb_cypher('CREATE (n:Flt593 {x: 1.5, l: [1]}) RETURN 1 AS k')->>'k' AS made;
SELECT pdb_cypher('MATCH (n:Flt593) CALL apoc.atomic.add(n, ''x'', 0.5) YIELD newValue RETURN valueType(newValue) AS t')->>'t' AS atomic_add;
SELECT pdb_cypher('MATCH (n:Flt593) RETURN valueType(n.x) AS t')->>'t' AS stored_after_add;
SELECT pdb_cypher('MATCH (n:Flt593) CALL apoc.atomic.insert(n, ''l'', 0, 2.0) YIELD newValue RETURN valueType(newValue[0]) AS t')->>'t' AS atomic_insert;
-- GDS: the memory estimates of a projection
SELECT pg_temp.vt(pdb_graph_project_estimate('{}'::jsonb) -> 'memory_estimates' -> 'node2vec_dense_mb') AS estimate;
-- APOC virtual subgraph: a relationship's weight
SELECT pdb_cypher('CREATE (:Flt593b {k: 1})-[:FLT593R]->(:Flt593b {k: 2}) RETURN 1 AS k')->>'k' AS made;
SELECT pg_temp.vt(v.element -> 'weight') AS virtual_weight
  FROM apoc_virtual_subgraph((SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels @> ARRAY['Flt593b']),
                             ARRAY['FLT593R']) v
 WHERE v.element_type = 'edge';
-- import: a query's float column becomes a node property; a CSV double
SELECT pdb_import_nodes_from_query('SELECT 7 AS id, 2::float8 AS score', 'Flt593c', 'id') ->> 'imported_nodes' AS imported;
SELECT pdb_cypher('MATCH (n:Flt593c) RETURN valueType(n.score) AS t')->>'t' AS imported_score;
-- explain: a plan's estimated cost (a scan the planner drops costs 0)
SELECT pg_temp.vt((SELECT details -> 'estimated_cost' FROM pdb_query_profile('SELECT FROM pg_class WHERE false')
                   WHERE stage = 'planning')) AS plan_cost;
-- geo: a point's coordinates and a stored location
SELECT pg_temp.vt(pdb_geojson_point(45, 7) -> 'coordinates' -> 0) AS geo_point;
SELECT pg_temp.vt(pdb_geojson_bbox('{"type": "LineString", "coordinates": [[1, 2], [3, 4]]}') -> 0) AS geo_bbox;
-- statistics over stored values
SELECT pdb_cypher('CREATE (:Flt593d {v: 1}), (:Flt593d {v: 3}) RETURN 1 AS k')->>'k' AS made;
SELECT pg_temp.vt(pdb_median('nodes', 'v', 'Flt593d') -> 'median') AS median,
       pg_temp.vt(pdb_percentile('nodes', 'v', 1.0, 'Flt593d') -> 'value') AS percentile;
-- query monitoring: the plan cache's hit rate
SELECT pdb_cypher_cache_clear();
SELECT pg_temp.vt(pdb_plan_cache_status() -> 'cypher_cache' -> 'hit_rate') AS hit_rate;
-- rows of a caller's query: paging and batch execution
SELECT pg_temp.vt(pdb_paginate('SELECT 2::float8 AS x', 0, 10) -> 'data' -> 0 -> 'x') AS paginate;
SELECT pg_temp.vt(result -> 0 -> 'x') AS bulk_execute FROM pdb_bulk_execute(ARRAY['SELECT 2::float8 AS x']);
SELECT pdb_cypher('MATCH (n) WHERE n:Flt593 OR n:Flt593b OR n:Flt593c OR n:Flt593d DETACH DELETE n RETURN count(*) AS c')->>'c' AS cleaned;
-- A real reads with its own shortest digits wherever it is read: a real
-- column through CALL, the same column through _pdb_float_jsonb, and its
-- SQL text agree (0.06079271, not the double nearest it).
SELECT pdb_cypher('CREATE (:Fts593 {name: ''apple pie with apple''}), (:Fts593 {name: ''apple''}) RETURN 1 AS k')->>'k' AS made;
SELECT c.r ->> 'rank' AS call_rank, s.rank::text AS sql_rank,
       c.r -> 'rank' = _pdb_float_jsonb(s.rank) AS same_as_helper
  FROM pdb_cypher('CALL pdb.fulltext_search_nodes(''apple'') YIELD node_id, rank RETURN node_id, rank') c(r)
  JOIN pdb_fulltext_search_nodes('apple') s ON s.node_id = (c.r ->> 'node_id')::bigint
 ORDER BY s.node_id;
