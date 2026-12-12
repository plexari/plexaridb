-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Literal normalization of vector lists.  Literal normalization
-- (plexaridb.cypher_lit_normalize) replaces a query's literals with
-- parameters, so queries that differ only in their literals share one
-- plan-cache entry.
--
-- Retrieval and hybrid-search queries vary the query vector from call to
-- call: the same query text with different `[v1, v2, ...]` values.  Were
-- the vector left literal, each call's vector text would create a cache
-- entry of its own.
--
-- The normalizer replaces the whole list literal of scalar literals in the
-- vector position of cosineSimilarity / euclideanDistance with one
-- parameter whose value is a JSONB array.  At execution, cypher_eval_expr
-- reads the parameter through ctx->params and the function operates on
-- the array, answering exactly as with the literal list, so these queries
-- share one cache entry.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup: 5 nodes with deterministic 3-dim embeddings.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3VEC'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES
  (15500001, 'M3VEC', ARRAY['M3VEC'],
     jsonb_build_object('id', 1,
                        'embedding', ARRAY[1.0, 0.0, 0.0])),
  (15500002, 'M3VEC', ARRAY['M3VEC'],
     jsonb_build_object('id', 2,
                        'embedding', ARRAY[0.95, 0.31, 0.0])),
  (15500003, 'M3VEC', ARRAY['M3VEC'],
     jsonb_build_object('id', 3,
                        'embedding', ARRAY[-1.0, 0.0, 0.0])),
  (15500004, 'M3VEC', ARRAY['M3VEC'],
     jsonb_build_object('id', 4,
                        'embedding', ARRAY[0.99, 0.14, 0.0])),
  (15500005, 'M3VEC', ARRAY['M3VEC'],
     jsonb_build_object('id', 5,
                        'embedding', ARRAY[0.0, 1.0, 0.0]));
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
  (15500001, ARRAY[1.0, 0.0, 0.0]::real[]),
  (15500002, ARRAY[0.95, 0.31, 0.0]::real[]),
  (15500003, ARRAY[-1.0, 0.0, 0.0]::real[]),
  (15500004, ARRAY[0.99, 0.14, 0.0]::real[]),
  (15500005, ARRAY[0.0, 1.0, 0.0]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- ====================================================================
-- 1. Many distinct vectors share a single cache entry.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    vecs text[] := ARRAY[
        '[1.0, 0.0, 0.0]',
        '[0.0, 1.0, 0.0]',
        '[0.5, 0.5, 0.0]',
        '[-1.0, 0.0, 0.0]',
        '[0.95, 0.31, 0.0]',
        '[0.7, 0.7, 0.0]',
        '[0.0, 0.0, 1.0]',
        '[0.99, 0.14, 0.0]',
        '[0.5, 0.0, 0.866]',
        '[1.0, 1.0, 1.0]'
    ];
    i int;
BEGIN
    FOR i IN 1..array_length(vecs, 1) LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, '
            || vecs[i] || ') > 0.5 RETURN n.id');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS vec_single_entry,
       ((cs->>'hits')::int   >= 8)        AS vec_hits_above_8
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 2. Per-call correctness: each call's vector resolves to its own
--    matches.  Vector [1,0,0] should hit nodes whose embedding has
--    cosine > 0.9 (so 1, 2, 4); vector [-1,0,0] should hit only 3.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

WITH r1 AS (
    SELECT pdb_cypher('MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, [1.0, 0.0, 0.0]) > 0.9 RETURN n.id AS id ORDER BY id') AS r
),
r2 AS (
    SELECT pdb_cypher('MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, [-1.0, 0.0, 0.0]) > 0.9 RETURN n.id AS id ORDER BY id') AS r
),
r3 AS (
    SELECT pdb_cypher('MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, [0.0, 1.0, 0.0]) > 0.9 RETURN n.id AS id ORDER BY id') AS r
)
SELECT
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM r1) AS r1_ids,
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM r2) AS r2_ids,
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM r3) AS r3_ids;

-- ====================================================================
-- 3. Differential: same workload off vs on must produce identical
--    result sets across many vectors.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3vec_collect(use_m3 BOOLEAN) RETURNS TEXT[]
LANGUAGE plpgsql AS $$
DECLARE
    out TEXT[] := ARRAY[]::TEXT[];
    vecs text[] := ARRAY[
        '[1.0, 0.0, 0.0]',
        '[0.0, 1.0, 0.0]',
        '[-1.0, 0.0, 0.0]',
        '[0.95, 0.31, 0.0]',
        '[0.0, 0.0, 1.0]'
    ];
    i int;
    rec record;
    snap text;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_m3 THEN 'on' ELSE 'off' END, false);
    PERFORM pdb_cypher_cache_clear();

    FOR i IN 1..array_length(vecs, 1) LOOP
        snap := '';
        FOR rec IN
            SELECT pdb_cypher(
                'MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, '
                || vecs[i] || ') > 0.5 RETURN n.id AS id ORDER BY id')
                AS r
        LOOP
            snap := snap || coalesce(rec.r->>'id', 'null') || ',';
        END LOOP;
        out := array_append(out, vecs[i] || ':' || snap);
    END LOOP;

    RETURN out;
END
$$;

SELECT (m3vec_collect(false) = m3vec_collect(true)) AS vec_off_vs_on_agree;

-- ====================================================================
-- 4. Threshold + vector both normalized: fingerprint folds across
--    different threshold values too.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
-- Ordered in SQL, not in the Cypher: the plan cache under test is keyed on
-- the query text, and these rows carry no order of their own.
SELECT * FROM pdb_cypher('MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, [1.0, 0.0, 0.0]) > 0.5 RETURN n.id') ORDER BY 1;
SELECT * FROM pdb_cypher('MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, [1.0, 0.0, 0.0]) > 0.7 RETURN n.id') ORDER BY 1;
SELECT pdb_cypher('MATCH (n:M3VEC) WHERE cosineSimilarity(n.embedding, [0.0, 1.0, 0.0]) > 0.95 RETURN n.id');
SELECT ((cs->>'entries')::int = 1)        AS combined_single_entry,
       ((cs->>'hits')::int   = 2)         AS combined_two_hits
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3vec_collect(BOOLEAN);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3VEC'];
RESET plexaridb.cypher_lit_normalize;
