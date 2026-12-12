-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Node ids above 2^31, and empty input, for every graph function
--
-- pdb_nodes.node_id is BIGINT.  Every function with a node-id parameter or
-- result column (found in the catalog by its argument and column names, so
-- a new function is covered without being listed here) runs on one graph
-- twice: once with small ids, once with every id shifted by 5,000,000,000.
-- Its answers must agree once the shift is taken off every number at or
-- above it.  A function that narrows an id to 32 bits, skips it, or keys a
-- table by it answers differently and is listed.  Each runs with the graph
-- store unbuilt and again with it built.
--
-- The same functions run on an empty graph and on a one-node graph: each
-- answers or refuses with an ordinary error.  An internal error (a memory
-- allocation request out of range, a cache lookup failure, an assertion) is
-- listed.
--
-- Every call runs in a subtransaction that is rolled back, so no call sees
-- another's writes.  Numbers are compared to 9 significant digits: the
-- shifted ids hash differently, which can reorder a floating-point sum.
-- The functions not run are listed below with the reason.
-- ============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;
SET search_path = plexaridb, public, pg_catalog;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Names of parameters and result columns that hold node ids (as
-- scripts/check-node-id-width.sh, which keeps them BIGINT).
CREATE TEMP TABLE idw_node_names (name text PRIMARY KEY);
INSERT INTO idw_node_names VALUES
    ('node_id'), ('node_ids'), ('node1_id'), ('node2_id'), ('node_a'), ('node_a_id'),
    ('node_b'), ('node_b_id'), ('node_u'), ('node_v'), ('node_v_center'), ('node_w'),
    ('node'), ('from_node'), ('to_node'), ('from_original'), ('to_original'),
    ('original_id'), ('neighbor_id'), ('predecessor'), ('removed_node'), ('center_id'),
    ('source_id'), ('sink_id'), ('target_id'), ('target_node'), ('target_node_id'),
    ('start_node'), ('start_id'), ('source_node'), ('source_nodes'), ('seeds'),
    ('terminal_ids'), ('affected_nodes'), ('boundary_witness'), ('depot_id'),
    ('landmark_id'), ('p_source_id'), ('p_node_id'), ('p_node_ids'), ('p_start_node'),
    ('p_target_node'), ('community_ids'), ('set_a'), ('set_b'), ('u'), ('v'),
    ('p_start'), ('p_end'), ('p_redirect_to'), ('person_id'), ('src_ids'),
    ('p_start_ids'), ('p_start_nodes'), ('p_ids'), ('nodes'), ('end_node');

-- Functions not run, with the reason.  Kept short: a function belongs here
-- only when calling it on a test graph is meaningless or changes the graph.
CREATE TEMP TABLE idw_skip (fn text PRIMARY KEY, reason text NOT NULL);
INSERT INTO idw_skip VALUES
    ('_pdb_edge_buf_add', 'queues a row for the view''s flush and answers nothing'),
    ('_pdb_gds_projection_enter', 'its nodes argument names a projection''s table, not node ids; it sets a restriction and answers nothing'),
    ('pdb_dijkstra_turn_cost', 'needs a caller-written cost function'),
    ('pdb_graph_store_segment_peek', 'reads a segmented store this test does not build'),
    ('pdb_graph_store_segment_plant', 'writes a fold segment'),
    ('pdb_sample_neighbors_batch', 'returns a random sample'),
    ('pdb_k_hop_sample', 'returns a random sample'),
    ('pdb_random_node_sample', 'returns a random sample'),
    ('pdb_random_edge_sparsify', 'returns a random sample'),
    ('pdb_snowball_sample', 'returns a random sample'),
    ('pdb_label_propagation_communities', 'breaks ties at random'),
    ('pdb_random_walk_restart', 'seeds its walks from the source id'),
    ('pdb_random_walk_restart_safe', 'seeds its walks from the source id'),
    ('pdb_random_walk', 'answers a random walk'),
    ('pdb_random_walk_batch', 'answers random walks'),
    ('pdb_node2vec_walks', 'answers random walks'),
    ('pdb_node2vec_cooccurrence', 'counts random walks'),
    ('pdb_large_graph_node2vec', 'embeds random walks'),
    ('pdb_sample_neighbors', 'returns a random sample'),
    ('pdb_weighted_sample_neighbors', 'returns a random sample'),
    ('pdb_sample_nodes_fraction', 'returns a random sample'),
    ('pdb_set_node_uuid', 'answers a random uuid'),
    ('pdb_node_uuid', 'derives the uuid from the id'),
    ('apoc_collapse_nodes', 'answers a new id from a sequence'),
    ('pdb_set_external_id', 'answers a new id from a sequence'),
    ('pdb_merge_lock_node', 'takes a lock, answers no graph question'),
    ('pdb_merge_lock_relationship', 'takes a lock, answers no graph question'),
    ('pdb_node_key_scan', 'takes a planner token SQL cannot make'),
    ('pdb_node_key_scan_text', 'takes a planner token SQL cannot make'),
    ('pdb_node_key_scan_eq', 'takes a planner token SQL cannot make'),
    ('pdb_node_key_scan_eq_setting', 'takes a planner token SQL cannot make');

