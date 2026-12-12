-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_plan_cache.sql
-- Tests plan cache variable-name normalization and the ANALYZE GRAPH
-- command: structurally identical queries with different variable names
-- share cached plans, and ANALYZE GRAPH flushes the cache.

-- ============================================================================
-- Setup: Create test data
-- ============================================================================
SELECT pdb_cypher('CREATE (a:CacheTest {name: ''Alice'', age: 30})');
SELECT pdb_cypher('CREATE (b:CacheTest {name: ''Bob'', age: 25})');
SELECT pdb_cypher('CREATE (c:CacheTest {name: ''Carol'', age: 35})');

-- ============================================================================
-- Section 1: Same query, different variable names — same results
-- ============================================================================

-- Query with variable name 'n'
SELECT pdb_cypher('MATCH (n:CacheTest) WHERE n.age > 28 RETURN n.name ORDER BY n.name');

-- Same structure with variable name 'p' — should produce same results
SELECT pdb_cypher('MATCH (p:CacheTest) WHERE p.age > 28 RETURN p.name ORDER BY p.name');

-- Same structure with variable name 'person' — should produce same results
SELECT pdb_cypher('MATCH (person:CacheTest) WHERE person.age > 28 RETURN person.name ORDER BY person.name');

-- ============================================================================
-- Section 2: Verify column names are correctly remapped
-- ============================================================================

-- Column name should be "n.name" for first query
SELECT pdb_cypher('MATCH (n:CacheTest) RETURN n.name ORDER BY n.name LIMIT 1');

-- Column name should be "x.name" for second query, NOT "n.name"
SELECT pdb_cypher('MATCH (x:CacheTest) RETURN x.name ORDER BY x.name LIMIT 1');

-- ============================================================================
-- Section 3: Cache stats — structural hits should increment hit counter
-- ============================================================================

-- Clear the cache first
SELECT pdb_cypher_cache_clear();

-- First query: cache miss (parse + plan)
SELECT pdb_cypher('MATCH (a:CacheTest) RETURN a.name ORDER BY a.name');

-- Same text: exact cache hit
SELECT pdb_cypher('MATCH (a:CacheTest) RETURN a.name ORDER BY a.name');

-- Different variable: structural cache hit
SELECT pdb_cypher('MATCH (b:CacheTest) RETURN b.name ORDER BY b.name');

-- Check cache stats — should show hits > 0
SELECT pdb_cypher_cache_stats() -> 'hits' AS cache_hits_after_queries;

-- ============================================================================
-- Section 4: ANALYZE GRAPH command
-- ============================================================================

-- ANALYZE GRAPH should succeed and return status
SELECT pdb_cypher('ANALYZE GRAPH');

-- After ANALYZE GRAPH, cache should be flushed — next query is a miss
SELECT pdb_cypher('MATCH (n:CacheTest) RETURN n.name ORDER BY n.name');

-- Check cache stats — should show 0 hits after flush
SELECT pdb_cypher_cache_stats() -> 'hits' AS cache_hits_after_analyze;

-- ============================================================================
-- Section 5: Multi-variable structural matching
-- ============================================================================

