-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_cypher_bolt with an empty '{}' parameter object keeps working across
-- repeated calls of the same query text.
--
-- The Bolt entry point always passes a non-null parameter JSONB (an empty
-- '{}' for a query with only literals).  With plexaridb.cypher_lit_normalize
-- on, literals are planned as reserved parameters `$_pdb_lit_N`, and the
-- plan cache entry stores their values beside the plan, whether the caller
-- passed NULL, '{}' or a parameter map.  A later call of the same text hits
-- the cache and binds those stored values; without them it fails with
--   "cypher: parameter $_pdb_lit_0 not found in params".
--
-- A single run cannot show this, because the failure only appears on the
-- second and later executions of the same query.  This test runs each
-- query many times.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup: a small labelled set with a literal-filterable property.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['BoltLit'];
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 13700000 + i, 'BoltLit', ARRAY['BoltLit'],
       jsonb_build_object('id', i, 'name', 'p' || i)
FROM generate_series(1, 5) AS i;

-- ====================================================================
-- 1. Repeated pdb_cypher_bolt with '{}' parameters and a property literal.
--    Every call returns the same one matching row, with no
--    "$_pdb_lit_0 not found" on the cache-hit calls.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

SELECT count(*) AS bolt_run_match_counts, count(DISTINCT c) AS distinct_counts
FROM (
    SELECT (SELECT count(*)
            FROM pdb_cypher_bolt(
                'MATCH (n:BoltLit {name: ''p3''}) RETURN n.id', '{}'::jsonb)) AS c
    FROM generate_series(1, 8)
) s;
-- Expected: 8 runs, all returning the same count (1), so distinct_counts = 1.

-- ====================================================================
-- 2. Repeated pdb_cypher_bolt with '{}' parameters and a WHERE literal,
--    aggregating with count().
-- ====================================================================
SELECT pdb_cypher_cache_clear();

SELECT count(DISTINCT c) AS where_lit_distinct_counts
FROM (
    SELECT (SELECT count(*)
            FROM pdb_cypher_bolt(
                'MATCH (n:BoltLit) WHERE n.id > 2 RETURN n.id AS id, count(*) AS c',
                '{}'::jsonb)) AS c
    FROM generate_series(1, 8)
) s;
-- Expected: every run returns the same count, so distinct_counts = 1.

-- ====================================================================
-- 3. '{}' parameters and NULL parameters give the same rows, and both
--    stay the same across repeats (the cache entry stores the literal
--    values in both cases).
-- ====================================================================
SELECT pdb_cypher_cache_clear();

SELECT bool_and(empty_eq_null) AS empty_params_equal_null
FROM (
    SELECT
        (SELECT count(*) FROM pdb_cypher_bolt(
            'MATCH (n:BoltLit {name: ''p4''}) RETURN n.id', '{}'::jsonb))
      = (SELECT count(*) FROM pdb_cypher_bolt(
            'MATCH (n:BoltLit {name: ''p4''}) RETURN n.id', NULL))
        AS empty_eq_null
    FROM generate_series(1, 5)
) s;

-- ====================================================================
-- 4. A literal and a caller parameter map, run repeatedly.  The cache
--    entry stores the literal values alone; every hit on the text merges
--    the caller's own parameters over them.  This is the shape every
--    parameterised query with a literal takes through Bolt, and the
--    second run of the text in a session must not fail with
--    "$_pdb_lit_0 not found in params".
-- ====================================================================
SELECT pdb_cypher_cache_clear();

SELECT count(*) AS lit_plus_param_runs, count(DISTINCT c) AS distinct_counts
FROM (
    SELECT (SELECT count(*)
            FROM pdb_cypher_bolt(
                'MATCH (n:BoltLit {name: ''p3''}) WHERE n.id = $want RETURN n.id',
                '{"want": 3}'::jsonb)) AS c
    FROM generate_series(1, 8)
) s;
-- Expected: 8 runs, all returning the same count (1), so distinct_counts = 1.

-- A cache hit binds the caller's parameters, not those of the call that
-- created the entry: the same text with a different map answers differently.
SELECT * FROM pdb_cypher_bolt(
    'MATCH (n:BoltLit {name: ''p3''}) WHERE n.id = $want RETURN n.id AS id',
    '{"want": 3}'::jsonb);
SELECT * FROM pdb_cypher_bolt(
    'MATCH (n:BoltLit {name: ''p3''}) WHERE n.id = $want RETURN n.id AS id',
    '{"want": 4}'::jsonb);
-- A hit without the caller's parameter fails on that parameter, never on
-- a reserved `_pdb_lit_N` name.
SELECT * FROM pdb_cypher(
    'MATCH (n:BoltLit {name: ''p3''}) WHERE n.id = $want RETURN n.id AS id');