-- Functions whose answer depends on the order ties are met in, which
-- follows hash order and so the id values: for these only the node ids the
-- answer names are compared (as a multiset), not the whole answer.
CREATE TEMP TABLE idw_order (fn text PRIMARY KEY, reason text NOT NULL);
INSERT INTO idw_order VALUES
    ('pdb_bfs_traversal', 'lists a level in visit order'),
    ('pdb_bfs_traversal_original', 'lists a level in visit order'),
    ('pdb_dfs_unique', 'visits neighbours in hash order'),
    ('pdb_bellman_ford', 'keeps the first of equal predecessors'),
    ('pdb_delete_incoming_edges', 'lists deleted edges in scan order'),
    ('pdb_delete_outgoing_edges', 'lists deleted edges in scan order'),
    ('pdb_neighborhood_json', 'lists neighbours in scan order'),
    ('pdb_edge_coloring', 'colours greedily in visit order'),
    ('pdb_line_graph', 'numbers edges in visit order'),
    ('pdb_max_matching', 'matches greedily in visit order'),
    ('pdb_multi_source_bfs', 'records the first parent a level meets'),
    ('pdb_influence_maximization', 'simulates cascades in visit order');

-- The functions under test: plexaridb functions with a node-id parameter or
-- result column, as the catalog declares them -- the core's, not the
-- enterprise extension's (its tests run where it is installed), so the
-- counts below do not depend on whether the enterprise extension is
-- installed.
CREATE TEMP TABLE idw_fn AS
SELECT p.oid AS fnoid, p.proname AS fn, p.proretset AS retset,
       p.prorettype = 'record'::regtype OR p.proretset OR t.typtype = 'c' AS composite,
       p.pronargs, p.pronargdefaults, p.proargtypes::oid[] AS argtypes,
       coalesce(p.proargnames, '{}') AS argnames, coalesce(p.proargmodes, '{}') AS argmodes,
       p.proallargtypes::oid[] AS allargtypes
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
JOIN pg_type t ON t.oid = p.prorettype
WHERE n.nspname = 'plexaridb' AND p.prokind = 'f'
  AND p.prorettype <> 'trigger'::regtype
  AND EXISTS (SELECT 1 FROM unnest(coalesce(p.proargnames, '{}')) a(name)
              JOIN idw_node_names nn USING (name))
  AND p.proname NOT IN (SELECT fn FROM idw_skip)
  AND NOT EXISTS (SELECT 1 FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid
                   WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                     AND d.deptype = 'e' AND e.extname = 'plexaridb_enterprise');

