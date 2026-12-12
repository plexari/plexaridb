-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Literal normalization in the Cypher plan cache.
--
-- With plexaridb.cypher_lit_normalize on (the default), the planner
-- replaces literal property values with parameters before it computes the
-- plan cache key, so statements that differ only in those literals share
-- one cache entry.  Sections 1 to 5 turn predicate pushdown off, so the
-- WHERE runs in the Filter, and check that 100 calls that differ only in a
-- literal give:
--   1. one cache entry for all 100 calls;
--   2. at least 95 hits and one miss;
--   3. the same results as the same calls with normalization off.
-- plexaridb_cypher_lit_normalize_pushdown.sql checks the pushed-down form.
-- Section 6 checks the limit on how many literals one statement binds.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ====================================================================
-- Setup: 100 nodes with deterministic ids 1..100.
-- ====================================================================
SELECT pdb_cypher('MATCH (n:M3LitT) DETACH DELETE n RETURN count(*)');

-- The nodes are inserted directly; node_labels must be set, or
-- MATCH (n:M3LitT) does not find them.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 7000000 + i,
       'M3LitT',
       ARRAY['M3LitT'],
       jsonb_build_object('id', i, 'name', 'p' || i)
FROM generate_series(1, 100) AS i;

-- ====================================================================
-- 1. Baseline, normalization off: each distinct literal value makes its
-- own cache entry, so 100 calls make 100 entries, of which the cache keeps
-- plexaridb.cypher_plan_cache_size (32 by default) and evicts the rest.
-- ====================================================================
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.cypher_lit_normalize = off;
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..100 LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3LitT) WHERE n.name = ''p' || i || ''' RETURN n.name AS name');
    END LOOP;
END $$;

-- With normalization off: 0 hits and 100 misses.
SELECT (cs->>'hits')::int                  AS off_hits,
       (cs->>'misses')::int                AS off_misses
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 2. Normalization on: the same calls make one cache entry, and at least
-- 95 of them hit it.
-- ====================================================================
SET plexaridb.cypher_lit_normalize = on;
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..100 LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3LitT) WHERE n.name = ''p' || i || ''' RETURN n.name AS name');
    END LOOP;
END $$;

SELECT ((cs->>'hits')::int >= 95)         AS on_hits_above_95,
       (cs->>'misses')::int                AS on_misses,
       (cs->>'entries')::int               AS on_entries
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 3. The results with normalization on equal those with it off, across
-- all 100 ids, so replacing the literals with parameters changes no
-- answer.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3lit_collect(use_m3 BOOLEAN) RETURNS TEXT[]
LANGUAGE plpgsql AS $$
DECLARE
    names TEXT[] := ARRAY[]::TEXT[];
    i int;
    rec record;
BEGIN
    PERFORM set_config('plexaridb.cypher_lit_normalize',
                       CASE WHEN use_m3 THEN 'on' ELSE 'off' END, false);
    PERFORM set_config('plexaridb.optimizer_predicate_pushdown', 'off', false);
    PERFORM pdb_cypher_cache_clear();
    FOR i IN 1..100 LOOP
        FOR rec IN
            SELECT pdb_cypher(
                'MATCH (n:M3LitT) WHERE n.name = ''p' || i || ''' RETURN n.name AS name')
                AS r
        LOOP
            names := array_append(names, rec.r->>'name');
        END LOOP;
    END LOOP;
    RETURN names;
END
$$;

SELECT (m3lit_collect(false) = m3lit_collect(true)) AS results_agree_off_vs_on;

-- ====================================================================
-- 4. A literal in a pattern's property map, `{name: literal}`, is
-- normalized too.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SET plexaridb.cypher_lit_normalize = on;

DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..50 LOOP
        PERFORM pdb_cypher(
            'MATCH (n:M3LitT {name: ''p' || i || '''}) RETURN n.name AS name');
    END LOOP;
END $$;

SELECT ((cs->>'entries')::int = 1)         AS pattern_form_single_entry,
       ((cs->>'hits')::int   >= 45)        AS pattern_form_hits_above_45
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 5. A call with normalization off, made while normalized entries are in
-- the cache, returns its own correct row: it does not pick up a
-- normalized plan.
-- ====================================================================
SET plexaridb.cypher_lit_normalize = off;
SELECT pdb_cypher('MATCH (n:M3LitT {name: ''p7''}) RETURN n.name AS name');