-- Two-variable pattern with names a,b
SELECT pdb_cypher('
  MATCH (a:CacheTest)-[]->(b:CacheTest)
  RETURN a.name, b.name
');

-- Same pattern with names x,y — should structurally match
SELECT pdb_cypher('
  MATCH (x:CacheTest)-[]->(y:CacheTest)
  RETURN x.name, y.name
');

-- ============================================================================
-- Section 6: case-insensitive ANALYZE GRAPH parsing
-- ============================================================================

SELECT pdb_cypher('analyze graph');

-- plan_cache_status introspection
SELECT jsonb_typeof(pdb_plan_cache_status()) AS status_type;
SELECT pdb_plan_cache_status() ? 'cypher_cache' AS has_cypher_cache;
-- The status reports the cache's own figures.  The flush above left no
-- hits; one statement run twice is a miss, then a hit.  (A flush from
-- inside a statement, as ANALYZE GRAPH's is, leaves the entries in place,
-- stale, so the entry count is compared with the cache's, not pinned.)
SELECT (pdb_plan_cache_status()->'cypher_cache'->>'hits')::int AS hits_after_flush;
SELECT pdb_cypher('MATCH (n:CacheTest) RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (n:CacheTest) RETURN count(n) AS c');
SELECT (s->>'hits')::int AS hits,
       (s->>'hits')::int = (c->>'hits')::int
         AND (s->>'misses')::int = (c->>'misses')::int
         AND (s->>'entries')::int = (c->>'entries')::int AS matches_cache_stats,
       round((s->>'hit_rate')::numeric, 6)
         = round((s->>'hits')::numeric / ((s->>'hits')::int + (s->>'misses')::int), 6)
         AS hit_rate_is_hits_over_lookups
FROM (SELECT pdb_plan_cache_status()->'cypher_cache' AS s,
             pdb_cypher_cache_stats() AS c) AS t;

-- ==============================================================================
-- Query cache functions
-- ==============================================================================

-- ==============================================================================
-- Key-value cache functions
-- ==============================================================================
SELECT pdb_cache_set('test_key', '{"val": 42}'::jsonb, 3600) AS cache_set_ok;
SELECT pdb_cache_get('test_key') IS NOT NULL AS cache_get_ok;
SELECT pdb_cache_clear() AS cache_cleared;
SELECT pdb_cache_get('test_key') IS NULL AS cache_cleared_ok;

-- ====================================================================
-- Plan cache stability: a repeated statement and a structurally
-- equivalent one both reuse the cached plan.
-- ====================================================================

-- Setup: Cache692 nodes
SELECT pdb_cypher('CREATE (a:Cache692 {name: "Alice", score: 95})');
SELECT pdb_cypher('CREATE (b:Cache692 {name: "Bob", score: 88})');

-- Clear cache
SELECT pdb_cypher_cache_clear();

-- First execution: cache miss
SELECT pdb_cypher('MATCH (n:Cache692) WHERE n.score > 90 RETURN n.name ORDER BY n.name');

-- Second execution: should use cached plan
SELECT pdb_cypher('MATCH (n:Cache692) WHERE n.score > 90 RETURN n.name ORDER BY n.name');

-- Different variable name: structural cache hit
SELECT pdb_cypher('MATCH (p:Cache692) WHERE p.score > 90 RETURN p.name ORDER BY p.name');

-- Cache stats should show hits
SELECT pdb_cypher_cache_stats() -> 'hits' AS cache_hits;

-- Cleanup: Cache692 nodes
SELECT pdb_cypher('MATCH (n:Cache692) DELETE n');

-- ====================================================================
-- Query plan cache invalidation: clearing the cache, its statistics,
-- ANALYZE GRAPH flushing it, and pdb_plan_cache_status().
-- ====================================================================

-- Cache clear
SELECT pdb_cypher_cache_clear();

-- Run several queries to populate cache.  ORDER BY makes the LIMIT 1
-- result deterministic whatever order the heap returns the rows in.
SELECT pdb_cypher('MATCH (n:CacheTest) RETURN n.name ORDER BY n.name LIMIT 1');
SELECT pdb_cypher('MATCH (n:CacheTest) WHERE n.age > 20 RETURN n.name ORDER BY n.name LIMIT 1');
SELECT pdb_cypher('MATCH (n:CacheTest) RETURN count(n)');

-- The cleared cache holds one entry for each of the three statements
SELECT (pdb_cypher_cache_stats() -> 'entries')::int AS entries;

-- ANALYZE GRAPH flushes cache
SELECT pdb_cypher('ANALYZE GRAPH');

-- After flush, cache should reset
SELECT (pdb_cypher_cache_stats() -> 'hits')::int AS hits_after_flush;

-- pdb_plan_cache_status returns status
SELECT jsonb_typeof(pdb_plan_cache_status()) = 'object' AS status_is_object;

-- ============================================================================
-- A structural hit answers the new statement's column names
-- ============================================================================
-- Two statements that differ only in their variable names share one plan.
-- The second, run after the first in one session, must answer the column
-- names it answers alone: an explicit alias that equals the other
-- statement's variable is no variable, an expression's text holds its
-- variables anywhere, and an aggregating RETURN, a DISTINCT, RETURN * and
-- a YIELD name theirs too.  Each pair in both orders; `hit` shows the
-- second statement did reuse the first one's plan (the YIELD and the
-- UNWIND pairs fingerprint apart: their names must hold without one).
SELECT pdb_cypher('CREATE (:W321 {k: 5})') IS NOT NULL AS w321_fixture;
CREATE FUNCTION pg_temp.w321_cols(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(k, ',' ORDER BY k), '-')
     FROM (SELECT DISTINCT jsonb_object_keys(r) k FROM pdb_cypher(q) r) s $$;
CREATE TEMP TABLE w321_pair (n int, a text, b text);
INSERT INTO w321_pair VALUES
 (1, 'MATCH (p:W321) RETURN p.k AS p', 'MATCH (q:W321) RETURN q.k AS p'),
 (2, 'MATCH (p:W321) RETURN p.k AS q', 'MATCH (q:W321) RETURN q.k AS q'),
 (3, 'MATCH (p:W321) RETURN count(p)', 'MATCH (q:W321) RETURN count(q)'),
 (4, 'MATCH (p:W321) RETURN toString(p.k)', 'MATCH (q:W321) RETURN toString(q.k)'),
 (5, 'MATCH (p:W321) RETURN p.k, count(*)', 'MATCH (q:W321) RETURN q.k, count(*)'),
 (6, 'MATCH (p:W321) RETURN p.k AS q, count(*) AS p', 'MATCH (q:W321) RETURN q.k AS q, count(*) AS p'),
 (7, 'MATCH (p:W321) RETURN *', 'MATCH (q:W321) RETURN *'),
 (8, 'MATCH (p:W321) RETURN p {.k} AS p', 'MATCH (q:W321) RETURN q {.k} AS p'),
 (9, 'MATCH (p:W321) WITH p, p.k AS k RETURN k AS p', 'MATCH (q:W321) WITH q, q.k AS k RETURN k AS p'),
 (10, 'MATCH (p:W321) RETURN p.k AS `p.k`', 'MATCH (q:W321) RETURN q.k AS `p.k`'),
 (11, 'MATCH (p:W321) RETURN DISTINCT p.k AS p', 'MATCH (q:W321) RETURN DISTINCT q.k AS p'),
 (12, 'MATCH (p:W321) RETURN p.k + 1', 'MATCH (q:W321) RETURN q.k + 1'),
 (13, 'MATCH (p:W321) RETURN p, p.k', 'MATCH (q:W321) RETURN q, q.k'),
 (14, 'CALL db.labels() YIELD label AS p RETURN p', 'CALL db.labels() YIELD label AS q RETURN q'),
 (15, 'UNWIND [1] AS p RETURN p, p AS q', 'UNWIND [1] AS q RETURN q, q AS p'),
 (16, 'MATCH (p:W321) RETURN p.k AS p UNION MATCH (p:W321) RETURN p.k AS p',
      'MATCH (q:W321) RETURN q.k AS p UNION MATCH (q:W321) RETURN q.k AS p');
CREATE TEMP TABLE w321_run (n int, dir text, insession text, hit bool, alone text);
DO $$
DECLARE
  r record;
  first text;
  second text;
  d int;
  h0 int;
BEGIN
  FOR r IN SELECT * FROM w321_pair ORDER BY n LOOP
    FOR d IN 1..2 LOOP
      first := CASE d WHEN 1 THEN r.a ELSE r.b END;
      second := CASE d WHEN 1 THEN r.b ELSE r.a END;
      PERFORM pdb_cypher_cache_clear();
      PERFORM count(*) FROM pdb_cypher(first);
      h0 := (pdb_cypher_cache_stats() ->> 'hits')::int;
      INSERT INTO w321_run VALUES (r.n, CASE d WHEN 1 THEN 'a, b' ELSE 'b, a' END,
                                   pg_temp.w321_cols(second),
                                   (pdb_cypher_cache_stats() ->> 'hits')::int > h0, NULL);
      PERFORM pdb_cypher_cache_clear();
      UPDATE w321_run SET alone = pg_temp.w321_cols(second)
       WHERE n = r.n AND dir = CASE d WHEN 1 THEN 'a, b' ELSE 'b, a' END;
    END LOOP;
  END LOOP;
END $$;
SELECT n, dir, hit, insession = alone AS w321_own_names, insession
FROM w321_run ORDER BY n, dir;
DROP TABLE w321_pair, w321_run;
SELECT pdb_cypher('MATCH (n:W321) DETACH DELETE n') IS NOT NULL AS w321_cleanup;

-- ============================================================================
-- Planning statistics: read when a plan needs them, gone once it is planned
-- ============================================================================
-- The estimator reads the count store when it reaches a label scan or an
-- expansion, so a plan of writes alone (a CREATE, a MERGE) reads none of
-- it.  The count tables it builds belong to the statement's planning: none
-- is left in the backend after it.  The count store's pending changes are
-- compacted first, so the CREATE's statement has none to fold and reads
-- the count tables only if its plan needs them; the probe is the count
-- store's table scans in this transaction, before and after.
DO $$ BEGIN PERFORM pdb_count_store_compact(); END $$;
SELECT pdb_cypher_cache_clear();
CREATE TEMP VIEW v459_count_reads AS
  SELECT COALESCE(sum(seq_scan + COALESCE(idx_scan, 0)), 0) AS n
    FROM pg_stat_xact_user_tables
   WHERE relid IN ('plexaridb.pdb_label_count_base'::regclass,
                   'plexaridb.pdb_triple_count_base'::regclass);
BEGIN;
SELECT n AS v459_reads0 FROM v459_count_reads \gset
SELECT count(*) AS v459_created FROM pdb_cypher('CREATE (:V459Plan {id: 1})');
SELECT n = :v459_reads0 AS create_reads_no_counts FROM v459_count_reads;
SELECT count(*) AS v459_matched
  FROM pdb_cypher('MATCH (n:V459Plan) RETURN n.id ORDER BY n.id LIMIT 1');
SELECT n > :v459_reads0 AS label_scan_reads_counts FROM v459_count_reads;
COMMIT;
DROP VIEW v459_count_reads;
DO $$
BEGIN
  FOR i IN 1..20 LOOP
    PERFORM pdb_cypher_cache_clear();
    PERFORM count(*) FROM pdb_cypher('MATCH (n:V459Plan) RETURN n.id ORDER BY n.id LIMIT 1');
  END LOOP;
END $$;
SELECT count(*) AS planner_count_tables_left
  FROM pg_backend_memory_contexts WHERE name LIKE 'Planner%Counts';
SELECT count(*) AS v459_cleanup FROM pdb_cypher('MATCH (n:V459Plan) DETACH DELETE n');

-- With the plan cache off, the plan a call builds goes with the call: a
-- statement of many calls holds one plan context at a time, and a PL/pgSQL
-- loop holds none between its statements.  Read from the backend's own
-- list of memory contexts; the probe names the row so it runs per call.
SET plexaridb.cypher_plan_cache_size = 0;
SELECT pdb_cypher_cache_clear();
SELECT max(c) AS plan_contexts_at_once FROM (
  SELECT (SELECT count(*) FROM pg_backend_memory_contexts
           WHERE name = 'CypherPlanCache' AND g.g = g.g AND r IS NOT NULL) AS c
    FROM generate_series(1, 200) g,
         LATERAL pdb_cypher('RETURN ' || g || ' AS x') r) s;
CREATE TEMP TABLE w648_loop (n int);
DO $$
BEGIN
  FOR i IN 1..200 LOOP
    PERFORM count(*) FROM pdb_cypher('RETURN ' || i || ' AS x');
    INSERT INTO w648_loop
      SELECT count(*) FROM pg_backend_memory_contexts WHERE name = 'CypherPlanCache';
  END LOOP;
END $$;
SELECT max(n) AS plan_contexts_between_statements FROM w648_loop;
DROP TABLE w648_loop;
RESET plexaridb.cypher_plan_cache_size;

-- Statements that differ only in what the plan cache's key leaves out
-- would share a plan in one session, the second answering the first one's
-- question.  An integer literal too large for 64 bits is refused even
-- after the same number written as a float was planned and kept, and a
-- cast keeps its own target type after another cast of the same value.
SELECT pdb_cypher_cache_clear();
\set VERBOSITY terse
SELECT * FROM pdb_cypher('RETURN 9223372036854775808.0 AS x');
SELECT * FROM pdb_cypher('RETURN 9223372036854775808 AS x');
SELECT * FROM pdb_cypher('RETURN 0x8000000000000000 AS x');
\set VERBOSITY default
SELECT * FROM pdb_cypher('RETURN ''12''::int AS x');
SELECT * FROM pdb_cypher('RETURN ''12''::text AS x');
-- A negative literal folds to INT64_MIN only when written as an integer:
-- -9223372036854775808.0 is a Float, so subtracting one is float
-- arithmetic, while the integer INT64_MIN minus one overflows.  Each runs
-- after the other in this session, so neither takes the other's plan.
SELECT * FROM pdb_cypher('RETURN toFloat(-9223372036854775808.0) = -9223372036854775808.0 AS float_kept,
                                 -9223372036854775808 = -9223372036854775807 - 1 AS int_min');
SELECT (r->>'f')::float8 < 0 AS float_arithmetic
  FROM pdb_cypher('RETURN -9223372036854775808.0 - 1 AS f') AS r;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('RETURN -9223372036854775808 - 1 AS i');
\set VERBOSITY default
SELECT (r->>'f')::float8 < 0 AS float_arithmetic_again
  FROM pdb_cypher('RETURN -9223372036854775808.0 - 1 AS f') AS r;

-- ============================================================================
-- A declared variable and count(*) keep their own plan
-- ============================================================================
-- A RETURN or WITH item's alias and a CALL's YIELD name declare a
-- variable, and a later reference names it; count(*) counts rows, not a
-- variable.  Each pair runs in this one session, the second after the
-- first, in both orders, and the second must answer as it does alone:
-- had the key numbered references by first use, `RETURN a` would take
-- the plan of `RETURN b`, and count(v) the plan of count(*).  A pattern
-- and a label write name such a variable too: `MATCH (a)` and `SET a:L`
-- after `WITH n AS a, m AS b` must not key as the same with b.
SELECT pdb_cypher('CREATE (:K599P {id: 1})-[:K599Q]->(:K599P {id: 3}),
                          (:K599P {id: 2})-[:K599Q]->(:K599P {id: 4})') IS NOT NULL AS k599_pairs_fixture;
CREATE FUNCTION plexaridb.k599_rows(a bigint[]) RETURNS TABLE(v bigint)
    LANGUAGE sql AS $$ SELECT unnest(a) $$;
CREATE FUNCTION plexaridb.k599_two() RETURNS TABLE(a bigint, b bigint)
    LANGUAGE sql AS $$ SELECT 1::bigint, 2::bigint $$;
CREATE TEMP TABLE k599_pair (n int, a text, b text);
INSERT INTO k599_pair VALUES
 (1, 'WITH 1 AS a, 2 AS b RETURN a AS r', 'WITH 1 AS a, 2 AS b RETURN b AS r'),
 (2, 'WITH 1 AS a, 2 AS b RETURN a + 0 AS r', 'WITH 1 AS a, 2 AS b RETURN b + 0 AS r'),
 (3, 'UNWIND [5] AS u WITH u AS a, u + 1 AS b RETURN a AS r', 'UNWIND [5] AS u WITH u AS a, u + 1 AS b RETURN b AS r'),
 (4, 'CALL k599_two() YIELD a, b RETURN a AS r', 'CALL k599_two() YIELD a, b RETURN b AS r'),
 (5, 'CALL k599_two() YIELD a AS p, b AS q RETURN p AS r', 'CALL k599_two() YIELD a AS p, b AS q RETURN q AS r'),
 (6, 'CALL k599_rows("{1,NULL,3}") YIELD v RETURN count(*) AS c', 'CALL k599_rows("{1,NULL,3}") YIELD v RETURN count(v) AS c'),
 (7, 'UNWIND [1, null, 3] AS u WITH u AS v RETURN count(*) AS c', 'UNWIND [1, null, 3] AS u WITH u AS v RETURN count(v) AS c'),
 (8, 'WITH 1 AS a RETURN a AS r UNION WITH 2 AS a RETURN a AS r', 'WITH 1 AS a RETURN a AS r UNION WITH 2 AS b RETURN b AS r'),
 (9, 'MATCH (n:K599P {id: 1}), (m:K599P {id: 2}) WITH n AS a, m AS b MATCH (a)-[:K599Q]->(c) RETURN c.id AS r',
     'MATCH (n:K599P {id: 1}), (m:K599P {id: 2}) WITH n AS a, m AS b MATCH (b)-[:K599Q]->(c) RETURN c.id AS r'),
 (10, 'MATCH (:K599P {id: 1})-[e:K599Q]->(), (:K599P {id: 2})-[f:K599Q]->() WITH e AS a, f AS b MATCH ()-[a]->(c) RETURN c.id AS r',
      'MATCH (:K599P {id: 1})-[e:K599Q]->(), (:K599P {id: 2})-[f:K599Q]->() WITH e AS a, f AS b MATCH ()-[b]->(c) RETURN c.id AS r'),
 (11, 'MATCH (n:K599P {id: 1}), (m:K599P {id: 2}) WITH n AS a, m AS b SET a:K599L WITH 1 AS z MATCH (x:K599L) REMOVE x:K599L RETURN x.id AS r',
      'MATCH (n:K599P {id: 1}), (m:K599P {id: 2}) WITH n AS a, m AS b SET b:K599L WITH 1 AS z MATCH (x:K599L) REMOVE x:K599L RETURN x.id AS r'),
 (12, 'MATCH (n:K599P {id: 1}), (m:K599P {id: 2}) SET n:K599L, m:K599L WITH n AS a, m AS b REMOVE a:K599L WITH 1 AS z MATCH (x:K599L) REMOVE x:K599L RETURN x.id AS r',
      'MATCH (n:K599P {id: 1}), (m:K599P {id: 2}) SET n:K599L, m:K599L WITH n AS a, m AS b REMOVE b:K599L WITH 1 AS z MATCH (x:K599L) REMOVE x:K599L RETURN x.id AS r');
CREATE TEMP TABLE k599_run (n int, dir text, insession text, alone text);
DO $$
DECLARE
  r record;
  first text;
  second text;
  d int;
BEGIN
  FOR r IN SELECT * FROM k599_pair ORDER BY n LOOP
    FOR d IN 1..2 LOOP
      first := CASE d WHEN 1 THEN r.a ELSE r.b END;
      second := CASE d WHEN 1 THEN r.b ELSE r.a END;
      PERFORM pdb_cypher_cache_clear();
      PERFORM count(*) FROM pdb_cypher(first);
      INSERT INTO k599_run VALUES (r.n, CASE d WHEN 1 THEN 'a, b' ELSE 'b, a' END,
        (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM pdb_cypher(second) x), NULL);
      PERFORM pdb_cypher_cache_clear();
      UPDATE k599_run SET alone =
        (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM pdb_cypher(second) x)
       WHERE n = r.n AND dir = CASE d WHEN 1 THEN 'a, b' ELSE 'b, a' END;
    END LOOP;
  END LOOP;
END $$;
SELECT n, dir, insession, alone, insession = alone AS same FROM k599_run ORDER BY n, dir;
DROP TABLE k599_pair, k599_run;
DROP FUNCTION plexaridb.k599_rows(bigint[]), plexaridb.k599_two();

-- ============================================================================
-- The expand cache compares the names it inlines
-- ============================================================================
-- The expand plan cache found an entry by hashes of the relationship types
-- and destination labels, and an XOR of name hashes cancels a repeated
-- name: [:K599A|K599A] and [:K599B|K599B] had one key, and the second
-- returned the first one's relationships.  With the store's paths off the
-- hop runs as SQL, through the cache (expand_force_path at its default,
-- auto); the pair runs in both orders in this one session.
SELECT pdb_cypher('CREATE (a:K599N {id: 1}), (b:K599N {id: 2}), (c:K599N {id: 3}),
                          (a)-[:K599A]->(b), (a)-[:K599B]->(c)') IS NOT NULL AS k599_fixture;
SET plexaridb.expand_csr_topology = off;
SET plexaridb.exec_native_chain = off;
SET plexaridb.expand_gai = off;
SET plexaridb.scan_expand_fusion = off;
SET plexaridb.anchored_expand_sql = off;
SET plexaridb.expand_use_graph_reader = 'sql';
SHOW plexaridb.expand_force_path;
SELECT pdb_expand_cache_clear() IS NOT NULL AS cleared;
SELECT r->>'id' AS a_first FROM pdb_cypher('MATCH (x:K599N)-[:K599A|K599A]->(y) RETURN y.id AS id') r;
SELECT r->>'id' AS b_second FROM pdb_cypher('MATCH (x:K599N)-[:K599B|K599B]->(y) RETURN y.id AS id') r;
SELECT pdb_expand_cache_clear() IS NOT NULL AS cleared;
SELECT r->>'id' AS b_first FROM pdb_cypher('MATCH (x:K599N)-[:K599B|K599B]->(y) RETURN y.id AS id') r;
SELECT r->>'id' AS a_second FROM pdb_cypher('MATCH (x:K599N)-[:K599A|K599A]->(y) RETURN y.id AS id') r;
-- Both statements went through the cache: a build for each.
SELECT (pdb_expand_cache_stats() ->> 'builds')::int >= 2 AS cached_builds;

-- ============================================================================
-- One statement text under two scopes in one session
-- ============================================================================
-- The plan caches keep the session's scope with each entry and compare it
-- whole on a hit.  The same Cypher text runs under one tenant, then
-- another, then the first again, then under two access-control
-- predicates, in this one session, through the plan cache and (with the
-- store's paths still off) the expand cache: each sees only its own rows.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (995901, 'K599T', ARRAY['K599T'], '{"id": 1, "tenant_id": "k599_a"}'),
    (995902, 'K599T', ARRAY['K599T'], '{"id": 2, "tenant_id": "k599_b"}'),
    (995903, 'K599U', ARRAY['K599U'], '{"id": 3, "tenant_id": "k599_a"}'),
    (995904, 'K599U', ARRAY['K599U'], '{"id": 4, "tenant_id": "k599_b"}');
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
    (995901, 995903, 'K599S'), (995902, 995904, 'K599S');
SET plexaridb.tenant_id = 'k599_a';
SELECT string_agg(r::text, ',') AS tenant_a FROM pdb_cypher('MATCH (t:K599T)-[:K599S]->(u) RETURN t.id AS t, u.id AS u') r;
SET plexaridb.tenant_id = 'k599_b';
SELECT string_agg(r::text, ',') AS tenant_b FROM pdb_cypher('MATCH (t:K599T)-[:K599S]->(u) RETURN t.id AS t, u.id AS u') r;
SET plexaridb.tenant_id = 'k599_a';
SELECT string_agg(r::text, ',') AS tenant_a_again FROM pdb_cypher('MATCH (t:K599T)-[:K599S]->(u) RETURN t.id AS t, u.id AS u') r;
RESET plexaridb.tenant_id;
SET plexaridb.acl_node_predicate = $$(properties->>'id')::int IN (1, 3)$$;
SELECT string_agg(r::text, ',') AS acl_one_three FROM pdb_cypher('MATCH (t:K599T)-[:K599S]->(u) RETURN t.id AS t, u.id AS u') r;
SET plexaridb.acl_node_predicate = $$(properties->>'id')::int IN (2, 4)$$;
SELECT string_agg(r::text, ',') AS acl_two_four FROM pdb_cypher('MATCH (t:K599T)-[:K599S]->(u) RETURN t.id AS t, u.id AS u') r;
RESET plexaridb.acl_node_predicate;
SELECT string_agg(r::text, ',' ORDER BY r::text) AS unscoped FROM pdb_cypher('MATCH (t:K599T)-[:K599S]->(u) RETURN t.id AS t, u.id AS u') r;
-- The text was planned once per scope and reused within one: the cache
-- answered hits, so the scopes above were told apart by the key.
SELECT (s ->> 'hits')::int > 0 AS plan_cache_hit FROM pdb_cypher_cache_stats() s;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.exec_native_chain;
RESET plexaridb.expand_gai;
RESET plexaridb.scan_expand_fusion;
RESET plexaridb.anchored_expand_sql;
RESET plexaridb.expand_use_graph_reader;

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_cypher('MATCH (n:CacheTest) DETACH DELETE n');