-- One call's text for the graph whose node ids start at base + 1.  Required
-- arguments only, by name; a node-id argument names node base+1 (base+5 for
-- a target, unless same: then the target is the source), a node-id array
-- the first four nodes.  NULL when an argument has no synthesis rule (the
-- function is reported, not run).
CREATE FUNCTION pg_temp.idw_call(f idw_fn, base bigint, same bool) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    i int;
    nreq int := f.pronargs - f.pronargdefaults;
    inames text[] := '{}';
    args text[] := '{}';
    an text;
    ty oid;
    v text;
BEGIN
    -- input argument names, in order (skip OUT and TABLE columns)
    FOR i IN 1 .. coalesce(array_length(f.argnames, 1), 0) LOOP
        IF coalesce(f.argmodes[i], 'i') IN ('i', 'b', 'v') THEN
            inames := inames || f.argnames[i];
        END IF;
    END LOOP;
    FOR i IN 1 .. nreq LOOP
        an := inames[i];
        ty := f.argtypes[i - 1];
        IF ty = 'int8'::regtype AND EXISTS (SELECT 1 FROM idw_node_names WHERE name = an) THEN
            v := (base + CASE WHEN NOT same AND an ~ '(target|sink|_b|node2|_v$|^v$|end|redirect)'
                              THEN 5 ELSE 1 END)::text;
        ELSIF ty = 'int8[]'::regtype AND EXISTS (SELECT 1 FROM idw_node_names WHERE name = an) THEN
            v := format('ARRAY[%s,%s,%s,%s]::bigint[]', base + 1, base + 2, base + 3, base + 4);
        ELSIF ty = 'int8'::regtype THEN
            v := '2';
        ELSIF ty = 'int8[]'::regtype THEN
            v := 'ARRAY[1,2]::bigint[]';
        ELSIF ty = 'date'::regtype THEN
            v := '''2026-01-05''::date';
        ELSIF ty = 'date[]'::regtype THEN
            v := 'ARRAY[''2026-01-06''::date]';
        ELSIF an = 'community_ids' AND ty = 'int4[]'::regtype THEN
            v := 'ARRAY[0,0,1,1]';
        ELSIF an IN ('labels_a', 'labels_b') THEN
            v := CASE an WHEN 'labels_a' THEN 'ARRAY[0,0,1,1,2]' ELSE 'ARRAY[0,1,1,2,2]' END;
        ELSIF ty IN ('int4'::regtype, 'int2'::regtype) THEN
            v := '2';
        ELSIF ty IN ('float8'::regtype, 'float4'::regtype, 'numeric'::regtype) THEN
            v := '0.5';
        ELSIF ty = 'bool'::regtype THEN
            v := 'false';
        ELSIF ty = 'jsonb'::regtype THEN
            v := '''{}''::jsonb';
        ELSIF ty = 'jsonb[]'::regtype THEN
            v := 'ARRAY[''{}''::jsonb, ''{}''::jsonb, ''{}''::jsonb, ''{}''::jsonb]';
        ELSIF ty = 'text[]'::regtype THEN
            v := 'ARRAY[''rank'']';
        ELSIF ty = 'float4[]'::regtype THEN
            v := 'ARRAY[0.25, 0.5]::real[]';
        ELSIF ty = 'float8[]'::regtype THEN
            v := 'ARRAY[0.25, 0.5, 0.75, 1.0]::float8[]';
        ELSIF ty = 'timestamptz'::regtype THEN
            v := '''2026-01-01 00:00:00+00''::timestamptz';
        ELSIF ty = 'interval'::regtype THEN
            v := '''1 day''::interval';
        ELSIF ty = 'text'::regtype THEN
            v := CASE
                WHEN an IN ('projection_name', 'name', 'graph_name') THEN '''idw'''
                WHEN an ~ 'direction|mode' THEN '''both'''
                WHEN an = 'algorithm' THEN '''wcc'''
                WHEN an ~ 'type' THEN '''IDW_E'''
                WHEN an ~ 'prop|weight' THEN '''weight'''
                WHEN an ~ 'label|node_type' THEN '''IdwNode'''
                WHEN an ~ 'key' THEN '''rank'''
                ELSE '''x''' END;
        ELSE
            RETURN NULL;
        END IF;
        args := args || format('%I => %s', an, v);
    END LOOP;
    RETURN format('%I(%s)', f.fn, array_to_string(args, ', '));