-- ====================================================================
-- 6. More eligible literals than normalization binds (64).  Past that
-- limit the statement is planned with its literals: nothing is bound and
-- no `$_pdb_lit_N` name reaches the plan tree.  A tree that held those
-- names with no binding behind them would fail in a Filter on
-- `$_pdb_lit_0`, and a predicate pushed down and removed from the Filter
-- would match every row (the AND chain would count, and the SET write,
-- every V291L node).
--
-- Each shape carries n eligible literals, n = 64, 65, 300: an OR chain,
-- an AND chain over pushed-down comparisons, a pattern property map,
-- a map and a WHERE together, a WITH's WHERE, a SET behind a pushed-down
-- WHERE, and an IN list (whose elements are never normalized).  `bound`
-- counts the reserved names in the cached entry's fingerprint: n at the
-- limit, 0 past it.
-- ====================================================================
RESET plexaridb.optimizer_predicate_pushdown;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 7291000 + i, 'V291L', ARRAY['V291L'], jsonb_build_object('k', i)
FROM generate_series(1, 300) AS i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 7291400, 'V291M', ARRAY['V291M'], jsonb_object_agg('p' || i, i)
FROM generate_series(1, 300) AS i;

CREATE FUNCTION v291_q(shape text, n int) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    h int := n / 2;
BEGIN
    RETURN CASE shape
        WHEN 'or' THEN
            'MATCH (a:V291L) WHERE '
            || (SELECT string_agg('a.k = ' || i, ' OR ' ORDER BY i)
                FROM generate_series(1, n) i)
            || ' RETURN count(a) AS c'
        WHEN 'and' THEN
            'MATCH (a:V291L) WHERE a.k = 5'
            || (SELECT string_agg(' AND a.k <> ' || (1000 + i), '' ORDER BY i)
                FROM generate_series(1, n - 1) i)
            || ' RETURN count(a) AS c'
        WHEN 'map' THEN
            'MATCH (a:V291M {'
            || (SELECT string_agg('p' || i || ': ' || i, ', ' ORDER BY i)
                FROM generate_series(1, n) i)
            || '}) RETURN count(a) AS c'
        WHEN 'map+where' THEN
            'MATCH (a:V291M {'
            || (SELECT string_agg('p' || i || ': ' || i, ', ' ORDER BY i)
                FROM generate_series(1, h) i)
            || '}) WHERE '
            || (SELECT string_agg('a.p' || i || ' = ' || i, ' AND ' ORDER BY i)
                FROM generate_series(h + 1, n) i)
            || ' RETURN count(a) AS c'
        WHEN 'with' THEN
            'MATCH (a:V291L) WITH a.k AS k WHERE '
            || (SELECT string_agg('k = ' || i, ' OR ' ORDER BY i)
                FROM generate_series(1, n) i)
            || ' RETURN count(k) AS c'
        WHEN 'set' THEN
            'MATCH (a:V291L) WHERE a.k = 5'
            || (SELECT string_agg(' AND a.k <> ' || (1000 + i), '' ORDER BY i)
                FROM generate_series(1, n - 2) i)
            || ' SET a.v291 = ' || n || ' RETURN count(a) AS c'
        WHEN 'in' THEN
            'MATCH (a:V291L) WHERE a.k IN ['
            || (SELECT string_agg(i::text, ', ' ORDER BY i)
                FROM generate_series(1, n) i)
            || '] RETURN count(a) AS c'
    END;
END
$$;

-- Run one statement: its answer (or the error), and how many reserved
-- names the fingerprint of its cached entry holds (null: no entry of
-- its own, as after a template hit).
CREATE FUNCTION v291_run(q text, OUT answer text, OUT bound int)
LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        SELECT string_agg(r->>'c', ',') INTO answer FROM pdb_cypher(q) r;
    EXCEPTION WHEN others THEN
        answer := 'ERROR: ' || SQLERRM;
    END;
    SELECT (length(t.fp_text)
            - length(replace(t.fp_text, '$''_pdb_lit_', ''))) / 11
      INTO bound
      FROM pdb_cypher_template_stats() t
     WHERE t.query_text = q;
