-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Plan cache: comparison operands put in a canonical order.
--
-- Two queries that differ only in operand order on a comparison
-- predicate are semantically identical:
--   `n.id = 42`         ≡  `42 = n.id`           (=, <> are symmetric)
--   `n.id < 100`        ≡  `100 > n.id`          (<, > are anti-symmetric;
--                                                  swap operands AND flip op)
--
-- Without canonicalization these produce different fingerprints and
-- thus different cache entries.  The literal-normalization walker rewrites
-- the AST to the canonical form (data side on the left) before
-- fingerprinting:
--   - `=` / `<>`: swap operands; operator stays the same.
--   - `<` / `<=` / `>` / `>=`: swap operands AND flip the operator
--     (e.g. `42 > n.id` becomes `n.id < 42`).
--
-- So queries like `1.0 > euclideanDistance(...)` share a cache entry with
-- their canonical form too (see section 3 of
-- plexaridb_cypher_lit_normalize_euclidean.sql).

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CAN'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 17000000 + i, 'M3CAN', ARRAY['M3CAN'],
       jsonb_build_object('id', i, 'name', 'p' || i)
FROM generate_series(1, 5) AS i;

-- ====================================================================
-- 1. Symmetric `=`: both forms share one entry.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE n.id = 1 RETURN n.name');
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE 1 = n.id RETURN n.name');
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE n.id = 2 RETURN n.name');
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE 2 = n.id RETURN n.name');

SELECT ((cs->>'entries')::int = 1)        AS eq_single_entry,
       ((cs->>'hits')::int   = 3)         AS eq_three_hits
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 2. Anti-symmetric `<` ↔ `>` (and `<=` ↔ `>=`): swap + flip share
-- one entry.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE n.id < 3 RETURN n.name');
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE 3 > n.id RETURN n.name');
-- Ordered in SQL, not in the Cypher: the plan cache under test is keyed on
-- the query text, and these rows carry no order of their own.
SELECT * FROM pdb_cypher('MATCH (n:M3CAN) WHERE n.id < 4 RETURN n.name') ORDER BY 1;
SELECT * FROM pdb_cypher('MATCH (n:M3CAN) WHERE 4 > n.id RETURN n.name') ORDER BY 1;

SELECT ((cs->>'entries')::int = 1)        AS lt_single_entry,
       ((cs->>'hits')::int   = 3)         AS lt_three_hits
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE n.id <= 2 RETURN n.name');
SELECT pdb_cypher('MATCH (n:M3CAN) WHERE 2 >= n.id RETURN n.name');

SELECT ((cs->>'entries')::int = 1)        AS lte_single_entry,
       ((cs->>'hits')::int   = 1)         AS lte_one_hit
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 3. Correctness: swapped form returns the same rows as canonical.
--    Tested on a string property (n.name comparison), which avoids
--    the JSONB-int comparison quirk that affects n.id queries.
-- ====================================================================
SELECT
    (SELECT array_agg(r->>'name' ORDER BY r->>'name') FROM
       (SELECT pdb_cypher('MATCH (n:M3CAN) WHERE n.name = ''p3'' RETURN n.name AS name') AS r) t)
        AS canonical_eq_names,
    (SELECT array_agg(r->>'name' ORDER BY r->>'name') FROM
       (SELECT pdb_cypher('MATCH (n:M3CAN) WHERE ''p3'' = n.name RETURN n.name AS name') AS r) t)
        AS swapped_eq_names;

-- ====================================================================
-- 4. A reversed comparator on euclideanDistance: both forms share a
-- single entry.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CANE'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (17100001, 'M3CANE', ARRAY['M3CANE'],
        jsonb_build_object('id', 1, 'embedding', ARRAY[0.1, 0.2]));

SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M3CANE) WHERE euclideanDistance(n.embedding, [0.1, 0.2]) < 1.0 RETURN n.id');
SELECT pdb_cypher('MATCH (n:M3CANE) WHERE 1.0 > euclideanDistance(n.embedding, [0.1, 0.2]) RETURN n.id');

SELECT ((cs->>'entries')::int = 1)        AS sim_reversed_single_entry,
       ((cs->>'hits')::int   = 1)         AS sim_reversed_one_hit
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 5. Differential: the same workload with normalization off and on
-- produces identical results across canonical and swapped forms.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3can_collect(use_m3 BOOLEAN) RETURNS TEXT[]
LANGUAGE plpgsql AS $$
DECLARE
    out TEXT[] := ARRAY[]::TEXT[];
    queries text[] := ARRAY[
        'MATCH (n:M3CAN) WHERE n.id = 1 RETURN n.id AS id',
        'MATCH (n:M3CAN) WHERE 1 = n.id RETURN n.id AS id',
        'MATCH (n:M3CAN) WHERE n.id < 4 RETURN n.id AS id ORDER BY id',
        'MATCH (n:M3CAN) WHERE 4 > n.id RETURN n.id AS id ORDER BY id',
        'MATCH (n:M3CAN) WHERE n.id >= 3 RETURN n.id AS id ORDER BY id',
        'MATCH (n:M3CAN) WHERE 3 <= n.id RETURN n.id AS id ORDER BY id'
    ];
    i int;
    rec record;
    snap text;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_m3 THEN 'on' ELSE 'off' END, false);
    PERFORM pdb_cypher_cache_clear();

    FOR i IN 1..array_length(queries, 1) LOOP
        snap := '';
        FOR rec IN SELECT pdb_cypher(queries[i]) AS r LOOP
            snap := snap || coalesce(rec.r->>'id', 'null') || ',';
        END LOOP;
        out := array_append(out, queries[i] || ':' || snap);
    END LOOP;

    RETURN out;
END
$$;

SELECT (m3can_collect(false) = m3can_collect(true)) AS canon_off_vs_on_agree;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3can_collect(BOOLEAN);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CAN'];
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3CANE'];
RESET plexaridb.cypher_lit_normalize;
