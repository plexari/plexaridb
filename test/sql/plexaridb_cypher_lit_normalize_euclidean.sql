-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- euclideanDistance thresholds under literal normalization.
--
-- This test verifies:
--   1. Templated workloads with varying vectors share a single cache
--      entry (the vector and the threshold are normalized to parameters).
--   2. The predicate keeps the right comparison direction (lower distance
--      = closer; keep when dist < threshold), in either operand order.
--   3. Results are identical with the normalization off and on.
--
-- Direction asymmetry:
--   cosineSimilarity (high = close):  WHERE sim(b.emb, $v) > t   → keep
--   euclideanDistance (low = close):  WHERE dist(b.emb, $v) < t  → keep
-- Both forms also accept their swapped variants (`t < sim` / `t > dist`).

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup: four 3-dim points spread across distance ranges.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3EUCT'];

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES
  (16500001, 'M3EUCT', ARRAY['M3EUCT'],
     jsonb_build_object('id', 1,
                        'embedding', ARRAY[0.0, 0.0, 0.0])),
  (16500002, 'M3EUCT', ARRAY['M3EUCT'],
     jsonb_build_object('id', 2,
                        'embedding', ARRAY[0.1, 0.1, 0.1])),
  (16500003, 'M3EUCT', ARRAY['M3EUCT'],
     jsonb_build_object('id', 3,
                        'embedding', ARRAY[5.0, 5.0, 5.0])),
  (16500004, 'M3EUCT', ARRAY['M3EUCT'],
     jsonb_build_object('id', 4,
                        'embedding', ARRAY[0.05, 0.05, 0.05]));
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
  (16500001, ARRAY[0.0, 0.0, 0.0]::real[]),
  (16500002, ARRAY[0.1, 0.1, 0.1]::real[]),
  (16500003, ARRAY[5.0, 5.0, 5.0]::real[]),
  (16500004, ARRAY[0.05, 0.05, 0.05]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- ====================================================================
-- 1. Templated reuse: 5 calls with different vectors share one entry.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    vecs text[] := ARRAY[
        '[0.0, 0.0, 0.0]',
        '[1.0, 1.0, 1.0]',
        '[5.0, 5.0, 5.0]',
        '[-1.0, -1.0, -1.0]',
        '[0.5, 0.5, 0.5]'
    ];
    i int;
BEGIN
    FOR i IN 1..array_length(vecs, 1) LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3EUCT) WHERE euclideanDistance(n.embedding, '
            || vecs[i] || ') < 2.0 RETURN n.id');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS euc_single_entry,
       ((cs->>'hits')::int   >= 4)        AS euc_hits_above_4
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 2. Per-call correctness.  Distance from origin
-- < 1.0 should match nodes 1 (0), 2 (≈0.173), 4 (≈0.087); node 3
-- (≈8.66) fails.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

WITH r1 AS (
    SELECT pdb_cypher('MATCH (n:M3EUCT) WHERE euclideanDistance(n.embedding, [0.0, 0.0, 0.0]) < 1.0 RETURN n.id AS id ORDER BY id') AS r
),
r2 AS (
    SELECT pdb_cypher('MATCH (n:M3EUCT) WHERE euclideanDistance(n.embedding, [5.0, 5.0, 5.0]) < 1.0 RETURN n.id AS id ORDER BY id') AS r
),
r3 AS (
    SELECT pdb_cypher('MATCH (n:M3EUCT) WHERE euclideanDistance(n.embedding, [0.0, 0.0, 0.0]) < 100.0 RETURN n.id AS id ORDER BY id') AS r
)
SELECT
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM r1) AS r1_close_to_origin,
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM r2) AS r2_close_to_5_5_5,
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM r3) AS r3_loose_threshold;

-- ====================================================================
-- 3. Reversed comparator: `threshold > euclideanDistance(...)` is the
-- same semantic as `euclideanDistance(...) < threshold`.  The planner
-- accepts both forms and applies the threshold the same way; both
-- calls return the same rows.  Operand canonicalization also folds them
-- into a single cache entry; plexaridb_cypher_lit_normalize_canon asserts
-- the cache entries.  This block checks the rows.
SELECT
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM
       (SELECT pdb_cypher('MATCH (n:M3EUCT) WHERE euclideanDistance(n.embedding, [0.0, 0.0, 0.0]) < 1.0 RETURN n.id AS id ORDER BY id') AS r) t)
        AS standard_form_ids,
    (SELECT array_agg((r->>'id')::int ORDER BY (r->>'id')::int) FROM
       (SELECT pdb_cypher('MATCH (n:M3EUCT) WHERE 1.0 > euclideanDistance(n.embedding, [0.0, 0.0, 0.0]) RETURN n.id AS id ORDER BY id') AS r) t)
        AS reversed_form_ids;

-- ====================================================================
-- 4. Differential: the same workload with literal normalization off and
-- on produces identical result sets across many vectors and thresholds.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3euc_collect(use_normalize BOOLEAN) RETURNS TEXT[]
LANGUAGE plpgsql AS $$
DECLARE
    out TEXT[] := ARRAY[]::TEXT[];
    vecs text[] := ARRAY[
        '[0.0, 0.0, 0.0]',
        '[5.0, 5.0, 5.0]',
        '[0.1, 0.1, 0.1]',
        '[0.05, 0.05, 0.05]'
    ];
    thresholds float[] := ARRAY[0.5, 1.0, 5.0, 100.0];
    vi int;
    ti int;
    rec record;
    snap text;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_normalize THEN 'on' ELSE 'off' END, false);
    PERFORM pdb_cypher_cache_clear();

    FOR vi IN 1..array_length(vecs, 1) LOOP
        FOR ti IN 1..array_length(thresholds, 1) LOOP
            snap := '';
            FOR rec IN
                SELECT pdb_cypher(
                    'MATCH (n:M3EUCT) WHERE euclideanDistance(n.embedding, '
                    || vecs[vi] || ') < ' || thresholds[ti]
                    || ' RETURN n.id AS id ORDER BY id')
                    AS r
            LOOP
                snap := snap || coalesce(rec.r->>'id', 'null') || ',';
            END LOOP;
            out := array_append(out, vecs[vi] || '@' || thresholds[ti] || ':' || snap);
        END LOOP;
    END LOOP;

    RETURN out;
END
$$;

SELECT (m3euc_collect(false) = m3euc_collect(true)) AS euc_off_vs_on_agree;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3euc_collect(BOOLEAN);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3EUCT'];
RESET plexaridb.cypher_lit_normalize;