-- ====================================================================
-- 5. pdb_cypher_profile on a text that pdb_cypher put in the cache (a plan
--    over the reserved names) binds the stored literal values the same way.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT * FROM pdb_cypher('MATCH (n:BoltLit {name: ''p2''}) RETURN n.id AS id');
SELECT count(*) AS profile_lines
FROM pdb_cypher_profile('MATCH (n:BoltLit {name: ''p2''}) RETURN n.id AS id');
SELECT count(*) AS profile_with_params_lines
FROM pdb_cypher_profile('MATCH (n:BoltLit {name: ''p2''}) RETURN n.id AS id',
                        '{"unused": 1}'::jsonb);

-- ====================================================================
-- 6. A first execution cancelled mid-run (statement_timeout) leaves a
--    cache entry the next run of the text can execute: the literal values
--    are stored before the plan runs, so the cancel cannot separate them.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
\set VERBOSITY terse
SET statement_timeout = '200ms';
SELECT count(*) FROM pdb_cypher_bolt(
    'MATCH (n:BoltLit {name: ''p1''}) UNWIND range(1, 3000000) AS x RETURN x',
    '{"k": 1}'::jsonb);
RESET statement_timeout;
\set VERBOSITY default
SELECT (SELECT count(*) FROM pdb_cypher_bolt(
    'MATCH (n:BoltLit {name: ''p1''}) UNWIND range(1, 3000000) AS x RETURN x',
    '{"k": 1}'::jsonb)) = 3000000 AS rerun_after_cancel_completes;

-- ====================================================================
-- 7. Every entry point executes a plan with the statement's own values.
--    With normalization on, `a.k = 7` is planned as `a.k = $_pdb_lit_0`,
--    pushed into the scan's SQL and removed from the Filter; the SQL
--    the plan emits reads the value from what the entry point installed
--    for this execution.  Each entry point must install the values: a
--    profile that installed none would read every V294Q node, and a SET
--    behind the literal would write all 300.  A pdb_cypher run from inside
--    another statement's SQL must leave the outer statement's values in
--    place, and a CALL's implicit arguments must reach the profile too.
--    Each entry point runs a text that pdb_cypher planned, and its answer
--    is compared with pdb_cypher's own; writes run inside BEGIN /
--    ROLLBACK.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 7294000 + i, 'V294Q', ARRAY['V294Q'], jsonb_build_object('k', i)
FROM generate_series(1, 300) AS i;

-- The row count the profile reports for its plan.
CREATE FUNCTION v294_profiled(q text, p jsonb DEFAULT NULL) RETURNS int
LANGUAGE sql AS $$
    SELECT (regexp_match(CASE WHEN p IS NULL THEN pdb_cypher_profile(q)
                              ELSE pdb_cypher_profile(q, p) END,
                         '^Cypher Profile \((\d+) rows\)'))[1]::int
$$;
CREATE FUNCTION v294_flagged() RETURNS bigint
LANGUAGE sql AS $$
    SELECT count(*) FROM pdb_nodes
    WHERE node_labels && ARRAY['V294Q'] AND properties ? 'flag'
$$;

\set rq 'MATCH (a:V294Q) WHERE a.k = 7 RETURN a.k AS k'
\set wq 'MATCH (a:V294Q) WHERE a.k = 7 SET a.flag = true'

-- 7a. Reads of a text pdb_cypher planned: every entry point answers 1.
SELECT pdb_cypher_cache_clear();
SELECT count(*) AS cypher_rows FROM pdb_cypher(:'rq');
SELECT count(*) AS bolt_rows FROM pdb_cypher_bolt(:'rq');
SELECT v294_profiled(:'rq') AS profile_rows;
SELECT v294_profiled(:'rq') AS profile_rows_again;
SELECT v294_profiled(:'rq', '{"unused": 1}') AS profile_rows_with_params;
SELECT count(*) AS profile_prefix_rows FROM pdb_cypher('PROFILE ' || :'rq');

-- The profile first in the session (it plans the text itself), then
-- pdb_cypher on that entry, then the profile again.
SELECT pdb_cypher_cache_clear();
SELECT v294_profiled(:'rq') AS profile_first;
SELECT count(*) AS cypher_after_profile FROM pdb_cypher(:'rq');
SELECT v294_profiled(:'rq') AS profile_second;