END
$$;

CREATE TEMP TABLE v291_shapes (ord int, shape text, expect text);
INSERT INTO v291_shapes VALUES
    (1, 'or', 'n'), (2, 'and', '1'), (3, 'map', '1'), (4, 'map+where', '1'),
    (5, 'with', 'n'), (6, 'set', '1'), (7, 'in', 'n');

-- 6a. At the defaults.
RESET plexaridb.cypher_lit_normalize;
SELECT pdb_cypher_cache_clear();
SELECT s.shape, n, r.answer,
       r.answer = CASE s.expect WHEN 'n' THEN n::text ELSE s.expect END AS ok,
       r.bound
FROM v291_shapes s
CROSS JOIN unnest(ARRAY[64, 65, 300]) AS n
CROSS JOIN LATERAL v291_run(v291_q(s.shape, n)) r
ORDER BY s.ord, n;

-- 6b. With normalization off: the same answers, nothing bound.
SET plexaridb.cypher_lit_normalize = off;
SELECT pdb_cypher_cache_clear();
SELECT s.shape, n, r.answer,
       r.answer = CASE s.expect WHEN 'n' THEN n::text ELSE s.expect END AS ok,
       r.bound
FROM v291_shapes s
CROSS JOIN unnest(ARRAY[64, 65, 300]) AS n
CROSS JOIN LATERAL v291_run(v291_q(s.shape, n)) r
ORDER BY s.ord, n;

-- The SETs wrote the one node they matched, every time.
SELECT count(*) AS v291_set_nodes,
       min((properties->>'k')::int) AS k
FROM pdb_nodes
WHERE node_labels && ARRAY['V291L'] AND properties ? 'v291';

-- 6c. Statements in one session, in order: (1) a text past the limit at
-- the defaults; (2) the same text with normalization off, which hits the
-- entry of the same text across the setting; (3) a text of the same shape
-- whose first 64 literals differ, which answers for its own literals;
-- (4) a text at the limit, and (5) one of its shape with other literals,
-- which hits the normalized entry and still answers for its own.
RESET plexaridb.cypher_lit_normalize;
SELECT pdb_cypher_cache_clear();
CREATE TEMP TABLE v291_pair (ord int, q text, setting text, expect text);
INSERT INTO v291_pair VALUES
    (1, v291_q('or', 65), 'on', '65'),
    (2, v291_q('or', 65), 'off', '65'),
    (3, 'MATCH (a:V291L) WHERE '
        || (SELECT string_agg('a.k = ' || (1000 + i), ' OR ' ORDER BY i)
            FROM generate_series(1, 64) i)
        || ' OR a.k = 65 RETURN count(a) AS c', 'on', '1'),
    (4, v291_q('or', 64), 'on', '64'),
    (5, 'MATCH (a:V291L) WHERE '
        || (SELECT string_agg('a.k = ' || (1000 + i), ' OR ' ORDER BY i)
            FROM generate_series(1, 63) i)
        || ' OR a.k = 7 RETURN count(a) AS c', 'on', '1');
CREATE FUNCTION v291_pairs()
RETURNS TABLE (ord int, setting text, answer text, ok boolean, bound int)
LANGUAGE plpgsql AS $$
DECLARE
    p record;
BEGIN
    FOR p IN SELECT * FROM v291_pair ORDER BY v291_pair.ord LOOP
        PERFORM set_config('plexaridb.cypher_lit_normalize', p.setting, false);
        ord := p.ord;
        setting := p.setting;
        SELECT r.answer, r.bound INTO answer, bound FROM v291_run(p.q) r;
        ok := (answer = p.expect);
        RETURN NEXT;
    END LOOP;
END
$$;
SELECT * FROM v291_pairs();
SELECT (cs->>'hits')::int AS pair_hits, (cs->>'entries')::int AS pair_entries
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3lit_collect(BOOLEAN);
DROP FUNCTION v291_pairs();
DROP FUNCTION v291_run(text);
DROP FUNCTION v291_q(text, int);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3LitT'];
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['V291L', 'V291M'];
RESET plexaridb.cypher_lit_normalize;
RESET plexaridb.optimizer_predicate_pushdown;