END $$;

-- A value with the shift taken off every number at or above it, and every
-- non-integer rounded to 9 significant digits.
CREATE FUNCTION pg_temp.idw_norm(j jsonb, shift bigint) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    n numeric;
BEGIN
    CASE jsonb_typeof(j)
    WHEN 'number' THEN
        n := j::text::numeric;
        IF abs(n) < 1e-12 THEN
            RETURN to_jsonb(0);
        END IF;
        IF shift > 0 AND n >= shift AND n < shift + 1000000 AND n = trunc(n) THEN
            RETURN to_jsonb(n - shift);
        ELSIF n <> trunc(n) THEN
            RETURN to_jsonb(round(n, greatest(0, 8 - floor(log(abs(n)))::int)));
        END IF;
        RETURN j;
    WHEN 'array' THEN
        RETURN coalesce((SELECT jsonb_agg(pg_temp.idw_norm(e, shift) ORDER BY o)
                         FROM jsonb_array_elements(j) WITH ORDINALITY a(e, o)), '[]'::jsonb);
    WHEN 'object' THEN
        -- timings are dropped
        RETURN coalesce((SELECT jsonb_object_agg(k, pg_temp.idw_norm(v, shift))
                         FROM jsonb_each(j) e(k, v)
                         WHERE k !~ '(duration|_ms$|millis|throughput|elapsed|_seconds$|_at$|timestamp)'),
                        '{}'::jsonb);
    WHEN 'string' THEN
        IF shift > 0 THEN
            -- an id written into a string (a URI, a label): 5000000001 -> 1
            RETURN to_jsonb(regexp_replace(j #>> '{}', '\m' || (shift / 1000000)::text || '0*([1-9][0-9]{0,5})\M', '\1', 'g'));
        END IF;
        RETURN j;
    ELSE
        RETURN j;
    END CASE;
END $$;

-- The node ids an answer names, sorted: the values of node-id keys, and
-- the elements of a bare array of numbers (a traversal's node list).
CREATE FUNCTION pg_temp.idw_ids(a jsonb) RETURNS numeric[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(array_agg(x ORDER BY x), '{}') FROM (
        SELECT (kv.value #>> '{}')::numeric AS x
        FROM jsonb_array_elements(a) r, jsonb_each(CASE jsonb_typeof(r) WHEN 'object' THEN r ELSE '{}' END) kv
        WHERE kv.key IN (SELECT name FROM idw_node_names) AND kv.key <> 'predecessor'
          AND jsonb_typeof(kv.value) = 'number'
        UNION ALL
        SELECT (e #>> '{}')::numeric
        FROM jsonb_array_elements(a) r, jsonb_array_elements(CASE jsonb_typeof(r) WHEN 'array' THEN r ELSE '[]' END) e
        WHERE jsonb_typeof(e) = 'number') s
$$;

-- Results: one row per (run, function).
CREATE TEMP TABLE idw_out (run text, fnoid oid, fn text, call text, ok bool, answer jsonb, err text);

-- Run every function once against the current graph, whose first node id
-- is base + 1; shift is what to take off the answers' ids (0 for none).
CREATE FUNCTION pg_temp.idw_run(run text, base bigint, shift bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    f idw_fn;
    c text;
    q text;
    ans jsonb;
    e text;
BEGIN
    FOR f IN SELECT * FROM idw_fn ORDER BY fn, fnoid LOOP
        c := pg_temp.idw_call(f, base, run = 'one_same');
        IF c IS NULL THEN
            INSERT INTO idw_out VALUES (run, f.fnoid, f.fn, NULL, NULL, NULL, 'no argument rule');
            CONTINUE;
        END IF;
        IF f.composite THEN
            q := format('SELECT coalesce(jsonb_agg(x ORDER BY x::text), ''[]'') FROM '
                        '(SELECT pg_temp.idw_norm(to_jsonb(t), %s) AS x FROM %s t) s', shift, c);
        ELSE
            q := format('SELECT jsonb_build_array(pg_temp.idw_norm(to_jsonb(%s), %s))', c, shift);
        END IF;
        ans := NULL;
        e := NULL;
        BEGIN
            EXECUTE q INTO ans;
            -- roll the call's writes back
            RAISE EXCEPTION USING ERRCODE = 'P0099';
        EXCEPTION
            WHEN SQLSTATE 'P0099' THEN NULL;
            WHEN OTHERS THEN e := SQLSTATE || ' ' || left(SQLERRM, 120);
        END;
        INSERT INTO idw_out VALUES (run, f.fnoid, f.fn, c, e IS NULL, ans, e);
    END LOOP;
END $$;

-- The graph: Zachary's karate club (34 nodes, one stored edge per
-- undirected edge, weights 1 to 3) and a directed part (a 3-cycle with a
-- tail, a sink, and an isolated node), ids base+1 .. base+40.
CREATE FUNCTION pg_temp.idw_load(base bigint) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT base + i, 'IdwNode', ARRAY['IdwNode'], jsonb_build_object('rank', i % 5)
    FROM generate_series(1, 40) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight)
    SELECT base + 1000 + row_number() OVER (ORDER BY a, b), base + a, base + b, 'IDW_E', 1 + (a + b) % 3
    FROM (VALUES
        (1,2),(1,3),(1,4),(1,5),(1,6),(1,7),(1,8),(1,9),(1,11),(1,12),(1,13),(1,14),(1,18),
        (1,20),(1,22),(1,32),(2,3),(2,4),(2,8),(2,14),(2,18),(2,20),(2,22),(2,31),(3,4),(3,8),
        (3,9),(3,10),(3,14),(3,28),(3,29),(3,33),(4,8),(4,13),(4,14),(5,7),(5,11),(6,7),(6,11),
        (6,17),(7,17),(9,31),(9,33),(9,34),(10,34),(14,34),(15,33),(15,34),(16,33),(16,34),
        (19,33),(19,34),(20,34),(21,33),(21,34),(23,33),(23,34),(24,26),(24,28),(24,30),
        (24,33),(24,34),(25,26),(25,28),(25,32),(26,32),(27,30),(27,34),(28,34),(29,32),
        (29,34),(30,33),(30,34),(31,33),(31,34),(32,33),(32,34),(33,34),
        (35,36),(36,37),(37,35),(37,38),(38,39)) AS e(a, b);
    BEGIN
        PERFORM pdb_projection_drop('idw');
    EXCEPTION WHEN OTHERS THEN NULL;
    END;
    PERFORM pdb_projection_create('idw');
END $$;

-- ----------------------------------------------------------------------------
-- 1. Empty graph, one node, and one node as both source and target:
--    answers or ordinary errors only.
-- ----------------------------------------------------------------------------
-- The functions' own notices and warnings are not the subject here.
SET client_min_messages = error;
SELECT pg_temp.idw_run('empty', 0, 0);
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (1, 'IdwNode', ARRAY['IdwNode']);
SELECT pg_temp.idw_run('one', 0, 0);
SELECT pg_temp.idw_run('one_same', 0, 0);

SELECT run, fn, err AS internal_error
FROM idw_out
WHERE run IN ('empty', 'one', 'one_same') AND NOT ok
  AND err ~* 'memory alloc|cache lookup|unrecognized|unexpected|TRAP|out of memory|corrupt'
ORDER BY run, fn;

-- ----------------------------------------------------------------------------
-- 2. Small ids against ids above 2^31, store unbuilt and built.
-- ----------------------------------------------------------------------------
-- Both runs without a store first (no build has happened yet), then both
-- with one built over the graph under test.
SELECT pg_temp.idw_load(0);
SELECT pg_temp.idw_run('small', 0, 0);
-- The same graph read sequentially: an answer that follows the plan's row
-- order (a neighbour read without an ORDER BY sets a walk's order) differs.
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SELECT pg_temp.idw_run('small_seq', 0, 0);
RESET enable_indexscan;
RESET enable_bitmapscan;
SELECT pg_temp.idw_load(5000000000);
SELECT pg_temp.idw_run('big', 5000000000, 5000000000);
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT pg_temp.idw_run('big_store', 5000000000, 5000000000);
SELECT pg_temp.idw_load(0);
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT pg_temp.idw_run('small_store', 0, 0);
SET client_min_messages = notice;

-- How many functions ran, and how many had no argument rule (listed).
SELECT count(DISTINCT fn) FILTER (WHERE ok IS NOT NULL) AS functions_run,
       count(DISTINCT fn) FILTER (WHERE ok IS NULL) AS functions_without_argument_rule
FROM idw_out WHERE run = 'small';
SELECT fn AS without_argument_rule FROM idw_out WHERE run = 'small' AND ok IS NULL ORDER BY fn;

-- How many answered at both widths (the rest refused at both, the same way,
-- which the comparison below also checks).
SELECT count(*) FILTER (WHERE s.ok AND b.ok) AS answered_at_both_widths,
       count(*) FILTER (WHERE s.ok AND b.ok AND s.answer <> '[]') AS answered_rows_at_both_widths
FROM idw_out s
JOIN idw_out b ON b.fnoid = s.fnoid AND b.run = 'big'
WHERE s.run = 'small';

-- Every disagreement between an index read and a sequential read of the
-- same graph.  Empty when correct.
SELECT s.fn,
       CASE WHEN s.ok AND b.ok THEN 'answers differ'
            WHEN s.ok THEN 'sequential read refused: ' || b.err
            WHEN b.ok THEN 'index read refused: ' || s.err
            ELSE 'errors differ' END AS plan_disagreement
FROM idw_out s
JOIN idw_out b ON b.fnoid = s.fnoid AND b.call IS NOT NULL AND b.run = 'small_seq'
WHERE s.run = 'small' AND s.ok IS NOT NULL
  AND (s.ok IS DISTINCT FROM b.ok
       OR (s.fn IN (SELECT fn FROM idw_order)
           AND pg_temp.idw_ids(s.answer) IS DISTINCT FROM pg_temp.idw_ids(b.answer))
       OR (s.fn NOT IN (SELECT fn FROM idw_order) AND s.answer IS DISTINCT FROM b.answer)
       OR (NOT s.ok AND left(s.err, 5) <> left(b.err, 5)))
ORDER BY s.fn;

-- Every disagreement between small and shifted ids.  Empty when correct.
SELECT s.run AS small_run, s.fn,
       CASE WHEN s.ok AND b.ok THEN 'answers differ'
            WHEN s.ok THEN 'shifted ids refused: ' || b.err
            WHEN b.ok THEN 'small ids refused: ' || s.err
            ELSE 'errors differ' END AS disagreement
FROM idw_out s
JOIN idw_out b ON b.fnoid = s.fnoid AND b.call IS NOT NULL
             AND b.run = CASE s.run WHEN 'small' THEN 'big' ELSE 'big_store' END
WHERE s.run IN ('small', 'small_store') AND s.ok IS NOT NULL
  AND (s.ok IS DISTINCT FROM b.ok
       OR (s.fn IN (SELECT fn FROM idw_order)
           AND pg_temp.idw_ids(s.answer) IS DISTINCT FROM pg_temp.idw_ids(b.answer))
       OR (s.fn NOT IN (SELECT fn FROM idw_order) AND s.answer IS DISTINCT FROM b.answer)
       OR (NOT s.ok AND left(s.err, 5) <> left(b.err, 5)))
ORDER BY s.run, s.fn;