-- 7b. A SET behind the pushed literal: every entry point writes the one
-- node pdb_cypher writes (EXPLAIN writes none).
SELECT pdb_cypher_cache_clear();
BEGIN;
SELECT count(*) FROM pdb_cypher(:'wq');
SELECT v294_flagged() AS cypher_wrote;
ROLLBACK;
BEGIN;
SELECT count(*) FROM pdb_cypher_bolt(:'wq');
SELECT v294_flagged() AS bolt_wrote;
ROLLBACK;
BEGIN;
SELECT v294_profiled(:'wq') AS profile_set_rows;
SELECT v294_flagged() AS profile_wrote;
ROLLBACK;
BEGIN;
SELECT v294_profiled(:'wq') AS profile_set_rows_again;
SELECT v294_flagged() AS profile_wrote_again;
ROLLBACK;
BEGIN;
SELECT count(*) FROM pdb_cypher('PROFILE ' || :'wq');
SELECT v294_flagged() AS profile_prefix_wrote;
ROLLBACK;
BEGIN;
SELECT count(*) FROM pdb_cypher('EXPLAIN ' || :'wq');
SELECT v294_flagged() AS explain_wrote;
ROLLBACK;

-- 7c. A statement whose pdb_sql() subquery runs pdb_cypher keeps its
-- own values for the scans after it: a read answers 1 and a SET writes
-- one node.
SELECT r->>'n' AS nested_rows FROM pdb_cypher($q$MATCH (a:V294Q) WHERE a.k IN pdb_sql("SELECT (r->>'k')::int FROM plexaridb.pdb_cypher('MATCH (b:V294Q) WHERE b.k = 3 RETURN b.k AS k') r") MATCH (c:V294Q) WHERE c.k = 4 RETURN count(*) AS n$q$) r;
BEGIN;
SELECT count(*) FROM pdb_cypher($q$MATCH (a:V294Q) WHERE a.k IN pdb_sql("SELECT (r->>'k')::int FROM plexaridb.pdb_cypher('MATCH (b:V294Q) WHERE b.k = 3 RETURN b.k AS k') r") MATCH (c:V294Q) WHERE c.k = 4 SET c.flag = true$q$) r;
SELECT v294_flagged() AS nested_wrote;
ROLLBACK;

-- 7d. A CALL's implicit arguments come from the parameters the entry
-- point installed, under the profile too.
SELECT pdb_cypher('CREATE PROCEDURE v294.echo(x :: INTEGER) :: (y :: INTEGER)');
UPDATE pdb_user_procedures SET body_rows = '[{"y": 1}]'::jsonb
 WHERE proc_name = 'v294_echo';
SELECT * FROM pdb_cypher('CALL v294.echo', '{"x": 3}');
SELECT v294_profiled('CALL v294.echo', '{"x": 3}') AS call_profile_rows;

-- 7e. A name in the reserved namespace with no value is refused, not
-- dropped: the read and the SET raise, nothing is written; with the
-- value supplied the read answers.  (The SET carries no literal of its
-- own, which the walker would bind under the same name.)
SELECT * FROM pdb_cypher('MATCH (a:V294Q) WHERE a.k = $_pdb_lit_0 RETURN count(a) AS c');
SELECT * FROM pdb_cypher('MATCH (a:V294Q) WHERE a.k = $_pdb_lit_0 SET a.flag = a.k');
SELECT v294_flagged() AS refused_wrote;
SELECT * FROM pdb_cypher('MATCH (a:V294Q) WHERE a.k = $_pdb_lit_0 RETURN count(a) AS c',
                         '{"_pdb_lit_0": 7}');

-- 7f. After a statement fails, the next one runs with its own values.
SELECT pdb_cypher_cache_clear();
SELECT count(*) AS cypher_rows_lt FROM pdb_cypher('MATCH (a:V294Q) WHERE a.k < 8 RETURN a.k AS k');
SELECT * FROM pdb_cypher('MATCH (a:V294Q) WHERE a.k = 200 RETURN 1 / 0 AS x');
SELECT v294_profiled('MATCH (a:V294Q) WHERE a.k < 8 RETURN a.k AS k') AS profile_after_error;

-- ====================================================================
-- 8. Every caller parameter reaches a statement that holds a literal,
--    whatever its type and wherever it sorts among the keys.  The
--    literals' bindings are merged into the caller's parameters, and a
--    map, a list of maps or a nested map is copied whole, so the keys
--    after it stay at the top level.  Each case runs at the defaults and
--    with normalization off (the literals are bound either way), on the
--    cache miss and on the text-cache hit after it.
-- ====================================================================
SELECT count(*) FROM pdb_cypher(
    'CREATE (:V295Q {k: 5, name: ''a''}), (:V295Q {k: 6, name: ''b''})');

