-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Literal normalization inside comprehension WHERE clauses.
--
-- With plexaridb.cypher_lit_normalize on, the plan cache replaces a
-- statement's literals with parameters, so statements that differ only in
-- their literals share one cached plan.  The normalization also descends
-- into the WHERE filter of:
--   - Quantified expressions: any/all/none/single(var IN list WHERE pred)
--   - List comprehensions:    [var IN list WHERE pred | map_expr]
--   - Pattern comprehensions: [(p) WHERE pred | expr]
--
-- The list_expr / map_expr remain literal (structural — they shape
-- input rows and output values).  Only the WHERE branch — which
-- mirrors MATCH WHERE semantics — is walked.
--
-- A comparison may have a bare variable on its left side (CYP_AST_IDENT),
-- not only a property access (PROP_ACCESS), as a comprehension's WHERE
-- over a scalar loop variable does (`t = 'a'`).  That is safe because the
-- SQL pushdown takes only property-access comparisons: the Filter
-- evaluates a bare-variable comparison through cypher_eval_expr, which
-- resolves the parameter from ctx->params.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup: nodes with a list property for the quantified predicates to read.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3LC'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 11000000 + i, 'M3LC', ARRAY['M3LC'],
       jsonb_build_object('id', i,
                          'tags', jsonb_build_array('a', 'b', 'c'))
FROM generate_series(1, 5) AS i;

-- ====================================================================
-- 1. A quantified `any` predicate with a literal on the right side: ten
--    statements with different literals share one cache entry.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    targets text[] := ARRAY['a', 'b', 'c', 'a', 'b', 'c', 'a', 'b', 'c', 'a'];
    i int;
BEGIN
    FOR i IN 1..array_length(targets, 1) LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3LC) WHERE any(t IN n.tags WHERE t = '''
            || targets[i] || ''') RETURN n.id AS id');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)        AS quant_any_single_entry,
       ((cs->>'hits')::int   >= 8)        AS quant_any_hits_above_8
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- Correctness: "a" matches all 5 nodes.
SELECT count(*) AS quant_any_a_count
FROM pdb_cypher(
    'MATCH (n:M3LC) WHERE any(t IN n.tags WHERE t = ''a'') RETURN n.id ORDER BY n.id');

-- ====================================================================
-- 2. Quantified `all` and `none`: one cache entry each.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M3LC) WHERE all(t IN n.tags WHERE t <> ''z'') RETURN n.id ORDER BY n.id');
SELECT pdb_cypher('MATCH (n:M3LC) WHERE all(t IN n.tags WHERE t <> ''y'') RETURN n.id ORDER BY n.id');
SELECT pdb_cypher('MATCH (n:M3LC) WHERE all(t IN n.tags WHERE t <> ''x'') RETURN n.id ORDER BY n.id');
SELECT ((cs->>'entries')::int = 1)        AS quant_all_single_entry,
       ((cs->>'hits')::int   = 2)         AS quant_all_two_hits
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M3LC) WHERE none(t IN n.tags WHERE t = ''z'') RETURN n.id ORDER BY n.id');
SELECT pdb_cypher('MATCH (n:M3LC) WHERE none(t IN n.tags WHERE t = ''y'') RETURN n.id ORDER BY n.id');
SELECT ((cs->>'entries')::int = 1)        AS quant_none_single_entry,
       ((cs->>'hits')::int   = 1)         AS quant_none_one_hit
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 3. The same statements with normalization off and on return the same
--    rows for each literal.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3lc_collect(use_m3 BOOLEAN) RETURNS TEXT[]
LANGUAGE plpgsql AS $$
DECLARE
    out TEXT[] := ARRAY[]::TEXT[];
    targets text[] := ARRAY['a', 'b', 'c', 'z'];
    i int;
    rec record;
    snap text;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_m3 THEN 'on' ELSE 'off' END, false);
    PERFORM pdb_cypher_cache_clear();

    FOR i IN 1..array_length(targets, 1) LOOP
        snap := '';
        FOR rec IN
            SELECT pdb_cypher('MATCH (n:M3LC) WHERE any(t IN n.tags WHERE t = '''
                              || targets[i] || ''') RETURN n.id AS id')
                   AS r
            ORDER BY 1
        LOOP
            snap := snap || coalesce(rec.r->>'id', 'null') || ',';
        END LOOP;
        out := array_append(out, targets[i] || ':' || snap);
    END LOOP;

    RETURN out;
END
$$;

SELECT (m3lc_collect(false) = m3lc_collect(true)) AS comp_off_vs_on_agree;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3lc_collect(BOOLEAN);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3LC'];
RESET plexaridb.cypher_lit_normalize;
