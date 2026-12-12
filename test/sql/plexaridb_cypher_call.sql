-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher CALL/YIELD Tests
-- Tests calling procedures from Cypher with CALL ... YIELD.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- ==============================================================================
-- Setup: Create test graph
-- ==============================================================================
-- Something for the truncate below to remove, so the derived tables have
-- rows to clear: two labeled nodes and an edge between them.
SELECT pdb_create_node(990001, 'CallTrunc', '{}'::jsonb);
SELECT pdb_create_node(990002, 'CallTrunc', '{}'::jsonb);
SELECT pdb_create_edge(990001::bigint, 990002::bigint, 'CALL_TRUNC', '{}'::jsonb);

-- TRUNCATE ... CASCADE empties the graph tables, and the memory cleanup and
-- store build drop cached adjacency and analytics, so PageRank and the other
-- algorithms below see only the graph this file creates.
SET client_min_messages = warning;
TRUNCATE pdb_edge_scope, pdb_edge_payload, pdb_edges_topology, pdb_node_graphs, pdb_nodes CASCADE;
SELECT pdb_memory_cleanup();
SELECT public.test_store_build();
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
RESET client_min_messages;

-- The truncate resets the counts derived from the truncated tables: they
-- describe what is left, which is nothing (the edge-type rows stay, at
-- zero, as the catalog of edge types).
SELECT (SELECT count(*) FROM pdb_label_counts) AS label_counts,
       (SELECT count(*) FROM pdb_triple_counts) AS triple_counts,
       (SELECT count(*) FROM pdb_edge_type_counts WHERE count <> 0) AS counted_edge_types;
-- A node created under an old id does not inherit the old node's label,
-- by a scan or by a count.
SELECT pdb_create_node(990001, 'CallTruncReused', '{}'::jsonb);
SELECT * FROM pdb_cypher('MATCH (n:CallTrunc) RETURN id(n) AS id');
SELECT * FROM pdb_cypher('MATCH (n:CallTrunc) RETURN count(n) AS stale');
DELETE FROM pdb_nodes WHERE node_id = 990001;

-- Create a small graph: a triangle (1-2-3) and a chain (3-4-5).
SELECT pdb_create_node(1, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Diana"}'::jsonb);
SELECT pdb_create_node(5, 'Person', '{"name": "Eve"}'::jsonb);

SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(3, 4, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(4, 5, 'KNOWS', '{}'::jsonb);

-- ==============================================================================
-- Test: CALL degree_centrality with YIELD and RETURN
-- ==============================================================================
SELECT 'Test: CALL degree_centrality' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.degree_centrality(''both'', 5) YIELD node_id, degree_score RETURN node_id AS node, degree_score AS score ORDER BY node'
);

-- ==============================================================================
-- Test: CALL pagerank with YIELD and RETURN
-- ==============================================================================
SELECT 'Test: CALL pagerank' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.pagerank(0.85, 20, 5) YIELD node_id, pagerank_score RETURN node_id AS node, pagerank_score AS score ORDER BY node'
);

-- ==============================================================================
-- Test: CALL betweenness_centrality
-- ==============================================================================
SELECT 'Test: CALL betweenness_centrality' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.betweenness_centrality(5) YIELD node_id, centrality_score RETURN node_id AS node, centrality_score AS score ORDER BY node'
);

-- ==============================================================================
-- Test: CALL triangle_count (a scalar function returns a single row)
-- ==============================================================================
SELECT 'Test: CALL triangle_count' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.triangle_count(true) YIELD pdb_triangle_count RETURN pdb_triangle_count AS count'
);

-- ==============================================================================
-- Test: CALL with LIMIT
-- ==============================================================================
SELECT 'Test: CALL with LIMIT' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.degree_centrality(''both'', 10) YIELD node_id, degree_score RETURN node_id AS node, degree_score AS score ORDER BY score DESC, node ASC LIMIT 3'
);

-- ==============================================================================
-- Test: a dotted procedure name maps to an underscored SQL function name
-- ==============================================================================
SELECT 'Test: dot notation' as test_description;
-- CALL pdb.degree_centrality runs the SQL function
-- pdb_degree_centrality: the dot after the namespace becomes an underscore.
SELECT * FROM pdb_cypher(
    'CALL pdb.degree_centrality(''out'', 5) YIELD node_id, degree_score RETURN node_id AS node, degree_score AS score ORDER BY node'
);