CREATE FUNCTION pg_temp.v295_cases() RETURNS TABLE(id int, p jsonb)
LANGUAGE sql AS $$
    VALUES
        (1, '{"a": {"x": 1}, "s": 3, "z": 1}'::jsonb),
        (2, '{"a": 1, "s": 3, "z": {"x": 1}}'),
        (3, '{"a": [{"x": 1}, {"y": 2}], "s": 3, "z": [{"w": [1, {"v": 2}]}]}'),
        (4, '{"a": {"x": {"y": {"w": 1}}}, "s": {"t": [1, {"u": 2}]}, "z": "end"}'),
        (5, '{"a": {}, "s": [], "z": {"e": {}}}'),
        -- a caller key in the reserved namespace loses to the literal
        (6, '{"_pdb_lit_0": 99, "a": {"x": 1}, "s": 3, "z": 1}')
$$;

-- The function returns 'reaches' when the statement answers exactly the
-- k = 5 row with each parameter as passed; otherwise it returns what the
-- statement answered or raised.
CREATE FUNCTION pg_temp.v295_reach(q text, p jsonb, fn text DEFAULT 'pdb_cypher')
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    got jsonb;
    msg text;
BEGIN
    EXECUTE format('SELECT jsonb_agg(r - '''') FROM %s($1, $2) r', fn)
        INTO got USING q, p;
    RETURN CASE WHEN got = jsonb_build_array(jsonb_build_object(
                    'name', 'a', 'a', p->'a', 's', p->'s', 'z', p->'z'))
                THEN 'reaches' ELSE 'answered ' || coalesce(got::text, 'nothing') END;
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS msg = MESSAGE_TEXT;
    RETURN 'error: ' || msg;
END $$;

CREATE FUNCTION pg_temp.v295_sweep(q text)
RETURNS TABLE(id int, lit_normalize text, miss text, hit text)
LANGUAGE plpgsql AS $$
DECLARE
    c     record;
    saved text := current_setting('plexaridb.cypher_lit_normalize');
BEGIN
    FOREACH lit_normalize IN ARRAY ARRAY['on', 'off'] LOOP
        PERFORM set_config('plexaridb.cypher_lit_normalize', lit_normalize, false);
        FOR c IN SELECT * FROM pg_temp.v295_cases() ORDER BY 1 LOOP
            id := c.id;
            PERFORM pdb_cypher_cache_clear();
            miss := pg_temp.v295_reach(q, c.p);
            hit := pg_temp.v295_reach(q, c.p);
            RETURN NEXT;
        END LOOP;
    END LOOP;
    PERFORM set_config('plexaridb.cypher_lit_normalize', saved, false);
END $$;

SELECT * FROM pg_temp.v295_sweep(
    'MATCH (a:V295Q) WHERE a.k = 5 RETURN a.name AS name, $a AS a, $s AS s, $z AS z');

-- A text-cache hit with other parameters than the miss's binds its own;
-- PROFILE and Bolt merge them the same way.
SELECT pdb_cypher_cache_clear();
SELECT c.id, pg_temp.v295_reach(
    'MATCH (a:V295Q) WHERE a.k = 5 RETURN a.name AS name, $a AS a, $s AS s, $z AS z',
    c.p) AS reached
FROM pg_temp.v295_cases() c ORDER BY c.id;
SELECT c.id, length(pdb_cypher_profile(
    'MATCH (a:V295Q) WHERE a.k = 5 RETURN a.name AS name, $a AS a, $s AS s, $z AS z',
    c.p)) > 0 AS profiled
FROM pg_temp.v295_cases() c ORDER BY c.id;
SELECT c.id, pg_temp.v295_reach(
    'MATCH (a:V295Q) WHERE a.k = 5 RETURN a.name AS name, $a AS a, $s AS s, $z AS z',
    c.p, 'pdb_cypher_bolt') AS bolt_reached
FROM pg_temp.v295_cases() c ORDER BY c.id;

-- SET n += $props beside a literal, with a map key sorting before and
-- after it.
SELECT * FROM pdb_cypher(
    'MATCH (a:V295Q {name: ''a''}) SET a += $props RETURN a.k AS k, a.p AS p, a.q AS q',
    '{"props": {"p": 1, "q": [1, 2]}, "zz": {"x": 1}}');
SELECT * FROM pdb_cypher(
    'MATCH (a:V295Q {name: ''b''}) SET a += $props RETURN a.k AS k, a.p AS p, a.q AS q',
    '{"a": {"x": 1}, "props": {"p": 2}}');

-- Parameters that are not a map bind no names: beside a literal the
-- statement runs.
SELECT * FROM pdb_cypher('MATCH (a:V295Q) WHERE a.k = 5 RETURN a.name AS name', 'null');
SELECT * FROM pdb_cypher('MATCH (a:V295Q) WHERE a.k = 5 RETURN a.name AS name', '[1]');

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION v294_profiled(text, jsonb);
DROP FUNCTION v294_flagged();
DELETE FROM pdb_user_procedures WHERE proc_name = 'v294_echo';
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['BoltLit', 'V294Q', 'V295Q'];
RESET plexaridb.cypher_lit_normalize;
