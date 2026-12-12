-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Literal normalization through function calls.  Literal normalization
-- (plexaridb.cypher_lit_normalize) replaces a query's literals with
-- parameters, so queries that differ only in their literals share one
-- plan-cache entry.  Two cases reach through a function call:
--
-- 1. A function on the left of a comparison: WHERE func(n.prop) OP literal.
--    The literal becomes a parameter; the pushed-down WHERE's SQL for the
--    function reads its value from the statement's saved literal values.
--
-- 2. A WHERE inside a function's argument:
--    WHERE size([s IN n.scores WHERE s > $X | s]) > 0.  The normalizer
--    descends into the function's arguments and finds the comprehension's
--    WHERE, normalizing s > $X.  The outer literal (`> 0`) and the
--    function's shape stay literal; only the inner predicate on the
--    caller's data becomes a parameter.
--
-- A scalar literal that is itself a function argument is never replaced:
-- the function's meaning may depend on it (cosineSimilarity's vector
-- argument, substring's start and length).  Only WHEREs nested inside
-- comprehensions are reached through a function's arguments.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3FN'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 13500000 + i, 'M3FN', ARRAY['M3FN'],
       jsonb_build_object('id', i,
                          'name', 'p' || i,
                          'scores', jsonb_build_array(10, 20, 30, 40, 50))
FROM generate_series(1, 5) AS i;

-- ====================================================================
-- 1. Func-RHS:  WHERE toUpper(n.name) = literal
--    Single template across many literal values; results correct.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    targets text[] := ARRAY['P1','P2','P3','P4','P5','P1','P2','P3','P4','P5'];
    i int;
BEGIN
    FOR i IN 1..array_length(targets, 1) LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3FN) WHERE toUpper(n.name) = ''' || targets[i]
            || ''' RETURN n.id');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS func_rhs_single_entry,
       ((cs->>'hits')::int   >= 8)        AS func_rhs_hits_above_8
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- Correctness: each call should match exactly one row (id 1..5).
SELECT count(*) AS func_rhs_p1_count
FROM pdb_cypher(
    'MATCH (n:M3FN) WHERE toUpper(n.name) = ''P3'' RETURN n.id');

-- ====================================================================
-- 2. Func-arg with nested comprehension WHERE.
--    The size() / [s IN ... WHERE s > $] / > 0 outer comparison is
--    structural; the inner s > $ normalizes.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    thresholds int[] := ARRAY[5, 15, 25, 35, 45, 5, 15, 25, 35, 45];
    i int;
BEGIN
    FOR i IN 1..array_length(thresholds, 1) LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3FN) WHERE size([s IN n.scores WHERE s > '
            || thresholds[i] || ' | s]) > 0 RETURN n.id');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS func_arg_single_entry,
       ((cs->>'hits')::int   >= 8)        AS func_arg_hits_above_8
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- Correctness: threshold 5 → all rows have at least one score > 5
-- (the array is [10,20,30,40,50]); threshold 100 → 0 rows.
SELECT count(*) AS func_arg_thresh_5_count
FROM pdb_cypher(
    'MATCH (n:M3FN) WHERE size([s IN n.scores WHERE s > 5 | s]) > 0 RETURN n.id');

SELECT count(*) AS func_arg_thresh_100_count
FROM pdb_cypher(
    'MATCH (n:M3FN) WHERE size([s IN n.scores WHERE s > 100 | s]) > 0 RETURN n.id');

-- ====================================================================
-- 3. Differential: the same workload with normalization off and on gives
--    byte-identical results across seven threshold values.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3fn_collect(use_m3 BOOLEAN) RETURNS TEXT[]
LANGUAGE plpgsql AS $$
DECLARE
    out TEXT[] := ARRAY[]::TEXT[];
    thresholds int[] := ARRAY[0, 10, 20, 30, 40, 50, 60];
    i int;
    rec record;
    snap text;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_m3 THEN 'on' ELSE 'off' END, false);
    PERFORM pdb_cypher_cache_clear();

    FOR i IN 1..array_length(thresholds, 1) LOOP
        snap := '';
        FOR rec IN
            SELECT pdb_cypher(
                'MATCH (n:M3FN) WHERE size([s IN n.scores WHERE s > '
                || thresholds[i] || ' | s]) > 0 RETURN n.id AS id ORDER BY id')
                AS r
        LOOP
            snap := snap || coalesce(rec.r->>'id', 'null') || ',';
        END LOOP;
        out := array_append(out, thresholds[i] || ':' || snap);
    END LOOP;

    RETURN out;
END
$$;

SELECT (m3fn_collect(false) = m3fn_collect(true)) AS func_off_vs_on_agree;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3fn_collect(BOOLEAN);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3FN'];
RESET plexaridb.cypher_lit_normalize;