-- ==============================================================================
-- Test: a list passed to an array argument
-- ==============================================================================
-- A Cypher list bound to a function's array argument is converted element by
-- element to the array's element type and passed as a parameter, whether it
-- arrives as a query parameter, a literal or an expression, once or per row.
-- One function per element type the extension's functions take returns its
-- array as text.
SET client_min_messages = warning;
CREATE FUNCTION plexaridb.t595_bigint(a bigint[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_integer(a integer[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_smallint(a smallint[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_double(a double precision[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_real(a real[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_numeric(a numeric[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_text(a text[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_boolean(a boolean[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_jsonb(a jsonb[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_uuid(a uuid[]) RETURNS TABLE(v text) LANGUAGE sql AS $$ SELECT a::text $$;
CREATE FUNCTION plexaridb.t595_rows(a bigint[]) RETURNS TABLE(v bigint) LANGUAGE sql AS $$ SELECT unnest(a) $$;
RESET client_min_messages;

CREATE TEMP TABLE t595_cases (fn text, list text, params jsonb);
INSERT INTO t595_cases VALUES
  ('bigint',   '[1, 2, 9007199254740993]', '{"l": [1, 2, 9007199254740993]}'),
  ('integer',  '[1, -2, 3]',               '{"l": [1, -2, 3]}'),
  ('smallint', '[1, 32767]',               '{"l": [1, 32767]}'),
  ('double',   '[1.5, 2.0, 3]',            '{"l": [1.5, 2.0, 3]}'),
  ('real',     '[0.1, 2]',                 '{"l": [0.1, 2]}'),
  ('numeric',  '[1.25, 2]',                '{"l": [1.25, 2]}'),
  ('text',     '["a", "b c", "it''s"]',    '{"l": ["a", "b c", "it''s"]}'),
  ('boolean',  '[true, false]',            '{"l": [true, false]}'),
  ('jsonb',    '[{k: 1}, [2], "s", 3]',     '{"l": [{"k": 1}, [2], "s", 3]}'),
  ('uuid',     '["a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"]', '{"l": ["a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"]}');

-- Each source gives the same array: a parameter, the literal, an expression,
-- and a per-row call over UNWIND (two rows, the second list empty).
SELECT c.fn,
       pdb_cypher(format('CALL t595_%s($l) YIELD v RETURN v', c.fn), c.params)->>'v' AS param,
       pdb_cypher(format('CALL t595_%s(%s) YIELD v RETURN v', c.fn, c.list))->>'v'
         = pdb_cypher(format('CALL t595_%s($l) YIELD v RETURN v', c.fn), c.params)->>'v' AS literal_same,
       pdb_cypher(format('WITH %s AS x CALL t595_%s(x[0..]) YIELD v RETURN v', c.list, c.fn))->>'v'
         = pdb_cypher(format('CALL t595_%s($l) YIELD v RETURN v', c.fn), c.params)->>'v' AS expression_same,
       (SELECT array_agg(r->>'v' ORDER BY o)
          FROM pdb_cypher(format('UNWIND [$l, []] AS x CALL t595_%s(x) YIELD v RETURN v', c.fn), c.params)
               WITH ORDINALITY t(r, o)) AS per_row
  FROM t595_cases c ORDER BY c.fn;

-- A null list is a null array; an empty list an empty one; a null element
-- stays null.
SELECT pdb_cypher('CALL t595_bigint($l) YIELD v RETURN v', '{"l": null}')->>'v' IS NULL AS null_list,
       pdb_cypher('CALL t595_bigint($l) YIELD v RETURN v', '{"l": []}')->>'v' AS empty_list,
       pdb_cypher('CALL t595_text($l) YIELD v RETURN v', '{"l": []}')->>'v' AS empty_text_list,
       pdb_cypher('CALL t595_bigint(null) YIELD v RETURN v')->>'v' IS NULL AS null_literal,
       pdb_cypher('CALL t595_bigint([1, null, 3]) YIELD v RETURN v')->>'v' AS null_element;

-- A count over the call reads the bound list too: one row per element.
SELECT pdb_cypher('CALL t595_rows($l) YIELD v RETURN count(*) AS c', '{"l": [1, 2, 3]}') AS counted;

-- An element of the wrong kind is refused, naming the element: a float or a
-- string for integers, a number for text, a nested list, a value out of the
-- element type's range.
\set VERBOSITY terse
SELECT pdb_cypher('CALL t595_bigint([1, 2.0]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_bigint($l) YIELD v RETURN v', '{"l": [1, "2"]}');
SELECT pdb_cypher('CALL t595_text([1]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_bigint([[1]]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_boolean([1]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_double(["x"]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_integer([3000000000]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_smallint([40000]) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_uuid(["not a uuid"]) YIELD v RETURN v');
-- A number or a map where every function takes an array is refused; a
-- string stays an array literal, as SQL reads it.
SELECT pdb_cypher('CALL t595_bigint(42) YIELD v RETURN v');
SELECT pdb_cypher('CALL t595_bigint({a: 1}) YIELD v RETURN v');
\set VERBOSITY default
SELECT pdb_cypher('CALL t595_bigint("{4,5}") YIELD v RETURN v')->>'v' AS array_literal_string;

-- Overloads that differ in the array type: the list's elements pick one
-- (integers the integer array, floats the double precision one, strings
-- text).
SELECT pdb_cypher('CALL pdb.array_product([2, 3]) YIELD value RETURN value') AS int_product,
       pdb_cypher('CALL pdb.array_product([2.5, 2.0]) YIELD value RETURN value') AS float_product,
       pdb_cypher('CALL pdb.array_unique_ordered($l) YIELD value RETURN value', '{"l": [3, 1, 3]}') AS unique_ints,
       pdb_cypher('CALL pdb.array_unique_ordered($l) YIELD value RETURN value', '{"l": ["b", "a", "b"]}') AS unique_texts;
-- An empty list, or one of mixed kinds, picks none of the overloads.
\set VERBOSITY terse
SELECT pdb_cypher('CALL pdb.array_product([]) YIELD value RETURN value');
SELECT pdb_cypher('CALL pdb.array_unique_ordered([1, "a"]) YIELD value RETURN value');
\set VERBOSITY default

-- An extension procedure taking bigint[], called with a list parameter of
-- node ids: the pair of the two nodes that share a neighbour.
SELECT pdb_create_node(995001, 'J595', '{}'::jsonb), pdb_create_node(995002, 'J595', '{}'::jsonb),
       pdb_create_node(995003, 'J595', '{}'::jsonb);
SELECT pdb_create_edge(995001::bigint, 995003::bigint, 'J595E', '{}'::jsonb),
       pdb_create_edge(995002::bigint, 995003::bigint, 'J595E', '{}'::jsonb);
SELECT r->>'a' AS a, r->>'b' AS b
  FROM pdb_cypher('CALL pdb.jaccard_similarity_pairs($ids) YIELD node1_id, node2_id, similarity
                   WHERE similarity > 0 RETURN node1_id AS a, node2_id AS b ORDER BY a, b',
                  '{"ids": [995001, 995002, 995003]}') r;

-- A list for a VARIADIC array is the whole array: pdb_safe_cypher fills
-- $1 and $2 from it, as from two arguments.
SELECT pdb_cypher('CALL pdb.safe_cypher("RETURN $1 AS a, $2 AS b", ["x", "it''s"]) YIELD pdb_safe_cypher RETURN pdb_safe_cypher AS q')->>'q'
       = pdb_safe_cypher('RETURN $1 AS a, $2 AS b', 'x', 'it''s') AS variadic_list_same;

-- Controls the rule below must list, so it is seen to catch them: a
-- polymorphic array, and of two overloads taking integer[] and xml[] the
-- xml[] one (no list element picks xml; integers pick integer[]).
SET client_min_messages = warning;
CREATE FUNCTION plexaridb.r595_poly(a anyarray) RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE FUNCTION plexaridb.r595_mix(a integer[]) RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE FUNCTION plexaridb.r595_mix(a xml[]) RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
RESET client_min_messages;
-- Every array argument of the extension's functions is one a list binds
-- to.  A position fails when its array is polymorphic, when it is a
-- VARIADIC array that an overload takes something else in place of, or
-- when overloads take several array types there and one has an element
-- type a list's elements cannot pick (the choice goes by integers, floats,
-- strings and booleans).  A function registered with such a position lists
-- here; only the two controls do.
WITH f AS (
  SELECT p.oid, p.proname, p.pronargs, p.pronargdefaults, p.provariadic,
         p.proargtypes::oid[] AS a
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'plexaridb' AND p.proname NOT LIKE 't595\_%'),
pos AS (
  SELECT f.*, i, f.a[i] AS t
    FROM f, generate_subscripts(f.a, 1) i
   WHERE (SELECT typcategory FROM pg_type WHERE oid = f.a[i]) = 'A'
      OR f.a[i] IN ('anyarray'::regtype, 'anycompatiblearray'::regtype)),
rivals AS (
  SELECT pos.oid, pos.i, g.a[pos.i] AS t
    FROM pos JOIN f g ON g.proname = pos.proname AND g.oid <> pos.oid
     AND greatest(pos.pronargs - pos.pronargdefaults, g.pronargs - g.pronargdefaults)
         <= least(pos.pronargs, g.pronargs)
     AND pos.i < g.pronargs AND g.a[pos.i] <> pos.t)
SELECT pos.proname, pos.i, format_type(pos.t, NULL) AS takes
  FROM pos
 WHERE pos.t IN ('anyarray'::regtype, 'anycompatiblearray'::regtype)
    OR (pos.provariadic <> 0 AND pos.i = pos.pronargs - 1
        AND EXISTS (SELECT 1 FROM rivals r WHERE r.oid = pos.oid AND r.i = pos.i))
    OR (EXISTS (SELECT 1 FROM rivals r JOIN pg_type ty ON ty.oid = r.t
                 WHERE r.oid = pos.oid AND r.i = pos.i AND ty.typcategory = 'A')
        AND (SELECT typelem FROM pg_type WHERE oid = pos.t) NOT IN
            ('int2'::regtype, 'int4'::regtype, 'int8'::regtype, 'numeric'::regtype,
             'float4'::regtype, 'float8'::regtype, 'text'::regtype, 'bool'::regtype))
 ORDER BY 1, 2;
-- Every element type those arguments take is one this file calls above;
-- only the control's xml is not.
SELECT DISTINCT format_type(ty.typelem, NULL) AS element_type_not_called
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace,
       unnest(p.proargtypes::oid[]) t JOIN pg_type ty ON ty.oid = t
 WHERE n.nspname = 'plexaridb' AND ty.typcategory = 'A' AND p.proname NOT LIKE 't595\_%'
   AND format_type(ty.typelem, NULL) NOT IN
       (SELECT format_type(pt.typelem, NULL)
          FROM pg_proc q JOIN pg_type pt ON pt.oid = q.proargtypes[0]
         WHERE q.proname LIKE 't595\_%')
 ORDER BY 1;

SET client_min_messages = warning;
DROP FUNCTION plexaridb.t595_bigint(bigint[]), plexaridb.t595_integer(integer[]),
  plexaridb.t595_smallint(smallint[]), plexaridb.t595_double(double precision[]),
  plexaridb.t595_real(real[]), plexaridb.t595_numeric(numeric[]), plexaridb.t595_text(text[]),
  plexaridb.t595_boolean(boolean[]), plexaridb.t595_jsonb(jsonb[]), plexaridb.t595_uuid(uuid[]),
  plexaridb.t595_rows(bigint[]), plexaridb.r595_poly(anyarray), plexaridb.r595_mix(integer[]), plexaridb.r595_mix(xml[]);
RESET client_min_messages;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_call tests completed' as status;

-- Procedure names accept reserved words as segments and are case-insensitive.
SELECT pdb_cypher('CALL apoc.coll.union([1,2],[2,3]) YIELD value RETURN value');
SELECT pdb_cypher('CALL apoc.text.camelCase("hello world test") YIELD value RETURN value');
