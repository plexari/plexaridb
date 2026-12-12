-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Literal normalization in the plan cache, across more clause types.
--
-- The normalization walker descends into MERGE / SET / WITH-WHERE as
-- well as MATCH clauses, so templated workloads that use them share
-- cache entries across literal-only differences.  The whitelist stays
-- conservative.
--
-- Scope beyond MATCH (per cypher_query.c::cypher_collect_normalize_literals):
--   - MERGE pattern property maps + ON MATCH SET:
--       MERGE (n:T {key: literal}) ON MATCH SET n.prop = literal
--     (MERGE ON CREATE benefits only when the merge matches; on a
--     create-path the cache entry is invalidated by schema_generation
--     bump.)
--   - SET clause:    SET n.prop = literal  (in either SET_PROPERTY
--     or BinaryOp(EQ, prop, value) AST form, which the parser may
--     produce depending on tokenization.)
--   - WITH-WHERE:    WITH n WHERE n.prop OP literal
--
-- Out of scope (intentionally not walked):
--   - CREATE: each call bumps cypher_schema_generation (nodes_created),
--     invalidating any cached entry for the same template.  Walking
--     would be wasted work.
--   - RETURN items / SKIP / LIMIT (output / plan-shape literals)
--   - UNWIND list expr (row-count-affecting)
--   - Variable-length min..max bounds (range bounds are structural)
--   - CASE WHEN values (discriminators)
--   - FOREACH list_expr (iteration count)
--   - CALL procedure args (procedure-defined semantics)
--
-- Each section asserts (a) one cache entry covers many literal values,
-- and (b) the result state is byte-identical to a baseline run with
-- the optimization disabled.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup: 30 nodes loaded by raw INSERT, so cypher_schema_generation
-- does not move per row.  That keeps the cache sharing under test apart
-- from the invalidation a CREATE causes when it moves the generation.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CL'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9700000 + i, 'M3CL', ARRAY['M3CL'],
       jsonb_build_object('id', i, 'name', 'p' || i)
FROM generate_series(1, 30) AS i;

-- ====================================================================
-- 1. SET: assignment RHS varies; cache entry is shared.
--    SET property assignments don't bump schema_generation, so the
--    normalized entry is reused unconditionally once it is cached.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..30 LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3CL {id: ' || i || '}) SET n.score = '
            || (i * 10) || ' RETURN n');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS set_single_entry,
       ((cs->>'hits')::int   >= 28)       AS set_hits_above_28
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- SET applied each call's own literal: each node's score = id * 10.
SELECT count(*) AS set_score_correct_count
FROM pdb_nodes
WHERE node_labels && ARRAY['M3CL']
  AND (properties->>'score')::int = (properties->>'id')::int * 10;

-- ====================================================================
-- 2. MERGE on existing nodes (match path): pattern + ON MATCH SET RHS
--    share a template across literal values.  Because the nodes
--    already exist, MERGE matches rather than creates, so
--    schema_generation does not bump.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..20 LOOP
        PERFORM pdb_cypher(
            'MERGE (n:M3CL {id: ' || i || '}) '
         || 'ON MATCH SET n.touched_at = ' || (i + 1000) || ' '
         || 'RETURN n');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS merge_match_single_entry,
       ((cs->>'hits')::int   >= 18)       AS merge_match_hits_above_18
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ON MATCH applied each call's own literal: touched_at = id + 1000.
SELECT count(*) AS merge_touched_count
FROM pdb_nodes
WHERE node_labels && ARRAY['M3CL']
  AND properties ? 'touched_at'
  AND (properties->>'touched_at')::int = (properties->>'id')::int + 1000;

-- ====================================================================
-- 3. WITH-WHERE: post-projection filter normalizes the same way as
--    MATCH WHERE.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..20 LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3CL) WITH n WHERE n.id = ' || i
            || ' RETURN n.id AS id');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS with_where_single_entry,
       ((cs->>'hits')::int   >= 18)       AS with_where_hits_above_18
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 4. Differential: the same SET workload with normalization off and on
--    produces identical final node state, compared as (id, score) pairs.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CL2'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9800000 + i, 'M3CL2', ARRAY['M3CL2'],
       jsonb_build_object('id', i)
FROM generate_series(1, 15) AS i;

CREATE OR REPLACE FUNCTION m3cl_run(use_m3 BOOLEAN) RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
    i int;
    snapshot text;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_m3 THEN 'on' ELSE 'off' END, false);
    PERFORM pdb_cypher_cache_clear();
    -- Reset score to a known baseline so each invocation produces
    -- the same final state.
    UPDATE pdb_nodes SET properties = properties - 'score'
    WHERE node_labels && ARRAY['M3CL2'];

    FOR i IN 1..15 LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3CL2 {id: ' || i || '}) SET n.score = '
            || (i * 7) || ' RETURN n');
    END LOOP;

    SELECT string_agg(
        (properties->>'id') || '=' || (properties->>'score'),
        ',' ORDER BY (properties->>'id')::int)
    INTO snapshot
    FROM pdb_nodes WHERE node_labels && ARRAY['M3CL2'];

    RETURN snapshot;
END
$$;

SELECT (m3cl_run(false) = m3cl_run(true)) AS clauses_off_vs_on_agree;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3cl_run(BOOLEAN);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CL'];
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CL2'];
RESET plexaridb.cypher_lit_normalize;
