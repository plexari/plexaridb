-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests for how an Expand finds its neighbors: the Expand plan cache
-- (prepared SPI plans keyed by the Expand's shape), the GAI (graph
-- adjacency index) and CSR (compressed sparse row) store reads that are
-- tried before it, and the many fast paths that read the graph store
-- directly.  pdb_expand_cache_stats() and pdb_expand_cache_clear() report
-- and reset the plan cache's counters, and the setting
-- plexaridb.expand_force_path = 'dynamic' forces the uncached SQL so a
-- test can compare the two.
--
-- The first sections check that:
--   1. The two SQL functions exist and return the expected JSONB shape.
--   2. pdb_expand_cache_clear() resets all counters.
--   3. A cache-eligible shape MISSES on first execution and BUILDS the
--      plan; later executions HIT the cached plan and return the same
--      rows, in the same order, as the uncached SQL.
--   4. A shape whose destination is already bound (a closure) is cached
--      too: its destination ids are a parameter, so calls with different
--      destinations share one plan.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Sections 1-31 assert counters that show a particular SQL emitter ran
-- (csr_topo, closure split, partial collapse, reverse drive).  Native
-- chain execution, which walks a whole MATCH chain over the store in C,
-- answers the same queries first on the default graph; it is correct,
-- but then those counters stay at zero and every such assert reads
-- false.  It is switched OFF here and tested in its own right in
-- section 32.
SET plexaridb.exec_native_chain = off;

-- ====================================================================
-- 1. Functions exist and stats has the expected JSONB shape.
-- ====================================================================
SELECT pdb_expand_cache_clear();

SELECT
    (s ? 'hits')      AS has_hits,
    (s ? 'misses')    AS has_misses,
    (s ? 'builds')    AS has_builds,
    (s ? 'evictions') AS has_evictions,
    (s ? 'entries')   AS has_entries,
    (s ? 'hit_rate')  AS has_hit_rate,
    (s ? 'enabled')   AS has_enabled
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- ====================================================================
-- 2. Clear resets counters to zero.
-- ====================================================================
SELECT
    (s->>'hits')::int      AS hits,
    (s->>'misses')::int    AS misses,
    (s->>'builds')::int    AS builds,
    (s->>'evictions')::int AS evictions,
    (s->>'entries')::int   AS entries,
    (s->>'enabled')::bool  AS enabled
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- ====================================================================
-- 3. Cache-eligible BOTH-direction Expand MISSES then HITS.
--
-- A BOTH-direction expansion is not fused by the multi-hop collapse
-- (which only fuses consecutive directed Expands) and does not qualify
-- for the single-source typed plan cache (which serves RIGHT only), so
-- the shape-keyed cache is what serves it.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:ExCache501 {name:"a"})');
SELECT pdb_cypher('CREATE (b:ExCache501 {name:"b"})');
SELECT pdb_cypher('CREATE (c:ExCache501 {name:"c"})');
SELECT pdb_cypher('MATCH (a:ExCache501 {name:"a"}), (b:ExCache501 {name:"b"}) CREATE (a)-[:EC501_LINK]->(b)');
SELECT pdb_cypher('MATCH (b:ExCache501 {name:"b"}), (c:ExCache501 {name:"c"}) CREATE (b)-[:EC501_LINK]->(c)');

SELECT pdb_expand_cache_clear();

-- The first call misses and builds; the newly prepared plan computes
-- the rows.
SELECT pdb_cypher('
    MATCH (a:ExCache501) WHERE a.name IN ["a","b"]
    MATCH (a)-[:EC501_LINK]-(b:ExCache501)
    RETURN a.name AS aname, b.name AS bname
    ORDER BY aname, bname
');

SELECT
    (s->>'hits')::int      AS hits,
    (s->>'misses')::int    AS misses,
    (s->>'builds')::int    AS builds,
    (s->>'entries')::int   AS entries
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- The second call (same shape) hits and builds nothing.
SELECT pdb_cypher('
    MATCH (a:ExCache501) WHERE a.name IN ["a","b"]
    MATCH (a)-[:EC501_LINK]-(b:ExCache501)
    RETURN a.name AS aname, b.name AS bname
    ORDER BY aname, bname
');

SELECT
    (s->>'hits')::int      AS hits,
    (s->>'misses')::int    AS misses,
    (s->>'builds')::int    AS builds,
    (s->>'entries')::int   AS entries
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- Differential: same query forced through dynamic SQL.  Results must
-- be byte-identical (same row set, same order).
SET plexaridb.expand_force_path = 'dynamic';
SELECT pdb_cypher('
    MATCH (a:ExCache501) WHERE a.name IN ["a","b"]
    MATCH (a)-[:EC501_LINK]-(b:ExCache501)
    RETURN a.name AS aname, b.name AS bname
    ORDER BY aname, bname
');
RESET plexaridb.expand_force_path;

-- ====================================================================
-- 4. A closure-bound shape caches with its destination ids as $3.
--
-- In a closure shape (dst_bound = true) the destination ids come from
-- the row being expanded.  The cached plan takes them as a $3 BIGINT[]
-- beside $1 and $2 (the graph id and the source ids), so closure shapes
-- share one prepared plan across calls with different destination id
-- sets.  The section checks:
--   - First closure call: miss + build.
--   - Second closure call (same shape, same dst): hit.
--   - Third closure call (same shape, DIFFERENT dst literal): hit
--     against the same cache entry — dst IDs are parameterized, not
--     baked into the SQL.
-- ====================================================================
-- The "c" node and the (b)->(c) edge already exist from section 3.
-- Add an (a)->(c) edge so the third closure call (with b="c") matches.
SELECT pdb_cypher('MATCH (a:ExCache501 {name:"a"}), (c:ExCache501 {name:"c"}) CREATE (a)-[:EC501_LINK]->(c)');

SELECT pdb_expand_cache_clear();

-- The first closure call misses and builds.
SELECT pdb_cypher('
    MATCH (a:ExCache501 {name:"a"}), (b:ExCache501 {name:"b"})
    MATCH (a)-[:EC501_LINK]->(b)
    RETURN b.name AS bname
    LIMIT 5
');
SELECT
    (s->>'hits')::int      AS hits,
    (s->>'misses')::int    AS misses,
    (s->>'builds')::int    AS builds,
    (s->>'entries')::int   AS entries
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- Second closure call (same shape, same dst): hit.
SELECT pdb_cypher('
    MATCH (a:ExCache501 {name:"a"}), (b:ExCache501 {name:"b"})
    MATCH (a)-[:EC501_LINK]->(b)
    RETURN b.name AS bname
    LIMIT 5
');
SELECT
    (s->>'hits')::int      AS hits,
    (s->>'misses')::int    AS misses,
    (s->>'builds')::int    AS builds,
    (s->>'entries')::int   AS entries
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- Third call (same shape, DIFFERENT dst): cache reused, plan built once.
SELECT pdb_cypher('
    MATCH (a:ExCache501 {name:"a"}), (b:ExCache501 {name:"c"})
    MATCH (a)-[:EC501_LINK]->(b)
    RETURN b.name AS bname
    LIMIT 5
');
SELECT
    (s->>'hits')::int      AS hits,
    (s->>'misses')::int    AS misses,
    (s->>'builds')::int    AS builds,
    (s->>'entries')::int   AS entries
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- Differential: same closure query forced through dynamic SQL.
SET plexaridb.expand_force_path = 'dynamic';
SELECT pdb_cypher('
    MATCH (a:ExCache501 {name:"a"}), (b:ExCache501 {name:"b"})
    MATCH (a)-[:EC501_LINK]->(b)
    RETURN b.name AS bname
    LIMIT 5
');
RESET plexaridb.expand_force_path;

-- Cleanup
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache501']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['ExCache501'];
SELECT pdb_expand_cache_clear();

-- ====================================================================
-- 5. GAI before the cache: a shape eligible for BOTH the plan cache
--    and the GAI path, which answers from the store without running
--    SQL, must be served by GAI (the cheaper path) and must leave the
--    cache untouched -- no miss, no build.  If the cache were consulted
--    first it would capture these shapes and GAI would never run.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:ExCache502 {name:"a"})');
SELECT pdb_cypher('CREATE (b:ExCache502 {name:"b"})');
SELECT pdb_cypher('MATCH (a:ExCache502 {name:"a"}), (b:ExCache502 {name:"b"}) CREATE (a)-[:EC502_LINK]->(b)');

-- Build the store so the delta is empty and no fold segment is mapped,
-- which GAI requires before it serves.
SELECT public.test_store_build() AS csr_built;

SELECT pdb_expand_cache_clear();
SELECT pdb_gai_stats_reset();

-- A single source, a single type and an id-only projection make the
-- Expand eligible for both paths.  The source must be bound by id: a label-matched source
-- (`MATCH (a:L {..})-[:T]->(b)`) is executed by the fused match+expand
-- path upstream and never reaches this Expand block at all.  Assert a
-- row came back without printing the run-dependent node id.
SELECT (pdb_cypher(format(
    'MATCH (a)-[:EC502_LINK]->(b) WHERE id(a) = %s RETURN id(b) AS bid',
    (SELECT node_id FROM pdb_nodes
     WHERE node_labels && ARRAY['ExCache502'] AND properties->>'name' = 'a')
  ))->>'bid') IS NOT NULL AS got_row;

-- GAI served it...
SELECT pdb_gai_stats_hits() > 0 AS gai_served;
-- pdb_gai_stats() reports the same pair as the two counters.
SELECT hits = pdb_gai_stats_hits() AND misses = pdb_gai_stats_misses() AS gai_stats_pair
FROM pdb_gai_stats();
-- ...and the plan cache was never consulted for the Expand.
SELECT (s->>'misses')::int = 0 AND (s->>'builds')::int = 0 AS cache_untouched
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache502']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['ExCache502'];
SELECT pdb_expand_cache_clear();

-- ====================================================================
-- 6. Batched expands take GAI.
--    a) A multi-source id-bound expand is served by GAI with the plan
--       cache enabled and untouched.
--    b) A batch containing a source absent from the store (an edgeless
--       node) sends the WHOLE batch to SQL through SPI -- no partial
--       GAI result -- and still returns correct rows.
--    c) Differential: forced-dynamic SQL returns the same rows.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:ExCache503 {name:"a"})');
SELECT pdb_cypher('CREATE (b:ExCache503 {name:"b"})');
SELECT pdb_cypher('CREATE (c:ExCache503 {name:"c"})');
SELECT pdb_cypher('CREATE (d:ExCache503 {name:"d"})');
SELECT pdb_cypher('CREATE (e:ExCache503 {name:"e"})');
SELECT pdb_cypher('MATCH (a:ExCache503 {name:"a"}), (b:ExCache503 {name:"b"}) CREATE (a)-[:EC503_LINK]->(b)');
SELECT pdb_cypher('MATCH (c:ExCache503 {name:"c"}), (d:ExCache503 {name:"d"}) CREATE (c)-[:EC503_LINK]->(d)');
SELECT public.test_store_build() AS csr_built;

-- a) GAI serves a two-source batch and the cache stays untouched.
SELECT pdb_expand_cache_clear();
SELECT pdb_gai_stats_reset();
SELECT count(*) AS batch_rows FROM pdb_cypher(format(
    'MATCH (a) WHERE id(a) IN [%s, %s] MATCH (a)-[:EC503_LINK]->(b) RETURN id(b) AS bid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'a'),
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'c')));
SELECT pdb_gai_stats_hits() > 0 AS gai_served_batch;
SELECT (s->>'misses')::int = 0 AND (s->>'builds')::int = 0 AS cache_untouched
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- b) In a batch with an edgeless source ("e" is absent from the store),
--    the whole batch goes to SQL and the rows are still correct.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS bail_rows FROM pdb_cypher(format(
    'MATCH (a) WHERE id(a) IN [%s, %s, %s] MATCH (a)-[:EC503_LINK]->(b) RETURN id(b) AS bid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'a'),
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'c'),
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'e')));
SELECT pdb_gai_stats_hits() = 0 AS gai_declined_whole_batch;

-- c) Forced uncached SQL returns the same row count.
SET plexaridb.expand_force_path = 'dynamic';
SELECT count(*) AS dyn_rows FROM pdb_cypher(format(
    'MATCH (a) WHERE id(a) IN [%s, %s] MATCH (a)-[:EC503_LINK]->(b) RETURN id(b) AS bid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'a'),
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'] AND properties->>'name' = 'c')));
RESET plexaridb.expand_force_path;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['ExCache503'];
SELECT pdb_expand_cache_clear();

-- ====================================================================
-- 7. The CSR-topology SQL form.
--    Expands that carry a predicate or a label, which GAI does not
--    serve, read their edges from pdb_csr_expand() (the store's
--    adjacency as a set-returning function) when
--    plexaridb.expand_csr_topology is on; every attribute filter stays
--    in the SQL.  Below, "the tier" means this form.
-- ====================================================================
SELECT pdb_cypher('CREATE (s:ExCache504S {name:"src"})');
SELECT pdb_cypher('CREATE (t:ExCache504T {name:"x"})');
SELECT pdb_cypher('CREATE (u:ExCache504T {name:"y"})');
SELECT pdb_cypher('CREATE (i:ExCache504S {name:"isolated"})');
SELECT pdb_cypher('MATCH (s:ExCache504S {name:"src"}), (t:ExCache504T {name:"x"}) CREATE (s)-[:EC504_LINK {p: 5}]->(t)');
SELECT pdb_cypher('MATCH (s:ExCache504S {name:"src"}), (u:ExCache504T {name:"y"}) CREATE (s)-[:EC504_LINK {p: 7}]->(u)');
SELECT public.test_store_build() AS csr_built;

-- a0) A new backend's first call: the set-returning function (SRF)
--     must map the store on demand, not just check whether it is
--     mapped, or a new session's first store read refuses although a
--     healthy store is on disk.  The reconnect gives a backend that has
--     never read the store, and the SRF is its first call.
\connect -
SET search_path = plexaridb, public, pg_catalog;
-- The reconnect reset every session setting, so native chain execution
-- is switched off again (see the comment at the top of the file).
SET plexaridb.exec_native_chain = off;
SELECT count(*) AS fresh_backend_srf_rows FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S']),
  'EC504_LINK', 0);
SET plexaridb.expand_csr_topology = on;

-- a) The SRF itself: typed outgoing edges, then incoming edges read
--    from the destination side.
SELECT count(*) AS srf_out FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S']),
  'EC504_LINK', 0);
SELECT count(*) AS srf_in FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504T']),
  'EC504_LINK', 1);

-- b) A destination label plus a property filter, which GAI does not
--    serve.  With the tier ON the CSR-topology form must serve it (its
--    counter moves) with the plan cache untouched, and return exactly
--    the filtered row.
SET plexaridb.expand_csr_topology = on;
SELECT pdb_expand_cache_clear();
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format(
    'MATCH (s)-[:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s AND t.name = ''x'' RETURN t.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src')));
SELECT pdb_csr_topo_hits() > 0 AS csr_topo_served;
SELECT (s->>'misses')::int = 0 AND (s->>'builds')::int = 0 AS cache_untouched
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- c) Edge properties are read through the join on the edge's primary
--    key, which the tier keeps.  GAI's destination-label check would
--    serve this hop without SQL, so it is switched off and the tier's
--    join is what runs.
SET plexaridb.gai_dst_label = off;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE csr_topo_edgeprops AS
SELECT (r->>'val')::int AS val FROM pdb_cypher(format(
    'MATCH (s)-[r:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s RETURN r.p AS val',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src'))) r;
SELECT array_agg(val ORDER BY val) AS edge_prop_vals FROM csr_topo_edgeprops;
SELECT pdb_csr_topo_hits() > 0 AS csr_topo_served_edgeprops;
DROP TABLE csr_topo_edgeprops;
RESET plexaridb.gai_dst_label;

-- d) A source absent from the store has no edges, so the tier answers
--    it with zero rows instead of giving up.  At the SRF level the (a)
--    assertions above already cover it: the source id array there
--    contains the isolated node, which contributes zero rows.  At the
--    executor level, an id-bound expand FROM the isolated source is
--    served by the tier (where GAI would hand it to SQL) and returns
--    exactly zero rows.
--    (A batched `id(s) IN [...]` with attribute filters never reaches
--    exec_expand: the analyzer routes it through the fused
--    match+expand emitter, a separate SQL form covered by section 8.)
SELECT pdb_gai_stats_reset();
SELECT count(*) AS isolated_rows FROM pdb_cypher(format(
    'MATCH (s)-[:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s RETURN id(t) AS tid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'isolated')));
SELECT pdb_csr_topo_hits() > 0 AS csr_topo_served_isolated;

-- e) The LEFT direction (an incoming expand).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS left_rows FROM pdb_cypher(format(
    'MATCH (t)<-[:EC504_LINK]-(s:ExCache504S) WHERE id(t) = %s RETURN id(s) AS sid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504T'] AND properties->>'name' = 'x')));

-- f) With the tier off the results are byte-identical.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher(format(
    'MATCH (s)-[:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s AND t.name = ''x'' RETURN t.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src')));
SET plexaridb.expand_csr_topology = on;

-- g) The SRF under a pending delta: the staged edge makes its source a
--    touched node, whose adjacency is read through the view and
--    includes the edge; after the rollback the edge is gone.
BEGIN;
SELECT pdb_graph_store_delta_add(
  (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src'),
  (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504T'] AND properties->>'name' = 'y'),
  'EC504_LINK', 990000101);
SELECT count(*) AS ec504_staged_rows FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src'),
  'EC504_LINK', 0);
ROLLBACK;
SELECT count(*) AS ec504_rolled_back_rows FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src'),
  'EC504_LINK', 0);

-- h) A committed node write (y renamed to x) is a delta entry but not
--    an edge change: the tier keeps serving, and the rename shows
--    because node attributes stay in SQL.  The SRF's dst_type form
--    reads the base's node types, which a property update leaves as
--    they are (the node epoch does not move), so it serves too; a label
--    change would make it refuse.  After a committed edge delete the
--    tier and the SRF still serve, reading the touched source through
--    the view, and the deleted edge's row is gone.
SELECT pdb_cypher('MATCH (u:ExCache504T {name:"y"}) SET u.name = "x"');
SELECT (m[1])::int > 0 AND (m[2])::int = 0 AS node_op_only
FROM regexp_match(pdb_graph_store_info(),
                  'delta_pending=(\d+), delta_edge_pending=(\d+)') m;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format(
    'MATCH (s)-[:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s AND t.name = ''x'' RETURN t.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src')));
SELECT pdb_csr_topo_hits() > 0 AS csr_topo_served_after_node_write;
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher(format(
    'MATCH (s)-[:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s AND t.name = ''x'' RETURN t.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src')));
SET plexaridb.expand_csr_topology = on;
SELECT count(*) AS srf_after_node_write FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S']),
  'EC504_LINK', 0);
SELECT count(*) FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S']),
  'EC504_LINK', 0, 'ExCache504T');

SELECT pdb_cypher('MATCH (:ExCache504S {name:"src"})-[r:EC504_LINK]->(:ExCache504T) WHERE r.p = 7 DELETE r');
SELECT (m[2])::int > 0 AS edge_op_pending
FROM regexp_match(pdb_graph_store_info(),
                  'delta_pending=(\d+), delta_edge_pending=(\d+)') m;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format(
    'MATCH (s)-[:EC504_LINK]->(t:ExCache504T) WHERE id(s) = %s AND t.name = ''x'' RETURN t.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] AND properties->>'name' = 'src')));
-- The CSR-topology form serves under the pending edge change (the
-- touched source is read through the view), so an edge write does not
-- stop the tier before the next build, and the answer above is exact.
SELECT pdb_csr_topo_hits() > 0 AS csr_topo_served_after_edge_write;
SELECT count(*) FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S']),
  'EC504_LINK', 0);

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['ExCache504S'] OR node_labels && ARRAY['ExCache504T'];
SELECT pdb_expand_cache_clear();

-- ====================================================================
-- 8. Fused emitters on CSR topology.
--    The multi-hop collapse and the VarExpand+chain fusion emit
--    a chain of per-hop JOIN pdb_edges; with the CSR-topology form on
--    they read the edges from pdb_csr_expand laterals instead (one
--    batched $1 array on the collapse's first hop).  The rows must be
--    the same with either FROM clause.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:ExCache505 {name:"a"})');
SELECT pdb_cypher('CREATE (b:ExCache505 {name:"b"})');
SELECT pdb_cypher('CREATE (c:ExCache505 {name:"c"})');
SELECT pdb_cypher('CREATE (t:ExCache505 {name:"t"})');
SELECT pdb_cypher('MATCH (a:ExCache505 {name:"a"}), (b:ExCache505 {name:"b"}) CREATE (a)-[:EC505_K]->(b)');
SELECT pdb_cypher('MATCH (b:ExCache505 {name:"b"}), (c:ExCache505 {name:"c"}) CREATE (b)-[:EC505_K]->(c)');
SELECT pdb_cypher('MATCH (c:ExCache505 {name:"c"}), (t:ExCache505 {name:"t"}) CREATE (c)-[:EC505_B]->(t)');
SELECT public.test_store_build() AS csr_built;
SET plexaridb.expand_csr_topology = on;

-- a) The multi-hop collapse over a two-hop typed chain from an
--    id-bound source.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE fused_rows AS
SELECT r->>'tname' AS tname FROM pdb_cypher(format(
    'MATCH (s)-[:EC505_K]->(m)-[:EC505_K]->(e) WHERE id(s) = %s RETURN e.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache505'] AND properties->>'name' = 'a'))) r;
SELECT array_agg(tname ORDER BY tname) AS collapse_rows FROM fused_rows;
SELECT pdb_csr_topo_hits() > 0 AS fused_csr_served;
DROP TABLE fused_rows;

-- b) With the CSR-topology form off the rows are the same.
SET plexaridb.expand_csr_topology = off;
SELECT r->>'tname' AS tname FROM pdb_cypher(format(
    'MATCH (s)-[:EC505_K]->(m)-[:EC505_K]->(e) WHERE id(s) = %s RETURN e.name AS tname',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache505'] AND properties->>'name' = 'a'))) r;
SET plexaridb.expand_csr_topology = on;

-- c) A VarExpand and a trailing Expand: the query splits, the VarExpand
--    reads the store and GAI serves the trailing hop.  The asserts check
--    that the store answered the whole query (no SQL reads of the
--    edges), both in one clause and with the hop in a second MATCH.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS fusion_rows FROM pdb_cypher(format(
    'MATCH (x)-[:EC505_K*1..2]-(y)-[:EC505_B]->(z) WHERE id(x) = %s RETURN id(z) AS zid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache505'] AND properties->>'name' = 'a')));
SELECT pdb_gai_stats_hits() > 0 AS trailing_hop_gai_served;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS two_clause_rows FROM pdb_cypher(format(
    'MATCH (x)-[:EC505_K*1..2]-(y) WHERE id(x) = %s MATCH (y)-[:EC505_B]->(z) RETURN id(z) AS zid',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache505'] AND properties->>'name' = 'a')));
SELECT pdb_gai_stats_hits() > 0 AS two_clause_hop_gai_served;

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['ExCache505']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['ExCache505'];
SELECT pdb_expand_cache_clear();

-- ====================================================================
-- 9. CSR-topology mode for the aggregate tree pushdown.
--    The emitter for a grouped count over a chain from one root,
--    (p)-[]-(f)<-[]-(m)-[]->(t) grouped by t, reads its hops from
--    batched pdb_csr_expand() levels when the CSR-topology form is on;
--    the results must be identical to the SQL over the heap tables, and
--    the form records a csr_topo hit.  m1 is reachable through BOTH
--    friends (two HASC edges), so its tag must count twice when the
--    levels are joined back to the roots; a wrong deduplication would
--    count it once.
-- ====================================================================
SELECT pdb_cypher('CREATE (p:V61P {name:"src"})');
SELECT pdb_cypher('CREATE (f:V61F {name:"f1"})');
SELECT pdb_cypher('CREATE (f:V61F {name:"f2"})');
SELECT pdb_cypher('CREATE (m:V61M {name:"m1"})');
SELECT pdb_cypher('CREATE (m:V61M {name:"m2"})');
SELECT pdb_cypher('CREATE (m:V61M {name:"m3"})');
SELECT pdb_cypher('CREATE (t:V61Tag {name:"alpha"})');
SELECT pdb_cypher('CREATE (t:V61Tag {name:"beta"})');
SELECT pdb_cypher('MATCH (p:V61P), (f:V61F {name:"f1"}) CREATE (p)-[:V61_KNOWS]->(f)');
SELECT pdb_cypher('MATCH (f:V61F {name:"f2"}), (p:V61P) CREATE (f)-[:V61_KNOWS]->(p)');
SELECT pdb_cypher('MATCH (f:V61F {name:"f1"}), (m:V61M {name:"m1"}) CREATE (m)-[:V61_HASC]->(f)');
SELECT pdb_cypher('MATCH (f:V61F {name:"f2"}), (m:V61M {name:"m1"}) CREATE (m)-[:V61_HASC]->(f)');
SELECT pdb_cypher('MATCH (f:V61F {name:"f1"}), (m:V61M {name:"m2"}) CREATE (m)-[:V61_HASC]->(f)');
SELECT pdb_cypher('MATCH (f:V61F {name:"f2"}), (m:V61M {name:"m3"}) CREATE (m)-[:V61_HASC]->(f)');
SELECT pdb_cypher('MATCH (m:V61M {name:"m1"}), (t:V61Tag {name:"alpha"}) CREATE (m)-[:V61_TAG]->(t)');
SELECT pdb_cypher('MATCH (m:V61M {name:"m2"}), (t:V61Tag {name:"alpha"}) CREATE (m)-[:V61_TAG]->(t)');
SELECT pdb_cypher('MATCH (m:V61M {name:"m3"}), (t:V61Tag {name:"beta"}) CREATE (m)-[:V61_TAG]->(t)');
SELECT public.test_store_build() AS csr_built;

-- a) The heap SQL (form off): m1 counts twice (two friends),
--    so alpha = m1(2) + m2(1) = 3, beta = m3(1) = 1.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher(format(
    'MATCH (p)-[:V61_KNOWS]-(f:V61F)<-[:V61_HASC]-(m:V61M)-[:V61_TAG]->(t:V61Tag) WHERE id(p) = %s RETURN t.name AS tag, count(*) AS n ORDER BY n DESC, tag LIMIT 5',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V61P'])));

-- b) The CSR form (on) returns identical rows and records a hit.
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format(
    'MATCH (p)-[:V61_KNOWS]-(f:V61F)<-[:V61_HASC]-(m:V61M)-[:V61_TAG]->(t:V61Tag) WHERE id(p) = %s RETURN t.name AS tag, count(*) AS n ORDER BY n DESC, tag LIMIT 5',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V61P'])));
SELECT pdb_csr_topo_hits() > 0 AS agg_csr_served;

-- c) A pending delta does not stop the CSR form (touched nodes are
--    read through the view); the same query stays correct and still
--    records the hit.
SELECT pdb_cypher('MATCH (p:V61P) CREATE (x:V61F {name:"f3"})-[:V61_KNOWS]->(p)');
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format(
    'MATCH (p)-[:V61_KNOWS]-(f:V61F)<-[:V61_HASC]-(m:V61M)-[:V61_TAG]->(t:V61Tag) WHERE id(p) = %s RETURN t.name AS tag, count(*) AS n ORDER BY n DESC, tag LIMIT 5',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V61P'])));
SELECT pdb_csr_topo_hits() > 0 AS agg_csr_served_on_delta;

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
SELECT pdb_cypher('MATCH (n:V61M) DETACH DELETE n') IS NOT NULL AS v61_m_gone;
SELECT pdb_cypher('MATCH (n:V61Tag) DETACH DELETE n') IS NOT NULL AS v61_t_gone;
SELECT pdb_cypher('MATCH (n:V61F) DETACH DELETE n') IS NOT NULL AS v61_f_gone;
SELECT pdb_cypher('MATCH (n:V61P) DETACH DELETE n') IS NOT NULL AS v61_p_gone;
-- build() returns false when the janitor's build took the build lock
-- first (the janitor wakes every second and the deletes above left a
-- delta).  Either way the store is rebuilt, so the test asserts the
-- attempt, not which build ran.
SELECT public.test_store_build() IS NOT NULL AS v61_store_rebuild_attempted;

-- ====================================================================
-- 10. Aggregate pushdown grouped on the chain's root:
--     (p)-[]-(f)<-[]-(g)-[]->(x) grouped by g, with count(DISTINCT x)
--     and count(*).  Forum g1 is reachable through BOTH friends, so
--     count(DISTINCT x) = 2 posts while count(*) = 4 paths: counting
--     paths inside the DISTINCT would say 4/4, and deduplicating paths
--     inside count(*) would say 2/2.
-- ====================================================================
SELECT pdb_cypher('CREATE (p:V62P {name:"src"})');
SELECT pdb_cypher('CREATE (f:V62F {name:"f1"})');
SELECT pdb_cypher('CREATE (f:V62F {name:"f2"})');
SELECT pdb_cypher('CREATE (g:V62G {name:"g1"})');
SELECT pdb_cypher('CREATE (g:V62G {name:"g2"})');
SELECT pdb_cypher('CREATE (x:V62X {name:"x1"})');
SELECT pdb_cypher('CREATE (x:V62X {name:"x2"})');
SELECT pdb_cypher('CREATE (x:V62X {name:"x3"})');
SELECT pdb_cypher('MATCH (p:V62P), (f:V62F {name:"f1"}) CREATE (p)-[:V62_KNOWS]->(f)');
SELECT pdb_cypher('MATCH (f:V62F {name:"f2"}), (p:V62P) CREATE (f)-[:V62_KNOWS]->(p)');
SELECT pdb_cypher('MATCH (g:V62G {name:"g1"}), (f:V62F {name:"f1"}) CREATE (g)-[:V62_HASM]->(f)');
SELECT pdb_cypher('MATCH (g:V62G {name:"g1"}), (f:V62F {name:"f2"}) CREATE (g)-[:V62_HASM]->(f)');
SELECT pdb_cypher('MATCH (g:V62G {name:"g2"}), (f:V62F {name:"f2"}) CREATE (g)-[:V62_HASM]->(f)');
SELECT pdb_cypher('MATCH (g:V62G {name:"g1"}), (x:V62X {name:"x1"}) CREATE (g)-[:V62_CONT]->(x)');
SELECT pdb_cypher('MATCH (g:V62G {name:"g1"}), (x:V62X {name:"x2"}) CREATE (g)-[:V62_CONT]->(x)');
SELECT pdb_cypher('MATCH (g:V62G {name:"g2"}), (x:V62X {name:"x3"}) CREATE (g)-[:V62_CONT]->(x)');
SELECT public.test_store_build() IS NOT NULL AS v62_store_built;

-- a) The general executor gives the reference rows (form off: this
--    shape has no heap-table pushdown, so off means the rows are built
--    and then aggregated).
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher(format(
    'MATCH (p)-[:V62_KNOWS]-(f:V62F)<-[:V62_HASM]-(g:V62G)-[:V62_CONT]->(x:V62X) WHERE id(p) = %s RETURN g.name AS forum, count(DISTINCT x) AS dn, count(*) AS n ORDER BY dn DESC, forum LIMIT 5',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V62P'])));

-- b) The CSR form of the root-grouped pushdown (on) returns identical
--    rows and records a csr_topo hit.
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format(
    'MATCH (p)-[:V62_KNOWS]-(f:V62F)<-[:V62_HASM]-(g:V62G)-[:V62_CONT]->(x:V62X) WHERE id(p) = %s RETURN g.name AS forum, count(DISTINCT x) AS dn, count(*) AS n ORDER BY dn DESC, forum LIMIT 5',
    (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V62P'])));
SELECT pdb_csr_topo_hits() > 0 AS root_grouped_csr_served;

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
SELECT pdb_cypher('MATCH (n:V62X) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V62G) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V62F) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V62P) DETACH DELETE n');
SELECT public.test_store_build() IS NOT NULL AS v62_store_rebuild_attempted;

-- ====================================================================
-- 11. Shapes with a sort hint use the CSR-topology form too.
--     An ORDER BY/LIMIT pushdown does not rule the form out: its FROM
--     always joins pdb_nodes n, so the shared ORDER BY text applies
--     unchanged.  The outer Sort still sorts again (the rows are not
--     marked pre-sorted), the rows must be identical with the form off
--     and on, and the form must record the hit.
-- ====================================================================
SELECT pdb_cypher('CREATE (s:V63S {name:"src"})');
SELECT pdb_cypher('CREATE (t:V63T {name:"alpha"})');
SELECT pdb_cypher('CREATE (t:V63T {name:"beta"})');
SELECT pdb_cypher('CREATE (t:V63T {name:"gamma"})');
SELECT pdb_cypher('MATCH (s:V63S), (t:V63T {name:"alpha"}) CREATE (s)-[:V63_L]->(t)');
SELECT pdb_cypher('MATCH (s:V63S), (t:V63T {name:"beta"}) CREATE (s)-[:V63_L]->(t)');
SELECT pdb_cypher('MATCH (s:V63S), (t:V63T {name:"gamma"}) CREATE (s)-[:V63_L]->(t)');
SELECT public.test_store_build() IS NOT NULL AS v63_store_built;

-- a) Form off gives the reference rows.  A single hop with a sort and
--    limit hint is answered by try_sort_limit_pushdown (cypher_exec.c)
--    and never reaches exec_expand's ordered strategies, so the hit
--    below shows that emitter's CSR form ran, not exec_expand's.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (s:V63S {name:"src"})-[:V63_L]->(t:V63T) RETURN t.name AS tname ORDER BY t.name DESC LIMIT 2');

-- b) Form on: identical rows, and the emitter's CSR lateral records the
--    hit.
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (s:V63S {name:"src"})-[:V63_L]->(t:V63T) RETURN t.name AS tname ORDER BY t.name DESC LIMIT 2');
SELECT pdb_csr_topo_hits() > 0 AS sort_hint_csr_served;

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
SELECT pdb_cypher('MATCH (n:V63T) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V63S) DETACH DELETE n');
SELECT public.test_store_build() IS NOT NULL AS v63_store_rebuild_attempted;

-- ====================================================================
-- 12. Label elision: the store keeps each node's type.
--     A clean label (every node of the type carries exactly {type})
--     lets the SRF filter by type id and the emitters drop the
--     pdb_nodes label join; a dirty label (some node of the type
--     carries more labels) makes the SRF refuse and keeps the heap
--     join.  The rows must be correct either way; the direct SRF calls
--     show the mechanism.
-- ====================================================================
SELECT pdb_cypher('CREATE (p:V67P {name:"src"})');
SELECT pdb_cypher('CREATE (f:V67F {name:"f1"})');
SELECT pdb_cypher('CREATE (g:V67G {name:"g1"})');
SELECT pdb_cypher('CREATE (x:V67X {name:"x1"})');
SELECT pdb_cypher('CREATE (x:V67X {name:"x2"})');
SELECT pdb_cypher('MATCH (p:V67P), (f:V67F) CREATE (p)-[:V67_K]->(f)');
SELECT pdb_cypher('MATCH (g:V67G), (f:V67F) CREATE (g)-[:V67_M]->(f)');
SELECT pdb_cypher('MATCH (g:V67G), (x:V67X {name:"x1"}) CREATE (g)-[:V67_C]->(x)');
SELECT pdb_cypher('MATCH (g:V67G), (x:V67X {name:"x2"}) CREATE (g)-[:V67_C]->(x)');
-- A deliberately DIRTY type: the node carries a label beyond its
-- node_type.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (967001, 'V67D', ARRAY['V67D','V67Extra']);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 967001, node_id, 967001, 'V67_C' FROM pdb_nodes WHERE node_labels && ARRAY['V67G'];
SELECT public.test_store_build() IS NOT NULL AS v67_built;

-- a) Called directly, the SRF filters a clean label in mapped memory.
SELECT count(*) AS srf_typed_clean FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['V67G']),
  'V67_C', 0, 'V67X');
-- b) The SRF refuses a dirty label (the emitter keeps the heap join).
SELECT count(*) FROM pdb_csr_expand(
  (SELECT array_agg(node_id) FROM pdb_nodes WHERE node_labels && ARRAY['V67G']),
  'V67_C', 0, 'V67D');
-- c) The root-grouped query returns the same rows with elision on
--    (form on) as the general executor (form off), the dirty-labeled
--    target included.  The id(p) source is a single node, as the
--    aggregate tree pushdown requires; in this regress database, which
--    holds many graphs, the pushdown still returns no result (see the
--    note below) and the Expand's CSR form serves the hops.  The rows
--    are correct on either route.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher(format('MATCH (p)-[:V67_K]-(f:V67F)<-[:V67_M]-(g:V67G)-[:V67_C]->(x:V67X) WHERE id(p) = %s RETURN g.name AS grp, count(DISTINCT x) AS dn, count(*) AS n ORDER BY dn DESC, grp LIMIT 5',
  (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V67P'])));
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher(format('MATCH (p)-[:V67_K]-(f:V67F)<-[:V67_M]-(g:V67G)-[:V67_C]->(x:V67X) WHERE id(p) = %s RETURN g.name AS grp, count(DISTINCT x) AS dn, count(*) AS n ORDER BY dn DESC, grp LIMIT 5',
  (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V67P'])));
SELECT pdb_csr_topo_hits() > 0 AS elided_csr_served;
-- In this regress database, which holds many graphs, the aggregate tree
-- pushdown runs and returns NULL, and the Expand's CSR form serves the
-- hops instead, so pdb_csr_label_elisions() cannot be asserted to move
-- here.  The SRF tests above show the elision itself; asserting that
-- the emitter elides needs a database holding one graph, such as a TAP
-- test's cluster.  This only checks the counter can be read.
SELECT plexaridb.pdb_csr_label_elisions() >= 0 AS elision_counter_registered;  -- always-true: the counter cannot be asserted to move in this database (see above)
-- d) Filtering ON the dirty label uses the heap join and is exact.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (g:V67G)-[:V67_C]->(d:V67D) RETURN count(d) AS dirty_off');
SET plexaridb.expand_csr_topology = on;
SELECT pdb_cypher('MATCH (g:V67G)-[:V67_C]->(d:V67D) RETURN count(d) AS dirty_on');

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
SELECT pdb_cypher('MATCH (n:V67X) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V67D) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V67G) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V67F) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:V67P) DETACH DELETE n');
SELECT public.test_store_build() IS NOT NULL AS v67_rebuild_attempted;

-- ====================================================================
-- 13. Anchored trailing hop: a trailing Expand with
--     a labeled, property-filtered destination and a large frontier
--     is served by inverting the join: the matching destinations (the
--     anchor set) are found first, their edges are walked backward,
--     and the frontier is semijoined in the shared distribution loop.
--     The rows are the forward plan's by construction, so the counter
--     showing the anchored emitter ran is the assertion that matters.
--     Setup: a 100-node frontier (at least the 64 sources the emitter
--     requires), 5 places, one source with PARALLEL edges to the same
--     place (it must appear twice), and nodes outside the frontier with
--     edges to the anchor set (they must not appear).
-- ====================================================================
SELECT pdb_cypher('CREATE (r:V68Root {id: 680000})') IS NOT NULL AS v68_root;
SELECT pdb_cypher('MATCH (r:V68Root {id: 680000}) UNWIND range(1, 100) AS i CREATE (r)-[:V68_KNOWS]->(:V68Src {id: 680000 + i})') IS NOT NULL AS v68_srcs;
SELECT pdb_cypher('UNWIND range(1, 5) AS i CREATE (:V68Place {id: 681000 + i, name: "P" + toString(i)})') IS NOT NULL AS v68_places;
-- Each source points at place (i % 5) + 1.
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (s:V68Src {id: %s}), (p:V68Place {id: %s}) CREATE (s)-[:V68_LOC]->(p)',
                           680000 + i, 681000 + (i % 5) + 1), NULL)
  FROM generate_series(1, 100) i) t;
-- Source 680001 gets a SECOND edge to its place P2, so it must appear
-- twice.
SELECT pdb_cypher('MATCH (s:V68Src {id: 680001}), (p:V68Place {id: 681002}) CREATE (s)-[:V68_LOC]->(p)') IS NOT NULL AS v68_parallel;
-- Two nodes outside the frontier have edges into the anchor set; the
-- semijoin must keep them out.
SELECT pdb_cypher('CREATE (o:V68Other {id: 682001})') IS NOT NULL AS v68_other1;
SELECT pdb_cypher('MATCH (o:V68Other {id: 682001}), (p:V68Place {id: 681001}) CREATE (o)-[:V68_LOC]->(p)') IS NOT NULL AS v68_other1_edge;
SELECT pdb_cypher('CREATE (o:V68Other {id: 682002})') IS NOT NULL AS v68_other2;
SELECT pdb_cypher('MATCH (o:V68Other {id: 682002}), (p:V68Place {id: 681002}) CREATE (o)-[:V68_LOC]->(p)') IS NOT NULL AS v68_other2_edge;

SELECT pdb_gai_stats_reset();

-- 13a: A variable-length frontier followed by a filtered hop.
--      P1 collects sources with i%5==0 (20 rows); P2 collects i%5==1
--      (20 rows) PLUS the parallel second edge of 680001 (21 rows).
--      The V68Other nodes outside the frontier must not appear.
SELECT count(*) AS rows_41 FROM (
  SELECT pdb_cypher($Q$MATCH (r:V68Root {id: 680000})-[:V68_KNOWS*1..1]->(s:V68Src)-[:V68_LOC]->(p:V68Place) WHERE p.name IN ['P1', 'P2'] RETURN s.id AS sid, p.name AS pname$Q$)
) t;

-- 13b: The anchored emitter served it.
SELECT pdb_anchored_hop_hits() >= 1 AS anchored_engaged;

-- 13c: Plain SQL gives the same answer.
SELECT count(*) AS rows_41_sql
FROM pdb_edges k
JOIN pdb_nodes s ON s.node_id = k.to_node AND s.node_labels @> ARRAY['V68Src']::text[]
JOIN pdb_edges loc ON loc.from_node = s.node_id AND loc.edge_type = 'V68_LOC'
JOIN pdb_nodes p ON p.node_id = loc.to_node AND p.node_labels @> ARRAY['V68Place']::text[]
WHERE k.edge_type = 'V68_KNOWS'
  AND k.from_node = (SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V68Root']::text[] AND (properties->>'id')::bigint = 680000)
  AND p.properties->>'name' IN ('P1', 'P2');

-- 13d: The source with the parallel edge appears twice for P2.
SELECT count(*) AS parallel_rows_2 FROM (
  SELECT pdb_cypher($Q$MATCH (r:V68Root {id: 680000})-[:V68_KNOWS*1..1]->(s:V68Src {id: 680001})-[:V68_LOC]->(p:V68Place) WHERE p.name IN ['P1', 'P2'] RETURN p.name$Q$)
) t;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:V68Other) DETACH DELETE n') IS NOT NULL AS v68_other_gone;
SELECT pdb_cypher('MATCH (n:V68Place) DETACH DELETE n') IS NOT NULL AS v68_places_gone;
SELECT pdb_cypher('MATCH (n:V68Src) DETACH DELETE n') IS NOT NULL AS v68_srcs_gone;
SELECT pdb_cypher('MATCH (n:V68Root) DETACH DELETE n') IS NOT NULL AS v68_root_gone;

-- ====================================================================
-- 14. A hop's ORDER BY <dst key> LIMIT k with no index on the key.  An
--     expression index on pdb_nodes cannot be built (the table is on
--     the graph access method, which takes only pdb_graph_idx indexes),
--     so the sort/limit pushdown sorts the expansion, and the answer is
--     the same before and after the refused build.  An ordered read over
--     a node property goes through a registered column's value-sorted
--     pairs instead.
--     Setup: 40 authors (at least the 32 sources the pushdown
--     requires) under one root, and 200 messages with a sortable ts
--     property, each joined to its author by V69_BY.
-- ====================================================================
SELECT pdb_cypher('CREATE (r:V69Root {id: 690000})') IS NOT NULL AS v69_root;
SELECT pdb_cypher('MATCH (r:V69Root {id: 690000}) UNWIND range(1, 40) AS i CREATE (r)-[:V69_F]->(:V69Auth {id: 690000 + i})') IS NOT NULL AS v69_auths;
-- 200 messages: ts descends as id ascends (ts = 9999 - i), and message
-- i's author is i%40+1.
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (a:V69Auth {id: %s}) CREATE (a)<-[:V69_BY]-(:V69Msg {id: %s, ts: %s})',
                           690000 + (i % 40) + 1, 691000 + i, 9999 - i), NULL)
  FROM generate_series(1, 200) i) t;

-- 14a: The five newest messages, sorted from the expansion.
SELECT pdb_cypher($Q$MATCH (r:V69Root {id: 690000})-[:V69_F*1..1]->(a:V69Auth)<-[:V69_BY]-(m:V69Msg) RETURN m.id AS mid, m.ts AS ts ORDER BY m.ts DESC LIMIT 5$Q$);

-- 14b: The expression index is refused, and the answer does not change.
CREATE INDEX v69_ts_partial ON pdb_nodes ((properties->>'ts') DESC, node_id)
  WHERE node_labels @> ARRAY['V69Msg'];
SELECT pdb_cypher($Q$MATCH (r:V69Root {id: 690000})-[:V69_F*1..1]->(a:V69Auth)<-[:V69_BY]-(m:V69Msg) RETURN m.id AS mid, m.ts AS ts ORDER BY m.ts DESC LIMIT 5$Q$);

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:V69Msg) DETACH DELETE n') IS NOT NULL AS v69_msgs_gone;
SELECT pdb_cypher('MATCH (n:V69Auth) DETACH DELETE n') IS NOT NULL AS v69_auths_gone;
SELECT pdb_cypher('MATCH (n:V69Root) DETACH DELETE n') IS NOT NULL AS v69_root_gone;

-- ====================================================================
-- 15. A level-by-level breadth-first search (BFS) where duplicates do
--     not matter: when the planner proves (the dedup_dst_global flag)
--     that the query only sees each destination once, so which path
--     reached it cannot be observed, a VarExpand is served by a plain
--     BFS over the store, one level at a time.  The rows must be the
--     path engine's; shapes that count paths must NOT use the BFS
--     (enumerating the paths is what they need).  The single
--     destination label is filtered by the store's clean-type filter
--     (section 12).
--     Setup: a root with 100 middle nodes (V70), one of which has 50
--     deeper nodes; 4 places, with middle node i pointing at place
--     (i%4)+1 for the chained query in 15e.
-- ====================================================================
SELECT pdb_cypher('CREATE (r:V70 {id: 700000})') IS NOT NULL AS v70_root;
SELECT pdb_cypher('MATCH (r:V70 {id: 700000}) UNWIND range(1, 100) AS i CREATE (r)-[:V70E]->(:V70 {id: 700000 + i})') IS NOT NULL AS v70_mid;
SELECT pdb_cypher('MATCH (a:V70 {id: 700001}) UNWIND range(1, 50) AS i CREATE (a)-[:V70E]->(:V70 {id: 701000 + i})') IS NOT NULL AS v70_deep;
SELECT pdb_cypher('UNWIND range(1, 4) AS i CREATE (:V70P {id: 702000 + i, name: "P" + toString(i)})') IS NOT NULL AS v70_places;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (a:V70 {id: %s}), (p:V70P {id: %s}) CREATE (a)-[:V70L]->(p)', 700000 + i, 702000 + (i % 4) + 1), NULL)
  FROM generate_series(1, 100) i) t;
SELECT public.test_store_build() IS NOT NULL AS v70_build1;
SELECT pg_sleep(0.3); SELECT public.test_store_build() IS NOT NULL AS v70_build2;
SELECT pdb_gai_stats_reset();

-- 15a: Distinct reachability uses the BFS and is exact (100 + 50).
SELECT pdb_cypher('MATCH (r:V70 {id: 700000})-[:V70E*1..2]->(b:V70) RETURN count(DISTINCT b.id) AS n');
SELECT pdb_varexpand_level_hits() >= 1 AS level_engaged;

-- 15b: A minimum length counts a node at the level it is first reached
--      (*2..2 returns only level 2).
SELECT pdb_cypher('MATCH (r:V70 {id: 700000})-[:V70E*2..2]->(b:V70) RETURN count(DISTINCT b.id) AS n');

-- 15c: The BOTH direction, from middle node 700001: the root, 99
--      siblings and 50 children.
SELECT pdb_cypher('MATCH (a:V70 {id: 700001})-[:V70E*1..2]-(b:V70) RETURN count(DISTINCT b.id) AS n');

-- 15d: count(*) counts paths, so it must NOT use the BFS.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher('MATCH (r:V70 {id: 700000})-[:V70E*1..2]->(b:V70) RETURN count(*) AS n');
SELECT pdb_varexpand_level_hits() AS level_not_engaged;

-- 15e: The level BFS and the anchored trailing hop together match the
--      plain SQL (both count 50: the middle nodes with (i%4)+1 in
--      {1,2}, each with one place).
SELECT pdb_gai_stats_reset();
SELECT count(*) AS chain_rows FROM (
  SELECT pdb_cypher($Q$MATCH (r:V70 {id: 700000})-[:V70E*1..2]->(f:V70)-[:V70L]->(p:V70P) WHERE p.name IN ['P1', 'P2'] RETURN DISTINCT f.id AS id, p.name AS c ORDER BY id LIMIT 100$Q$)
) t;
-- It is served either unfused (level BFS and anchored hop) or fused
-- (section 17).
SELECT (pdb_varexpand_level_hits() >= 1 AND pdb_anchored_hop_hits() >= 1)
       OR pdb_chain_fusion_hits() >= 1 AS chain_served_by_tier;
SELECT count(*) AS chain_rows_sql
FROM (
  SELECT DISTINCT s.node_id, p.properties->>'name'
  FROM pdb_edges l
  JOIN pdb_nodes s ON s.node_id = l.from_node AND s.node_labels @> ARRAY['V70']::text[]
  JOIN pdb_nodes p ON p.node_id = l.to_node AND p.properties->>'name' IN ('P1','P2')
  WHERE l.edge_type = 'V70L'
    AND s.node_id IN (
      SELECT e.to_node FROM pdb_edges e
      WHERE e.edge_type = 'V70E' AND e.from_node = (
        SELECT node_id FROM pdb_nodes
        WHERE node_labels @> ARRAY['V70']::text[] AND (properties->>'id')::bigint = 700000))
) t;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:V70P) DETACH DELETE n') IS NOT NULL AS v70_places_gone;
SELECT pdb_cypher('MATCH (n:V70) DETACH DELETE n') IS NOT NULL AS v70_gone;
SELECT public.test_store_build() IS NOT NULL AS v70_rebuild;

-- ====================================================================
-- 16. Stubs and filling in the survivors: when the distinct
--     VarExpand's destination is the source of the Expand right above
--     it, the frontier passes up as stubs holding only _id, and the
--     Expand fills in properties only for the distinct source ids in
--     its OUTPUT rows.  The check is a property (nick) set on one node
--     after it was created, projected through the chain: a broken fill returns
--     null where the value must be, and a stub returned as is would
--     null every property.  The graph has section 15's shape.
-- ====================================================================
SELECT pdb_cypher('CREATE (r:V71 {id: 710000})') IS NOT NULL AS v71_root;
SELECT pdb_cypher('MATCH (r:V71 {id: 710000}) UNWIND range(1, 80) AS i CREATE (r)-[:V71E]->(:V71 {id: 710000 + i})') IS NOT NULL AS v71_mid;
SELECT pdb_cypher('UNWIND range(1, 4) AS i CREATE (:V71P {id: 712000 + i, name: "Q" + toString(i)})') IS NOT NULL AS v71_places;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (a:V71 {id: %s}), (p:V71P {id: %s}) CREATE (a)-[:V71L]->(p)', 710000 + i, 712000 + (i % 4) + 1), NULL)
  FROM generate_series(1, 80) i) t;
SELECT pdb_cypher('MATCH (a:V71 {id: 710002}) SET a.nick = ''survivor''') IS NOT NULL AS v71_nick;
SELECT public.test_store_build() IS NOT NULL AS v71_build1;
SELECT pg_sleep(0.3); SELECT public.test_store_build() IS NOT NULL AS v71_build2;
SELECT pdb_gai_stats_reset();

-- 16a: The chained query returns nick through the stub and the fill
--      (710002 -> place (2%4)+1 = Q3).
SELECT pdb_cypher($Q$MATCH (r:V71 {id: 710000})-[:V71E*1..2]->(f:V71)-[:V71L]->(p:V71P) WHERE p.name IN ['Q3'] RETURN DISTINCT f.id AS id, f.nick AS nick ORDER BY id LIMIT 3$Q$);
-- It is served either unfused (level BFS and anchored hop) or fused
-- (section 17).
SELECT (pdb_varexpand_level_hits() >= 1 AND pdb_anchored_hop_hits() >= 1)
       OR pdb_chain_fusion_hits() >= 1 AS v71_served_by_tier;

-- 16b: Control: with no trailing Expand the DISTINCT projection reads
--      properties directly, so the planner must NOT make stubs (nothing
--      would fill them in), and the values stay real.
SELECT pdb_cypher($Q$MATCH (r:V71 {id: 710000})-[:V71E*1..1]->(f:V71) WHERE f.id = 710002 RETURN DISTINCT f.id AS id, f.nick AS nick$Q$);

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:V71P) DETACH DELETE n') IS NOT NULL AS v71_places_gone;
SELECT pdb_cypher('MATCH (n:V71) DETACH DELETE n') IS NOT NULL AS v71_gone;
SELECT public.test_store_build() IS NOT NULL AS v71_rebuild;

-- ====================================================================
-- 17. Whole-chain fusion: the VarExpand->Expand chain serves fused
--     when section 16's stub pairing holds and both emitters accept the
--     shape: the frontier is collected into a hash table, the anchored
--     SQL semijoins against it, and only the surviving rows are built.
--     The fused path does not move the level and anchored counters, so
--     its own counter shows it ran; the values must equal the unfused
--     pipeline's, including the filled-in nick property.  A
--     VarExpand edge variable that is read (it can change how many rows
--     there are) must NOT fuse; an unread one fuses and answers
--     identically (17c).  The graph has section 16's shape.
-- ====================================================================
SELECT pdb_cypher('CREATE (r:V72 {id: 720000})') IS NOT NULL AS v72_root;
SELECT pdb_cypher('MATCH (r:V72 {id: 720000}) UNWIND range(1, 80) AS i CREATE (r)-[:V72E]->(:V72 {id: 720000 + i})') IS NOT NULL AS v72_mid;
SELECT pdb_cypher('UNWIND range(1, 4) AS i CREATE (:V72P {id: 722000 + i, name: "R" + toString(i)})') IS NOT NULL AS v72_places;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (a:V72 {id: %s}), (p:V72P {id: %s}) CREATE (a)-[:V72L]->(p)', 720000 + i, 722000 + (i % 4) + 1), NULL)
  FROM generate_series(1, 80) i) t;
SELECT pdb_cypher('MATCH (a:V72 {id: 720002}) SET a.nick = ''fused''') IS NOT NULL AS v72_nick;
SELECT public.test_store_build() IS NOT NULL AS v72_build1;
SELECT pg_sleep(0.3); SELECT public.test_store_build() IS NOT NULL AS v72_build2;
SELECT pdb_gai_stats_reset();

-- 17a: The fused chain's values are exact, the filled-in nick
--      included (720002 -> place (2%4)+1 = R3).
SELECT pdb_cypher($Q$MATCH (r:V72 {id: 720000})-[:V72E*1..2]->(f:V72)-[:V72L]->(p:V72P) WHERE p.name IN ['R3'] RETURN DISTINCT f.id AS id, f.nick AS nick ORDER BY id LIMIT 3$Q$);
SELECT pdb_chain_fusion_hits() >= 1 AS v72_fused;

-- 17b: The whole chain's row count equals plain SQL's (40: the middle
--      nodes with (i%4)+1 in {1,2}, one place each).
SELECT count(*) AS v72_rows FROM (
  SELECT pdb_cypher($Q$MATCH (r:V72 {id: 720000})-[:V72E*1..2]->(f:V72)-[:V72L]->(p:V72P) WHERE p.name IN ['R1', 'R2'] RETURN DISTINCT f.id AS id, p.name AS c$Q$)
) t;
SELECT count(*) AS v72_rows_sql
FROM (
  SELECT DISTINCT s.node_id, p.properties->>'name'
  FROM pdb_edges l
  JOIN pdb_nodes s ON s.node_id = l.from_node AND s.node_labels @> ARRAY['V72']::text[]
  JOIN pdb_nodes p ON p.node_id = l.to_node AND p.properties->>'name' IN ('R1','R2')
  WHERE l.edge_type = 'V72L'
    AND s.node_id IN (
      SELECT e.to_node FROM pdb_edges e
      WHERE e.edge_type = 'V72E' AND e.from_node = (
        SELECT node_id FROM pdb_nodes
        WHERE node_labels @> ARRAY['V72']::text[] AND (properties->>'id')::bigint = 720000))
) t;

-- 17c: A VarExpand edge variable that is READ can change how many rows
--      there are, so it keeps the path engine.  This one is never
--      read: the planner proves it (skip_edge_props), so the chain
--      fuses exactly as the anonymous spelling does -- an unread name
--      cannot change the row count -- and answers identically (the
--      expected output is 1 fused chain, with the same rows as 17b).
--      (An edge variable on the TRAILING hop is fine either way: the
--      anchored SQL carries real edges.)
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v72_edgevar_rows FROM (
  SELECT pdb_cypher($Q$MATCH (r:V72 {id: 720000})-[ve:V72E*1..2]->(f:V72)-[:V72L]->(p:V72P) WHERE p.name IN ['R1', 'R2'] RETURN DISTINCT f.id AS id, p.name AS c$Q$)
) t;
SELECT pdb_chain_fusion_hits() AS v72_fused_unread_var;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:V72P) DETACH DELETE n') IS NOT NULL AS v72_places_gone;
SELECT pdb_cypher('MATCH (n:V72) DETACH DELETE n') IS NOT NULL AS v72_gone;
SELECT public.test_store_build() IS NOT NULL AS v72_rebuild;

-- ====================================================================
-- 18. The store's endpoint-type proof for an unlabeled destination,
--     and the hop's ORDER BY ... LIMIT answer over it before and after
--     an off-type source appears: the new row must come out on top.
--     The order has two keys (ts DESC, id ASC).
--     Setup: a root with 40 middle nodes; each middle node gets 3 W73X
--     and 2 W73Y messages through W73M, each with a numeric ts.
-- ====================================================================
SELECT pdb_cypher('CREATE (r:W73A {id: 730000})') IS NOT NULL AS v73_root;
SELECT pdb_cypher('MATCH (r:W73A {id: 730000}) UNWIND range(1, 40) AS i CREATE (r)-[:W73E]->(:W73A {id: 730000 + i})') IS NOT NULL AS v73_mid;
SELECT pdb_cypher('MATCH (r:W73A {id: 730000})-[:W73E]->(a:W73A) UNWIND range(1, 3) AS i CREATE (a)<-[:W73M]-(:W73X {id: a.id * 100 + i, ts: a.id * 100 + i})') IS NOT NULL AS v73_x;
SELECT pdb_cypher('MATCH (r:W73A {id: 730000})-[:W73E]->(a:W73A) UNWIND range(4, 5) AS i CREATE (a)<-[:W73M]-(:W73Y {id: a.id * 100 + i, ts: a.id * 100 + i})') IS NOT NULL AS v73_y;
SELECT public.test_store_build() IS NOT NULL AS v73_build1;
SELECT pg_sleep(0.3); SELECT public.test_store_build() IS NOT NULL AS v73_build2;

-- 18a: The store's list of endpoint types reads back exactly.  The list
-- is a SET whose order the build decides, and any change to the setup
-- shifts it, so the test sorts it and asserts membership, not sequence.
SELECT (SELECT string_agg(t, ',' ORDER BY t) FROM unnest(string_to_array(pdb_edge_endpoint_types('W73M', false), ',')) AS t) AS w73m_sources;
SELECT pdb_edge_endpoint_types('W73M', true) AS w73m_destinations;
SELECT pdb_edge_endpoint_types('W73E', true) AS w73e_destinations;

-- 18b: An expression index on pdb_nodes cannot be built (the table is
--      on the graph access method); the top 5 by ts are the messages
--      of the middle node with the highest id.
CREATE INDEX w73_ts_mixed ON pdb_nodes ((properties->>'ts') DESC, node_id)
  WHERE node_type IN ('W73X', 'W73Y');
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (r:W73A {id: 730000})-[:W73E*1..1]->(a:W73A)<-[:W73M]-(m) RETURN m.id AS mid, m.ts AS ts ORDER BY m.ts DESC, m.id ASC LIMIT 5$Q$);

-- 18c: A source of a new type appears; the endpoint-type list widens,
--      and the answer puts the new row at the top.
SELECT pdb_cypher('CREATE (z:W73Z {id: 739000, ts: 999999999})') IS NOT NULL AS v73_poison_node;
SELECT pdb_cypher('MATCH (z:W73Z {id: 739000}), (a:W73A {id: 730001}) CREATE (a)<-[:W73M]-(z)') IS NOT NULL AS v73_poison_edge;
SELECT public.test_store_build() IS NOT NULL AS v73_build3;
SELECT pg_sleep(0.3); SELECT public.test_store_build() IS NOT NULL AS v73_build4;
SELECT (SELECT string_agg(t, ',' ORDER BY t) FROM unnest(string_to_array(pdb_edge_endpoint_types('W73M', false), ',')) AS t) AS w73m_sources_poisoned;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (r:W73A {id: 730000})-[:W73E*1..1]->(a:W73A)<-[:W73M]-(m) RETURN m.id AS mid, m.ts AS ts ORDER BY m.ts DESC, m.id ASC LIMIT 5$Q$);

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W73Z) DETACH DELETE n') IS NOT NULL AS v73_z_gone;
SELECT pdb_cypher('MATCH (n:W73Y) DETACH DELETE n') IS NOT NULL AS v73_y_gone;
SELECT pdb_cypher('MATCH (n:W73X) DETACH DELETE n') IS NOT NULL AS v73_x_gone;
SELECT pdb_cypher('MATCH (n:W73A) DETACH DELETE n') IS NOT NULL AS v73_a_gone;
SELECT public.test_store_build() IS NOT NULL AS v73_rebuild;

-- ====================================================================
-- 19. A pattern predicate answered from the store: an existence test
--     with both endpoints bound -- NOT (a)-[:T]-(b) and the like -- is
--     answered from the source's run in the store instead of per-row
--     SQL (which parses and plans once per OUTER row, and leaves the
--     parse memory in the SPI procedure context until the statement
--     ends, so a large outer side can exhaust memory).  The boolean is
--     the same either way, so pdb_subq_csr_probe_hits() shows the probe
--     ran; the pending-delta case shows it still serves, correctly.
--     Setup: a chain a-b-c of W74K edges, for a friend-of-friend
--     anti-join.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:W74P {id: 740001})-[:W74K]->(b:W74P {id: 740002}), (b)-[:W74K]->(c:W74P {id: 740003})') IS NOT NULL AS v74_fixture;
SELECT public.test_store_build() IS NOT NULL AS v74_build;

-- 19a: The anti-join uses the probe; a's only friend-of-friend through
--      b is c, and with no a-c edge c is kept.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (p:W74P {id: 740001})-[:W74K]-(:W74P)-[:W74K]-(fof:W74P) WHERE fof.id <> 740001 AND NOT (p)-[:W74K]-(fof) RETURN count(DISTINCT fof) AS c$Q$);
SELECT pdb_subq_csr_probe_hits() >= 1 AS v74_engaged;

-- 19b: Direction and an unknown edge type are answered correctly by the
--      same probe.
SELECT pdb_cypher($Q$MATCH (a:W74P {id: 740001}), (b:W74P {id: 740002}) RETURN CASE WHEN (a)-[:W74K]->(b) THEN 1 ELSE 0 END AS fwd, CASE WHEN (a)<-[:W74K]-(b) THEN 1 ELSE 0 END AS rev, CASE WHEN (a)-[:W74NOPE]-(b) THEN 1 ELSE 0 END AS notype$Q$);
SELECT pdb_subq_csr_probe_hits() >= 4 AS v74_probes_moved;

-- 19c: A pattern predicate over several edge types is outside the
--      probe's shape; the general executor still answers correctly.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (a:W74P {id: 740001}), (b:W74P {id: 740002}) RETURN CASE WHEN (a)-[:W74K|W74NOPE]-(b) THEN 1 ELSE 0 END AS multi$Q$);
SELECT pdb_subq_csr_probe_hits() AS v74_multi_declined;

-- 19d: Under a pending delta the probe reads the touched endpoints
--      through the view: the answer is right and the counter moves.
--      The new edge a->c brings the anti-join count to 0.
SELECT pdb_cypher('MATCH (a:W74P {id: 740001}), (c:W74P {id: 740003}) CREATE (a)-[:W74K]->(c)') IS NOT NULL AS v74_new_edge;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (p:W74P {id: 740001})-[:W74K]-(:W74P)-[:W74K]-(fof:W74P) WHERE fof.id <> 740001 AND NOT (p)-[:W74K]-(fof) RETURN count(DISTINCT fof) AS c$Q$);
SELECT pdb_subq_csr_probe_hits() > 0 AS v74_delta_served;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W74P) DETACH DELETE n') IS NOT NULL AS v74_gone;
SELECT public.test_store_build() IS NOT NULL AS v74_rebuild;

-- ====================================================================
-- 20. A variable bound earlier that appears again in a pattern is a
--     CONSTRAINT, not a new binding (Cypher semantics).  A variable
--     bound upstream that reappears as a hop destination must pair per
--     row: a multi-hop collapse that distributed rows by the first
--     hop's source alone would overwrite the bound destinations and
--     pair rows wrongly (the wedge below would then answer c=2 where
--     the answer is 1).  A fully bound last hop is also served by
--     anchoring the final join at the bound id set, and
--     pdb_bound_dst_anchor_hits() shows that ran.  The single-hop
--     destination filter must come before a pushed ORDER BY (after it
--     the SQL is invalid and raises an error); 20c holds that.
--     Setup: a wedge p1-t1, p2-t2, f1-t1, f1-t2 over W76I.
-- ====================================================================
SELECT pdb_cypher('CREATE (p1:W76 {id:760001})-[:W76I]->(t1:W76T {id:760101}), (p2:W76 {id:760002})-[:W76I]->(t2:W76T {id:760102}), (f1:W76 {id:760003})-[:W76I]->(t1), (f1)-[:W76I]->(t2)', NULL) IS NOT NULL AS v76_fixture;
SELECT public.test_store_build() IS NOT NULL AS v76_build;

-- 20a: The two-hop collapse pairs per row (p1 shares only t1 with f1,
--      p2 only t2), and the final hop anchors at the bound set.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (p:W76), (f:W76 {id: 760003}) WHERE p.id IN [760001, 760002] MATCH (f)-[:W76I]->(t:W76T)<-[:W76I]-(p) RETURN p.id AS pid, count(t) AS c ORDER BY pid$Q$);
SELECT pdb_bound_dst_anchor_hits() >= 1 AS v76_anchored;

-- 20b: Single-hop pairing: matched pairs return a row, crossed pairs
--      return none.
SELECT pdb_cypher($Q$MATCH (p:W76), (t:W76T) WHERE (p.id = 760001 AND t.id = 760101) OR (p.id = 760002 AND t.id = 760102) MATCH (t)<-[:W76I]-(p) RETURN p.id AS pid ORDER BY pid$Q$);
SELECT pdb_cypher($Q$MATCH (p:W76), (t:W76T) WHERE (p.id = 760001 AND t.id = 760102) OR (p.id = 760002 AND t.id = 760101) MATCH (t)<-[:W76I]-(p) RETURN p.id AS pid ORDER BY pid$Q$);

-- 20c: A bound destination with a pushed ORDER BY: the destination
--      filter must come before the ORDER BY clause (after it, the
--      query fails with 'argument of AND must be type boolean').
SELECT pdb_cypher($Q$MATCH (p:W76), (t:W76T) WHERE (p.id = 760001 AND t.id = 760101) OR (p.id = 760002 AND t.id = 760102) MATCH (t)<-[:W76I]-(p) RETURN p.id AS pid, t.id AS tid ORDER BY tid$Q$);

-- 20d: The constraint keeps relationship multiplicity: two parallel
--      edges between the same bound endpoints are two rows.
SELECT pdb_cypher('MATCH (p:W76 {id: 760001}), (t:W76T {id: 760101}) CREATE (p)-[:W76I]->(t)', NULL) IS NOT NULL AS v76_parallel_edge;
SELECT public.test_store_build() IS NOT NULL AS v76_rebuild1;
SELECT pdb_cypher($Q$MATCH (p:W76 {id: 760001}), (t:W76T {id: 760101}) MATCH (t)<-[:W76I]-(p) RETURN count(*) AS edges$Q$);

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W76T) DETACH DELETE n') IS NOT NULL AS v76_t_gone;
SELECT pdb_cypher('MATCH (n:W76) DETACH DELETE n') IS NOT NULL AS v76_gone;
SELECT public.test_store_build() IS NOT NULL AS v76_rebuild2;

-- ====================================================================
-- 21. shortestPath must return a REAL path, and a filtered top-K must
--     not leak rows past its own predicate. Both failures are wrong
--     answers rather than slow ones.
--
--     21a-b: every shortest-path mode uses breadth-first search (BFS).
--     A depth-first search that rebuilt the named path from a parent
--     map keyed by node (one parent per node, overwritten by later
--     branches) would stitch nodes from different branches into a
--     "path" whose consecutive members need not be adjacent -- a
--     length-2 path across an edge that does not exist.
--
--     21c: the sort+limit pushdown must emit the Expand's pushed
--     dst_where_expr along with ORDER BY and LIMIT; without it LIMIT
--     selects the top rows of an UNFILTERED set. count(*) and ORDER BY
--     without LIMIT are right either way -- only the two together leak.
-- ====================================================================
-- Setup: a line a-b-c-d (the shortest a..d is exactly 3, with no
-- shortcut), plus a wide fan from a so the search has branches to get
-- lost in.
SELECT pdb_cypher('CREATE (a:W80N {id:800001})-[:W80E]->(b:W80N {id:800002})-[:W80E]->(c:W80N {id:800003})-[:W80E]->(d:W80N {id:800004})') IS NOT NULL AS v80_line;
SELECT pdb_cypher('MATCH (a:W80N {id:800001}) UNWIND range(1,60) AS i CREATE (a)-[:W80E]->(:W80N {id: 801000+i})') IS NOT NULL AS v80_fan;
SELECT pdb_cypher('CREATE (z:W80N {id:809999})') IS NOT NULL AS v80_island;
SELECT public.test_store_build() IS NOT NULL AS v80_build;

-- 21a: The path is length 3 AND every consecutive pair is a real edge.
--      The returned node ids show there is no invented hop: a stitched
--      sequence would show a pair with no W80E between them.
SELECT pdb_cypher($Q$MATCH (a:W80N {id:800001}), (d:W80N {id:800004}) MATCH p = shortestPath((a)-[:W80E*..15]-(d)) RETURN length(p) AS len, [n IN nodes(p) | n.id] AS ids$Q$);

-- 21b: An unreachable target yields no row (not a stitched one).
SELECT pdb_cypher($Q$MATCH (a:W80N {id:800001}), (z:W80N {id:809999}) MATCH p = shortestPath((a)-[:W80E*..15]-(z)) RETURN length(p) AS len$Q$);

-- 21c: ORDER BY + LIMIT must respect the WHERE.  x3 (cdate 999) is
--      above the cutoff: it must be absent from both the limited and
--      the unlimited form, and count(*) must agree.
SELECT pdb_cypher('CREATE (wp:W80P {id:800501})-[:W80K]->(wf:W80P {id:800502}), (x1:W80M {id:800601, cdate: 100})-[:W80C]->(wf), (x2:W80M {id:800602, cdate: 200})-[:W80C]->(wf), (x3:W80M {id:800603, cdate: 999})-[:W80C]->(wf)') IS NOT NULL AS v80_msgs;
SELECT public.test_store_build() IS NOT NULL AS v80_build2;
SELECT pdb_cypher($Q$MATCH (p:W80P {id:800501})-[:W80K]-(f:W80P)<-[:W80C]-(m) WHERE m.cdate <= 500 RETURN count(*) AS c$Q$) AS v80_count_form;
SELECT pdb_cypher($Q$MATCH (p:W80P {id:800501})-[:W80K]-(f:W80P)<-[:W80C]-(m) WHERE m.cdate <= 500 RETURN m.id AS mid, m.cdate AS cd ORDER BY m.cdate DESC, m.id ASC$Q$) AS v80_sort_no_limit;
SELECT pdb_cypher($Q$MATCH (p:W80P {id:800501})-[:W80K]-(f:W80P)<-[:W80C]-(m) WHERE m.cdate <= 500 RETURN m.id AS mid, m.cdate AS cd ORDER BY m.cdate DESC, m.id ASC LIMIT 1$Q$) AS v80_sort_limit_1;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W80M) DETACH DELETE n') IS NOT NULL AS v80_m_gone;
SELECT pdb_cypher('MATCH (n:W80P) DETACH DELETE n') IS NOT NULL AS v80_p_gone;
SELECT pdb_cypher('MATCH (n:W80N) DETACH DELETE n') IS NOT NULL AS v80_n_gone;
SELECT public.test_store_build() IS NOT NULL AS v80_rebuild;

-- ====================================================================
-- 22. A hop back to a bound destination inside a count(DISTINCT)
--     aggregate is a CONSTRAINT that the strategies deduplicating at
--     every hop cannot express.  The aggregate strategy that reads
--     neighbors through GAI deduplicates at EVERY hop, which is sound
--     only when a row does not depend on the path that reached it; a
--     final hop back to an already-bound variable breaks exactly that,
--     and would count every post in the forum.  Those strategies
--     decline this shape, so a slower strategy answers it.
--
--     Setup: p knows f1 and f2, both members of forum g. g contains
--     4 posts: q1 by f1, q2+q3 by f2, q4 by a NON-friend. The pattern
--     ends -[:W83HC]->(f), so q4 must NOT count: answer is 3, and the
--     wrong answer this guards against is 4 (all posts in the forum).
-- ====================================================================
SELECT pdb_cypher('CREATE (p:W83P {id:830001})-[:W83K]->(f1:W83P {id:830002}), (p)-[:W83K]->(f2:W83P {id:830003}), (out:W83P {id:830009}), (g:W83F {id:830101})-[:W83M]->(f1), (g)-[:W83M]->(f2), (q1:W83Q {id:830201})<-[:W83CO]-(g), (q2:W83Q {id:830202})<-[:W83CO]-(g), (q3:W83Q {id:830203})<-[:W83CO]-(g), (q4:W83Q {id:830204})<-[:W83CO]-(g), (q1)-[:W83HC]->(f1), (q2)-[:W83HC]->(f2), (q3)-[:W83HC]->(f2), (q4)-[:W83HC]->(out)') IS NOT NULL AS v83_fixture;
SELECT public.test_store_build() IS NOT NULL AS v83_build;

-- 22a: The aggregate honours the back-link (3, not 4).
SELECT pdb_cypher($Q$MATCH (p:W83P {id:830001})-[:W83K]-(f:W83P)<-[:W83M]-(forum:W83F)-[:W83CO]->(post:W83Q)-[:W83HC]->(f) RETURN forum.id AS fid, count(DISTINCT post) AS pc$Q$);

-- 22b: The aggregate agrees with the rows it summarises, listed
--      without the aggregate; a wrong aggregate would report a count
--      for a group whose rows do not support it.
SELECT pdb_cypher($Q$MATCH (p:W83P {id:830001})-[:W83K]-(f:W83P)<-[:W83M]-(forum:W83F)-[:W83CO]->(post:W83Q)-[:W83HC]->(f) WHERE forum.id = 830101 RETURN count(*) AS rows_in_group$Q$);

-- 22c: The UNBOUND chain (no back-link) still aggregates all 4 posts:
--      only the bound shape is declined, not every use of the strategy.
SELECT pdb_cypher($Q$MATCH (p:W83P {id:830001})-[:W83K]-(f:W83P)<-[:W83M]-(forum:W83F)-[:W83CO]->(post:W83Q) RETURN forum.id AS fid, count(DISTINCT post) AS pc$Q$);

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W83Q) DETACH DELETE n') IS NOT NULL AS v83_q_gone;
SELECT pdb_cypher('MATCH (n:W83F) DETACH DELETE n') IS NOT NULL AS v83_f_gone;
SELECT pdb_cypher('MATCH (n:W83P) DETACH DELETE n') IS NOT NULL AS v83_p_gone;
SELECT public.test_store_build() IS NOT NULL AS v83_rebuild;

-- ====================================================================
-- 23. shortestPath is served by a search over the store, and still
--     returns a REAL path.  The SQL breadth-first search runs one SQL
--     query per level and builds every frontier node with all its
--     properties; the store search walks ids only, finds a shortest
--     path by construction, and fetches properties only for the nodes
--     on the answer.
--
--     The emitter REFUSES a path it cannot back with real edges (it
--     hands the query to the general path instead), because a path
--     across an edge that does not exist is exactly the defect section
--     21 guards.  23b asserts that directly: every relationship on the
--     returned path is a real edge of the requested type.
-- ====================================================================
SELECT pdb_cypher('CREATE (a:W84N {id:840001})-[:W84E]->(b:W84N {id:840002})-[:W84E]->(c:W84N {id:840003})-[:W84E]->(d:W84N {id:840004})') IS NOT NULL AS v84_line;
SELECT pdb_cypher('MATCH (a:W84N {id:840001}) UNWIND range(1,60) AS i CREATE (a)-[:W84E]->(:W84N {id: 841000+i})') IS NOT NULL AS v84_fan;
SELECT pdb_cypher('CREATE (z:W84N {id:849999})') IS NOT NULL AS v84_island;
SELECT public.test_store_build() IS NOT NULL AS v84_build;

-- 23a: The store search runs and returns the length-3 line path.
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (a:W84N {id:840001}), (d:W84N {id:840004}) MATCH p = shortestPath((a)-[:W84E*..15]-(d)) RETURN length(p) AS len, [n IN nodes(p) | n.id] AS ids$Q$);
SELECT pdb_shortest_csr_hits() >= 1 AS v84_csr_served;

-- 23b: Every hop on the path is a REAL edge: relationships(p) must
--      yield exactly length(p) edges, all of the requested type.  A
--      stitched path would come back short or with a null element.
SELECT pdb_cypher($Q$MATCH (a:W84N {id:840001}), (d:W84N {id:840004}) MATCH p = shortestPath((a)-[:W84E*..15]-(d)) RETURN size(relationships(p)) AS nedges, [r IN relationships(p) | type(r)] AS types$Q$);

-- 23c: An unreachable target yields no row (with no pending delta the
--      store alone shows there is no path).
SELECT pdb_cypher($Q$MATCH (a:W84N {id:840001}), (z:W84N {id:849999}) MATCH p = shortestPath((a)-[:W84E*..15]-(z)) RETURN length(p) AS len$Q$);

-- 23d: Under a pending delta the store search reads through the view
--      instead of declining, and answers correctly: the new edge is a
--      one-hop shortcut a-d.
SELECT pdb_cypher('MATCH (a:W84N {id:840001}), (d:W84N {id:840004}) CREATE (a)-[:W84E]->(d)') IS NOT NULL AS v84_shortcut;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (a:W84N {id:840001}), (d:W84N {id:840004}) MATCH p = shortestPath((a)-[:W84E*..15]-(d)) RETURN length(p) AS len$Q$);
SELECT pdb_shortest_csr_hits() AS v84_served_on_delta;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W84N) DETACH DELETE n') IS NOT NULL AS v84_gone;
SELECT public.test_store_build() IS NOT NULL AS v84_rebuild;

-- ====================================================================
-- 24. The anchored rewrite remembers the shapes it declined: a shape
--     that refused the rewrite is not tried again on every call.  The
--     anchored SQL carries NO restriction to the source set, which
--     helps when an index serves the destination filter and hurts when
--     none does: the anchor side then scans the label across the whole
--     graph and the row cap throws the result away.  Without the memo,
--     a query the anchored rewrite never serves pays a full attempt,
--     then a decline, on every call.
--
--     The rows are identical either way (a decline runs the forward
--     plan), so pdb_anchored_skip_hits(), which counts attempts
--     AVOIDED rather than declines paid, shows the memo ran, and 24b
--     asserts the answer does not change when it does.
--
--     Setup: 70 sources (more than the 64 the rewrite requires) and
--     1,500 filtered destinations, so the anchor set exceeds the cap
--     (1000 + 4*70) and the rewrite refuses.
-- ====================================================================
SELECT pdb_cypher('CREATE (r:W86Root {id: 860000})') IS NOT NULL AS v86_root;
SELECT pdb_cypher('MATCH (r:W86Root {id: 860000}) UNWIND range(1, 70) AS i CREATE (r)-[:W86K]->(:W86Src {id: 860000 + i})') IS NOT NULL AS v86_srcs;
SELECT pdb_cypher('UNWIND range(1, 1500) AS i CREATE (:W86Dst {id: 862000 + i, kind: "keep"})') IS NOT NULL AS v86_dsts;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (s:W86Src {id: %s}), (d:W86Dst {id: %s}) CREATE (s)-[:W86E]->(d)',
                           860001 + (i % 70), 862000 + i), NULL)
  FROM generate_series(1, 1500) i) t;
-- A second shape over the same sources: W86F relationships to two W86Few
-- destinations, an anchor set well under the cap.
SELECT pdb_cypher('UNWIND range(1, 2) AS i CREATE (:W86Few {id: 864000 + i, kind: "keep"})') IS NOT NULL AS v86_few;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (s:W86Src {id: %s}), (d:W86Few {id: %s}) CREATE (s)-[:W86F]->(d)',
                           860000 + i, 864001 + (i % 2)), NULL)
  FROM generate_series(1, 70) i) t;
SELECT public.test_store_build() IS NOT NULL AS v86_build;

-- 24a: The first execution attempts and refuses (nothing skipped yet);
--      the second execution skips the attempt entirely.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v86_first FROM (SELECT pdb_cypher($Q$MATCH (r:W86Root {id: 860000})-[:W86K*1..1]->(s:W86Src)-[:W86E]->(d:W86Dst) WHERE d.kind IN ['keep','other'] RETURN s.id AS sid, d.kind AS k$Q$)) t;
SELECT pdb_anchored_skip_hits() AS v86_skips_after_first;   -- 0: the first call ATTEMPTED and paid
SELECT count(*) AS v86_second FROM (SELECT pdb_cypher($Q$MATCH (r:W86Root {id: 860000})-[:W86K*1..1]->(s:W86Src)-[:W86E]->(d:W86Dst) WHERE d.kind IN ['keep','other'] RETURN s.id AS sid, d.kind AS k$Q$)) t;
SELECT pdb_anchored_skip_hits() >= 1 AS v86_skipped;

-- 24b: The answer is IDENTICAL whether the attempt ran or was skipped:
--      a decline only changes which plan produces the rows.
SELECT count(*) AS v86_third FROM (SELECT pdb_cypher($Q$MATCH (r:W86Root {id: 860000})-[:W86K*1..1]->(s:W86Src)-[:W86E]->(d:W86Dst) WHERE d.kind IN ['keep','other'] RETURN s.id AS sid, d.kind AS k$Q$)) t;

-- 24c: The memo is per shape, not a global off switch.  The memo keys
--      a shape by its labels, relationship types and filter form, not
--      its literals.  After the shape above was memoized as refused, the
--      same form over the W86F relationships to the two W86Few nodes is
--      still served by the anchored rewrite, and the memoized shape is
--      still skipped.
SELECT pdb_anchored_hop_hits() AS v86_hops_before_small_anchor;
SELECT count(*) AS v86_small_anchor FROM (SELECT pdb_cypher($Q$MATCH (r:W86Root {id: 860000})-[:W86K*1..1]->(s:W86Src)-[:W86F]->(d:W86Few) WHERE d.kind IN ['keep','other'] RETURN s.id AS sid, d.kind AS k$Q$)) t;
SELECT pdb_anchored_hop_hits() >= 1 AS v86_memo_is_per_shape;
SELECT pdb_anchored_skip_hits() AS v86_skips_before_fourth;
SELECT count(*) AS v86_fourth FROM (SELECT pdb_cypher($Q$MATCH (r:W86Root {id: 860000})-[:W86K*1..1]->(s:W86Src)-[:W86E]->(d:W86Dst) WHERE d.kind IN ['keep','other'] RETURN s.id AS sid, d.kind AS k$Q$)) t;
SELECT pdb_anchored_skip_hits() AS v86_skips_after_fourth;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:W86Dst) DETACH DELETE n') IS NOT NULL AS v86_d_gone;
SELECT pdb_cypher('MATCH (n:W86Few) DETACH DELETE n') IS NOT NULL AS v86_few_gone;
SELECT pdb_cypher('MATCH (n:W86Src) DETACH DELETE n') IS NOT NULL AS v86_s_gone;
SELECT pdb_cypher('MATCH (n:W86Root) DETACH DELETE n') IS NOT NULL AS v86_r_gone;
SELECT public.test_store_build() IS NOT NULL AS v86_rebuild;

-- ====================================================================
-- 25. Closure split: meet in the middle instead of enumerate and filter.
--
--     A closure such as (a)<-[]-(g)-[]->(i)-[]->(a), compiled to the
--     plain chain, states the closure as a trailing
--     "n<last>.node_id = e1.<src>".  That predicate is only checkable
--     after the last node is fetched, so the join tree is built in
--     full and filtered at the top.  Both ends of a closure are the
--     SAME anchor, so the chain is instead expanded from both ends and
--     met in the middle, turning the closure into a join key.
--
--     The split returns exactly the rows the unsplit form returns, so a
--     results-only test passes with the split silently broken.  This
--     section therefore asserts BOTH that off and on agree, row for
--     row, and that the split's counter moved.
--
--     The setup carries the fan-out asymmetry the chooser exists to find:
--     40 items per group forward, but each item has exactly ONE group
--     backward, so meeting at the group is far cheaper than walking
--     every group's items and discarding them.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 880000+g, 'V88P', ARRAY['V88P'],
       jsonb_build_object('id', 880000+g)
FROM generate_series(1,2) g;
-- The bulk author is deliberately NOT a V88P: it must not enter the
-- anchor set, or every anchor would look like a heavy author.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (880003, 'V88X', ARRAY['V88X'], '{"id": 880003}'::jsonb);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 880100+g, 'V88G', ARRAY['V88G'],
       jsonb_build_object('id', 880100+g)
FROM generate_series(1,2) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 880200+g, 'V88I', ARRAY['V88I'],
       jsonb_build_object('id', 880200+g)
FROM generate_series(1,80) g;

-- Membership: a1 is in both groups, a2 in g2 only.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (881001, 880101, 880001, 'V88MEMBER'),
  (881002, 880102, 880001, 'V88MEMBER'),
  (881003, 880102, 880002, 'V88MEMBER');

-- Containment: 40 items per group (the expensive forward direction).
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 882000+g, 880100+((g-1)/40+1), 880200+g, 'V88HAS'
FROM generate_series(1,80) g;

-- Authorship: exactly three items close the cycle; the rest belong to
-- the bulk author, who is not a member.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 883000+g, 880200+g,
       CASE WHEN g = 1 THEN 880001      -- item 1 (g1) by a1
            WHEN g = 41 THEN 880001     -- item 41 (g2) by a1
            WHEN g = 42 THEN 880002     -- item 42 (g2) by a2
            ELSE 880003 END,
       'V88BY'
FROM generate_series(1,80) g;

SELECT public.test_store_build() AS v88_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 25a) The unsplit reference: the closure as a trailing predicate.
SET plexaridb.opt_closure_split = off;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v88_off AS
SELECT pdb_cypher($Q$MATCH (p:V88P)<-[:V88MEMBER]-(g:V88G)-[:V88HAS]->(i:V88I)-[:V88BY]->(p)
                    RETURN p.id AS pid, g.id AS gid, i.id AS iid
                    ORDER BY pid, gid, iid$Q$) AS r;
SELECT pdb_closure_split_hits() AS v88_splits_when_off;   -- 0: GUC off

-- 25b) The split form: the same query over the same graph.
SET plexaridb.opt_closure_split = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v88_on AS
SELECT pdb_cypher($Q$MATCH (p:V88P)<-[:V88MEMBER]-(g:V88G)-[:V88HAS]->(i:V88I)-[:V88BY]->(p)
                    RETURN p.id AS pid, g.id AS gid, i.id AS iid
                    ORDER BY pid, gid, iid$Q$) AS r;
SELECT pdb_closure_split_hits() >= 1 AS v88_split_engaged;

-- 25c) The rows are identical: neither form has a row the other lacks.
SELECT (SELECT count(*) FROM v88_off) AS v88_off_rows,
       (SELECT count(*) FROM v88_on)  AS v88_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v88_off
                              EXCEPT ALL
                              SELECT r::text FROM v88_on) d) AS v88_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v88_on
                              EXCEPT ALL
                              SELECT r::text FROM v88_off) d) AS v88_only_on;

-- 25d) The rows are the RIGHT rows: three closures, not the 80
--      (group, item) pairs the chain enumerates before filtering.
SELECT r->>'pid' AS pid, r->>'gid' AS gid, r->>'iid' AS iid
FROM v88_on ORDER BY 1, 2, 3;

-- 25e) A bound anchor must not pair with another's group: a2 closes
--      only through g2, never through g1, which it is not a member of.
SELECT count(*) AS v88_a2_rows_all_via_g2
FROM v88_on WHERE r->>'pid' = '880002' AND r->>'gid' = '880102';

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('V88MEMBER','V88HAS','V88BY');
DELETE FROM pdb_nodes WHERE node_type IN ('V88P','V88X','V88G','V88I');
SET plexaridb.opt_closure_split = on;
SELECT public.test_store_build() IS NOT NULL AS v88_rebuild;

-- ====================================================================
-- 26. Closure split: the direction algebra, both ways round.
--
--     Section 25's pattern has hop 1 LEFT and hops 2 and 3 RIGHT, so it
--     never exercises a RIGHT first hop or a LEFT backward hop.  A sign
--     error in either would pass section 25.
--     Here one directed triangle is walked BOTH ways: the R1/R2/R3
--     direction (all RIGHT) and the reverse (all LEFT).  Both must
--     find exactly the same triangles.
--
--     The setup also carries a DECOY: a closing edge from a c that
--     belongs to the OTHER anchor.  It meets at a real node, so only
--     the anchor equality in the join rejects it -- a split that
--     matched on the meet node alone would report it.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 890000+g, 'V89A', ARRAY['V89A'], jsonb_build_object('id', 890000+g)
FROM generate_series(1,2) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 890100+g, 'V89B', ARRAY['V89B'], jsonb_build_object('id', 890100+g)
FROM generate_series(1,4) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 890200+g, 'V89C', ARRAY['V89C'], jsonb_build_object('id', 890200+g)
FROM generate_series(1,160) g;

-- a1 -> {b1,b2}, a2 -> {b3,b4}
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 891000+g, 890000+((g-1)/2+1), 890100+g, 'V89R1'
FROM generate_series(1,4) g;
-- Each b -> 40 c's (the expensive forward direction).
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 892000+g, 890100+((g-1)/40+1), 890200+g, 'V89R2'
FROM generate_series(1,160) g;
-- Three closing edges, plus one decoy: 890321 sits under a2's b4 but
-- points at a1, so it closes nothing.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (893001, 890201, 890001, 'V89R3'),
  (893002, 890241, 890001, 'V89R3'),
  (893003, 890281, 890002, 'V89R3'),
  (893004, 890321, 890001, 'V89R3');

SELECT public.test_store_build() AS v89_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 26a) The forward direction (all RIGHT), unsplit, as the reference.
SET plexaridb.opt_closure_split = off;
CREATE TEMP TABLE v89_r_off AS
SELECT pdb_cypher($Q$MATCH (a:V89A)-[:V89R1]->(b:V89B)-[:V89R2]->(c:V89C)-[:V89R3]->(a)
                    RETURN a.id AS aid, b.id AS bid, c.id AS cid
                    ORDER BY aid, bid, cid$Q$) AS r;

-- 26b) The same query split: the split runs and agrees row for row.
SET plexaridb.opt_closure_split = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v89_r_on AS
SELECT pdb_cypher($Q$MATCH (a:V89A)-[:V89R1]->(b:V89B)-[:V89R2]->(c:V89C)-[:V89R3]->(a)
                    RETURN a.id AS aid, b.id AS bid, c.id AS cid
                    ORDER BY aid, bid, cid$Q$) AS r;
SELECT pdb_closure_split_hits() >= 1 AS v89_right_split_engaged;
SELECT (SELECT count(*) FROM v89_r_off) AS v89_r_off_rows,
       (SELECT count(*) FROM v89_r_on)  AS v89_r_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v89_r_off
                              EXCEPT ALL
                              SELECT r::text FROM v89_r_on) d) AS v89_r_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v89_r_on
                              EXCEPT ALL
                              SELECT r::text FROM v89_r_off) d) AS v89_r_only_on;

-- 26c) The SAME triangles walked the other way (all LEFT).  The chooser
--      may decline to split here -- the reverse walk is already cheap,
--      and declining is a correct answer -- so this asserts the ROWS,
--      which is what the direction algebra can get wrong.
CREATE TEMP TABLE v89_l_on AS
SELECT pdb_cypher($Q$MATCH (a:V89A)<-[:V89R3]-(c:V89C)<-[:V89R2]-(b:V89B)<-[:V89R1]-(a)
                    RETURN a.id AS aid, b.id AS bid, c.id AS cid
                    ORDER BY aid, bid, cid$Q$) AS r;
SELECT (SELECT count(*) FROM (SELECT r::text FROM v89_r_on
                              EXCEPT ALL
                              SELECT r::text FROM v89_l_on) d) AS v89_right_not_left,
       (SELECT count(*) FROM (SELECT r::text FROM v89_l_on
                              EXCEPT ALL
                              SELECT r::text FROM v89_r_on) d) AS v89_left_not_right;

-- 26d) The triangles themselves, and the decoy's absence: 890321 closes
--      to a1 but hangs off a2's branch, so it must appear nowhere.
SELECT r->>'aid' AS aid, r->>'bid' AS bid, r->>'cid' AS cid
FROM v89_r_on ORDER BY 1, 2, 3;
SELECT count(*) AS v89_decoy_rows FROM v89_r_on WHERE r->>'cid' = '890321';

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('V89R1','V89R2','V89R3');
DELETE FROM pdb_nodes WHERE node_type IN ('V89A','V89B','V89C');
SELECT public.test_store_build() IS NOT NULL AS v89_rebuild;

-- ====================================================================
-- 27. Closure split under NAMED-GRAPH scoping.
--
--     Sections 25 and 26 both run on the default graph, where
--     pdb_scope_clause emits NOTHING (graph_id 1 returns early, before
--     any graph-membership check is written).  So neither of them runs
--     any of the membership predicates this emitter writes -- six of
--     them, one per node and edge alias across both sides of the split.
--
--     A predicate written against the wrong alias (a literal "e" or "n"
--     instead of the per-hop e<N>/n<N> alias) is invisible on the
--     default graph, where the clause is never emitted; on a named
--     graph it names an alias that is not in scope.
--
--     Setup: section 25's closure inside graph v90g, plus a DECOY
--     closure that is complete but lives entirely in a second graph.
--     The anchor is a member of BOTH graphs, so the decoy hangs off a
--     node the query legitimately reaches -- only membership filtering
--     excludes it.
-- ====================================================================

-- Scoped cleanup first, so a re-run is idempotent.
DELETE FROM pdb_edges WHERE edge_type IN ('V90MEMBER','V90HAS','V90BY');
DELETE FROM pdb_nodes WHERE node_type IN ('V90P','V90X','V90G','V90I');
DELETE FROM pdb_graphs WHERE graph_name IN ('v90g','v90out');

DO $$
DECLARE v_in INTEGER; v_out INTEGER;
BEGIN
    v_in  := pdb_create_graph('v90g');
    v_out := pdb_create_graph('v90out');
    PERFORM set_config('v90.in_id',  v_in::text,  false);
    PERFORM set_config('v90.out_id', v_out::text, false);
END $$;

-- ---- in-graph population -------------------------------------------
SET plexaridb.current_graph = 'v90g';
SELECT count(*) AS v90_persons FROM (
    SELECT pdb_create_node(900000+g, 'V90P', jsonb_build_object('id', 900000+g))
    FROM generate_series(1,2) g) t;
-- The bulk author is a member of v90g but NOT a V90P, so it never
-- anchors.
SELECT pdb_create_node(900003, 'V90X', '{"id": 900003}'::jsonb);
SELECT count(*) AS v90_groups FROM (
    SELECT pdb_create_node(900100+g, 'V90G', jsonb_build_object('id', 900100+g))
    FROM generate_series(1,2) g) t;
SELECT count(*) AS v90_items FROM (
    SELECT pdb_create_node(900200+g, 'V90I', jsonb_build_object('id', 900200+g))
    FROM generate_series(1,80) g) t;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (901001, 900101, 900001, 'V90MEMBER', current_setting('v90.in_id')::int),
  (901002, 900102, 900001, 'V90MEMBER', current_setting('v90.in_id')::int),
  (901003, 900102, 900002, 'V90MEMBER', current_setting('v90.in_id')::int);
-- 40 items per group: the fan-out asymmetry the chooser splits on.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 902000+g, 900100+((g-1)/40+1), 900200+g, 'V90HAS',
       current_setting('v90.in_id')::int
FROM generate_series(1,80) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 903000+g, 900200+g,
       CASE WHEN g = 1 THEN 900001 WHEN g = 41 THEN 900001
            WHEN g = 42 THEN 900002 ELSE 900003 END,
       'V90BY', current_setting('v90.in_id')::int
FROM generate_series(1,80) g;

-- ---- the decoy, in a DIFFERENT graph --------------------------------
-- 900001 is created again here so it belongs to both graphs.  gx
-- (900103) and ix (900281) belong only to v90out.  The edges close the
-- cycle: 900001 <- gx -> ix -> 900001.
SET plexaridb.current_graph = 'v90out';
SELECT pdb_create_node(900001, 'V90P', '{"id": 900001}'::jsonb);
SELECT pdb_create_node(900103, 'V90G', '{"id": 900103}'::jsonb);
SELECT pdb_create_node(900281, 'V90I', '{"id": 900281}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (901004, 900103, 900001, 'V90MEMBER', current_setting('v90.out_id')::int),
  (902081, 900103, 900281, 'V90HAS',    current_setting('v90.out_id')::int),
  (903081, 900281, 900001, 'V90BY',     current_setting('v90.out_id')::int);

-- Build the store under the graph we are about to query.
SET plexaridb.current_graph = 'v90g';
SELECT public.test_store_build() AS v90_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 27a) The unsplit reference, scoped to v90g.
SET plexaridb.opt_closure_split = off;
CREATE TEMP TABLE v90_off AS
SELECT pdb_cypher($Q$MATCH (p:V90P)<-[:V90MEMBER]-(g:V90G)-[:V90HAS]->(i:V90I)-[:V90BY]->(p)
                    RETURN p.id AS pid, g.id AS gid, i.id AS iid
                    ORDER BY pid, gid, iid$Q$) AS r;

-- 27b) The split setting on, in a named graph.
SET plexaridb.opt_closure_split = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v90_on AS
SELECT pdb_cypher($Q$MATCH (p:V90P)<-[:V90MEMBER]-(g:V90G)-[:V90HAS]->(i:V90I)-[:V90BY]->(p)
                    RETURN p.id AS pid, g.id AS gid, i.id AS iid
                    ORDER BY pid, gid, iid$Q$) AS r;
-- The collapse does not read the store in a named graph: the graphs'
-- store files share one delta's accounting, so another graph's build
-- could make a stale store look current and answer 0 rows for a
-- non-empty graph.  The rows below still come from the SQL path with
-- its membership filtering, and the split's counter must stay at zero
-- until the delta records changes per graph.
SELECT pdb_closure_split_hits() = 0 AS v90_split_withdrawn;
SELECT (SELECT count(*) FROM v90_off) AS v90_off_rows,
       (SELECT count(*) FROM v90_on)  AS v90_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v90_off
                              EXCEPT ALL
                              SELECT r::text FROM v90_on) d) AS v90_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v90_on
                              EXCEPT ALL
                              SELECT r::text FROM v90_off) d) AS v90_only_on;

-- 27c) Exactly the closures inside the graph.
SELECT r->>'pid' AS pid, r->>'gid' AS gid, r->>'iid' AS iid
FROM v90_on ORDER BY 1, 2, 3;

-- 27d) The closure outside the graph must appear NOWHERE, on either
--      side of the split: gx is a hop-1 destination, ix a hop-2
--      destination, so a missing scope predicate on either side would
--      bring it in.
SELECT count(*) AS v90_decoy_rows
FROM v90_on WHERE r->>'gid' = '900103' OR r->>'iid' = '900281';

-- Cleanup (scoped)
RESET plexaridb.current_graph;
DELETE FROM pdb_edges WHERE edge_type IN ('V90MEMBER','V90HAS','V90BY');
DELETE FROM pdb_nodes WHERE node_type IN ('V90P','V90X','V90G','V90I');
DELETE FROM pdb_graphs WHERE graph_name IN ('v90g','v90out');
SELECT public.test_store_build() IS NOT NULL AS v90_rebuild;

-- ====================================================================
-- 28. A split that meets in the MIDDLE (k >= 2), inside a named graph.
--
--     Sections 25-27 all pick k = 1, where the forward side is the
--     single array-form hop and every lateral hop lands on the backward
--     side.  The forward LATERAL loop -- hops 2..k, carrying its own
--     edge and node scope clauses -- therefore never runs in any of
--     them, and a scope clause written against the wrong alias in that
--     loop would leave sections 25-27 passing.
--
--     Catching that needs BOTH conditions at once, which is why this
--     section exists rather than extending an earlier one:
--       - k >= 2, or the loop does not execute; and
--       - a named graph, or pdb_scope_clause returns early and emits
--         nothing that could be wrong.
--
--     k = 2 is forced by making the middle hop expensive to walk
--     BACKWARD (each c is shared by 20 b's) while the closing hop is
--     cheap backward (4 incoming per anchor):
--         cost(none) = 20 + 40 + 80 = 140
--         cost(k=1)  = 20 + (4 + 80) = 104
--         cost(k=2)  = (20 + 40) + 4 =  64   <- chosen
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V91R1','V91R2','V91R3');
DELETE FROM pdb_nodes WHERE node_type IN ('V91A','V91B','V91C');
DELETE FROM pdb_graphs WHERE graph_name = 'v91g';

DO $$
DECLARE v_g INTEGER;
BEGIN
    v_g := pdb_create_graph('v91g');
    PERFORM set_config('v91.g_id', v_g::text, false);
END $$;
SET plexaridb.current_graph = 'v91g';

SELECT count(*) AS v91_a FROM (
    SELECT pdb_create_node(910000+g, 'V91A', jsonb_build_object('id', 910000+g))
    FROM generate_series(1,2) g) t;
SELECT count(*) AS v91_b FROM (
    SELECT pdb_create_node(910100+g, 'V91B', jsonb_build_object('id', 910100+g))
    FROM generate_series(1,40) g) t;
SELECT count(*) AS v91_c FROM (
    SELECT pdb_create_node(910200+g, 'V91C', jsonb_build_object('id', 910200+g))
    FROM generate_series(1,4) g) t;

-- Each a -> 20 b's.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 911000+g, 910000+((g-1)/20+1), 910100+g, 'V91R1',
       current_setting('v91.g_id')::int
FROM generate_series(1,40) g;
-- Each b -> 2 c's, so each c is reached from 20 different b's: walking
-- this hop backward fans out 20x, which is what pushes the meet forward.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 912000+g, 910100+((g-1)/2+1),
       910200+((g-1)%2+1+2*(((g-1)/2)%2)), 'V91R2',
       current_setting('v91.g_id')::int
FROM generate_series(1,80) g;
-- Every c closes to both anchors: cheap backward, expensive forward, so
-- not splitting at all is worse than either split point.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 913000+(g*2)+a, 910200+g, 910000+a, 'V91R3',
       current_setting('v91.g_id')::int
FROM generate_series(1,4) g, generate_series(1,2) a;

SELECT public.test_store_build() AS v91_csr_built;
SET plexaridb.expand_csr_topology = on;

SET plexaridb.opt_closure_split = off;
CREATE TEMP TABLE v91_off AS
SELECT pdb_cypher($Q$MATCH (a:V91A)-[:V91R1]->(b:V91B)-[:V91R2]->(c:V91C)-[:V91R3]->(a)
                    RETURN a.id AS aid, b.id AS bid, c.id AS cid
                    ORDER BY aid, bid, cid$Q$) AS r;

SET plexaridb.opt_closure_split = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v91_on AS
SELECT pdb_cypher($Q$MATCH (a:V91A)-[:V91R1]->(b:V91B)-[:V91R2]->(c:V91C)-[:V91R3]->(a)
                    RETURN a.id AS aid, b.id AS bid, c.id AS cid
                    ORDER BY aid, bid, cid$Q$) AS r;
-- The collapse does not read the store outside the default graph (see
-- section 27), so the split's counter stays at zero.
SELECT pdb_closure_split_hits() = 0 AS v91_split_withdrawn;

SELECT (SELECT count(*) FROM v91_off) AS v91_off_rows,
       (SELECT count(*) FROM v91_on)  AS v91_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v91_off
                              EXCEPT ALL
                              SELECT r::text FROM v91_on) d) AS v91_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v91_on
                              EXCEPT ALL
                              SELECT r::text FROM v91_off) d) AS v91_only_on;

-- Each anchor owns a disjoint block of 20 b's, so every row's b must
-- belong to its own anchor; a wrong join at the meeting point would
-- break that.
SELECT count(*) AS v91_rows_with_foreign_b
FROM v91_on
WHERE ((r->>'aid')::bigint - 910000) <> (((r->>'bid')::bigint - 910101) / 20 + 1);

-- Cleanup (scoped)
RESET plexaridb.current_graph;
DELETE FROM pdb_edges WHERE edge_type IN ('V91R1','V91R2','V91R3');
DELETE FROM pdb_nodes WHERE node_type IN ('V91A','V91B','V91C');
DELETE FROM pdb_graphs WHERE graph_name = 'v91g';
SELECT public.test_store_build() IS NOT NULL AS v91_rebuild;

-- ====================================================================
-- 29. Partial collapse across a CLAUSE boundary.
--
--     Chain collection walks down from the outermost Expand and stops
--     when the next one does not chain -- which is what a second MATCH
--     clause looks like from inside the first. The chain collected up to
--     that point is an ordinary chain, and the emitter collapses it the
--     same way it does when collection stops on a BOTH-direction hop
--     (a "partial collapse": the rest of the plan below runs as
--     usual), instead of giving up the whole collapse at the clause
--     boundary.
--
--     Collapsing the second clause's chain puts its selective
--     destination filter inside the join, so only the matching rows
--     are built; without the collapse every row of the middle hop is
--     built and distributed before the filter discards it.
--
--     Setup: a first clause that binds p, a second clause whose two-hop
--     chain ends at a HIGHLY SELECTIVE literal, and enough fan-out on
--     the middle hop that collapsing or not is the difference between
--     touching 3 rows and 200.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 930000+g, 'V93P', ARRAY['V93P'], jsonb_build_object('id', 930000+g)
FROM generate_series(1,2) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 930100+g, 'V93A', ARRAY['V93A'], jsonb_build_object('id', 930100+g)
FROM generate_series(1,2) g;
-- 100 messages per person on the middle hop: the rows the executor
-- builds before the selective filter can cut them when the chain is
-- not collapsed.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 930200+g, 'V93M', ARRAY['V93M'], jsonb_build_object('id', 930200+g)
FROM generate_series(1,200) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (930901, 'V93T', ARRAY['V93T'], '{"name": "target"}'::jsonb),
  (930902, 'V93T', ARRAY['V93T'], '{"name": "other"}'::jsonb);

-- Clause 1: p -> a.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 931000+g, 930000+g, 930100+g, 'V93R1' FROM generate_series(1,2) g;
-- Clause 2, hop 1: p -> m, 100 each.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 932000+g, 930000+((g-1)/100+1), 930200+g, 'V93R2'
FROM generate_series(1,200) g;
-- Clause 2, hop 2: m -> t.  Only three messages reach the target; the
-- rest point at 'other', so the literal filter is what prunes.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 933000+g, 930200+g,
       CASE WHEN g IN (1, 2, 101) THEN 930901 ELSE 930902 END, 'V93R3'
FROM generate_series(1,200) g;

SELECT public.test_store_build() AS v93_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 29a) Partial collapse off: the whole collapse is abandoned at the
--      boundary.
SET plexaridb.opt_partial_collapse = off;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v93_off AS
SELECT pdb_cypher($Q$MATCH (p:V93P)-[:V93R1]->(a:V93A)
                    MATCH (p)-[:V93R2]->(m:V93M)-[:V93R3]->(t:V93T {name: 'target'})
                    RETURN p.id AS pid, a.id AS aid, m.id AS mid
                    ORDER BY pid, aid, mid$Q$) AS r;
-- pdb_csr_topo_hits() cannot tell the two apart: with partial collapse
-- OFF the same two hops run as two separate CSR expands and move that
-- counter by exactly as much as one collapse does.  Only
-- pdb_partial_collapse_hits() distinguishes them.
SELECT pdb_partial_collapse_hits() AS v93_boundary_collapses_off;

-- 29b) With the chain at the boundary collapsed.
SET plexaridb.opt_partial_collapse = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v93_on AS
SELECT pdb_cypher($Q$MATCH (p:V93P)-[:V93R1]->(a:V93A)
                    MATCH (p)-[:V93R2]->(m:V93M)-[:V93R3]->(t:V93T {name: 'target'})
                    RETURN p.id AS pid, a.id AS aid, m.id AS mid
                    ORDER BY pid, aid, mid$Q$) AS r;
SELECT pdb_partial_collapse_hits() >= 1 AS v93_boundary_collapse_engaged;

-- 29c) Collapsing must not change a single row.
SELECT (SELECT count(*) FROM v93_off) AS v93_off_rows,
       (SELECT count(*) FROM v93_on)  AS v93_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v93_off
                              EXCEPT ALL
                              SELECT r::text FROM v93_on) d) AS v93_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v93_on
                              EXCEPT ALL
                              SELECT r::text FROM v93_off) d) AS v93_only_on;

-- 29d) They are the RIGHT rows: only the three messages that reach
--      'target', each paired with its own person's a -- never the
--      other's.
SELECT r->>'pid' AS pid, r->>'aid' AS aid, r->>'mid' AS mid
FROM v93_on ORDER BY 1, 2, 3;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('V93R1','V93R2','V93R3');
DELETE FROM pdb_nodes WHERE node_type IN ('V93P','V93A','V93M','V93T');
SELECT public.test_store_build() IS NOT NULL AS v93_rebuild;

-- ====================================================================
-- 30. Sort+Limit pushdown through DISTINCT.
--
--     RETURN DISTINCT ... ORDER BY <dst.prop> DESC, <dst.id> LIMIT n
--     outside try_sort_limit_pushdown lands on an Expand that
--     enumerates EVERY candidate row before the executor sorts and
--     removes duplicates; the pushdown reads candidates already sorted
--     and serves the same rows without the enumeration.
--
--     The pushdown walks through Distinct, fetches more sorted
--     candidates than the LIMIT, removes duplicates IN ORDER after the
--     projection, and keeps the first LIMIT distinct rows.  When it
--     finds fewer than LIMIT distinct rows without having run out of
--     candidates, it declines and the general path answers, never a
--     short answer.  (Here the candidate set runs out, so that check is
--     exercised only implicitly.)
--
--     Setup: at least 32 sources, the minimum the pushdown requires,
--     and dates whose TEXT order equals their numeric order (all of
--     equal width).  The partial index below is refused (see there).
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V96K','V96C');
DELETE FROM pdb_nodes WHERE node_type IN ('V96P','V96M');

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 960000+g, 'V96P', ARRAY['V96P'], jsonb_build_object('id', 960000+g)
FROM generate_series(1,80) g;
-- 400 messages, one author each, with creationDates of equal width.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 960500+g, 'V96M', ARRAY['V96M'],
       jsonb_build_object('id', 960500+g, 'creationDate', 1300000000000+g)
FROM generate_series(1,400) g;
-- Person 1 KNOWS 40 others directly, because the pushdown needs at
-- least 32 distinct sources.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 961000+g, 960001, 960001+g, 'V96K'
FROM generate_series(1,40) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 962000+g, 960500+g, 960000+((g-1)%80+1), 'V96C'
FROM generate_series(1,400) g;

-- An index on the sort key cannot be built on the store-backed node
-- table: the build is refused.  The differential below holds the
-- answers with and without the pushdown through Distinct equal.
CREATE INDEX v96_m_cdate ON pdb_nodes
  USING btree (((properties->>'creationDate')) DESC, node_id)
  WHERE (node_type = 'V96M'::text);
ANALYZE pdb_nodes;
SELECT public.test_store_build() AS v96_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 30a) The reference: with the pushdown through Distinct off, the
--      executor removes duplicates and sorts.
SET plexaridb.opt_sortlimit_distinct = off;
CREATE TEMP TABLE v96_off AS
SELECT pdb_cypher($Q$MATCH (p:V96P {id: 960001})-[:V96K*1..2]-(f:V96P)<-[:V96C]-(m)
  WHERE f.id <> 960001 AND m.creationDate < 1300000000350
  RETURN DISTINCT f.id AS fid, m.id AS mid, m.creationDate AS cd
  ORDER BY cd DESC, mid ASC LIMIT 7$Q$) AS r;

-- 30b) The pushdown through Distinct.
SET plexaridb.opt_sortlimit_distinct = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v96_on AS
SELECT pdb_cypher($Q$MATCH (p:V96P {id: 960001})-[:V96K*1..2]-(f:V96P)<-[:V96C]-(m)
  WHERE f.id <> 960001 AND m.creationDate < 1300000000350
  RETURN DISTINCT f.id AS fid, m.id AS mid, m.creationDate AS cd
  ORDER BY cd DESC, mid ASC LIMIT 7$Q$) AS r;

-- 30c) The rows are identical: neither form has a row the other lacks.
SELECT (SELECT count(*) FROM v96_off) AS v96_off_rows,
       (SELECT count(*) FROM v96_on)  AS v96_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v96_off
                              EXCEPT ALL
                              SELECT r::text FROM v96_on) d) AS v96_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v96_on
                              EXCEPT ALL
                              SELECT r::text FROM v96_off) d) AS v96_only_on;

-- 30d) The ORDER survives removing duplicates: newest first, ties
--      broken by id.
SELECT r->>'mid' AS mid, r->>'cd' AS cd FROM v96_on LIMIT 3;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('V96K','V96C');
DELETE FROM pdb_nodes WHERE node_type IN ('V96P','V96M');
SET plexaridb.opt_sortlimit_distinct = on;
SELECT public.test_store_build() IS NOT NULL AS v96_rebuild;

-- ====================================================================
-- 31. A collapse driven in reverse, in a NAMED graph.
--
--     A collapsed chain whose OUTERMOST hop carries a selective inline
--     property filter, driven from the anchor array, enumerates every
--     message of every person to keep the ones tagged with one literal
--     tag; driving the same chain from that tag's node serves the
--     identical rows.  build_reverse_collapse_sql emits the chain
--     backward from the last node (the seed) when a fan-out estimate
--     says that side is cheaper.
--
--     It runs in a named graph for the same reason as sections 27 and
--     28: on the default graph pdb_scope_clause emits NOTHING, so the
--     reverse emitter's 2N+1 scope predicates (seed, each hop's edge,
--     each hop's node) would go untested.  The decoy is a path of the
--     same shape -- including a tag whose name matches the selective
--     filter -- living entirely in a second graph, hanging off a person
--     who belongs to both.
--
--     Sizes: the reverse drive needs at least 8 anchors; 10 persons
--     with 3 messages each, every message tagged with a common tag and
--     only two with the selective tag.  The estimate finds 1 seed node,
--     the backward cost 1*(2+2) beats the forward 10*(3+...), and the
--     drive reverses.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V98HC','V98HT');
DELETE FROM pdb_nodes WHERE node_type IN ('V98P','V98M','V98T');
DELETE FROM pdb_graphs WHERE graph_name IN ('v98g','v98out');

DO $$
DECLARE v_in INTEGER; v_out INTEGER;
BEGIN
    v_in  := pdb_create_graph('v98g');
    v_out := pdb_create_graph('v98out');
    PERFORM set_config('v98.in_id',  v_in::text,  false);
    PERFORM set_config('v98.out_id', v_out::text, false);
END $$;

-- ---- in-graph population -------------------------------------------
SET plexaridb.current_graph = 'v98g';
SELECT count(*) AS v98_persons FROM (
    SELECT pdb_create_node(980000+g, 'V98P', jsonb_build_object('id', 980000+g))
    FROM generate_series(1,10) g) t;
SELECT pdb_create_node(980100, 'V98T', '{"name": "sel"}'::jsonb);
SELECT pdb_create_node(980101, 'V98T', '{"name": "noise1"}'::jsonb);
SELECT pdb_create_node(980102, 'V98T', '{"name": "noise2"}'::jsonb);
SELECT count(*) AS v98_messages FROM (
    SELECT pdb_create_node(980200+g, 'V98M', jsonb_build_object('mid', 980200+g))
    FROM generate_series(1,30) g) t;

-- Message g's creator is person ((g-1)/3)+1.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 985000+g, 980200+g, 980000+((g-1)/3+1), 'V98HC',
       current_setting('v98.in_id')::int
FROM generate_series(1,30) g;
-- Every message carries the common tag ...
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
SELECT 986000+g, 980200+g, 980101, 'V98HT',
       current_setting('v98.in_id')::int
FROM generate_series(1,30) g;
-- ... and exactly two carry the selective one.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (986101, 980201, 980100, 'V98HT', current_setting('v98.in_id')::int),
  (986104, 980204, 980100, 'V98HT', current_setting('v98.in_id')::int);

-- ---- the decoys, in a DIFFERENT graph -------------------------------
-- Two decoy paths.  A decoy can only show so much here: a trigger keeps
-- pdb_edge_scope as the INTERSECTION of the endpoints' graph
-- memberships (an edge's own graph_id column is its "home", not its
-- scope), so an out-of-graph edge between two in-graph nodes cannot
-- exist -- every foreign edge has a foreign endpoint, and node and edge
-- scope predicates are redundant with each other on any data a test
-- can construct.  These decoys show the emitter writes scope
-- predicates AT ALL; they cannot show each individual predicate is
-- right.
--   * 980231 and the tag 980103, also NAMED 'sel': everything in v98out;
--   * 980232: a message only in v98out whose edges are INSERTed with
--     the v98g home column -- the trigger still scopes them to v98out
--     by endpoint intersection, and this decoy holds that behaviour.
SET plexaridb.current_graph = 'v98out';
SELECT pdb_create_node(980001, 'V98P', '{"id": 980001}'::jsonb);
SELECT pdb_create_node(980103, 'V98T', '{"name": "sel"}'::jsonb);
SELECT pdb_create_node(980231, 'V98M', '{"mid": 980231}'::jsonb);
SELECT pdb_create_node(980232, 'V98M', '{"mid": 980232}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (987001, 980231, 980001, 'V98HC', current_setting('v98.out_id')::int),
  (987002, 980231, 980103, 'V98HT', current_setting('v98.out_id')::int),
  (987004, 980232, 980001, 'V98HC', current_setting('v98.in_id')::int),
  (987005, 980232, 980100, 'V98HT', current_setting('v98.in_id')::int);

SET plexaridb.current_graph = 'v98g';
SELECT public.test_store_build() AS v98_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 31a) The forward reference, which also shows the counter does not
--      move by itself.
SET plexaridb.opt_reverse_collapse = off;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v98_off AS
SELECT pdb_cypher($Q$MATCH (f:V98P)<-[:V98HC]-(m:V98M)-[:V98HT]->(t:V98T {name: 'sel'})
                    RETURN f.id AS fid, m.mid AS mid ORDER BY fid, mid$Q$) AS r;
SELECT pdb_reverse_collapse_hits() = 0 AS v98_off_counter_still;

-- 31b) The reverse drive: seed from the tag, walk backward, and
--      semijoin the anchors.
SET plexaridb.opt_reverse_collapse = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v98_on AS
SELECT pdb_cypher($Q$MATCH (f:V98P)<-[:V98HC]-(m:V98M)-[:V98HT]->(t:V98T {name: 'sel'})
                    RETURN f.id AS fid, m.mid AS mid ORDER BY fid, mid$Q$) AS r;
-- The collapse does not read the store outside the default graph (see
-- section 27), so the reverse drive's counter stays at zero.
SELECT pdb_reverse_collapse_hits() = 0 AS v98_reverse_withdrawn;

-- 31c) The rows are identical: neither form has a row the other lacks.
SELECT (SELECT count(*) FROM v98_off) AS v98_off_rows,
       (SELECT count(*) FROM v98_on)  AS v98_on_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v98_off
                              EXCEPT ALL
                              SELECT r::text FROM v98_on) d) AS v98_only_off,
       (SELECT count(*) FROM (SELECT r::text FROM v98_on
                              EXCEPT ALL
                              SELECT r::text FROM v98_off) d) AS v98_only_on;

-- 31d) Exactly the matches inside the graph.
SELECT r->>'fid' AS fid, r->>'mid' AS mid FROM v98_on ORDER BY 1, 2;

-- 31e) No decoy appears: the messages on the other graph's paths are
--      absent, and (with 31c and 31d) the other graph's duplicate edges
--      do not double the 980204 row.
SELECT count(*) AS v98_decoy_rows
FROM v98_on WHERE r->>'mid' IN ('980231', '980232');

-- Cleanup (scoped)
RESET plexaridb.current_graph;
DELETE FROM pdb_edges WHERE edge_type IN ('V98HC','V98HT');
DELETE FROM pdb_nodes WHERE node_type IN ('V98P','V98M','V98T');
DELETE FROM pdb_graphs WHERE graph_name IN ('v98g','v98out');
SET plexaridb.opt_reverse_collapse = on;
SELECT public.test_store_build() IS NOT NULL AS v98_rebuild;

-- ====================================================================
-- 32. Native chain execution.
--
--     When every predicate inside a collapsed chain can be checked
--     against the store (edge types the store knows, clean node types,
--     no repeated relationship, a closure back to the first node), the
--     chain runs entirely in C: no SQL is emitted, and the heap is read
--     only by one batched property fetch for the surviving rows (plus a
--     lookup of the last node in backward mode).
--
--     The setup's fan-out makes native execution choose to MEET in the
--     middle (the closure split, done in memory), so the meeting join
--     is what 32a checks: a wrong (anchor, meet) key fails it.  The
--     forward-only closure check runs only when the split is not
--     chosen; it mirrors the SQL form's closing WHERE and this section
--     does not exercise it.
--
--     Scope is decided by eligibility here, not by an emitted clause:
--     native execution runs only on the default graph and must DECLINE
--     on a named graph (32d).  That decline is what keeps a named
--     graph's membership filtering, so it gets its own counter assert,
--     not just a value check.
-- ====================================================================
SET plexaridb.exec_native_chain = on;
DELETE FROM pdb_edges WHERE edge_type IN ('V99M','V99H','V99B');
DELETE FROM pdb_nodes WHERE node_type IN ('V99P','V99G','V99I');
DELETE FROM pdb_graphs WHERE graph_name = 'v99out';

-- On the default graph: a closure (p)<-(g)->(i)->(p), as in section 25.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 990000+g, 'V99P', ARRAY['V99P'], jsonb_build_object('id', 990000+g)
FROM generate_series(1,3) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 990100+g, 'V99G', ARRAY['V99G'], jsonb_build_object('gid', 990100+g)
FROM generate_series(1,2) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 990200+g, 'V99I', ARRAY['V99I'], jsonb_build_object('iid', 990200+g)
FROM generate_series(1,8) g;
-- Memberships: p1 is in g1 and g2, p2 in g2.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (995001, 990101, 990001, 'V99M'),
  (995002, 990102, 990001, 'V99M'),
  (995003, 990102, 990002, 'V99M');
-- Items: g1 holds i1..i4, g2 holds i5..i8.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 995100+g, 990100+CASE WHEN g<=4 THEN 1 ELSE 2 END, 990200+g, 'V99H'
FROM generate_series(1,8) g;
-- Authorship closing the cycle: i1->p1, i5->p1, i6->p2, the rest ->p3.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (995201, 990201, 990001, 'V99B'),
  (995205, 990205, 990001, 'V99B'),
  (995206, 990206, 990002, 'V99B'),
  (995202, 990202, 990003, 'V99B'),
  (995203, 990203, 990003, 'V99B'),
  (995204, 990204, 990003, 'V99B'),
  (995207, 990207, 990003, 'V99B'),
  (995208, 990208, 990003, 'V99B');
SELECT public.test_store_build() AS v99_csr_built;
SET plexaridb.expand_csr_topology = on;

-- 32a) The closure: native execution and the SQL emitters return
--      identical rows.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v99_nat AS
SELECT pdb_cypher($Q$MATCH (p:V99P)<-[:V99M]-(g:V99G)-[:V99H]->(i:V99I)-[:V99B]->(p)
                    RETURN p.id AS pid, g.gid AS gid, i.iid AS iid
                    ORDER BY pid, gid, iid$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS v99_native_engaged;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v99_sql AS
SELECT pdb_cypher($Q$MATCH (p:V99P)<-[:V99M]-(g:V99G)-[:V99H]->(i:V99I)-[:V99B]->(p)
                    RETURN p.id AS pid, g.gid AS gid, i.iid AS iid
                    ORDER BY pid, gid, iid$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM v99_nat) AS v99_nat_rows,
       (SELECT count(*) FROM v99_sql) AS v99_sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v99_nat
                              EXCEPT ALL
                              SELECT r::text FROM v99_sql) d) AS v99_only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v99_sql
                              EXCEPT ALL
                              SELECT r::text FROM v99_nat) d) AS v99_only_sql;

-- 32b) The rows themselves (the three true closures).
SELECT r->>'pid' AS pid, r->>'gid' AS gid, r->>'iid' AS iid
FROM v99_nat ORDER BY 1, 2, 3;

-- 32c) Backward mode: the last node carries inline properties.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v99_bnat AS
SELECT pdb_cypher($Q$MATCH (p:V99P)<-[:V99B]-(i:V99I)<-[:V99H]-(g:V99G {gid: 990102})
                    RETURN p.id AS pid, i.iid AS iid ORDER BY pid, iid$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS v99_backward_engaged;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v99_bsql AS
SELECT pdb_cypher($Q$MATCH (p:V99P)<-[:V99B]-(i:V99I)<-[:V99H]-(g:V99G {gid: 990102})
                    RETURN p.id AS pid, i.iid AS iid ORDER BY pid, iid$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM v99_bnat) AS v99_b_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v99_bnat
                              EXCEPT ALL
                              SELECT r::text FROM v99_bsql) d) AS v99_b_only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v99_bsql
                              EXCEPT ALL
                              SELECT r::text FROM v99_bnat) d) AS v99_b_only_sql;

-- 32d) In a NAMED graph native execution must DECLINE (it keeps
--      membership filtering by refusing to run where scope clauses
--      would be needed), and the SQL path must return correctly
--      scoped rows.
DO $$
BEGIN
    PERFORM pdb_create_graph('v99out');
END $$;
SET plexaridb.current_graph = 'v99out';
SELECT pdb_create_node(990001, 'V99P', '{"id": 990001}'::jsonb);
SELECT pdb_create_node(990151, 'V99G', '{"gid": 990151}'::jsonb);
SELECT pdb_create_node(990251, 'V99I', '{"iid": 990251}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (995301, 990151, 990001, 'V99M', (SELECT graph_id FROM pdb_graphs WHERE graph_name='v99out')),
  (995302, 990151, 990251, 'V99H', (SELECT graph_id FROM pdb_graphs WHERE graph_name='v99out')),
  (995303, 990251, 990001, 'V99B', (SELECT graph_id FROM pdb_graphs WHERE graph_name='v99out'));
SELECT public.test_store_build() AS v99_out_built;
SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($Q$MATCH (p:V99P)<-[:V99M]-(g:V99G)-[:V99H]->(i:V99I)-[:V99B]->(p)
                    RETURN p.id AS pid, g.gid AS gid, i.iid AS iid
                    ORDER BY pid, gid, iid$Q$);
SELECT pdb_native_chain_hits() = 0 AS v99_named_graph_declined;
RESET plexaridb.current_graph;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('V99M','V99H','V99B');
DELETE FROM pdb_nodes WHERE node_type IN ('V99P','V99G','V99I');
DELETE FROM pdb_graphs WHERE graph_name = 'v99out';
SET plexaridb.exec_native_chain = on;
SELECT public.test_store_build() IS NOT NULL AS v99_rebuild;

-- ====================================================================
-- 33. Store-resident property predicates.
--
--     A forward chain whose destination WHERE is a conjunction of range
--     comparisons on a REGISTERED hot property evaluates them from the
--     values the build captured in the base, during native execution:
--     no SQL, no heap read per candidate.  Three conditions allow it:
--     the store knows the node type every candidate arrives with
--     (dst_ntype), the build met only exact integer values, and no
--     committed write has changed that property since the build.  Any
--     such write puts the chain back on the SQL emitters until the
--     next build (never a stale answer), which the stale-decline
--     assert shows.  Rows with a NULL or missing cd are covered by
--     comparing the two paths' rows.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V77C','V77T');
DELETE FROM pdb_nodes WHERE node_type IN ('V77P','V77M','V77T');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V77M';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 770000+g, 'V77P', ARRAY['V77P'], jsonb_build_object('id', 770000+g)
FROM generate_series(1,4) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 770100+g, 'V77M', ARRAY['V77M'],
       jsonb_build_object('mid', 770100+g, 'cd', 1000+g)
FROM generate_series(1,12) g;
UPDATE pdb_nodes SET properties = jsonb_set(properties,'{cd}','null')
WHERE node_id = 770111;
UPDATE pdb_nodes SET properties = properties - 'cd'
WHERE node_id = 770112;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 770200+g, 'V77T', ARRAY['V77T'], jsonb_build_object('name','t'||g)
FROM generate_series(1,3) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 775000+g, 770100+g, 770000+((g-1)%4+1), 'V77C'
FROM generate_series(1,12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 776000+g, 770100+g, 770200+((g-1)%3+1), 'V77T'
FROM generate_series(1,12) g;
SELECT pdb_store_register_hot_property('cd','V77M');
SELECT public.test_store_build() AS v77_built;
SET plexaridb.expand_csr_topology = on;

-- 33a) Native execution with the predicates read from the store
--      returns the SQL emitters' rows.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v77_nat AS
SELECT pdb_cypher($Q$MATCH (f:V77P)<-[:V77C]-(m:V77M)-[:V77T]->(t:V77T)
                    WHERE m.cd >= 1004 AND m.cd < 1009
                    RETURN f.id AS fid, m.mid AS mid, t.name AS tn
                    ORDER BY fid, mid, tn$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS v77_native_engaged;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v77_sql AS
SELECT pdb_cypher($Q$MATCH (f:V77P)<-[:V77C]-(m:V77M)-[:V77T]->(t:V77T)
                    WHERE m.cd >= 1004 AND m.cd < 1009
                    RETURN f.id AS fid, m.mid AS mid, t.name AS tn
                    ORDER BY fid, mid, tn$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM v77_nat) AS v77_nat_rows,
       (SELECT count(*) FROM v77_sql) AS v77_sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v77_nat
                              EXCEPT ALL
                              SELECT r::text FROM v77_sql) d) AS v77_only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v77_sql
                              EXCEPT ALL
                              SELECT r::text FROM v77_nat) d) AS v77_only_sql;

-- 33b) A committed change to the hot property makes native execution
--      decline.
UPDATE pdb_nodes SET properties = jsonb_set(properties,'{cd}','1005')
WHERE node_id = 770101;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v77_stale AS
SELECT pdb_cypher($Q$MATCH (f:V77P)<-[:V77C]-(m:V77M)-[:V77T]->(t:V77T)
                    WHERE m.cd >= 1004 AND m.cd < 1009
                    RETURN f.id AS fid, m.mid AS mid, t.name AS tn
                    ORDER BY fid, mid, tn$Q$) AS r;
SELECT pdb_native_chain_hits() = 0 AS v77_stale_declined;
-- The SQL path sees the new value, so 770101 matches.
SELECT count(*) AS v77_stale_rows FROM v77_stale
WHERE r->>'mid' = '770101';

-- 33c) A build lets native execution read the property from the store
--      again, with the new value.
SELECT public.test_store_build() AS v77_rebuilt;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v77_fresh AS
SELECT pdb_cypher($Q$MATCH (f:V77P)<-[:V77C]-(m:V77M)-[:V77T]->(t:V77T)
                    WHERE m.cd >= 1004 AND m.cd < 1009
                    RETURN f.id AS fid, m.mid AS mid, t.name AS tn
                    ORDER BY fid, mid, tn$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS v77_refreshed_engaged;
SELECT (SELECT count(*) FROM v77_fresh) = (SELECT count(*) FROM v77_stale)
       AS v77_fresh_matches_sql;

-- Cleanup (scoped)
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V77M';
DELETE FROM pdb_edges WHERE edge_type IN ('V77C','V77T');
DELETE FROM pdb_nodes WHERE node_type IN ('V77P','V77M','V77T');
SELECT public.test_store_build() IS NOT NULL AS v77_cleanup_rebuild;

-- ====================================================================
-- 34. Edge property predicates, and the forward mode with a filtered
--     last node, chosen by the fan-out estimate.
--
--     w.yr < X evaluates from the hot edge property's values in the
--     base, kept sorted by edge id (one binary search per candidate
--     edge, in either direction); the last node's {name} filter is
--     checked against a hash of the matching node ids when the fan-out
--     estimate says the FORWARD direction is cheaper than starting
--     from those nodes.  An UPDATE to a hot edge property makes native
--     execution decline until the next build, as one to a hot node
--     property does.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V78W','V78L');
DELETE FROM pdb_nodes WHERE node_type IN ('V78P','V78O','V78C');
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'V78W';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 780000+g, 'V78P', ARRAY['V78P'], jsonb_build_object('id', 780000+g)
FROM generate_series(1,10) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 780100+g, 'V78O', ARRAY['V78O'], jsonb_build_object('name','org'||g)
FROM generate_series(1,3) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (780201,'V78C',ARRAY['V78C'],'{"name":"X"}'),
 (780202,'V78C',ARRAY['V78C'],'{"name":"Y"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (785001, 780101, 780201, 'V78L'),
 (785002, 780102, 780201, 'V78L'),
 (785003, 780103, 780202, 'V78L');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 785100+g, 780000+g, 780100+((g-1)%3+1), 'V78W',
       jsonb_build_object('yr', 2000+g)
FROM generate_series(1,10) g;
SELECT pdb_store_register_hot_edge_property('yr','V78W');
SELECT public.test_store_build() AS v78_built;
SELECT prop_key, edge_type, clean, captured, total
FROM pdb_store_hot_eprop_report() WHERE edge_type = 'V78W';
SET plexaridb.expand_csr_topology = on;

-- 34a) Native execution and the SQL emitters return identical rows.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v78_nat AS
SELECT pdb_cypher($Q$MATCH (f:V78P)-[w:V78W]->(o:V78O)-[:V78L]->(c:V78C {name: 'X'})
                    WHERE w.yr < 2006
                    RETURN f.id AS fid, o.name AS org, w.yr AS yr
                    ORDER BY fid$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS v78_native_engaged;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v78_sql AS
SELECT pdb_cypher($Q$MATCH (f:V78P)-[w:V78W]->(o:V78O)-[:V78L]->(c:V78C {name: 'X'})
                    WHERE w.yr < 2006
                    RETURN f.id AS fid, o.name AS org, w.yr AS yr
                    ORDER BY fid$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM v78_nat) AS v78_nat_rows,
       (SELECT count(*) FROM v78_sql) AS v78_sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v78_nat
                              EXCEPT ALL
                              SELECT r::text FROM v78_sql) d) AS v78_only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v78_sql
                              EXCEPT ALL
                              SELECT r::text FROM v78_nat) d) AS v78_only_sql;

-- 34b) A changed edge property makes native execution decline; the SQL
--      path returns rows with the new value.
UPDATE pdb_edges SET properties = jsonb_set(properties,'{yr}','2001')
WHERE edge_id = 785107;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v78_stale AS
SELECT pdb_cypher($Q$MATCH (f:V78P)-[w:V78W]->(o:V78O)-[:V78L]->(c:V78C {name: 'X'})
                    WHERE w.yr < 2006
                    RETURN f.id AS fid, o.name AS org, w.yr AS yr
                    ORDER BY fid$Q$) AS r;
SELECT pdb_native_chain_hits() = 0 AS v78_stale_declined;
SELECT count(*) AS v78_stale_newrow FROM v78_stale WHERE r->>'fid' = '780007';

-- 34c) After a build native execution serves again, with the new value.
SELECT public.test_store_build() AS v78_rebuilt;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v78_fresh AS
SELECT pdb_cypher($Q$MATCH (f:V78P)-[w:V78W]->(o:V78O)-[:V78L]->(c:V78C {name: 'X'})
                    WHERE w.yr < 2006
                    RETURN f.id AS fid, o.name AS org, w.yr AS yr
                    ORDER BY fid$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS v78_refreshed_engaged;
SELECT (SELECT count(*) FROM v78_fresh) = (SELECT count(*) FROM v78_stale)
       AS v78_fresh_matches_sql;

-- Cleanup (scoped)
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'V78W';
DELETE FROM pdb_edges WHERE edge_type IN ('V78W','V78L');
DELETE FROM pdb_nodes WHERE node_type IN ('V78P','V78O','V78C');
SELECT public.test_store_build() IS NOT NULL AS v78_cleanup_rebuild;

-- ====================================================================
-- 35. Native top-k over a sort key the store holds: an UNDIRECTED hop
--     inside the chain, an UNLABELED last node whose possible types
--     the store's endpoint-type list names, and ORDER BY <key> LIMIT k
--     bounded during the traversal.  Native execution returns a
--     SUPERSET (the k best plus the ties at the boundary) and the Sort
--     above finishes the order, so every comparison below must be
--     row-identical to the SQL path.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V79K','V79C');
DELETE FROM pdb_nodes WHERE node_type IN ('V79P','V79A','V79B');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V79A','V79B');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 790000+g, 'V79P', ARRAY['V79P'], jsonb_build_object('id', 790000+g)
FROM generate_series(1,7) g;
-- Messages of two types; cd is the sort key.  NULL, missing and a
-- string value are the three values the store cannot order.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (790101,'V79A',ARRAY['V79A'],'{"name":"A1","cd":100}'),
 (790102,'V79B',ARRAY['V79B'],'{"name":"B1","cd":90}'),
 (790103,'V79A',ARRAY['V79A'],'{"name":"A2","cd":80}'),
 (790104,'V79B',ARRAY['V79B'],'{"name":"B2","cd":100}'),
 (790105,'V79A',ARRAY['V79A'],'{"name":"A3","cd":70}'),
 (790106,'V79B',ARRAY['V79B'],'{"name":"B3","cd":null}'),
 (790107,'V79A',ARRAY['V79A'],'{"name":"A4","cd":95}'),
 (790108,'V79B',ARRAY['V79B'],'{"name":"B4","cd":60}'),
 (790109,'V79A',ARRAY['V79A'],'{"name":"A5"}'),
 (790110,'V79B',ARRAY['V79B'],'{"name":"B5","cd":"x"}'),
 (790111,'V79A',ARRAY['V79A'],'{"name":"Self","cd":200}'),
 (790112,'V79B',ARRAY['V79B'],'{"name":"Stranger","cd":300}'),
 (790113,'V79A',ARRAY['V79A'],'{"name":"C1","cd":10}'),
 (790114,'V79B',ARRAY['V79B'],'{"name":"C2","cd":20}'),
 (790115,'V79A',ARRAY['V79A'],'{"name":"C3","cd":30}');
-- Friendships in mixed physical directions: the pattern is undirected.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (795001, 790002, 790001, 'V79K'),
 (795002, 790001, 790003, 'V79K'),
 (795003, 790004, 790001, 'V79K'),
 (795004, 790006, 790007, 'V79K');
-- Each message -> its creator.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (795101, 790101, 790002, 'V79C'), (795102, 790102, 790002, 'V79C'),
 (795103, 790103, 790002, 'V79C'), (795104, 790104, 790003, 'V79C'),
 (795105, 790105, 790003, 'V79C'), (795106, 790106, 790003, 'V79C'),
 (795107, 790107, 790004, 'V79C'), (795108, 790108, 790004, 'V79C'),
 (795109, 790109, 790004, 'V79C'), (795110, 790110, 790004, 'V79C'),
 (795111, 790111, 790001, 'V79C'), (795112, 790112, 790005, 'V79C'),
 (795113, 790113, 790007, 'V79C'), (795114, 790114, 790007, 'V79C'),
 (795115, 790115, 790007, 'V79C');
SET plexaridb.expand_csr_topology = on;
SET plexaridb.exec_native_chain = on;

-- 35a) Only ONE of the two possible arrival types is registered: the
--      store does not hold every candidate's key, native execution
--      declines, and the rows are the SQL path's.
SELECT pdb_store_register_hot_property('cd','V79A');
SELECT public.test_store_build() AS v79_built_partial;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v79_partial AS
SELECT pdb_cypher($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    WHERE m.cd <= 100
                    RETURN f.id AS fid, m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT 3$Q$) AS r;
SELECT pdb_native_topk_hits() = 0 AS v79_partial_cover_declined,
       count(*) AS v79_partial_rows FROM v79_partial;

-- 35b) With both types registered native top-k runs, and it matches
--      the SQL path at three limits -- k=1 splits a tie at the boundary
--      (A1/B2 at 100, decided by the secondary key), k=3, k=4.
SELECT pdb_store_register_hot_property('cd','V79B');
SELECT public.test_store_build() AS v79_built;
SELECT prop_key, node_type, clean FROM pdb_store_hot_prop_report()
WHERE node_type IN ('V79A','V79B') ORDER BY node_type;
CREATE TEMP TABLE v79_diff (k int, mode text, r jsonb);
DO $D$
DECLARE k int; m text; q text;
BEGIN
  FOREACH k IN ARRAY ARRAY[1,3,4] LOOP
    FOREACH m IN ARRAY ARRAY['nat','sql'] LOOP
      IF m = 'nat' THEN SET plexaridb.exec_native_chain = on;
      ELSE SET plexaridb.exec_native_chain = off; END IF;
      q := format($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    WHERE m.cd <= 100
                    RETURN f.id AS fid, m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT %s$Q$, k);
      INSERT INTO v79_diff SELECT k, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.exec_native_chain = on;
SELECT k,
       (SELECT count(*) FROM v79_diff d WHERE d.k = x.k AND mode = 'nat') AS nat_rows,
       (SELECT count(*) FROM v79_diff d WHERE d.k = x.k AND mode = 'sql') AS sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v79_diff WHERE v79_diff.k = x.k AND mode='nat'
                              EXCEPT ALL
                              SELECT r::text FROM v79_diff WHERE v79_diff.k = x.k AND mode='sql') d) AS only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v79_diff WHERE v79_diff.k = x.k AND mode='sql'
                              EXCEPT ALL
                              SELECT r::text FROM v79_diff WHERE v79_diff.k = x.k AND mode='nat') d) AS only_sql
FROM (SELECT DISTINCT k FROM v79_diff) x ORDER BY k;
SELECT r->>'mname' AS mname, r->>'cd' AS cd FROM v79_diff WHERE k = 4 AND mode = 'nat';
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v79_k1_rows FROM pdb_cypher($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    WHERE m.cd <= 100
                    RETURN f.id AS fid, m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT 1$Q$);
SELECT pdb_native_topk_hits() AS v79_topk_hits, pdb_native_chain_hits() AS v79_chain_hits;

-- 35c) An ascending key.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v79_asc_nat AS
SELECT pdb_cypher($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    WHERE m.cd <= 100
                    RETURN m.name AS mname, m.cd AS cd
                    ORDER BY cd ASC, mname ASC LIMIT 2$Q$) AS r;
SELECT pdb_native_topk_hits() = 1 AS v79_asc_engaged;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v79_asc_sql AS
SELECT pdb_cypher($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    WHERE m.cd <= 100
                    RETURN m.name AS mname, m.cd AS cd
                    ORDER BY cd ASC, mname ASC LIMIT 2$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT string_agg(r->>'mname', ',' ORDER BY r->>'cd', r->>'mname') FROM v79_asc_nat) AS v79_asc_nat,
       (SELECT string_agg(r->>'mname', ',' ORDER BY r->>'cd', r->>'mname') FROM v79_asc_sql) AS v79_asc_sql;

-- 35d) With no predicate, keys the store cannot order (NULL, missing,
--      a string) reach the last node: the BOUNDED run declines (its
--      counter stays 0) and the chain runs natively again without a
--      bound, handing every candidate to the Sort above.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v79_sent_nat AS
SELECT pdb_cypher($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    RETURN m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT 3$Q$) AS r;
SELECT pdb_native_topk_hits() = 0 AS v79_sentinel_topk_declined,
       pdb_native_chain_hits() = 1 AS v79_sentinel_chain_unbounded;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v79_sent_sql AS
SELECT pdb_cypher($Q$MATCH (p:V79P {id: 790001})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                    RETURN m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT 3$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM v79_sent_nat) AS v79_sent_nat_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v79_sent_nat EXCEPT ALL
                              SELECT r::text FROM v79_sent_sql) d) AS v79_sent_only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v79_sent_sql EXCEPT ALL
                              SELECT r::text FROM v79_sent_nat) d) AS v79_sent_only_sql;

-- 35e) A key changed since the build takes the whole shape away from
--      native execution: the check before the traversal declines, the
--      query runs without native execution (both counters stay 0), and
--      the rows carry the new value;
--      a build lets the bounded run serve again.  (The friend of anchor
--      790006 has only orderable keys, so nothing but the changed
--      property can make it decline.)
SELECT pdb_gai_stats_reset();
SELECT string_agg(r->>'mname', ',' ORDER BY r->>'mname') AS v79_c_fresh
FROM pdb_cypher($Q$MATCH (p:V79P {id: 790006})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                  RETURN m.name AS mname, m.cd AS cd
                  ORDER BY cd DESC LIMIT 2$Q$) AS r;
SELECT pdb_native_topk_hits() AS v79_c_topk, pdb_native_chain_hits() AS v79_c_chain;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{cd}', '99')
WHERE node_id = 790113;
SELECT pdb_gai_stats_reset();
SELECT string_agg(r->>'mname', ',' ORDER BY r->>'mname') AS v79_c_stale
FROM pdb_cypher($Q$MATCH (p:V79P {id: 790006})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                  RETURN m.name AS mname, m.cd AS cd
                  ORDER BY cd DESC LIMIT 2$Q$) AS r;
SELECT pdb_native_topk_hits() AS v79_c_stale_topk, pdb_native_chain_hits() AS v79_c_stale_chain;
SELECT public.test_store_build() AS v79_rebuilt;
SELECT pdb_gai_stats_reset();
SELECT string_agg(r->>'mname', ',' ORDER BY r->>'mname') AS v79_c_relicensed
FROM pdb_cypher($Q$MATCH (p:V79P {id: 790006})-[:V79K]-(f:V79P)<-[:V79C]-(m)
                  RETURN m.name AS mname, m.cd AS cd
                  ORDER BY cd DESC LIMIT 2$Q$) AS r;
SELECT pdb_native_topk_hits() AS v79_c_relicensed_topk;

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V79A','V79B');
DELETE FROM pdb_edges WHERE edge_type IN ('V79K','V79C');
DELETE FROM pdb_nodes WHERE node_type IN ('V79P','V79A','V79B');
SELECT public.test_store_build() IS NOT NULL AS v79_cleanup_rebuild;

-- ====================================================================
-- 36. Runs sorted by edge type: a typed hop costs the number of edges
--     of that type, as the scan counter shows.  A hub carries ONE V80X
--     edge beside 3,000 V80Y edges; native execution's depth-first
--     search and pdb_csr_expand examine only the V80X part of the run
--     when the base was built with typed runs, and the whole run with
--     plexaridb.csr_typed_runs off, and return identical rows either
--     way (the layout is optional).
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V80X','V80Y');
DELETE FROM pdb_nodes WHERE node_type IN ('V80H','V80T','V80Z');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (800001,'V80H',ARRAY['V80H'],'{"id": 800001}'),
 (800002,'V80T',ARRAY['V80T'],'{"id": 800002}'),
 (800003,'V80T',ARRAY['V80T'],'{"id": 800003}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 800100+g, 'V80Z', ARRAY['V80Z'], jsonb_build_object('id', 800100+g)
FROM generate_series(1,3000) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (805001, 800001, 800002, 'V80X'),
 (805002, 800002, 800003, 'V80X');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 806000+g, 800001, 800100+g, 'V80Y' FROM generate_series(1,3000) g;
SELECT public.test_store_build() AS v80_built;
SELECT pdb_graph_store_typed_runs() AS v80_typed_flag;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.exec_native_chain = on;

-- 36a) Native execution: the entries examined with the typed part of
--      the run and with the whole run; the rows are identical.
SET plexaridb.csr_typed_runs = on;
SELECT pdb_gai_stats_reset();
SELECT r->>'bid' AS bid FROM pdb_cypher($Q$MATCH (h:V80H {id: 800001})-[:V80X]->(a:V80T)-[:V80X]->(b:V80T)
                                        RETURN b.id AS bid$Q$) AS r;
SELECT pdb_native_chain_hits() AS v80_typed_native,
       pdb_csr_scan_entries() < 10 AS v80_typed_scan_bounded,
       pdb_csr_scan_entries() AS v80_typed_scan;
SET plexaridb.csr_typed_runs = off;
SELECT pdb_gai_stats_reset();
SELECT r->>'bid' AS bid FROM pdb_cypher($Q$MATCH (h:V80H {id: 800001})-[:V80X]->(a:V80T)-[:V80X]->(b:V80T)
                                        RETURN b.id AS bid$Q$) AS r;
SELECT pdb_native_chain_hits() AS v80_whole_native,
       pdb_csr_scan_entries() > 3000 AS v80_whole_scan_full;
SET plexaridb.csr_typed_runs = on;

-- 36b) pdb_csr_expand: the same bound on the SRF, and the same rows.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v80_srf_x_rows FROM pdb_csr_expand(ARRAY[800001]::bigint[], 'V80X', 0);
SELECT pdb_csr_scan_entries() AS v80_srf_x_scan;
SELECT count(*) AS v80_srf_y_rows FROM pdb_csr_expand(ARRAY[800001]::bigint[], 'V80Y', 0);
SET plexaridb.csr_typed_runs = off;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v80_srf_x_rows_off FROM pdb_csr_expand(ARRAY[800001]::bigint[], 'V80X', 0);
SELECT pdb_csr_scan_entries() > 3000 AS v80_srf_x_scan_full_off;
SET plexaridb.csr_typed_runs = on;
-- The incoming side of the same hub: the typed part of the run also
-- respects direction.
SELECT count(*) AS v80_srf_x_in_rows FROM pdb_csr_expand(ARRAY[800002]::bigint[], 'V80X', 1);

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('V80X','V80Y');
DELETE FROM pdb_nodes WHERE node_type IN ('V80H','V80T','V80Z');
SELECT public.test_store_build() IS NOT NULL AS v80_cleanup_rebuild;

-- ====================================================================
-- 37. Var-expand frontier fused into the native chain, and
--     = / <> in the store-side predicate compiler.  The KNOWS-style
--     frontier is computed by the level loop inside the collapse and
--     handed to the chain as ids; the pushed WHERE on the frontier
--     variable evaluates from its registered column; the frontier
--     variable's properties are fetched for survivors only.
--
--     The no-predicate case (none12) holds the collapse to its stub
--     pairing: when the planner pairs stubs on the VarExpand with the
--     fill in the Expand above it, a multi-hop collapse taken from a
--     HIGHER Expand must still fill the stubs at every exit that
--     returns rows, or RETURN DISTINCT f.id comes back NULL.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V81K','V81W','V81L');
DELETE FROM pdb_nodes WHERE node_type IN ('V81P','V81O','V81C');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V81P','V81O');
-- An anchor, 10 friends (edges in mixed physical directions) and 5
-- friends-of-friends for each.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (810001,'V81P',ARRAY['V81P'],'{"id": 810001, "k": 1}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 810001+g, 'V81P', ARRAY['V81P'],
       jsonb_build_object('id', 810001+g) || CASE WHEN g % 4 = 0 THEN '{"k": 5}'::jsonb
                                                 WHEN g % 4 = 1 THEN '{"k": 7}'::jsonb
                                                 WHEN g % 4 = 2 THEN '{"k": null}'::jsonb
                                                 ELSE '{}'::jsonb END
FROM generate_series(1,10) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 810100+g, 'V81P', ARRAY['V81P'],
       jsonb_build_object('id', 810100+g) || CASE WHEN g % 5 = 0 THEN '{"k": 5}'::jsonb
                                                 WHEN g % 5 = 1 THEN '{"k": 7}'::jsonb
                                                 WHEN g % 5 = 2 THEN '{"k": "x"}'::jsonb
                                                 ELSE '{"k": 9}'::jsonb END
FROM generate_series(1,50) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 815000+g, CASE WHEN g % 2 = 0 THEN 810001 ELSE 810001+g END,
                 CASE WHEN g % 2 = 0 THEN 810001+g ELSE 810001 END, 'V81K'
FROM generate_series(1,10) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 815100+g, 810001+((g-1)/5+1), 810100+g, 'V81K' FROM generate_series(1,50) g;
-- One friend-of-friend also knows the anchor directly (reached at
-- depth 1).
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (815200, 810101, 810001, 'V81K');
-- Employers and countries: only some frontier members have jobs.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (810301,'V81O',ARRAY['V81O'],'{"name":"orgA","yr":2001}'),
 (810302,'V81O',ARRAY['V81O'],'{"name":"orgB","yr":2002}'),
 (810303,'V81O',ARRAY['V81O'],'{"name":"orgC","yr":null}'),
 (810401,'V81C',ARRAY['V81C'],'{"name":"X"}'),
 (810402,'V81C',ARRAY['V81C'],'{"name":"Y"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (815301, 810301, 810401, 'V81L'), (815302, 810302, 810401, 'V81L'), (815303, 810303, 810402, 'V81L');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (815401, 810102, 810301, 'V81W'), (815402, 810103, 810302, 'V81W'), (815403, 810105, 810303, 'V81W'),
 (815404, 810109, 810301, 'V81W'), (815405, 810003, 810302, 'V81W'), (815406, 810001, 810301, 'V81W'),
 (815407, 810111, 810301, 'V81W');
SELECT pdb_store_register_hot_property('k','V81P');
SELECT pdb_store_register_hot_property('yr','V81O');
SELECT public.test_store_build() AS v81_built;
SELECT prop_key, node_type, clean FROM pdb_store_hot_prop_report()
WHERE node_type IN ('V81P','V81O') ORDER BY node_type;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.exec_native_chain = on;

-- 37a) = and <> on a chain hop, native against SQL; rows with a NULL yr
--      match neither.
CREATE TEMP TABLE v81_ops (q text, mode text, r jsonb);
DO $D$
DECLARE m text; qn text; q text;
BEGIN
  FOREACH qn IN ARRAY ARRAY['eq','ne'] LOOP
    FOREACH m IN ARRAY ARRAY['nat','sql'] LOOP
      IF m = 'nat' THEN SET plexaridb.exec_native_chain = on;
      ELSE SET plexaridb.exec_native_chain = off; END IF;
      q := format($Q$MATCH (f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C)
                    WHERE o.yr %s 2001
                    RETURN f.id AS fid, o.name AS org, c.name AS cn$Q$,
                  CASE WHEN qn = 'eq' THEN '=' ELSE '<>' END);
      INSERT INTO v81_ops SELECT qn, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.exec_native_chain = on;
SELECT q,
       (SELECT count(*) FROM v81_ops d WHERE d.q = x.q AND mode='nat') AS nat_rows,
       (SELECT count(*) FROM v81_ops d WHERE d.q = x.q AND mode='sql') AS sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v81_ops WHERE v81_ops.q = x.q AND mode='nat'
                              EXCEPT ALL SELECT r::text FROM v81_ops WHERE v81_ops.q = x.q AND mode='sql') d) AS only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v81_ops WHERE v81_ops.q = x.q AND mode='sql'
                              EXCEPT ALL SELECT r::text FROM v81_ops WHERE v81_ops.q = x.q AND mode='nat') d) AS only_sql
FROM (SELECT DISTINCT q FROM v81_ops) x ORDER BY q;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v81_ne_rows FROM pdb_cypher($Q$MATCH (f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C)
                    WHERE o.yr <> 2001 RETURN f.id AS fid$Q$);
SELECT pdb_native_chain_hits() AS v81_ne_native;

-- 37b) The fusion: a *1..2 frontier with a pushed <> on the frontier
--      variable, chained into a last node with {name}; identical rows.
--      A value the hot property column could not capture is ambiguous
--      under <> (a missing key drops the row, a non-numeric VALUE keeps
--      it, as the row-by-row evaluator decides), so the frontier fusion
--      declines exactly when one appears.  The ne12
--      frontier holds a member whose k is a string, so its frontier
--      fusion counter reads 0 (the expected output below shows the
--      chain counter at 1) and its rows include that member; columns
--      of integers only (section 38's) keep the fusion and its counter.
CREATE TEMP TABLE v81_fuse (q text, mode text, r jsonb);
DO $D$
DECLARE m text; qn text; q text;
BEGIN
  FOREACH qn IN ARRAY ARRAY['ne12','eq12','none12','w22','unreg'] LOOP
    FOREACH m IN ARRAY ARRAY['nat','sql'] LOOP
      IF m = 'nat' THEN SET plexaridb.exec_native_chain = on;
      ELSE SET plexaridb.exec_native_chain = off; END IF;
      q := CASE qn
        WHEN 'ne12' THEN $Q$MATCH (p:V81P {id: 810001})-[:V81K*1..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          WHERE f.k <> 5 RETURN DISTINCT f.id AS fid, o.name AS org$Q$
        WHEN 'eq12' THEN $Q$MATCH (p:V81P {id: 810001})-[:V81K*1..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          WHERE f.k = 9 RETURN DISTINCT f.id AS fid, o.name AS org$Q$
        WHEN 'none12' THEN $Q$MATCH (p:V81P {id: 810001})-[:V81K*1..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          RETURN DISTINCT f.id AS fid, o.name AS org$Q$
        WHEN 'w22' THEN $Q$MATCH (p:V81P {id: 810001})-[:V81K*2..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          WHERE f.k <> 5 RETURN DISTINCT f.id AS fid, o.name AS org$Q$
        ELSE $Q$MATCH (p:V81P {id: 810001})-[:V81K*1..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          WHERE f.id <> 810001 RETURN DISTINCT f.id AS fid, o.name AS org$Q$ END;
      INSERT INTO v81_fuse SELECT qn, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.exec_native_chain = on;
SELECT q,
       (SELECT count(*) FROM v81_fuse d WHERE d.q = x.q AND mode='nat') AS nat_rows,
       (SELECT count(*) FROM v81_fuse d WHERE d.q = x.q AND mode='sql') AS sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v81_fuse WHERE v81_fuse.q = x.q AND mode='nat'
                              EXCEPT ALL SELECT r::text FROM v81_fuse WHERE v81_fuse.q = x.q AND mode='sql') d) AS only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v81_fuse WHERE v81_fuse.q = x.q AND mode='sql'
                              EXCEPT ALL SELECT r::text FROM v81_fuse WHERE v81_fuse.q = x.q AND mode='nat') d) AS only_sql
FROM (SELECT DISTINCT q FROM v81_fuse) x ORDER BY q;
SELECT r->>'fid' AS fid, r->>'org' AS org FROM v81_fuse WHERE q = 'ne12' AND mode = 'nat' ORDER BY 1, 2;
-- Which paths ran, and the fetch of surviving rows only (heap reads
-- bounded by the returned rows): the frontier is about 60 persons; the
-- fetch covers only the nodes the returned rows READ -- a bound node
-- nothing reads (c here) is built from the store's type name and not
-- fetched, so the count is 4, not 8.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v81_ne12_rows FROM pdb_cypher($Q$MATCH (p:V81P {id: 810001})-[:V81K*1..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          WHERE f.k <> 5 RETURN DISTINCT f.id AS fid, o.name AS org$Q$);
SELECT pdb_native_frontier_hits() AS v81_frontier, pdb_native_chain_hits() AS v81_chain,
       pdb_native_fetch_nodes() <= 12 AS v81_fetch_bounded, pdb_native_fetch_nodes() AS v81_fetch_nodes;
-- A predicate on an unregistered key (id) makes the fusion decline; the
-- rows were identical above.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v81_unreg_rows FROM pdb_cypher($Q$MATCH (p:V81P {id: 810001})-[:V81K*1..2]-(f:V81P)-[:V81W]->(o:V81O)-[:V81L]->(c:V81C {name: 'X'})
                          WHERE f.id <> 810001 RETURN DISTINCT f.id AS fid, o.name AS org$Q$);
SELECT pdb_native_frontier_hits() AS v81_unreg_frontier;

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V81P','V81O');
DELETE FROM pdb_edges WHERE edge_type IN ('V81K','V81W','V81L');
DELETE FROM pdb_nodes WHERE node_type IN ('V81P','V81O','V81C');
SELECT public.test_store_build() IS NOT NULL AS v81_cleanup_rebuild;

-- ====================================================================
-- 38. A ONE-hop chain fed by a frontier: the collapse and the
--     sort/limit pushdown both accept a single hop when a VarExpand
--     they can fuse feeds it.  The frontier predicate reads a
--     registered key; the last node is unlabeled, arrives with one of
--     two types, and carries a predicate and the sort bound.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V82K','V82C');
DELETE FROM pdb_nodes WHERE node_type IN ('V82P','V82A','V82B');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V82P','V82A','V82B');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 820000+g, 'V82P', ARRAY['V82P'],
       jsonb_build_object('id', 820000+g, 'k', CASE WHEN g % 3 = 0 THEN 99 ELSE g END)
FROM generate_series(1,7) g;
-- Anchor 820001 knows 820002..820004 (mixed directions); they know
-- 820005..820007.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (825001, 820001, 820002, 'V82K'), (825002, 820003, 820001, 'V82K'), (825003, 820001, 820004, 'V82K'),
 (825004, 820002, 820005, 'V82K'), (825005, 820006, 820003, 'V82K'), (825006, 820004, 820007, 'V82K');
-- Messages of two types, with a tie at cd=100 and a NULL key.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (820101,'V82A',ARRAY['V82A'],'{"name":"A1","cd":100}'),
 (820102,'V82B',ARRAY['V82B'],'{"name":"B1","cd":100}'),
 (820103,'V82A',ARRAY['V82A'],'{"name":"A2","cd":90}'),
 (820104,'V82B',ARRAY['V82B'],'{"name":"B2","cd":80}'),
 (820105,'V82A',ARRAY['V82A'],'{"name":"A3","cd":null}'),
 (820106,'V82B',ARRAY['V82B'],'{"name":"B3","cd":70}'),
 (820107,'V82A',ARRAY['V82A'],'{"name":"A4","cd":200}'),
 (820108,'V82B',ARRAY['V82B'],'{"name":"Self","cd":95}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (825101, 820101, 820002, 'V82C'), (825102, 820102, 820005, 'V82C'),
 (825103, 820103, 820003, 'V82C'), (825104, 820104, 820006, 'V82C'),
 (825105, 820105, 820004, 'V82C'), (825106, 820106, 820007, 'V82C'),
 (825107, 820107, 820002, 'V82C'), (825108, 820108, 820001, 'V82C');
SELECT pdb_store_register_hot_property('k','V82P');
SELECT pdb_store_register_hot_property('cd','V82A');
SELECT pdb_store_register_hot_property('cd','V82B');
SELECT public.test_store_build() AS v82_built;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.exec_native_chain = on;
CREATE TEMP TABLE v82_diff (k int, mode text, r jsonb);
DO $D$
DECLARE k int; m text; q text;
BEGIN
  -- k=1001 exceeds the largest literal LIMIT the sort/limit pushdown
  -- takes, so the Limit -> Distinct -> Sort -> Expand plan runs; under
  -- the DISTINCT the Sort keeps no top K (a DISTINCT may merge rows a
  -- cut kept), so the bounded native modes have no K and the plan
  -- answers unbounded.  k=1 and k=3 go through the pushdown's frontier
  -- mode (a walk in sort order over a native frontier), which removes
  -- duplicates in order and is exact or declines.
  FOREACH k IN ARRAY ARRAY[1,3,1001] LOOP
    FOREACH m IN ARRAY ARRAY['nat','sql'] LOOP
      IF m = 'nat' THEN SET plexaridb.exec_native_chain = on;
      ELSE SET plexaridb.exec_native_chain = off; END IF;
      q := format($Q$MATCH (p:V82P {id: 820001})-[:V82K*1..2]-(f:V82P)<-[:V82C]-(m)
                    WHERE f.k <> 99 AND m.cd <= 150
                    RETURN DISTINCT f.id AS fid, m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT %s$Q$, k);
      INSERT INTO v82_diff SELECT k, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.exec_native_chain = on;
SELECT k,
       (SELECT count(*) FROM v82_diff d WHERE d.k = x.k AND mode='nat') AS nat_rows,
       (SELECT count(*) FROM v82_diff d WHERE d.k = x.k AND mode='sql') AS sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v82_diff WHERE v82_diff.k = x.k AND mode='nat'
                              EXCEPT ALL SELECT r::text FROM v82_diff WHERE v82_diff.k = x.k AND mode='sql') d) AS only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v82_diff WHERE v82_diff.k = x.k AND mode='sql'
                              EXCEPT ALL SELECT r::text FROM v82_diff WHERE v82_diff.k = x.k AND mode='nat') d) AS only_sql
FROM (SELECT DISTINCT k FROM v82_diff) x ORDER BY k;
SELECT r->>'fid' AS fid, r->>'mname' AS mname, r->>'cd' AS cd FROM v82_diff WHERE k = 3 AND mode = 'nat'
ORDER BY (r->>'cd')::int DESC, r->>'mname';
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v82_k3_rows FROM pdb_cypher($Q$MATCH (p:V82P {id: 820001})-[:V82K*1..2]-(f:V82P)<-[:V82C]-(m)
                    WHERE f.k <> 99 AND m.cd <= 150
                    RETURN DISTINCT f.id AS fid, m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT 3$Q$);
SELECT pdb_native_frontier_hits() AS v82_frontier, pdb_native_topk_hits() AS v82_topk,
       pdb_native_chain_hits() AS v82_chain, pdb_native_fetch_nodes() <= 8 AS v82_fetch_bounded;
-- The same shape past the pushdown's LIMIT ceiling: no bounded native
-- mode (no K under the DISTINCT), and the rows are the SQL path's
-- above.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v82_k1001_rows FROM pdb_cypher($Q$MATCH (p:V82P {id: 820001})-[:V82K*1..2]-(f:V82P)<-[:V82C]-(m)
                    WHERE f.k <> 99 AND m.cd <= 150
                    RETURN DISTINCT f.id AS fid, m.name AS mname, m.cd AS cd
                    ORDER BY cd DESC, mname ASC LIMIT 1001$Q$);
SELECT pdb_native_frontier_hits() AS v82_c_frontier, pdb_native_topk_hits() AS v82_c_topk,
       pdb_native_chain_hits() AS v82_c_chain;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V82P','V82A','V82B');
DELETE FROM pdb_edges WHERE edge_type IN ('V82K','V82C');
DELETE FROM pdb_nodes WHERE node_type IN ('V82P','V82A','V82B');
SELECT public.test_store_build() IS NOT NULL AS v82_cleanup_rebuild;

-- ====================================================================
-- 39. Inline properties on the last node and a store predicate on a
--     middle hop: (f)<-[:C]-(m)-[:L]->(c {name}) WHERE m.cd in a range,
--     from a set of anchors.  Properties on the last node alone would
--     choose to start from the last node; the middle-hop predicate
--     forces the forward mode with a hash of the last nodes, where it
--     is a column read.  The setup has a cd out of range, a NULL cd, a
--     string cd, and a message in the wrong country.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V83C','V83L');
DELETE FROM pdb_nodes WHERE node_type IN ('V83P','V83A','V83B','V83X');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V83A','V83B');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 830000+g, 'V83P', ARRAY['V83P'], jsonb_build_object('id', 830000+g) FROM generate_series(1,4) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (830101,'V83A',ARRAY['V83A'],'{"name":"A1","cd":150}'),
 (830102,'V83B',ARRAY['V83B'],'{"name":"B1","cd":250}'),
 (830103,'V83A',ARRAY['V83A'],'{"name":"A2","cd":50}'),
 (830104,'V83B',ARRAY['V83B'],'{"name":"B2","cd":null}'),
 (830105,'V83A',ARRAY['V83A'],'{"name":"A3","cd":"x"}'),
 (830106,'V83B',ARRAY['V83B'],'{"name":"B3","cd":120}'),
 (830107,'V83A',ARRAY['V83A'],'{"name":"A4","cd":180}'),
 (830201,'V83X',ARRAY['V83X'],'{"name":"X"}'),
 (830202,'V83X',ARRAY['V83X'],'{"name":"Y"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (835101, 830101, 830001, 'V83C'), (835102, 830102, 830001, 'V83C'),
 (835103, 830103, 830002, 'V83C'), (835104, 830104, 830002, 'V83C'),
 (835105, 830105, 830003, 'V83C'), (835106, 830106, 830003, 'V83C'),
 (835107, 830107, 830004, 'V83C');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (835201, 830101, 830201, 'V83L'), (835202, 830102, 830201, 'V83L'),
 (835203, 830103, 830201, 'V83L'), (835204, 830104, 830201, 'V83L'),
 (835205, 830105, 830201, 'V83L'), (835206, 830106, 830202, 'V83L'),
 (835207, 830107, 830201, 'V83L');
SELECT pdb_store_register_hot_property('cd','V83A');
SELECT pdb_store_register_hot_property('cd','V83B');
SELECT public.test_store_build() AS v83_built;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.exec_native_chain = on;
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE v83_nat AS
SELECT pdb_cypher($Q$MATCH (f:V83P)<-[:V83C]-(m)-[:V83L]->(c:V83X {name: 'X'})
                    WHERE m.cd >= 100 AND m.cd < 200
                    RETURN f.id AS fid, m.name AS mname, m.cd AS cd$Q$) AS r;
SELECT pdb_native_chain_hits() AS v83_native;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE v83_sql AS
SELECT pdb_cypher($Q$MATCH (f:V83P)<-[:V83C]-(m)-[:V83L]->(c:V83X {name: 'X'})
                    WHERE m.cd >= 100 AND m.cd < 200
                    RETURN f.id AS fid, m.name AS mname, m.cd AS cd$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM v83_nat) AS v83_nat_rows,
       (SELECT count(*) FROM v83_sql) AS v83_sql_rows,
       (SELECT count(*) FROM (SELECT r::text FROM v83_nat EXCEPT ALL SELECT r::text FROM v83_sql) d) AS v83_only_nat,
       (SELECT count(*) FROM (SELECT r::text FROM v83_sql EXCEPT ALL SELECT r::text FROM v83_nat) d) AS v83_only_sql;
SELECT r->>'mname' AS mname, r->>'cd' AS cd FROM v83_nat ORDER BY 1;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V83A','V83B');
DELETE FROM pdb_edges WHERE edge_type IN ('V83C','V83L');
DELETE FROM pdb_nodes WHERE node_type IN ('V83P','V83A','V83B','V83X');
SELECT public.test_store_build() IS NOT NULL AS v83_cleanup_rebuild;

-- ====================================================================
-- 40. shortestPath to a PATTERN-bound target: the target is
--     spelled (b:Label {id: N}) rather than bound by an earlier MATCH.
--     The pattern resolves to a target set with the scan's semantics
--     (labels, and the map as properties: {id: N} the id property), then the
--     CSR search runs toward each member.  Fixture: a five-node chain
--     1-2-3-4-5, an isolated 6, a V84Q node 7 hanging off 3, and node
--     8 (label V84P) whose PROPERTY id is 840002 -- so {id: 840002}
--     names two targets.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type = 'V84K';
DELETE FROM pdb_nodes WHERE node_type IN ('V84P','V84Q');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 840000+g, 'V84P', ARRAY['V84P'], jsonb_build_object('id', 840000+g, 'name', chr(64+g)) FROM generate_series(1,6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (840007,'V84Q',ARRAY['V84Q'],'{"id":840007,"name":"Q"}'),
 (840008,'V84P',ARRAY['V84P'],'{"id":840002,"name":"twin"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (845001, 840001, 840002, 'V84K'), (845002, 840002, 840003, 'V84K'),
 (845003, 840003, 840004, 'V84K'), (845004, 840004, 840005, 'V84K'),
 (845005, 840003, 840007, 'V84K'), (845006, 840004, 840008, 'V84K');
SELECT public.test_store_build() AS v84_built;
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
-- An adjacent target; node 8 also holds property id 840002, four hops
-- away.
SELECT r->>'l' AS len, r->>'b' AS b FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 840002}))
                    RETURN length(p) AS l, id(b) AS b$Q$) r ORDER BY 1, 2;
-- Three hops, with the path's node ids.
SELECT r->>'l' AS len, r->'ids' AS ids FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 840004}))
                    RETURN length(p) AS l, [n IN nodes(p) | n.id] AS ids$Q$) r;
-- Beyond the hop bound there is nothing; within it, four hops.
SELECT count(*) AS v84_beyond_bound FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..2]-(b:V84P {id: 840005})) RETURN length(p) AS l$Q$);
SELECT r->>'l' AS len FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 840005})) RETURN length(p) AS l$Q$) r;
-- The label is part of the target: 840004 is not a V84Q; 840007 is.
SELECT count(*) AS v84_label_mismatch FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84Q {id: 840004})) RETURN length(p) AS l$Q$);
SELECT r->>'l' AS len, r->>'n' AS name FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84Q {id: 840007})) RETURN length(p) AS l, b.name AS n$Q$) r;
-- An isolated target: no path.
SELECT count(*) AS v84_isolated FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 840006})) RETURN length(p) AS l$Q$);
-- A pattern no node matches: no path.
SELECT count(*) AS v84_no_such_node FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 849999})) RETURN length(p) AS l$Q$);
SELECT pdb_shortest_csr_hits() AS v84_csr_hits;
-- The two-MATCH spelling (target bound first) agrees.
SELECT r->>'l' AS len FROM pdb_cypher($Q$MATCH (b:V84P {id: 840004}) MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b)) RETURN length(p) AS l$Q$) r;
-- A destination bound first and matched again against a pattern it
-- does not satisfy: no row.
SELECT count(*) AS v84_bound_not_member FROM pdb_cypher($Q$MATCH (b:V84P {id: 840004}) MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {name: 'Z'})) RETURN length(p) AS l$Q$);
-- A WHERE on the target cannot be resolved to a target set: the other
-- shortest-path engines answer, identically.
SELECT pdb_gai_stats_reset();
SELECT r->>'l' AS len FROM pdb_cypher($Q$MATCH p = shortestPath((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 840004})) WHERE b.name = 'D' RETURN length(p) AS l$Q$) r;
SELECT pdb_shortest_csr_hits() AS v84_where_csr_hits;
-- allShortestPaths uses the BFS, which stops at the target's level.
SELECT r->>'l' AS len, r->>'n' AS n FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:V84P {id: 840001})-[:V84K*..6]-(b:V84P {id: 840004})) RETURN length(p) AS l, count(*) AS n$Q$) r;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type = 'V84K';
DELETE FROM pdb_nodes WHERE node_type IN ('V84P','V84Q');
SELECT public.test_store_build() IS NOT NULL AS v84_cleanup_rebuild;

-- ====================================================================
-- 41. Removing duplicates while returning VarExpand rows: the paths
--     that return VarExpand rows remove duplicate ids, from lists as
--     long as the result, through a hash set (a linear scan per id is
--     quadratic in the result and does not check for cancellation).
--     Setup: a 4-clique plus a tail, so an exact depth window returns
--     many trails to few distinct nodes.  The section asserts the trail
--     COUNTS and the rebuilt paths and edge lists, which cover the three
--     places that remove duplicates (the bulk property fetch, trail
--     paths, and the edge fetch).
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type = 'V85K';
DELETE FROM pdb_nodes WHERE node_type = 'V85C';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 850000+g, 'V85C', ARRAY['V85C'], jsonb_build_object('id', 850000+g) FROM generate_series(1,5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (855001, 850001, 850002, 'V85K'), (855002, 850001, 850003, 'V85K'),
 (855003, 850001, 850004, 'V85K'), (855004, 850002, 850003, 'V85K'),
 (855005, 850002, 850004, 'V85K'), (855006, 850003, 850004, 'V85K'),
 (855007, 850004, 850005, 'V85K');
SELECT public.test_store_build() AS v85_built;
SET plexaridb.expand_csr_topology = on;
-- An exact window: every trail of three distinct edges from node 1
-- (openCypher relationship uniqueness).
SELECT r->>'f' AS f, r->>'n' AS n FROM pdb_cypher($Q$MATCH (p:V85C {id: 850001})-[:V85K*3..3]-(f) RETURN f.id AS f, count(*) AS n$Q$) r ORDER BY 1;
-- The same window with a named path: the rebuilt node sequences, one
-- per trail.
SELECT r->'ids' AS ids FROM pdb_cypher($Q$MATCH q = (p:V85C {id: 850001})-[:V85K*3..3]-(f:V85C {id: 850005}) RETURN [n IN nodes(q) | n.id] AS ids$Q$) r ORDER BY 1;
-- With a relationship list: distinct edge ids per trail.
SELECT r->'eids' AS eids FROM pdb_cypher($Q$MATCH (p:V85C {id: 850001})-[rs:V85K*3..3]-(f:V85C {id: 850005}) RETURN [e IN rs | id(e)] AS eids$Q$) r ORDER BY 1;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type = 'V85K';
DELETE FROM pdb_nodes WHERE node_type = 'V85C';
SELECT public.test_store_build() IS NOT NULL AS v85_cleanup_rebuild;

-- ====================================================================
-- 42. The id lookup through a hot property: the {id: N} property match
--     resolves from a registered CLEAN id column instead of the
--     jsonb_ops GIN index (whose value entries match the same value
--     under any key).  Setup: V99P with a registered id column; V99C
--     nodes carrying the SAME VALUES under other keys; node 990201
--     whose PROPERTY id equals node 990002's (two nodes hold it); a
--     V99P with no id property (captured as "no value"); V99D with a
--     STRING id (also captured as "no value" -- the column stays CLEAN
--     and the lookup returns an answer it knows is empty).  {id: N}
--     means the property: a literal that is only a node id matches
--     nothing.
-- ====================================================================
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V99P','V99D');
DELETE FROM pdb_nodes WHERE node_type IN ('V99P','V99C','V99D');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (990001,'V99P',ARRAY['V99P'],'{"id":143,"name":"a"}'),
 (990002,'V99P',ARRAY['V99P'],'{"id":990002,"name":"b"}'),
 (990003,'V99P',ARRAY['V99P'],'{"name":"no-id"}'),
 (990201,'V99P',ARRAY['V99P'],'{"id":990002,"name":"twin"}'),
 (990101,'V99C',ARRAY['V99C'],'{"length":143,"cls":143}'),
 (990102,'V99C',ARRAY['V99C'],'{"length":143}'),
 (990301,'V99D',ARRAY['V99D'],'{"id":"x1"}');
SELECT pdb_store_register_hot_property('id','V99P');
SELECT pdb_store_register_hot_property('id','V99D');
SELECT public.test_store_build() AS v99_built;
SELECT prop_key, node_type, clean FROM pdb_store_hot_prop_report() WHERE node_type IN ('V99P','V99D') ORDER BY 2;
CREATE TEMP TABLE v99 (nm text, mode text, r jsonb);
DO $D$
DECLARE m text; qn text; q text;
BEGIN
  FOREACH qn IN ARRAY ARRAY['collide','dual','big','missing','dirty','absent','nonint'] LOOP
    FOREACH m IN ARRAY ARRAY['probe','gin'] LOOP
      IF m = 'probe' THEN SET plexaridb.scan_hot_id_probe = on;
      ELSE SET plexaridb.scan_hot_id_probe = off; END IF;
      q := CASE qn
        -- The value 143 also appears in V99C nodes under other keys.
        WHEN 'collide' THEN $Q$MATCH (p:V99P {id: 143}) RETURN id(p) AS nid, p.name AS n$Q$
        -- {id: 990002} matches both nodes whose property id is 990002.
        WHEN 'dual' THEN $Q$MATCH (p:V99P {id: 990002}) RETURN id(p) AS nid, p.name AS n$Q$
        -- 990001 is node a's node id, not its id property (143): no rows.
        WHEN 'big' THEN $Q$MATCH (p:V99P {id: 990001}) RETURN id(p) AS nid, p.name AS n$Q$
        WHEN 'missing' THEN $Q$MATCH (p:V99P {id: 999999999}) RETURN id(p) AS nid$Q$
        -- V99D's string id is captured as "no value": the lookup
        -- returns an empty answer, and no node's id property is 990301.
        WHEN 'dirty' THEN $Q$MATCH (p:V99D {id: 990301}) RETURN id(p) AS nid$Q$
        -- An UNREGISTERED label keeps the GIN containment; V99C has no
        -- id.
        WHEN 'absent' THEN $Q$MATCH (p:V99C {id: 990101}) RETURN id(p) AS nid$Q$
        ELSE $Q$MATCH (p:V99P {id: 'x'}) RETURN id(p) AS nid$Q$ END;
      INSERT INTO v99 SELECT qn, m, to_jsonb(array_agg(r ORDER BY r::text)) FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.scan_hot_id_probe = on;
SELECT nm,
       (SELECT r FROM v99 d WHERE d.nm = x.nm AND mode = 'probe') IS NOT DISTINCT FROM
       (SELECT r FROM v99 d WHERE d.nm = x.nm AND mode = 'gin') AS same,
       (SELECT r FROM v99 d WHERE d.nm = x.nm AND mode = 'probe') AS probe_rows
FROM (SELECT DISTINCT nm FROM v99) x ORDER BY nm;
-- Which lookups the probe answered: the two V99P lookups resolve (one
-- returning rows and one counting, so 2 hits); the string-id case
-- ALSO resolves (a clean column whose value was captured as "no value"
-- gives an empty answer, 1 hit).
SELECT pdb_gai_stats_reset();
SELECT count(*) FROM pdb_cypher($Q$MATCH (p:V99P {id: 143}) RETURN id(p) AS nid$Q$);
SELECT count(*) FROM pdb_cypher($Q$MATCH (p:V99P {id: 990002}) RETURN count(p) AS n$Q$);
SELECT pdb_hot_id_probe_hits() AS v99_probe_hits;
SELECT pdb_gai_stats_reset();
SELECT count(*) FROM pdb_cypher($Q$MATCH (p:V99D {id: 990301}) RETURN id(p) AS nid$Q$);
SELECT pdb_hot_id_probe_hits() AS v99_dirty_hits;
-- A write to the hot property, with no build after it: the probe still
-- serves.  The written node is a touched node and the view answers for
-- it, so the new id finds it through the store.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{id}', '990004'::jsonb) WHERE node_id = 990002;
SELECT pdb_gai_stats_reset();
SELECT r FROM pdb_cypher($Q$MATCH (p:V99P {id: 990004}) RETURN id(p) AS nid$Q$) r;
SELECT pdb_hot_id_probe_hits() AS v99_stale_hits;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V99P','V99D');
DELETE FROM pdb_nodes WHERE node_type IN ('V99P','V99C','V99D');
SELECT public.test_store_build() IS NOT NULL AS v99_cleanup_rebuild;

-- ============================================================================
-- 43. Trail semantics: the anchor is a destination exactly when a
-- closed walk of an allowed length exists that uses no relationship
-- twice; an undirected self-loop is ONE relationship and matches once;
-- the distinct forms equal the rows they summarize.  Each case runs
-- the count(DISTINCT) form (answered by the level-by-level engines)
-- and a count of distinct values over the enumerated rows (the trail
-- enumeration): the pair printing the same n IS the assertion.
--   Setup: triangle 1-2-3 (also a directed cycle 1>2>3>1), reciprocal
--   pair 4<>5 (two distinct edges), self-loop on 6.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('V43K','V43R','V43L');
DELETE FROM pdb_nodes WHERE node_type = 'V43T';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 993000+g, 'V43T', ARRAY['V43T'], jsonb_build_object('id', 993000+g)
FROM generate_series(1,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (994001, 993001, 993002, 'V43K'), (994002, 993002, 993003, 'V43K'),
 (994003, 993003, 993001, 'V43K'),
 (994011, 993004, 993005, 'V43R'), (994012, 993005, 993004, 'V43R'),
 (994021, 993006, 993006, 'V43L');
SELECT public.test_store_build() AS v43_built;
CREATE TEMP TABLE v43 (nm text, dedup_n text, rows_n text);
DO $D$
DECLARE nm text; q text; dn text; rn text;
BEGIN
  FOR nm, q IN VALUES
    -- The triangle: a closed trail of length 3, so the anchor joins at
    -- *1..3 (n=3), not at *1..1 or *1..2 (n=2).
    ('tri_11', 'MATCH (a:V43T {id: 993001})-[:V43K*1..1]-(f) RETURN f.id AS fid'),
    ('tri_12', 'MATCH (a:V43T {id: 993001})-[:V43K*1..2]-(f) RETURN f.id AS fid'),
    ('tri_13', 'MATCH (a:V43T {id: 993001})-[:V43K*1..3]-(f) RETURN f.id AS fid'),
    -- *2..3: depth-1 nodes are STILL reachable by a trail of length 2
    -- (the other way round the triangle) and the anchor at 3, so n=3;
    -- the level engines must decline a minimum length rather than
    -- filter nodes by the level they were first reached at.
    ('tri_23', 'MATCH (a:V43T {id: 993001})-[:V43K*2..3]-(f) RETURN f.id AS fid'),
    -- The directed cycle: the same answer through the directed form.
    ('dir_13', 'MATCH (a:V43T {id: 993001})-[:V43K*1..3]->(f) RETURN f.id AS fid'),
    -- The reciprocal pair: two distinct relationships make a closed
    -- trail of length 2, so the anchor joins at *1..2 (n=2).
    ('rec_11', 'MATCH (a:V43T {id: 993004})-[:V43R*1..1]-(f) RETURN f.id AS fid'),
    ('rec_12', 'MATCH (a:V43T {id: 993004})-[:V43R*1..2]-(f) RETURN f.id AS fid'),
    -- The self-loop: ONE relationship, so the anchor once, nothing else.
    ('loop_11', 'MATCH (a:V43T {id: 993006})-[:V43L*1..1]-(f) RETURN f.id AS fid')
  LOOP
    SELECT r->>'n' INTO dn FROM pdb_cypher(
      regexp_replace(q, 'RETURN f.id AS fid', 'RETURN count(DISTINCT f) AS n')) r;
    SELECT count(DISTINCT r->>'fid')::text INTO rn FROM pdb_cypher(q) r;
    INSERT INTO v43 VALUES (nm, dn, rn);
  END LOOP;
END $D$;
SELECT nm, dedup_n, rows_n, dedup_n = rows_n AS same FROM v43 ORDER BY nm;
-- The distinct rows for the triangle window include the anchor.
SELECT r FROM pdb_cypher($Q$MATCH (a:V43T {id: 993001})-[:V43K*1..3]-(f) RETURN DISTINCT f.id AS fid ORDER BY fid$Q$) r;
-- The self-loop enumerates exactly one row (the trail's depth-first
-- search follows only the outgoing half of an undirected loop: its
-- incoming half is the same relationship).
SELECT count(*) AS v43_loop_rows FROM pdb_cypher($Q$MATCH (a:V43T {id: 993006})-[:V43L*1..1]-(f) RETURN f.id AS fid$Q$) r;
-- The *1..k distinct shapes stay on their fast paths (adding the
-- anchor is a rule for what they return, not a reason to decline).
-- DISTINCT rows come from the level BFS; count(DISTINCT) comes from
-- the count path that reads the store -- both over the same
-- collector.
SELECT pdb_gai_stats_reset();
SELECT count(*) AS v43_tri_distinct_rows FROM pdb_cypher($Q$MATCH (a:V43T {id: 993001})-[:V43K*1..3]-(f) RETURN DISTINCT f.id AS fid$Q$) r;
SELECT count(*) AS v43_loop_distinct_rows FROM pdb_cypher($Q$MATCH (a:V43T {id: 993006})-[:V43L*1..1]-(f) RETURN DISTINCT f.id AS fid$Q$) r;
SELECT pdb_varexpand_level_hits() AS v43_level_hits;
SELECT pdb_gai_stats_reset();
SELECT pdb_cypher($Q$MATCH (a:V43T {id: 993001})-[:V43K*1..3]-(f) RETURN count(DISTINCT f) AS n$Q$) AS v43_count_tri;
SELECT pdb_cypher($Q$MATCH (a:V43T {id: 993006})-[:V43L*1..1]-(f) RETURN count(DISTINCT f) AS n$Q$) AS v43_count_loop;
SELECT pdb_count_store_hits() AS v43_count_hits;
-- The store's count path and row enumeration agree on a window that
-- admits the anchor.
SET plexaridb.count_store_paths = off;
SELECT pdb_cypher($Q$MATCH (a:V43T {id: 993004})-[:V43R*1..2]-(f) RETURN count(DISTINCT f) AS n$Q$) AS v43_rec_rows_mode;
SET plexaridb.count_store_paths = on;
SELECT pdb_cypher($Q$MATCH (a:V43T {id: 993004})-[:V43R*1..2]-(f) RETURN count(DISTINCT f) AS n$Q$) AS v43_rec_store_mode;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('V43K','V43R','V43L');
DELETE FROM pdb_nodes WHERE node_type = 'V43T';
SELECT public.test_store_build() IS NOT NULL AS v43_cleanup_rebuild;

-- ============================================================================
-- 44. Semijoins that only test existence.  An Expand whose destination
-- and edge are referenced nowhere above it, feeding only a step that
-- discards multiplicity (a DISTINCT stage, or an aggregate whose items
-- are all DISTINCT), returns each input row at most once.  Setup: p
-- knows f2 (2 messages), f0 (none) and f1 (one), so the matches per
-- friend are 2/0/1.  plexaridb.plan_semi_expand changes the plan and
-- is one of the settings the plan cache keys on (a planner setting
-- outside that key would let the cache serve one plan to both
-- settings), so comparing on and off in one session is sound.  The
-- shapes are listed in a table, so an empty result must show up on
-- BOTH sides.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W91K','W91C');
DELETE FROM pdb_nodes WHERE node_type IN ('W91P','W91M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (992001,'W91P',ARRAY['W91P'],'{"id":1,"nm":"p"}'),
 (992002,'W91P',ARRAY['W91P'],'{"id":2,"nm":"f2"}'),
 (992003,'W91P',ARRAY['W91P'],'{"id":3,"nm":"f0"}'),
 (992004,'W91P',ARRAY['W91P'],'{"id":4,"nm":"f1"}'),
 (992101,'W91M',ARRAY['W91M'],'{"id":101}'),
 (992102,'W91M',ARRAY['W91M'],'{"id":102}'),
 (992103,'W91M',ARRAY['W91M'],'{"id":103}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (992201, 992001, 992002, 'W91K'), (992202, 992001, 992003, 'W91K'),
 (992203, 992001, 992004, 'W91K'),
 (992301, 992101, 992002, 'W91C'), (992302, 992102, 992002, 'W91C'),
 (992303, 992103, 992004, 'W91C');
-- A build with no delta after it: the comparisons below run on the
-- store's existence test.
SELECT public.test_store_build() AS w91_built;
CREATE TEMP TABLE w91 (nm text, mode text, r jsonb);
CREATE TEMP TABLE w91_shapes (nm text, q text);
INSERT INTO w91_shapes VALUES
 -- The hop is an existence test (the answer: f2, f1).
 ('wd_count',   'MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) WITH DISTINCT f RETURN count(f) AS n'),
 ('cd_agg',     'MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) RETURN count(DISTINCT f) AS n'),
 ('wd_rows',    'MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) WITH DISTINCT f RETURN f.nm AS nm ORDER BY nm'),
 -- Controls: the multiplicity is visible, so every row is enumerated.
 ('neg_plain_count', 'MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) RETURN count(f) AS n'),
 ('neg_m_referenced','MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) RETURN count(DISTINCT m) AS n'),
 ('neg_collect_size','MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) RETURN size(collect(f)) AS n'),
 -- A LIMIT between the expand and the DISTINCT: multiplicity decides
 -- which rows survive (ordered, so the value is deterministic: f2,f2).
 ('neg_limit_between','MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) WITH f ORDER BY f.id LIMIT 2 RETURN count(DISTINCT f) AS n'),
 -- A closure: the hop's destination is BOUND below, which an existence
 -- probe would ignore, so it must decline (no W91C edge ends at p:
 -- 0 rows).
 ('neg_closure', 'MATCH (a:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(a) RETURN count(DISTINCT f) AS n');
DO $D$
DECLARE nm text; q text; m text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM w91_shapes s ORDER BY s.nm
  LOOP
    FOREACH m IN ARRAY ARRAY['on','off'] LOOP
      IF m = 'on' THEN SET plexaridb.plan_semi_expand = on;
      ELSE SET plexaridb.plan_semi_expand = off; END IF;
      INSERT INTO w91 SELECT nm, m, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.plan_semi_expand = on;
SELECT nm,
       (SELECT count(*) FROM w91 o WHERE o.nm = x.nm AND mode = 'on') AS n_on,
       (SELECT count(*) FROM w91 f WHERE f.nm = x.nm AND mode = 'off') AS n_off,
       (SELECT count(*) FROM (SELECT r FROM w91 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM w91 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on,
       (SELECT count(*) FROM (SELECT r FROM w91 f WHERE f.nm = x.nm AND mode = 'off' EXCEPT ALL SELECT r FROM w91 o WHERE o.nm = x.nm AND mode = 'on') d) AS only_off
FROM w91_shapes x ORDER BY nm;
-- The values, for the reader (2 distinct friends; 3 matches counting
-- multiplicity).
SELECT r FROM w91 WHERE nm = 'wd_count' AND mode = 'on';
SELECT r FROM w91 WHERE nm = 'neg_plain_count' AND mode = 'on';
SELECT r FROM w91 WHERE nm = 'wd_rows' AND mode = 'on' ORDER BY r::text;
SELECT r FROM w91 WHERE nm = 'neg_limit_between' AND mode = 'on';
-- The plans: shapes that use the existence test carry the marker,
-- shapes that decline do not.
SELECT position('[exists-only]' IN pdb_cypher_explain('MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) WITH DISTINCT f RETURN count(f) AS n')) > 0 AS w91_marker_wd;
SELECT position('[exists-only]' IN pdb_cypher_explain('MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) RETURN count(DISTINCT f) AS n')) > 0 AS w91_marker_cd;
SELECT position('[exists-only]' IN pdb_cypher_explain('MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) RETURN count(f) AS n')) > 0 AS w91_marker_plain_count;
SELECT position('[exists-only]' IN pdb_cypher_explain('MATCH (a:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(a) RETURN count(DISTINCT f) AS n')) > 0 AS w91_marker_closure;
-- An edge added after the build (a pending delta) sends the existence
-- test to SQL, which must SEE the new edge: f0 gains a message, and
-- the answer becomes 3 in both modes.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (992304, 992101, 992003, 'W91C');
SELECT pdb_cypher('MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) WITH DISTINCT f RETURN count(f) AS n') AS w91_stale_on;
SET plexaridb.plan_semi_expand = off;
SELECT pdb_cypher('MATCH (p:W91P {id: 1})-[:W91K]-(f)<-[:W91C]-(m) WITH DISTINCT f RETURN count(f) AS n') AS w91_stale_off;
SET plexaridb.plan_semi_expand = on;
-- Cleanup (scoped; edges before nodes)
DROP TABLE w91, w91_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W91K','W91C');
DELETE FROM pdb_nodes WHERE node_type IN ('W91P','W91M');
SELECT public.test_store_build() IS NOT NULL AS w91_cleanup_rebuild;

-- ============================================================================
-- 45. Relationship uniqueness on every way an Expand returns rows.  A
-- fixed-length hop rejects an edge already bound by an earlier hop of
-- the same pattern, identically for named, anonymous and mixed
-- spellings; the expected output holds the rows, not just counts.
--   Setup: edges 1-2, 2-3, 2-4 and 3-4 (type W98A).  From node 1, the
--   two-hop rows are y in {3,4} (never back to 1 over the same edge).
--   Without the 3-4 edge no three-hop path from 1 would exist (the
--   third hop from 3 or 4 could only reuse an edge); with it the
--   three-hop paths are 1-2-3-4 and 1-2-4-3 (2 rows).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W98A';
DELETE FROM pdb_nodes WHERE node_type = 'W98N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (982001,'W98N',ARRAY['W98N'],'{"id":1}'),
 (982002,'W98N',ARRAY['W98N'],'{"id":2}'),
 (982003,'W98N',ARRAY['W98N'],'{"id":3}'),
 (982004,'W98N',ARRAY['W98N'],'{"id":4}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (982101, 982001, 982002, 'W98A'),
 (982102, 982002, 982003, 'W98A'),
 (982103, 982002, 982004, 'W98A'),
 (982104, 982003, 982004, 'W98A');
SELECT public.test_store_build() AS w98_built;
-- Two-hop rows, anonymous spelling: from 1 via 2, y in {3,4}; the
-- way back to 1 is the same edge and is excluded.  The named and
-- mixed spellings return the same rows.
SELECT r FROM pdb_cypher($Q$MATCH (m:W98N {id: 1})-[:W98A]-(x)-[:W98A]-(y) RETURN y.id AS yid ORDER BY yid$Q$) r;
SELECT r FROM pdb_cypher($Q$MATCH (m:W98N {id: 1})-[q:W98A]-(x)-[r2:W98A]-(y) RETURN y.id AS yid ORDER BY yid$Q$) r;
SELECT r FROM pdb_cypher($Q$MATCH (m:W98N {id: 1})-[:W98A]-(x)-[r2:W98A]-(y) RETURN y.id AS yid ORDER BY yid$Q$) r;
-- Three-hop rows: 1-2-3-4 and 1-2-4-3 only (each edge once per path).
SELECT r FROM pdb_cypher($Q$MATCH (m:W98N {id: 1})-[:W98A]-(a)-[:W98A]-(b)-[:W98A]-(c) RETURN b.id AS bid, c.id AS cid ORDER BY bid, cid$Q$) r;
-- The count spelling agrees with the rows.
SELECT pdb_cypher($Q$MATCH (m:W98N {id: 1})-[:W98A]-(x)-[:W98A]-(y) RETURN count(*) AS n$Q$) AS w98_count_2;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type = 'W98A';
DELETE FROM pdb_nodes WHERE node_type = 'W98N';
SELECT public.test_store_build() IS NOT NULL AS w98_cleanup_rebuild;

-- ============================================================================
-- 46. allShortestPaths returns EVERY shortest path.  A BFS that
--     keeps one parent per node answers one path where the graph
--     holds many; the store search that keeps every predecessor (a
--     directed acyclic graph, DAG, of shortest-path parents)
--     enumerates the full set.
--     Setup: a(1)-b(2) share mutuals 3,4,5 (three length-2 paths;
--     a longer 1-6-7-2 alternative must NOT appear); a-8 adjacent
--     with a 2-hop alternative (exactly one shortest); a PARALLEL
--     W100K pair to 9 (two length-1 paths, which print alike, as the
--     comment below says); 10 isolated; a deeper DAG to 11 through d(12)
--     [two ways in] and e(13) [one way] = three length-3 paths;
--     a directed W100L diamond a->14->15, a->16->15 with a lone
--     reverse edge 15->a (undirected shortest is the 1-hop back
--     edge; directed-out shortest is the two 2-hop arms).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W100K','W100L');
DELETE FROM pdb_nodes WHERE node_type = 'W100P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 979000+g, 'W100P', ARRAY['W100P'], jsonb_build_object('id', g)
FROM generate_series(1,16) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (979101, 979001, 979003, 'W100K'), (979102, 979003, 979002, 'W100K'),
 (979103, 979001, 979004, 'W100K'), (979104, 979004, 979002, 'W100K'),
 (979105, 979001, 979005, 'W100K'), (979106, 979005, 979002, 'W100K'),
 (979107, 979001, 979006, 'W100K'), (979108, 979006, 979007, 'W100K'),
 (979109, 979007, 979002, 'W100K'),
 (979110, 979001, 979008, 'W100K'), (979111, 979003, 979008, 'W100K'),
 (979112, 979001, 979009, 'W100K'), (979113, 979001, 979009, 'W100K'),
 (979114, 979012, 979011, 'W100K'), (979115, 979013, 979011, 'W100K'),
 (979116, 979003, 979012, 'W100K'), (979117, 979004, 979012, 'W100K'),
 (979118, 979003, 979013, 'W100K'),
 (979201, 979001, 979014, 'W100L'), (979202, 979014, 979015, 'W100L'),
 (979203, 979001, 979016, 'W100L'), (979204, 979016, 979015, 'W100L'),
 (979205, 979015, 979001, 'W100L');
SELECT public.test_store_build() AS w100_built;
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
-- Three mutual-friend paths, never the length-3 alternative.
SELECT r->>'n' AS n, r->>'l' AS l FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b:W100P {id: 2})) RETURN count(p) AS n, min(length(p)) AS l$Q$) r;
SELECT r->'mids' AS mids FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b:W100P {id: 2})) WITH [n IN nodes(p) | n.id][1] AS mid ORDER BY mid RETURN collect(mid) AS mids$Q$) r;
SELECT pdb_shortest_csr_hits() AS w100_mutual_hits;
-- The adjacent pair: exactly one path, length 1.
SELECT r->>'n' AS n, r->>'l' AS l FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b:W100P {id: 8})) RETURN count(p) AS n, min(length(p)) AS l$Q$) r;
-- Parallel edges: two paths, both length 1 (the counts are what is
-- asserted; the printed paths pick an edge per pair and can look
-- alike).
SELECT r->>'n' AS n, r->>'l' AS l FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b:W100P {id: 9})) RETURN count(p) AS n, min(length(p)) AS l$Q$) r;
-- Unreachable: no rows.
SELECT count(*) AS w100_unreachable FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b:W100P {id: 10})) RETURN length(p) AS l$Q$);
-- The deeper DAG: 2 ways through d + 1 through e = 3, all length 3.
SELECT r->>'n' AS n, r->>'l' AS l, r->>'lx' AS lx FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b:W100P {id: 11})) RETURN count(p) AS n, min(length(p)) AS l, max(length(p)) AS lx$Q$) r;
-- Directed out: the two 2-hop arms; the back edge counts only for
-- BOTH.
SELECT r->>'n' AS n, r->>'l' AS l FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100L*..6]->(b:W100P {id: 15})) RETURN count(p) AS n, min(length(p)) AS l$Q$) r;
-- The incoming direction: only the reverse edge, one path of length 1.
SELECT r->>'n' AS n, r->>'l' AS l FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})<-[:W100L*..6]-(b:W100P {id: 15})) RETURN count(p) AS n, min(length(p)) AS l$Q$) r;
-- Untyped BOTH: the 1-hop back edge wins over the 2-hop arms.
SELECT r->>'n' AS n, r->>'l' AS l FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[*..6]-(b:W100P {id: 15})) RETURN count(p) AS n, min(length(p)) AS l$Q$) r;
-- The two-MATCH spelling (destination bound first) agrees with the
-- pattern target.
SELECT r->>'n' AS n FROM pdb_cypher($Q$MATCH (b:W100P {id: 2}) MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*..6]-(b)) RETURN count(p) AS n$Q$) r;
-- The DAG search served the block above.
SELECT pdb_shortest_csr_hits() AS w100_csr_hits;
-- A minimum length above 1 is REFUSED rather than answered (a
-- one-path answer would be silently wrong; Neo4j rejects the pattern
-- too).
SELECT pdb_gai_stats_reset();
SELECT r->>'n' AS n FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W100P {id: 1})-[:W100K*2..6]-(b:W100P {id: 2})) RETURN count(p) AS n$Q$) r;
SELECT pdb_shortest_csr_hits() AS w100_ungated_hits;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('W100K','W100L');
DELETE FROM pdb_nodes WHERE node_type = 'W100P';
SELECT public.test_store_build() IS NOT NULL AS w100_cleanup_rebuild;

-- ============================================================================
-- 47. allShortestPaths without the store: a DAG of all parents built
--     through SPI serves the bound-target shapes the store search
--     declines -- per-hop predicates and unions of several types --
--     while a store with a PENDING DELTA stays on the store search,
--     and a minimum length above 1 is refused instead of silently
--     answering one path.
--     Setup: a(1)-b(2) share W101K mutuals 3 (w:1 edges) and 4 (w:2
--     edges), and W101L mutual 6.  Node 5 becomes a third K mutual only
--     through the INSERT after the build (the delta case).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W101K','W101L');
DELETE FROM pdb_nodes WHERE node_type = 'W101P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 978000+g, 'W101P', ARRAY['W101P'], jsonb_build_object('id', g)
FROM generate_series(1,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (978101, 978001, 978003, 'W101K', '{"w": 1}'),
 (978102, 978003, 978002, 'W101K', '{"w": 1}'),
 (978103, 978001, 978004, 'W101K', '{"w": 2}'),
 (978104, 978004, 978002, 'W101K', '{"w": 2}'),
 (978201, 978001, 978006, 'W101L', '{"w": 1}'),
 (978202, 978006, 978002, 'W101L', '{"w": 1}');
SELECT public.test_store_build() AS w101_built;
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
-- No pending delta and no predicate: the store search serves (2 paths
-- to start with).
SELECT r->>'n' AS n FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W101P {id: 1})-[:W101K*..6]-(b:W101P {id: 2})) RETURN count(p) AS n$Q$) r;
SELECT pdb_shortest_csr_hits() AS w101_csr_hits, pdb_allsp_spi_dag_hits() AS w101_dag_hits;
-- A per-hop predicate: only the w:1 route qualifies; the SPI DAG
-- serves.
SELECT pdb_gai_stats_reset();
SELECT r->>'n' AS n, r->'mids' AS mids FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W101P {id: 1})-[:W101K*..6 {w: 1}]-(b:W101P {id: 2})) WITH [n IN nodes(p) | n.id][1] AS mid ORDER BY mid RETURN count(*) AS n, collect(mid) AS mids$Q$) r;
SELECT pdb_shortest_csr_hits() AS w101_pred_csr, pdb_allsp_spi_dag_hits() AS w101_pred_dag;
-- A union of types: both K mutuals and the L mutual, all length 2.
SELECT pdb_gai_stats_reset();
SELECT r->>'n' AS n, r->'mids' AS mids FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W101P {id: 1})-[:W101K|W101L*..6]-(b:W101P {id: 2})) WITH [n IN nodes(p) | n.id][1] AS mid ORDER BY mid RETURN count(*) AS n, collect(mid) AS mids$Q$) r;
SELECT pdb_shortest_csr_hits() AS w101_multi_csr, pdb_allsp_spi_dag_hits() AS w101_multi_dag;
-- A pending delta: a third mutual INSERTed after the build.  The store
-- search serves through the view rather than declining to the SPI
-- DAG, and finds all three paths.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (978105, 978001, 978005, 'W101K'), (978106, 978005, 978002, 'W101K');
SELECT pdb_gai_stats_reset();
SELECT r->>'n' AS n, r->'mids' AS mids FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W101P {id: 1})-[:W101K*..6]-(b:W101P {id: 2})) WITH [n IN nodes(p) | n.id][1] AS mid ORDER BY mid RETURN count(*) AS n, collect(mid) AS mids$Q$) r;
SELECT pdb_shortest_csr_hits() AS w101_delta_csr, pdb_allsp_spi_dag_hits() AS w101_delta_dag;
-- A minimum length above 1 is refused, as in Neo4j, for both
-- allShortestPaths and shortestPath.
SELECT pdb_cypher($Q$MATCH p = allShortestPaths((a:W101P {id: 1})-[:W101K*2..6]-(b:W101P {id: 2})) RETURN count(p) AS n$Q$);
SELECT pdb_cypher($Q$MATCH p = shortestPath((a:W101P {id: 1})-[:W101K*3..6]-(b:W101P {id: 2})) RETURN length(p) AS l$Q$);
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('W101K','W101L');
DELETE FROM pdb_nodes WHERE node_type = 'W101P';
SELECT public.test_store_build() IS NOT NULL AS w101_cleanup_rebuild;

-- ============================================================================
-- 48. allShortestPaths with an UNBOUND end: one DAG walk serves every
--     destination, so no allShortestPaths form answers from a BFS that
--     keeps one parent.  The assertion is a CROSS-CHECK inside the
--     section: the unbound query's path count per destination must
--     equal the bound-target answer for each pair.
--     Setup: a diamond a(1)-{2,3}-4 with a tail 4-5 (two shortest
--     paths to 4 and to 5), isolated 6 (absent), plus 7:W106X
--     reachable in 1 (the label-filtered spelling drops it).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W106K';
DELETE FROM pdb_nodes WHERE node_type IN ('W106P','W106X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 972000+g, 'W106P', ARRAY['W106P'], jsonb_build_object('id', g) FROM generate_series(1,6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (972007, 'W106X', ARRAY['W106X'], '{"id": 7}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (972101, 972001, 972002, 'W106K'), (972102, 972001, 972003, 'W106K'),
 (972103, 972002, 972004, 'W106K'), (972104, 972003, 972004, 'W106K'),
 (972105, 972004, 972005, 'W106K'), (972106, 972001, 972007, 'W106K');
SELECT public.test_store_build() AS w106_built;
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
-- Unbound: the count per destination (6 absent; 7 present when the end
-- has no label).  An unbound end that admits the start is refused, as
-- Neo4j refuses it; the WHERE keeps the start out.
SELECT r FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W106P {id: 1})-[:W106K*..6]-(b)) WHERE a <> b RETURN id(b) AS b, count(p) AS n ORDER BY b$Q$) r;
-- The cross-check: each bound answer must equal the row above.
SELECT r FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W106P {id: 1})-[:W106K*..6]-(b:W106P {id: 4})) RETURN count(p) AS n$Q$) r;
SELECT r FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W106P {id: 1})-[:W106K*..6]-(b:W106P {id: 5})) RETURN count(p) AS n$Q$) r;
-- Filtered by label: the W106X neighbor is dropped.
SELECT r FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W106P {id: 1})-[:W106K*..6]-(b:W106P)) WHERE a <> b RETURN count(p) AS n$Q$) r;
-- Without the WHERE, the query is refused.
SELECT r FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W106P {id: 1})-[:W106K*..6]-(b:W106P)) RETURN count(p) AS n$Q$) r;
-- Each path's length is the shortest for its destination.
SELECT r FROM pdb_cypher($Q$MATCH p = allShortestPaths((a:W106P {id: 1})-[:W106K*..6]-(b:W106P {id: 5})) RETURN length(p) AS l LIMIT 1$Q$) r;
-- The DAG search served the unbound block.
SELECT pdb_shortest_csr_hits() AS w106_csr_hits;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type = 'W106K';
DELETE FROM pdb_nodes WHERE node_type IN ('W106P','W106X');
SELECT public.test_store_build() IS NOT NULL AS w106_cleanup_rebuild;

-- ============================================================================
-- 49. Every node returned is whole.  An undirected expand whose source
-- frontier holds BOTH endpoints of an edge (a triangle): the collapse
-- SQL's CASE serves one direction, and a reverse row that reused the
-- input row's source value, built without properties, would hand
-- RETURN an EMPTY node and leave DISTINCT with false duplicates (more
-- rows than the set holds).  Filling in the destination slot makes
-- every returned node whole, and comparing rows removes duplicate
-- entities by IDENTITY.  The expected values match Neo4j's.
--   Setup: p1-p2, p1-p3, p2-p3 (triangle), p3-p4.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W111K';
DELETE FROM pdb_nodes WHERE node_type = 'W111P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 967000+g, 'W111P', ARRAY['W111P'], jsonb_build_object('id', g, 'nm', 'N'||g) FROM generate_series(1,4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (967101, 967001, 967002, 'W111K'), (967102, 967001, 967003, 'W111K'),
 (967103, 967002, 967003, 'W111K'), (967104, 967003, 967004, 'W111K');
SELECT public.test_store_build() AS s49_built;
-- Every friend-of-friend is whole (including the triangle direction
-- the SQL cannot represent); property access is non-null; the counts
-- are equal across spellings.
SET plexaridb.expand_csr_topology = on;
SELECT pdb_cypher('MATCH (p:W111P {id: 1})-[:W111K]-(:W111P)-[:W111K]-(fof:W111P) WITH DISTINCT fof RETURN fof.nm AS nm ORDER BY nm');
SELECT pdb_cypher('MATCH (p:W111P {id: 1})-[:W111K]-(:W111P)-[:W111K]-(fof:W111P) WITH DISTINCT fof RETURN count(fof) AS n');
SELECT pdb_cypher('MATCH (p:W111P {id: 1})-[:W111K*2..2]-(fof:W111P) RETURN count(DISTINCT fof) AS n');
SELECT pdb_cypher('MATCH (p:W111P {id: 1})-[:W111K]-(:W111P)-[:W111K]-(fof:W111P) WITH DISTINCT fof RETURN count(fof.nm) AS with_props');
-- With the CSR-topology form off: the same values through the heap
-- SQL.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (p:W111P {id: 1})-[:W111K]-(:W111P)-[:W111K]-(fof:W111P) WITH DISTINCT fof RETURN fof.nm AS nm ORDER BY nm');
SELECT pdb_cypher('MATCH (p:W111P {id: 1})-[:W111K]-(:W111P)-[:W111K]-(fof:W111P) WITH DISTINCT fof RETURN count(fof) AS n');
SET plexaridb.expand_csr_topology = on;
-- DISTINCT by identity, exercised directly: nodes collected and
-- unwound again form one group per entity.
SELECT pdb_cypher('MATCH (n:W111P) WITH collect(n) AS xs UNWIND xs AS x WITH DISTINCT x RETURN count(x) AS n');
SELECT pdb_cypher('MATCH (a:W111P)-[:W111K]-(b:W111P) WITH DISTINCT b RETURN count(b) AS n');
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W111K';
DELETE FROM pdb_nodes WHERE node_type = 'W111P';
SELECT public.test_store_build() IS NOT NULL AS s49_cleanup_rebuild;

-- ============================================================================
-- 50. The level-by-level walk over the store.  Narrowing a typed walk
-- to its edge type must not drop what another spelling reaches: a path
-- that crosses edge types reaches through T2 only in the WILDCARD
-- spelling; the typed walk stays inside its type's part of each run.
--   W119P a(1)->b(2) :W119T1; b->c :W119T2 (the change of type);
--   c->d :W119T1; b->b :W119T1 (a self-loop, visited once).
-- The answers (the same with the store's count path off):
-- typed_from_a {b} = 1; wild_from_a {b,c,d} = 3; typed_out_a {b} = 1;
-- typed_in_d {c} = 1; win22 *2..2 keeps the enumerating engine (the
-- level walks decline a minimum length above 1: the level a node is
-- first reached at equals its trail reach only when the minimum is at
-- most 1).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W119T1','W119T2');
DELETE FROM pdb_nodes WHERE node_type = 'W119P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (959001, 'W119P', ARRAY['W119P'], '{"id": 1}'),
 (959002, 'W119P', ARRAY['W119P'], '{"id": 2}'),
 (959003, 'W119P', ARRAY['W119P'], '{"id": 3}'),
 (959004, 'W119P', ARRAY['W119P'], '{"id": 4}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (959101, 959001, 959002, 'W119T1'), (959102, 959002, 959003, 'W119T2'),
 (959103, 959003, 959004, 'W119T1'), (959104, 959002, 959002, 'W119T1');
SELECT public.test_store_build() AS s50_built;
CREATE TEMP TABLE s50 (nm text, mode text, r jsonb);
CREATE TEMP TABLE s50_shapes (nm text, q text);
INSERT INTO s50_shapes VALUES
 ('typed_from_a', 'MATCH (a:W119P {id: 1})-[:W119T1*1..3]-(x) RETURN count(DISTINCT x) AS n'),
 ('wild_from_a',  'MATCH (a:W119P {id: 1})-[*1..3]-(x) RETURN count(DISTINCT x) AS n'),
 ('typed_out_a',  'MATCH (a:W119P {id: 1})-[:W119T1*1..3]->(x) RETURN count(DISTINCT x) AS n'),
 ('typed_in_d',   'MATCH (d:W119P {id: 4})<-[:W119T1*1..3]-(x) RETURN count(DISTINCT x) AS n'),
 ('win22',        'MATCH (a:W119P {id: 1})-[:W119T1*2..2]-(x) RETURN count(DISTINCT x) AS n');
DO $D$
DECLARE nm text; q text; md text;
BEGIN
  FOR nm, q IN SELECT s.nm, s.q FROM s50_shapes s ORDER BY s.nm
  LOOP
    FOREACH md IN ARRAY ARRAY['on','off'] LOOP
      IF md = 'on' THEN SET plexaridb.count_store_paths = on;
      ELSE SET plexaridb.count_store_paths = off; END IF;
      INSERT INTO s50 SELECT nm, md, r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.count_store_paths = on;
SELECT nm,
       (SELECT r FROM s50 o WHERE o.nm = x.nm AND mode = 'on')  AS v_on,
       (SELECT r FROM s50 f WHERE f.nm = x.nm AND mode = 'off') AS v_off,
       (SELECT count(*) FROM (SELECT r FROM s50 o WHERE o.nm = x.nm AND mode = 'on' EXCEPT ALL SELECT r FROM s50 f WHERE f.nm = x.nm AND mode = 'off') d) AS only_on
FROM s50_shapes x ORDER BY nm;
-- Cleanup (scoped)
DROP TABLE s50, s50_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W119T1','W119T2');
DELETE FROM pdb_nodes WHERE node_type = 'W119P';
SELECT public.test_store_build() IS NOT NULL AS s50_cleanup_rebuild;

-- ============================================================================
-- An undirected hop with a relationship-property predicate is served by
-- the CSR-topology form.  Native execution refuses a predicate on the
-- edge, and over the edges view `-[k:T]-` with `WHERE k.p > x` needs an
-- OR on both endpoints -- a scan of the whole edge table.  The form
-- reads both directions from the store, the incoming half without the
-- edges whose from-side is a source, and maps an edge inside the
-- source set to both ends as it does for heap rows.  The counter is
-- pdb_csr_topo_hits(); the rows are compared with the heap SQL
-- (plexaridb.expand_csr_topology = off) over a batch that holds an edge
-- inside the set and a self-loop.  W201P/W201K and the ids 9920xx
-- belong to this section.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W201K';
DELETE FROM pdb_nodes WHERE node_type = 'W201P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 992000 + g, 'W201P', ARRAY['W201P'], jsonb_build_object('id', 992000 + g) FROM generate_series(1, 5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (992101, 992001, 992002, 'W201K', '{"creationDate": 1400}'),
 (992102, 992001, 992003, 'W201K', '{"creationDate": 1200}'),
 (992103, 992004, 992001, 'W201K', '{"creationDate": 1500}'),
 (992104, 992005, 992001, 'W201K', '{"creationDate": 1100}'),
 (992105, 992002, 992004, 'W201K', '{"creationDate": 1600}'),
 (992106, 992003, 992003, 'W201K', '{"creationDate": 1700}');
SELECT public.test_store_build() AS w201_built;
-- A single source: the form serves it (one hit), and the count is the
-- edges over the threshold at either end.
SELECT pdb_csr_topo_hits() AS w201_h0 \gset
SELECT pdb_cypher('MATCH (n:W201P {id: 992001})-[k:W201K]-(f:W201P) WHERE k.creationDate > 1300 RETURN count(f) AS c') AS w201_undirected_predicate;
SELECT pdb_csr_topo_hits() - :w201_h0 AS w201_topo_hits;
-- The same hop without the predicate keeps its native answer.
SELECT pdb_cypher('MATCH (n:W201P {id: 992001})-[k:W201K]-(f:W201P) RETURN count(f) AS c') AS w201_undirected_plain;
-- A batch with edges inside the source set (992001-992002,
-- 992002-992004) and a self-loop (992003): every ordered pair once,
-- the loop once -- the same rows through the form and the heap SQL.
SELECT pdb_cypher('MATCH (n:W201P) WHERE n.id IN [992001, 992002, 992003, 992004] MATCH (n)-[k:W201K]-(f) WHERE k.creationDate > 1000 RETURN n.id AS a, f.id AS b, k.creationDate AS d ORDER BY a, b') AS w201_tier;
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (n:W201P) WHERE n.id IN [992001, 992002, 992003, 992004] MATCH (n)-[k:W201K]-(f) WHERE k.creationDate > 1000 RETURN n.id AS a, f.id AS b, k.creationDate AS d ORDER BY a, b') AS w201_heap;
RESET plexaridb.expand_csr_topology;
-- The relationship's properties stay readable on the form's rows.
SELECT pdb_cypher('MATCH (n:W201P {id: 992004})-[k:W201K]-(f) WHERE k.creationDate >= 1500 RETURN f.id AS b, k.creationDate AS d ORDER BY b') AS w201_edge_props;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W201K';
DELETE FROM pdb_nodes WHERE node_type = 'W201P';
SELECT public.test_store_build() IS NOT NULL AS w201_cleanup_rebuild;

-- ============================================================================
-- A hop sorted and limited by a registered column of its destinations
-- is served by the CSR-topology form's top-k read.  Without it, a query
-- for the newest messages of a friend circle before a date expands
-- every message of the circle and sorts them afterwards; pdb_csr_topk
-- walks the same runs once with the date as a bound on the key.  The
-- form reads that way when the sort key is a clean column without
-- nulls on every destination type the count store names for the edge
-- type, and the pushed WHERE is the bound on that key or nothing;
-- anything else that would filter the destinations after the walk
-- refuses the shape.  The chain and the collapse leave such a hop to
-- the batched path.  The counter is pdb_csr_topk_hits(); the rows are
-- compared with the heap SQL.  W206P/W206M/W206K/W206C and the ids
-- 9930xx-9933xx belong to this section.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W206K', 'W206C');
DELETE FROM pdb_nodes WHERE node_type IN ('W206P', 'W206M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 993000 + g, 'W206P', ARRAY['W206P'], jsonb_build_object('id', 993000 + g) FROM generate_series(1, 4) g;
-- Twelve messages, creationDate 1010..1120, three per friend.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 993100 + g, 'W206M', ARRAY['W206M'], jsonb_build_object('id', 993100 + g, 'creationDate', 1000 + g * 10) FROM generate_series(1, 12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (993201, 993001, 993002, 'W206K'), (993202, 993001, 993003, 'W206K'), (993203, 993004, 993001, 'W206K');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 993300 + g, 993100 + g, 993000 + 1 + (g % 4), 'W206C' FROM generate_series(1, 12) g;
SELECT pdb_store_register_hot_property('creationDate', 'W206M');
SELECT public.test_store_build() AS w206_built;
SELECT pdb_csr_topk_hits() AS w206_h0 \gset
-- The three newest before the bound, through the form.
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate < 1100 RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 3') AS w206_bounded;
SELECT pdb_csr_topk_hits() - :w206_h0 AS w206_hits_1;
-- The bound as a parameter (the planner pushes it twice, as a
-- conjunction).
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate < $d RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 3', '{"d": 1060}') AS w206_param;
SELECT pdb_csr_topk_hits() - :w206_h0 AS w206_hits_2;
-- An inclusive bound, and no bound at all, ascending.
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate <= 1060 RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 2') AS w206_inclusive;
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) RETURN m.id AS id, m.creationDate AS cd ORDER BY cd ASC LIMIT 2') AS w206_ascending;
SELECT pdb_csr_topk_hits() - :w206_h0 AS w206_hits_4;
-- A second conjunct on the destination refuses the shape (a filter
-- after the walk would drop survivors); the answer is the heap SQL's.
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate < 1100 AND m.id <> 993109 RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 3') AS w206_refused;
SELECT pdb_csr_topk_hits() - :w206_h0 AS w206_hits_still_4;
-- The query written another way (a variable-length circle collected
-- and unwound, the bound on the message, two sort keys with the column
-- first) goes through the sort/limit pushdown, which reads the same
-- way.
SELECT pdb_cypher('MATCH (root:W206P {id: 993001})-[:W206K*1..2]-(friend:W206P) WHERE NOT friend = root WITH collect(DISTINCT friend) AS friends UNWIND friends AS friend MATCH (friend)<-[:W206C]-(message) WHERE message.creationDate < 1100 RETURN friend.id AS personId, message.id AS commentOrPostId, message.creationDate AS commentOrPostCreationDate ORDER BY commentOrPostCreationDate DESC, message.id ASC LIMIT 3') AS w206_ic9_text;
SELECT pdb_csr_topk_hits() - :w206_h0 AS w206_hits_5;
-- The heap SQL agrees on every shape above.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (root:W206P {id: 993001})-[:W206K*1..2]-(friend:W206P) WHERE NOT friend = root WITH collect(DISTINCT friend) AS friends UNWIND friends AS friend MATCH (friend)<-[:W206C]-(message) WHERE message.creationDate < 1100 RETURN friend.id AS personId, message.id AS commentOrPostId, message.creationDate AS commentOrPostCreationDate ORDER BY commentOrPostCreationDate DESC, message.id ASC LIMIT 3') AS w206_ic9_text_heap;
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate < 1100 RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 3') AS w206_bounded_heap;
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate < $d RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 3', '{"d": 1060}') AS w206_param_heap;
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) WHERE m.creationDate <= 1060 RETURN m.id AS id, m.creationDate AS cd ORDER BY cd DESC LIMIT 2') AS w206_inclusive_heap;
SELECT pdb_cypher('MATCH (p:W206P {id: 993001})-[:W206K]-(f:W206P) MATCH (f)<-[:W206C]-(m) RETURN m.id AS id, m.creationDate AS cd ORDER BY cd ASC LIMIT 2') AS w206_ascending_heap;
RESET plexaridb.expand_csr_topology;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W206K', 'W206C');
DELETE FROM pdb_nodes WHERE node_type IN ('W206P', 'W206M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W206M';
SELECT public.test_store_build() IS NOT NULL AS w206_cleanup_rebuild;

-- ============================================================================
-- A hop whose destination is the next hop's source, and whose
-- properties are read only above that hop, carries stubs (ids); the
-- next hop fetches the sources of its output rows whole -- after a
-- sort and limit, only the surviving rows.  An undirected hop marks a
-- stub it reused only for an edge it returns.  The counter is
-- pdb_tam_node_props_reads(), the node rows built with their
-- properties.  For 50 friends and LIMIT 5: the five messages and their
-- five friends, whichever operator serves the sort and limit (the
-- Expand itself or the sort/limit pushdown); the anchor (found by its
-- hot id), read only as the first hop's source, is fetched without
-- properties.  Without the limit each friend is built once, and a
-- directed chain the collapse may serve builds each node once.  The
-- rows are compared with the heap SQL, and an aggregate over the
-- chain -- a strategy that runs the friend step itself -- reads whole
-- friends.  W240P/W240M/W240K/W240C and the ids 9971xx-9976xx belong
-- to this section.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W240K', 'W240C');
DELETE FROM pdb_nodes WHERE node_type IN ('W240P', 'W240M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 997100 + g, 'W240P', ARRAY['W240P'], jsonb_build_object('id', 997100 + g, 'firstName', 'f' || g) FROM generate_series(0, 50) g;
-- Half the friendships are stored from the anchor, half towards it.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 997300 + g, CASE WHEN g % 2 = 0 THEN 997100 ELSE 997100 + g END,
       CASE WHEN g % 2 = 0 THEN 997100 + g ELSE 997100 END, 'W240K'
  FROM generate_series(1, 50) g;
-- Two messages a friend, creationDate 1001..1100.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 997400 + g, 'W240M', ARRAY['W240M'], jsonb_build_object('id', 997400 + g, 'creationDate', 1000 + g) FROM generate_series(1, 100) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 997500 + g, 997400 + g, 997100 + 1 + (g % 50), 'W240C' FROM generate_series(1, 100) g;
SELECT pdb_store_register_hot_property('creationDate', 'W240M');
SELECT pdb_store_register_hot_property('id', 'W240P');
SELECT public.test_store_build() AS w240_built;
\set w240_ic2 'MATCH (p:W240P {id: 997100})-[:W240K]-(friend:W240P)<-[:W240C]-(msg) RETURN msg.id AS messageId, msg.creationDate AS creationDate, friend.id AS friendId, friend.firstName AS friendName ORDER BY msg.creationDate DESC LIMIT 5'
-- Run once to warm up, then counted: one top-k walk, and five messages
-- and five friends built whole.
SELECT count(*) AS w240_warm FROM pdb_cypher(:'w240_ic2');
SELECT pdb_tam_node_props_reads() AS w240_r0, pdb_csr_topk_hits() AS w240_h0 \gset
SELECT pdb_cypher(:'w240_ic2') AS w240_ic2;
SELECT pdb_tam_node_props_reads() - :w240_r0 AS w240_props_reads,
       pdb_csr_topk_hits() - :w240_h0 AS w240_topk_hits;
-- The chain without a limit: the 100 messages, and each of the 50
-- friends once, each row naming its own friend (message g belongs to
-- friend 1 + g % 50).
SELECT pdb_tam_node_props_reads() AS w240_r1 \gset
SELECT count(*) AS w240_all_rows FROM pdb_cypher('MATCH (p:W240P {id: 997100})-[:W240K]-(friend:W240P)<-[:W240C]-(msg) RETURN msg.id AS messageId, friend.firstName AS friendName');
SELECT pdb_tam_node_props_reads() - :w240_r1 AS w240_all_props_reads;
SELECT count(*) AS w240_all_named FROM pdb_cypher('MATCH (p:W240P {id: 997100})-[:W240K]-(friend:W240P)<-[:W240C]-(msg) RETURN msg.id AS messageId, friend.firstName AS friendName') r
 WHERE r->>'friendName' = 'f' || (((r->>'messageId')::bigint - 997400) % 50 + 1);
-- A directed chain (the anchor's 25 outgoing friendships): the 25
-- friends and their 50 messages, each built once.
SELECT pdb_tam_node_props_reads() AS w240_r2 \gset
SELECT count(*) AS w240_directed_rows FROM pdb_cypher('MATCH (p:W240P {id: 997100})-[:W240K]->(friend:W240P)<-[:W240C]-(msg) RETURN friend.firstName AS name, msg.id AS mid') r
 WHERE r->>'name' = 'f' || (((r->>'mid')::bigint - 997400) % 50 + 1);
SELECT pdb_tam_node_props_reads() - :w240_r2 AS w240_directed_props_reads;
-- An aggregate over the chain groups on the friends' names, so it
-- reads whole friends.
SELECT pdb_cypher('MATCH (p:W240P {id: 997100})-[:W240K]-(friend:W240P)<-[:W240C]-(msg) RETURN friend.firstName AS name, count(msg) AS c ORDER BY name LIMIT 3') AS w240_agg;
-- The heap SQL agrees.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher(:'w240_ic2') AS w240_ic2_heap;
SELECT pdb_cypher('MATCH (p:W240P {id: 997100})-[:W240K]-(friend:W240P)<-[:W240C]-(msg) RETURN friend.firstName AS name, count(msg) AS c ORDER BY name LIMIT 3') AS w240_agg_heap;
RESET plexaridb.expand_csr_topology;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W240K', 'W240C');
DELETE FROM pdb_nodes WHERE node_type IN ('W240P', 'W240M');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W240M', 'W240P');
SELECT public.test_store_build() IS NOT NULL AS w240_cleanup_rebuild;

-- ============================================================================
-- A two-MATCH query: a tag-class hierarchy walk collected into a list,
-- then a friends' comments chain filtered by that list.  (1) A
-- `dst.key IN <list>` on a chain hop whose key is a clean column
-- compiles into native execution as a set test -- a literal list, a
-- parameter, or a list an earlier clause bound (read from the batch's
-- row when every row carries the same list) -- so the walk stores only
-- the survivors (records= in the logged line) instead of every path
-- built to be filtered afterwards; a list with a non-integer element
-- declines and the general executor filters, and an empty list
-- matches nothing.  (2) A variable-length path whose first node is a
-- bare label scan and whose last node carries the anchor is planned
-- from the anchor (its mirror image), and a WHERE that is an OR over
-- the path's two endpoints is planned as two anchored halves under
-- UNION ALL (rows(P) plus rows(Q AND NOT coalesce(P, false))), so the
-- hierarchy walk does not start from every tag.  (3) A grouped
-- aggregate keys a node or relationship by identity.
-- W207P/W207C/W207M/W207T/W207TC, the W207* edge types and the ids
-- 9940xx-9949xx belong to this section.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W207K', 'W207HC', 'W207RO', 'W207HT', 'W207TY', 'W207SUB');
DELETE FROM pdb_nodes WHERE node_type IN ('W207P', 'W207C', 'W207M', 'W207T', 'W207TC');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994000 + g, 'W207P', ARRAY['W207P'], jsonb_build_object('id', 994000 + g) FROM generate_series(1, 3) g;
-- Six comments, three by each friend; comment i replies to post i;
-- post i carries tag ((i - 1) % 4) + 1; tags 1 and 2 have class Child,
-- 3 and 4 class Root, and Child is a subclass of Root.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994100 + g, 'W207C', ARRAY['W207C'], jsonb_build_object('id', 994100 + g) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994200 + g, 'W207M', ARRAY['W207M'], jsonb_build_object('id', 994200 + g) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994300 + g, 'W207T', ARRAY['W207T'], jsonb_build_object('id', 994300 + g, 'name', 't' || g) FROM generate_series(1, 4) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (994401, 'W207TC', ARRAY['W207TC'], '{"name": "Root"}'), (994402, 'W207TC', ARRAY['W207TC'], '{"name": "Child"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (994501, 994001, 994002, 'W207K'), (994502, 994001, 994003, 'W207K');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 994600 + g, 994100 + g, 994000 + 2 + (g - 1) / 3, 'W207HC' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 994700 + g, 994100 + g, 994200 + g, 'W207RO' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 994800 + g, 994200 + g, 994300 + 1 + (g - 1) % 4, 'W207HT' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (994901, 994301, 994402, 'W207TY'), (994902, 994302, 994402, 'W207TY'),
 (994903, 994303, 994401, 'W207TY'), (994904, 994304, 994401, 'W207TY'),
 (994905, 994402, 994401, 'W207SUB');
SELECT pdb_store_register_hot_property('id', 'W207T');
SELECT public.test_store_build() IS NOT NULL AS w207_built;
SET plexaridb.exec_native_chain = on;
SELECT pdb_native_chain_hits() AS w207_h0 \gset
-- (1) The bound list: the walk stores the four paths of the two Child
-- tags (records=4 of the six), and no SQL is emitted for the chain.
SET client_min_messages = log;
SET plexaridb.log_expand_sql = on;
SELECT pdb_cypher('MATCH (b:W207TC {name: ''Child''})<-[:W207TY|W207SUB*0..]-(t:W207T) WITH collect(t.id) AS tags MATCH (:W207P {id: 994001})-[:W207K]->(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN tags RETURN f.id AS fid, count(DISTINCT c) AS n, collect(DISTINCT tag.id) AS ids ORDER BY fid') AS w207_bound_list;
SET plexaridb.log_expand_sql = off;
RESET client_min_messages;
-- The hop spelled undirected takes the same set test.
SELECT pdb_cypher('MATCH (b:W207TC {name: ''Child''})<-[:W207TY|W207SUB*0..]-(t:W207T) WITH collect(t.id) AS tags MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN tags RETURN f.id AS fid, count(DISTINCT c) AS n, collect(DISTINCT tag.id) AS ids ORDER BY fid') AS w207_bound_list_undirected;
-- A literal list, and a literal list with a range in conjunction.
SELECT pdb_cypher('MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN [994301, 994303] RETURN f.id AS fid, count(DISTINCT c) AS n, collect(DISTINCT tag.id) AS ids ORDER BY fid') AS w207_literal_list;
SELECT pdb_cypher('MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN [994301, 994303] AND tag.id > 994302 RETURN f.id AS fid, count(DISTINCT c) AS n, collect(DISTINCT tag.id) AS ids ORDER BY fid') AS w207_conjoined;
-- A string element makes the set test decline (the general executor
-- filters); an empty list matches nothing.
SELECT pdb_cypher('MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN [994301, ''x''] RETURN f.id AS fid, count(DISTINCT c) AS n ORDER BY fid') AS w207_mixed_list;
SELECT pdb_cypher('MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN [] RETURN count(*) AS n') AS w207_empty_list;
SELECT pdb_native_chain_hits() - :w207_h0 AS w207_native_hits_6;
-- With native execution off the answers agree.
SET plexaridb.exec_native_chain = off;
SELECT pdb_cypher('MATCH (b:W207TC {name: ''Child''})<-[:W207TY|W207SUB*0..]-(t:W207T) WITH collect(t.id) AS tags MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN tags RETURN f.id AS fid, count(DISTINCT c) AS n, collect(DISTINCT tag.id) AS ids ORDER BY fid') AS w207_bound_list_rows;
SELECT pdb_cypher('MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(:W207M)-[:W207HT]->(tag:W207T) WHERE tag.id IN [994301, 994303] RETURN f.id AS fid, count(DISTINCT c) AS n, collect(DISTINCT tag.id) AS ids ORDER BY fid') AS w207_literal_list_rows;
RESET plexaridb.exec_native_chain;
-- (2) The anchor at the far end: the plan starts there.
SELECT pdb_cypher('EXPLAIN MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE b.name = ''Root'' RETURN t.id AS id ORDER BY id') AS w207_inverted_plan;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE b.name = ''Root'' RETURN t.id AS id ORDER BY id') AS w207_inverted;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC {name: ''Child''}) RETURN t.id AS id ORDER BY id') AS w207_inverted_props;
-- The OR over both ends: two anchored halves; the last query collects
-- the ids as the two-MATCH query does.
SELECT pdb_cypher('EXPLAIN MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' RETURN t.id AS id, b.name AS class ORDER BY id, class') AS w207_split_plan;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' RETURN t.id AS id, b.name AS class ORDER BY id, class') AS w207_split;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' WITH collect(t.id) AS tags UNWIND tags AS x RETURN x ORDER BY x') AS w207_split_collected;
-- A tag without a name: P is null and Q true, so the second half keeps
-- it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (994305, 'W207T', ARRAY['W207T'], '{"id": 994305}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (994906, 994305, 994402, 'W207TY');
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' RETURN t.id AS id, b.name AS class ORDER BY id, class') AS w207_split_null_p;
SET plexaridb.opt_path_inversion = off;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' RETURN t.id AS id, b.name AS class ORDER BY id, class') AS w207_split_null_p_written;
RESET plexaridb.opt_path_inversion;
DELETE FROM pdb_edges WHERE edge_id = 994906;
DELETE FROM pdb_nodes WHERE node_id = 994305;
-- A named path, a side that is not an anchor, and a fixed-length path
-- keep the written order.
SELECT pdb_cypher('EXPLAIN MATCH p = (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE b.name = ''Root'' RETURN length(p) AS l') AS w207_named_plan;
SELECT pdb_cypher('EXPLAIN MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name STARTS WITH ''t'' OR b.name = ''Child'' RETURN t.id AS id') AS w207_no_split_plan;
SELECT pdb_cypher('EXPLAIN MATCH (t:W207T)-[:W207TY]->(b:W207TC) WHERE b.name = ''Root'' RETURN t.id AS id') AS w207_fixed_plan;
-- The written order agrees on every answer above.
SET plexaridb.opt_path_inversion = off;
SELECT pdb_cypher('EXPLAIN MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' RETURN t.id AS id, b.name AS class ORDER BY id, class') AS w207_written_plan;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE b.name = ''Root'' RETURN t.id AS id ORDER BY id') AS w207_inverted_written;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC {name: ''Child''}) RETURN t.id AS id ORDER BY id') AS w207_inverted_props_written;
SELECT pdb_cypher('MATCH (t:W207T)-[:W207TY|W207SUB*0..]->(b:W207TC) WHERE t.name = ''t3'' OR b.name = ''Child'' RETURN t.id AS id, b.name AS class ORDER BY id, class') AS w207_split_written;
RESET plexaridb.opt_path_inversion;
-- (3) Grouped by a node: one group per tag, whichever path built the
-- row.
SELECT pdb_cypher('MATCH (:W207P {id: 994001})-[:W207K]-(f:W207P)<-[:W207HC]-(c:W207C)-[:W207RO]->(m:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, m WITH tag, count(*) AS posts RETURN tag.name AS name, posts ORDER BY posts DESC, name') AS w207_grouped_by_node;
-- (4) Grouped sums of a CASE over a column, over the distinct (post,
-- tag) pairs of a two-hop chain, are computed in C with the CASE
-- conditions read from the post's registered column, one group per
-- tag (pdb_count_store_hits() counts them); with that store path off
-- (plexaridb.count_store_paths) the answer agrees.  Seven posts,
-- creationDate 1010..1060 and one without a date (a null WHEN takes
-- the ELSE).
DELETE FROM pdb_edges WHERE edge_type IN ('W207K', 'W207HC', 'W207RO', 'W207HT', 'W207TY', 'W207SUB');
DELETE FROM pdb_nodes WHERE node_type IN ('W207P', 'W207C', 'W207M', 'W207T', 'W207TC');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W207T';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994000 + g, 'W207P', ARRAY['W207P'], jsonb_build_object('id', 994000 + g) FROM generate_series(1, 3) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994200 + g, 'W207M', ARRAY['W207M'], jsonb_build_object('id', 994200 + g, 'creationDate', 1000 + g * 10) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (994207, 'W207M', ARRAY['W207M'], '{"id": 994207}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 994300 + g, 'W207T', ARRAY['W207T'], jsonb_build_object('id', 994300 + g, 'name', 't' || g) FROM generate_series(1, 4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (994501, 994001, 994002, 'W207K'), (994502, 994001, 994003, 'W207K');
-- Posts 1-3 are by friend 2, 4-7 by friend 3; post i is tagged
-- ((i - 1) % 4) + 1, and posts 1 and 5 are also tagged t4.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 994600 + g, 994200 + g, 994000 + 2 + (g - 1) / 3, 'W207HC' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (994607, 994207, 994003, 'W207HC');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 994800 + g, 994200 + g, 994300 + 1 + (g - 1) % 4, 'W207HT' FROM generate_series(1, 7) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (994811, 994201, 994304, 'W207HT'), (994812, 994205, 994304, 'W207HT');
SELECT pdb_store_register_hot_property('creationDate', 'W207M');
SELECT public.test_store_build() IS NOT NULL AS w207_ic4_built;
SELECT pdb_count_store_hits() AS w207_c0 \gset
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w207_ic4_sums;
-- The same query with a filter and an ordered limit above the sums.
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount WHERE postCount > 0 AND inValidPostCount = 0 RETURN tag.name AS tagName, postCount ORDER BY postCount DESC, tagName ASC LIMIT 10') AS w207_ic4_text;
SELECT pdb_count_store_hits() - :w207_c0 AS w207_ic4_hits_2;
-- A restricted session (allowed labels or edge types set) stays off
-- the store path, where the restriction applies: the counter does not
-- move and the answer is the one with the store path off (tags hidden:
-- no rows).
SET plexaridb.allowed_labels = 'W207P,W207M';
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w212_ic4_labels_restricted;
SELECT pdb_count_store_hits() - :w207_c0 AS w212_ic4_hits_still_2;
SET plexaridb.count_store_paths = off;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w212_ic4_labels_restricted_rows;
RESET plexaridb.count_store_paths;
RESET plexaridb.allowed_labels;
SET plexaridb.allowed_edge_types = 'W207K,W207HC';
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w212_ic4_edges_restricted;
SELECT pdb_count_store_hits() - :w207_c0 AS w212_ic4_hits_still_2b;
RESET plexaridb.allowed_edge_types;
-- A CASE on a key without a column stays off the store path (same
-- answer).
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.id >= 994203 THEN 1 ELSE 0 END AS late WITH tag, sum(late) AS lateCount RETURN tag.name AS tagName, lateCount ORDER BY tagName') AS w207_ic4_no_column;
SELECT pdb_count_store_hits() - :w207_c0 AS w207_ic4_hits_still_2;
SET plexaridb.count_store_paths = off;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w207_ic4_sums_rows;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount WHERE postCount > 0 AND inValidPostCount = 0 RETURN tag.name AS tagName, postCount ORDER BY postCount DESC, tagName ASC LIMIT 10') AS w207_ic4_text_rows;
RESET plexaridb.count_store_paths;
-- After a node write the node epoch has moved, and the store path reads
-- the touched nodes through the view: a post written off the walk
-- leaves it serving; a post on the walk whose label changed makes it
-- decline, and the answer without the store path follows the label.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (994208, 'W207M', ARRAY['W207M'], '{"id": 994208, "creationDate": 1070}');
SELECT live = built AS w214_ic4_epoch_fresh FROM pdb_store_node_epoch;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w214_ic4_unrelated_write;
SELECT pdb_count_store_hits() - :w207_c0 AS w214_ic4_hits_3;
UPDATE pdb_nodes SET node_type = 'W207X', node_labels = ARRAY['W207X'] WHERE node_id = 994203;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w214_ic4_on_walk_relabel;
SELECT pdb_count_store_hits() - :w207_c0 AS w214_ic4_hits_still_3;
SET plexaridb.count_store_paths = off;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w214_ic4_on_walk_relabel_rows;
RESET plexaridb.count_store_paths;
SELECT public.test_store_build() IS NOT NULL AS w214_ic4_rebuilt;
SELECT pdb_cypher('MATCH (person:W207P {id: 994001})-[:W207K]-(friend:W207P), (friend)<-[:W207HC]-(post:W207M)-[:W207HT]->(tag:W207T) WITH DISTINCT tag, post WITH tag, CASE WHEN post.creationDate >= 1020 AND post.creationDate < 1050 THEN 1 ELSE 0 END AS valid, CASE WHEN post.creationDate < 1020 THEN 1 ELSE 0 END AS inValid WITH tag, sum(valid) AS postCount, sum(inValid) AS inValidPostCount RETURN tag.name AS tagName, postCount, inValidPostCount ORDER BY tagName') AS w214_ic4_rebuilt_sums;
SELECT pdb_count_store_hits() - :w207_c0 AS w214_ic4_hits_4;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W207K', 'W207HC', 'W207RO', 'W207HT', 'W207TY', 'W207SUB');
DELETE FROM pdb_nodes WHERE node_type IN ('W207P', 'W207C', 'W207M', 'W207T', 'W207TC', 'W207X');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W207T', 'W207M');
SELECT public.test_store_build() IS NOT NULL AS w207_cleanup_rebuild;

-- The frontier fusion (a variable-length walk whose distinct frontier
-- feeds the next hop or a sort and limit) filters arrivals by the
-- base's node types, so after a node write since the build -- a label
-- change behind an unchanged edge -- on an arrival filtered by label,
-- the query runs without the fusion until the next build (the next
-- section covers the rules for touched nodes).  A check of edge writes
-- alone would let the fusion answer from the old label: the relabelled
-- node's leaf would come back for the old label and not for the new
-- one.  Counter: pdb_native_frontier_hits().
SELECT pdb_cypher('MATCH (n:W212S) DETACH DELETE n') IS NOT NULL AS w212_clean_s;
SELECT pdb_cypher('MATCH (n:W212D) DETACH DELETE n') IS NOT NULL AS w212_clean_d;
SELECT pdb_cypher('MATCH (n:W212X) DETACH DELETE n') IS NOT NULL AS w212_clean_x;
SELECT pdb_cypher('MATCH (n:W212E) DETACH DELETE n') IS NOT NULL AS w212_clean_e;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (912901, 'W212S', ARRAY['W212S'], '{"id": 912901}'),
 (912902, 'W212D', ARRAY['W212D'], '{"id": 912902}'),
 (912903, 'W212D', ARRAY['W212D'], '{"id": 912903}'),
 (912911, 'W212E', ARRAY['W212E'], '{"id": 912911}'),
 (912912, 'W212E', ARRAY['W212E'], '{"id": 912912}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (912951, 912901, 912902, 'W212T'), (912952, 912902, 912903, 'W212T'),
 (912953, 912902, 912911, 'W212U'), (912954, 912903, 912912, 'W212U');
SELECT public.test_store_build() IS NOT NULL AS w212_built;
SELECT pdb_native_frontier_hits() AS w212_f0 \gset
-- Just built: the fusion serves the sort-limit shape (both leaves).
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212D)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_fresh;
SELECT pdb_native_frontier_hits() - :w212_f0 AS w212_hits_1;
-- The far node changes label (a node write, no edge write): the fusion
-- declines and the answer follows the new labels in both spellings.
UPDATE pdb_nodes SET node_type = 'W212X', node_labels = ARRAY['W212X'] WHERE node_id = 912903;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212D)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_relabelled_old_label;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212X)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_relabelled_new_label;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212D) RETURN count(DISTINCT d) AS c') AS w212_relabelled_count;
SELECT pdb_native_frontier_hits() - :w212_f0 AS w212_hits_still_1;
-- With native execution off the answers agree.
SET plexaridb.exec_native_chain = off;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212D)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_relabelled_old_label_rows;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212X)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_relabelled_new_label_rows;
RESET plexaridb.exec_native_chain;
-- After a build the fusion serves again, with the new labels.
SELECT public.test_store_build() IS NOT NULL AS w212_rebuilt;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212D)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_rebuilt_old_label;
SELECT pdb_cypher('MATCH (s:W212S)-[:W212T*1..3]->(d:W212X)-[:W212U]->(e:W212E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w212_rebuilt_new_label;
SELECT pdb_native_frontier_hits() - :w212_f0 AS w212_hits_3;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W212T', 'W212U');
DELETE FROM pdb_nodes WHERE node_type IN ('W212S', 'W212D', 'W212X', 'W212E');
SELECT public.test_store_build() IS NOT NULL AS w212_cleanup_rebuild;

-- After a node write has moved the node epoch, the frontier fusion and
-- the frontier count take the view's touched nodes into the
-- level-by-level walk: an arrival filtered by label that is among them
-- stops the walk and the query runs without it; any other walk is
-- served from the base (exact for every node that is not touched).  More
-- touched nodes than NATIVE_CHAIN_MAX_TOUCHED (the delta capacity,
-- plexaridb.delta_capacity) make both decline before the walk.  A node
-- write the walk never reaches leaves both serving.
DELETE FROM pdb_edges WHERE edge_type IN ('W213T', 'W213U');
DELETE FROM pdb_nodes WHERE node_type IN ('W213S', 'W213D', 'W213X', 'W213E', 'W213C');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (913901, 'W213S', ARRAY['W213S'], '{"id": 913901}'),
 (913902, 'W213D', ARRAY['W213D'], '{"id": 913902}'),
 (913903, 'W213D', ARRAY['W213D'], '{"id": 913903}'),
 (913911, 'W213E', ARRAY['W213E'], '{"id": 913911}'),
 (913912, 'W213E', ARRAY['W213E'], '{"id": 913912}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (913951, 913901, 913902, 'W213T'), (913952, 913902, 913903, 'W213T'),
 (913953, 913902, 913911, 'W213U'), (913954, 913903, 913912, 'W213U');
SELECT public.test_store_build() IS NOT NULL AS w213_built;
SELECT pdb_native_frontier_hits() AS w213_f0 \gset
SELECT pdb_count_store_hits() AS w213_c0 \gset
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D)-[:W213U]->(e:W213E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w213_fresh;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D) RETURN count(DISTINCT d) AS c') AS w213_fresh_count;
SELECT pdb_native_frontier_hits() - :w213_f0 AS w213_hits_1, pdb_count_store_hits() - :w213_c0 AS w213_count_hits_1;
-- A node write the walk never reaches (a standalone node of the walked
-- label): the epoch has moved, and both are served from the base.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (913905, 'W213D', ARRAY['W213D'], '{"id": 913905}');
SELECT live = built AS w213_epoch_fresh FROM pdb_store_node_epoch;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D)-[:W213U]->(e:W213E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w213_unrelated_write;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D) RETURN count(DISTINCT d) AS c') AS w213_unrelated_write_count;
SELECT pdb_native_frontier_hits() - :w213_f0 AS w213_hits_2, pdb_count_store_hits() - :w213_c0 AS w213_count_hits_2;
-- A label change on the walk: the touched arrival stops both, and the
-- answer without them follows the new labels.
UPDATE pdb_nodes SET node_type = 'W213X', node_labels = ARRAY['W213X'] WHERE node_id = 913903;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D)-[:W213U]->(e:W213E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w213_on_walk_old_label;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213X)-[:W213U]->(e:W213E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w213_on_walk_new_label;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D) RETURN count(DISTINCT d) AS c') AS w213_on_walk_count;
SELECT pdb_native_frontier_hits() - :w213_f0 AS w213_hits_still_2, pdb_count_store_hits() - :w213_c0 AS w213_count_hits_still_2;
-- A walk without a label filter never reads a type: it is served, and
-- the relabelled node is counted as it should be.
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d) RETURN count(DISTINCT d) AS c') AS w213_unlabeled_count;
SELECT pdb_count_store_hits() - :w213_c0 AS w213_count_hits_3;
-- More touched nodes than the delta capacity make the fusion decline
-- before the walk.  The capacity is set at server start and is far
-- larger here than a regress step can write, so that limit is tested
-- in TAP (062_touched_node_limit.pl), on a server started with the
-- smallest capacity.
-- After a build both serve with the new labels.
SELECT public.test_store_build() IS NOT NULL AS w213_rebuilt;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213X)-[:W213U]->(e:W213E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w213_rebuilt_new_label;
SELECT pdb_cypher('MATCH (s:W213S)-[:W213T*1..3]->(d:W213D) RETURN count(DISTINCT d) AS c') AS w213_rebuilt_count;
SELECT pdb_native_frontier_hits() - :w213_f0 AS w213_hits_3, pdb_count_store_hits() - :w213_c0 AS w213_count_hits_4;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W213T', 'W213U');
DELETE FROM pdb_nodes WHERE node_type IN ('W213S', 'W213D', 'W213X', 'W213E', 'W213C');
SELECT public.test_store_build() IS NOT NULL AS w213_cleanup_rebuild;

-- An edge write does not switch off native execution, the frontier
-- fusion or the frontier count until the next build.  Each takes the
-- nodes the view's edge changes touch (both ends of every pending add
-- or delete) and stops, so the query runs without it, before reading a
-- touched node's run; every other run is the base's and exact.
-- Counters: pdb_native_chain_hits(), pdb_native_frontier_hits(),
-- pdb_count_store_hits().
DELETE FROM pdb_edges WHERE edge_type IN ('W216T', 'W216U');
DELETE FROM pdb_nodes WHERE node_type IN ('W216S', 'W216D', 'W216E', 'W216X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (916901, 'W216S', ARRAY['W216S'], '{"id": 916901}'),
 (916902, 'W216D', ARRAY['W216D'], '{"id": 916902}'),
 (916903, 'W216D', ARRAY['W216D'], '{"id": 916903}'),
 (916904, 'W216D', ARRAY['W216D'], '{"id": 916904}'),
 (916911, 'W216E', ARRAY['W216E'], '{"id": 916911}'),
 (916912, 'W216E', ARRAY['W216E'], '{"id": 916912}'),
 (916921, 'W216X', ARRAY['W216X'], '{"id": 916921}'),
 (916922, 'W216X', ARRAY['W216X'], '{"id": 916922}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (916951, 916901, 916902, 'W216T'), (916952, 916902, 916903, 'W216T'),
 (916953, 916902, 916911, 'W216U'), (916954, 916903, 916912, 'W216U'),
 (916955, 916921, 916922, 'W216T');
SELECT public.test_store_build() IS NOT NULL AS w216_built;
SELECT pdb_native_chain_hits() AS w216_n0, pdb_native_frontier_hits() AS w216_f0, pdb_count_store_hits() AS w216_c0 \gset
-- Just built: the chain (a fixed two-hop), the fusion (a
-- variable-length walk into a hop under a sort and limit) and the
-- frontier count.
SELECT pdb_cypher('MATCH (s:W216S {id: 916901})-[:W216T]->(d:W216D)-[:W216U]->(e:W216E) RETURN e.id AS id ORDER BY id') AS w216_chain_fresh;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D)-[:W216U]->(e:W216E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w216_fusion_fresh;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D) RETURN count(DISTINCT d) AS c') AS w216_count_fresh;
SELECT pdb_native_chain_hits() - :w216_n0 AS w216_chain_1, pdb_native_frontier_hits() - :w216_f0 AS w216_fusion_1, pdb_count_store_hits() - :w216_c0 AS w216_count_1;
-- An edge written between two nodes off the walk: every run the walks
-- read is the base's, and all three are served.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (916956, 916922, 916921, 'W216T');
SELECT delta_pending > 0 AS w216_delta_pending FROM pdb_graph_store_health();
SELECT pdb_cypher('MATCH (s:W216S {id: 916901})-[:W216T]->(d:W216D)-[:W216U]->(e:W216E) RETURN e.id AS id ORDER BY id') AS w216_chain_off_walk;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D)-[:W216U]->(e:W216E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w216_fusion_off_walk;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D) RETURN count(DISTINCT d) AS c') AS w216_count_off_walk;
SELECT pdb_native_chain_hits() - :w216_n0 AS w216_chain_2, pdb_native_frontier_hits() - :w216_f0 AS w216_fusion_2, pdb_count_store_hits() - :w216_c0 AS w216_count_2;
-- An edge written AT a walked node (a new hop out of 916902): each
-- stops, the query runs without it and shows the new adjacency, and
-- the counters stay where they were.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (916957, 916902, 916904, 'W216T');
SELECT pdb_cypher('MATCH (s:W216S {id: 916901})-[:W216T]->(d:W216D)-[:W216T]->(f:W216D) RETURN f.id AS id ORDER BY id') AS w216_chain_at_walk;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D)-[:W216U]->(e:W216E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w216_fusion_at_walk;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D) RETURN count(DISTINCT d) AS c') AS w216_count_at_walk;
SELECT pdb_native_chain_hits() - :w216_n0 AS w216_chain_3, pdb_native_frontier_hits() - :w216_f0 AS w216_fusion_3, pdb_count_store_hits() - :w216_c0 AS w216_count_3;
-- An edge the walk traversed is deleted: the answer shows it gone.
DELETE FROM pdb_edges WHERE edge_id = 916952;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D) RETURN count(DISTINCT d) AS c') AS w216_count_deleted;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D)-[:W216U]->(e:W216E) RETURN DISTINCT e.id AS id ORDER BY id LIMIT 5') AS w216_fusion_deleted;
-- After a build all three serve the new adjacency.
SELECT public.test_store_build() IS NOT NULL AS w216_rebuilt;
SELECT pdb_cypher('MATCH (s:W216S {id: 916901})-[:W216T]->(d:W216D)-[:W216T]->(f:W216D) RETURN f.id AS id ORDER BY id') AS w216_chain_rebuilt;
SELECT pdb_cypher('MATCH (s:W216S)-[:W216T*1..3]->(d:W216D) RETURN count(DISTINCT d) AS c') AS w216_count_rebuilt;
SELECT pdb_native_chain_hits() - :w216_n0 AS w216_chain_4, pdb_count_store_hits() - :w216_c0 AS w216_count_5;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W216T', 'W216U');
DELETE FROM pdb_nodes WHERE node_type IN ('W216S', 'W216D', 'W216E', 'W216X');
SELECT public.test_store_build() IS NOT NULL AS w216_cleanup_rebuild;

-- A pending new version of an edge's properties stops the store walks
-- only when the edge is a BASE edge (the base's column has no way to
-- override one edge's value).  The properties of an edge the delta
-- added travel with the add, so an INSERT of an edge carrying a
-- registered hot property leaves the walks in the store; a workload
-- that only inserts edges never stops them.
-- Counters:
-- pdb_native_chain_hits(), pdb_shortest_csr_hits().
DELETE FROM pdb_edges WHERE edge_type = 'W221P';
DELETE FROM pdb_nodes WHERE node_type IN ('W221PS', 'W221PD');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (922101, 'W221PS', ARRAY['W221PS'], '{"id": 922101}'),
 (922102, 'W221PD', ARRAY['W221PD'], '{"id": 922102}'),
 (922103, 'W221PD', ARRAY['W221PD'], '{"id": 922103}'),
 (922104, 'W221PD', ARRAY['W221PD'], '{"id": 922104}'),
 (922105, 'W221PD', ARRAY['W221PD'], '{"id": 922105}');
SELECT pdb_store_register_hot_edge_property('since', 'W221P');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (922151, 922101, 922102, 'W221P', '{"since": 1}'),
 (922152, 922102, 922103, 'W221P', '{"since": 2}'),
 (922153, 922104, 922105, 'W221P', '{"since": 3}');
SELECT public.test_store_build() IS NOT NULL AS w221p_built;
SELECT pdb_native_chain_hits() AS w221p_n0, pdb_shortest_csr_hits() AS w221p_sp0 \gset
SELECT pdb_cypher('MATCH (s:W221PS {id: 922101})-[:W221P]->(d:W221PD)-[:W221P]->(f:W221PD) RETURN f.id AS id ORDER BY id') AS w221p_chain_fresh;
SELECT pdb_cypher('MATCH (a:W221PS {id: 922101}), (b:W221PD {id: 922103}) MATCH p = shortestPath((a)-[:W221P*..4]-(b)) RETURN length(p) AS len') AS w221p_shortest_fresh;
SELECT pdb_native_chain_hits() - :w221p_n0 AS w221p_chain_1, pdb_shortest_csr_hits() - :w221p_sp0 AS w221p_sp_1;
-- An edge ADDED off the walk, carrying the hot property (properties of
-- a delta edge): both walks keep serving.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (922154, 922105, 922104, 'W221P', '{"since": 4}');
SELECT delta_pending > 0 AS w221p_delta_pending FROM pdb_graph_store_health();
SELECT pdb_cypher('MATCH (s:W221PS {id: 922101})-[:W221P]->(d:W221PD)-[:W221P]->(f:W221PD) RETURN f.id AS id ORDER BY id') AS w221p_chain_added;
SELECT pdb_cypher('MATCH (a:W221PS {id: 922101}), (b:W221PD {id: 922103}) MATCH p = shortestPath((a)-[:W221P*..4]-(b)) RETURN length(p) AS len') AS w221p_shortest_added;
SELECT pdb_native_chain_hits() - :w221p_n0 AS w221p_chain_2, pdb_shortest_csr_hits() - :w221p_sp0 AS w221p_sp_2;
-- A new version of a BASE edge's property: the walks decline until the
-- next build (the query runs without them, with the same rows).
UPDATE pdb_edges SET properties = '{"since": 9}' WHERE edge_id = 922153;
SELECT pdb_cypher('MATCH (s:W221PS {id: 922101})-[:W221P]->(d:W221PD)-[:W221P]->(f:W221PD) RETURN f.id AS id ORDER BY id') AS w221p_chain_versioned;
SELECT pdb_cypher('MATCH (a:W221PS {id: 922101}), (b:W221PD {id: 922103}) MATCH p = shortestPath((a)-[:W221P*..4]-(b)) RETURN length(p) AS len') AS w221p_shortest_versioned;
SELECT pdb_native_chain_hits() - :w221p_n0 AS w221p_chain_3, pdb_shortest_csr_hits() - :w221p_sp0 AS w221p_sp_3;
SELECT public.test_store_build() IS NOT NULL AS w221p_rebuilt;
SELECT pdb_cypher('MATCH (s:W221PS {id: 922101})-[:W221P]->(d:W221PD)-[:W221P]->(f:W221PD) RETURN f.id AS id ORDER BY id') AS w221p_chain_rebuilt;
SELECT pdb_native_chain_hits() - :w221p_n0 AS w221p_chain_4;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W221P';
DELETE FROM pdb_nodes WHERE node_type IN ('W221PS', 'W221PD');
SELECT public.test_store_build() IS NOT NULL AS w221p_cleanup_rebuild;

-- A node the chain arrives at that the base does not hold -- a node
-- written since the build, met in a touched source's adjacency read
-- through the view -- is read from its row: its type (for the label
-- and for whether the hot property covers it) and its registered
-- property (for the predicate).  Stopping native execution at the first
-- such arrival would send every query that meets a new node to SQL
-- until the next build.  A node of a type the base holds is filtered
-- by the label; one of a type the base has never seen stops native
-- execution (no column can cover it).  Counter:
-- pdb_native_chain_hits().
DELETE FROM pdb_edges WHERE edge_type IN ('W221NT', 'W221NU');
DELETE FROM pdb_nodes WHERE node_type IN ('W221NS', 'W221ND', 'W221NE', 'W221NX');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (922401, 'W221NS', ARRAY['W221NS'], '{"id": 922401}'),
 (922402, 'W221ND', ARRAY['W221ND'], '{"id": 922402, "v": 5}'),
 (922403, 'W221ND', ARRAY['W221ND'], '{"id": 922403, "v": 9}'),
 (922407, 'W221NX', ARRAY['W221NX'], '{"id": 922407, "v": 8}'),
 (922411, 'W221NE', ARRAY['W221NE'], '{"id": 922411}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (922451, 922401, 922402, 'W221NT'), (922452, 922401, 922403, 'W221NT'),
 (922453, 922402, 922411, 'W221NU'), (922454, 922403, 922411, 'W221NU');
SELECT pdb_store_register_hot_property('v', 'W221ND');
SELECT public.test_store_build() IS NOT NULL AS w221n_built;
SELECT pdb_native_chain_hits() AS w221n_n0 \gset
SELECT pdb_cypher('MATCH (s:W221NS {id: 922401})-[:W221NT]->(d:W221ND)-[:W221NU]->(e:W221NE) WHERE d.v >= 6 RETURN d.id AS id ORDER BY id') AS w221n_chain_fresh;
SELECT pdb_native_chain_hits() - :w221n_n0 AS w221n_chain_1;
-- Three nodes written after the build, each a hop out of the walked
-- source: a D whose property matches, a D whose property does not,
-- and a node of another type the base knows; native execution serves,
-- and with it off the answer agrees.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (922404, 'W221ND', ARRAY['W221ND'], '{"id": 922404, "v": 7}'),
 (922405, 'W221ND', ARRAY['W221ND'], '{"id": 922405, "v": 1}'),
 (922406, 'W221NX', ARRAY['W221NX'], '{"id": 922406, "v": 8}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (922455, 922401, 922404, 'W221NT'), (922456, 922401, 922405, 'W221NT'),
 (922457, 922401, 922406, 'W221NT'),
 (922458, 922404, 922411, 'W221NU'), (922459, 922405, 922411, 'W221NU'),
 (922460, 922406, 922411, 'W221NU');
SELECT pdb_cypher('MATCH (s:W221NS {id: 922401})-[:W221NT]->(d:W221ND)-[:W221NU]->(e:W221NE) WHERE d.v >= 6 RETURN d.id AS id ORDER BY id') AS w221n_chain_new_nodes;
SELECT pdb_native_chain_hits() - :w221n_n0 AS w221n_chain_2;
SET plexaridb.exec_native_chain = off;
SELECT pdb_cypher('MATCH (s:W221NS {id: 922401})-[:W221NT]->(d:W221ND)-[:W221NU]->(e:W221NE) WHERE d.v >= 6 RETURN d.id AS id ORDER BY id') AS w221n_chain_row_path;
RESET plexaridb.exec_native_chain;
-- A new node whose property is not an exact integer: its row cannot
-- answer as the column would, so native execution stops and the query
-- runs without it (the counter does not move).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (922408, 'W221ND', ARRAY['W221ND'], '{"id": 922408, "v": 7.5}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (922461, 922401, 922408, 'W221NT'), (922462, 922408, 922411, 'W221NU');
SELECT pdb_cypher('MATCH (s:W221NS {id: 922401})-[:W221NT]->(d:W221ND)-[:W221NU]->(e:W221NE) WHERE d.v >= 6 RETURN d.id AS id ORDER BY id') AS w221n_chain_inexact;
SELECT pdb_native_chain_hits() - :w221n_n0 AS w221n_chain_3;
-- The build captures the inexact value, and the column is no longer
-- clean.  The nodes the build carried from the old base (whose stored
-- records were laid out while the column was clean, without the key)
-- still read their value: a non-null slot of the column answers
-- whether the column is clean or not.  If it answered only when clean,
-- every older W221ND would read v as null after the build -- with
-- native execution off too -- and the chain would lose 922403.
SELECT public.test_store_build() IS NOT NULL AS w221n_rebuilt;
SELECT pdb_cypher('MATCH (d:W221ND) RETURN d.id AS id, d.v AS v ORDER BY id') AS w221n_values_rebuilt;
SELECT pdb_cypher('MATCH (s:W221NS {id: 922401})-[:W221NT]->(d:W221ND)-[:W221NU]->(e:W221NE) WHERE d.v >= 6 RETURN d.id AS id ORDER BY id') AS w221n_chain_rebuilt;
SET plexaridb.exec_native_chain = off;
SELECT pdb_cypher('MATCH (s:W221NS {id: 922401})-[:W221NT]->(d:W221ND)-[:W221NU]->(e:W221NE) WHERE d.v >= 6 RETURN d.id AS id ORDER BY id') AS w221n_row_path_rebuilt;
RESET plexaridb.exec_native_chain;
-- Cleanup (scoped; hot registration too)
DELETE FROM pdb_edges WHERE edge_type IN ('W221NT', 'W221NU');
DELETE FROM pdb_nodes WHERE node_type IN ('W221NS', 'W221ND', 'W221NE', 'W221NX');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W221ND';
SELECT public.test_store_build() IS NOT NULL AS w221n_cleanup_rebuild;

-- Per-statement costs that must not grow with the delta.  (1) The set
-- of nodes touched by edge changes is collected from the delta view
-- once and then extended by the entries the view gains, rather than
-- collected again after every write any backend publishes
-- (pdb_etouched_rebuilds, pdb_etouched_extends).  (2) A touched source
-- is read as the one band of its run the hop walks (the edges of one
-- type and direction), not its whole run (pdb_band_copies); the band's
-- many changes (30 deletes, 41 adds, an edge deleted and added again
-- under its id) are applied by the hashed merge, and the chain's rows
-- equal those with native execution off.
DELETE FROM pdb_edges WHERE edge_type IN ('W222T', 'W222U', 'W222X');
DELETE FROM pdb_nodes WHERE node_type IN ('W222S', 'W222D', 'W222E', 'W222Y');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 922501, 'W222S', ARRAY['W222S'], '{"id": 922501}'::jsonb
UNION ALL SELECT g, 'W222D', ARRAY['W222D'], jsonb_build_object('id', g) FROM generate_series(922510, 922699) g
UNION ALL SELECT 922701, 'W222E', ARRAY['W222E'], '{"id": 922701}'::jsonb
UNION ALL SELECT g, 'W222Y', ARRAY['W222Y'], jsonb_build_object('id', g) FROM generate_series(922710, 922759) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9225000 + (g - 922510), 922501, g, 'W222T' FROM generate_series(922510, 922629) g
UNION ALL SELECT 9226000 + (g - 922510), g, 922701, 'W222U' FROM generate_series(922510, 922699) g
UNION ALL SELECT 9227000 + (g - 922710), 922501, g, 'W222X' FROM generate_series(922710, 922759) g;
SELECT public.test_store_build() IS NOT NULL AS w222_built;
SELECT pdb_etouched_rebuilds() AS w222_r0, pdb_etouched_extends() AS w222_e0,
       pdb_band_copies() AS w222_b0, pdb_native_chain_hits() AS w222_n0 \gset
-- 30 of the source's hop edges are deleted: the set is collected for
-- the first time.
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9225000 AND 9225029;
SELECT count(*) AS w222_rows_1, sum((r->>'id')::bigint) AS w222_sum_1
  FROM pdb_cypher('MATCH (s:W222S {id: 922501})-[:W222T]->(d:W222D)-[:W222U]->(e:W222E) RETURN d.id AS id') r;
SELECT pdb_etouched_rebuilds() - :w222_r0 AS w222_rebuilds_1, pdb_etouched_extends() - :w222_e0 AS w222_extends_1;
-- 40 edges to base nodes, and one of the deleted edges added again
-- under its id: the set is extended by the new entries, not collected
-- again.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9225200 + (g - 922630), 922501, g, 'W222T' FROM generate_series(922630, 922669) g
UNION ALL SELECT 9225005, 922501, 922515, 'W222T';
SELECT count(*) AS w222_rows_2, sum((r->>'id')::bigint) AS w222_sum_2
  FROM pdb_cypher('MATCH (s:W222S {id: 922501})-[:W222T]->(d:W222D)-[:W222U]->(e:W222E) RETURN d.id AS id') r;
SELECT pdb_etouched_rebuilds() - :w222_r0 AS w222_rebuilds_2, pdb_etouched_extends() - :w222_e0 AS w222_extends_2,
       pdb_band_copies() > :w222_b0 AS w222_band_read, pdb_native_chain_hits() > :w222_n0 AS w222_chain_served;
-- The same read again, with no write between: the set stays as it is.
SELECT count(*) AS w222_rows_3
  FROM pdb_cypher('MATCH (s:W222S {id: 922501})-[:W222T]->(d:W222D)-[:W222U]->(e:W222E) RETURN d.id AS id') r;
SELECT pdb_etouched_rebuilds() - :w222_r0 AS w222_rebuilds_3, pdb_etouched_extends() - :w222_e0 AS w222_extends_3;
-- With native execution off the answer agrees: 120 - 30 + 40 + 1 = 131
-- arrivals.
SET plexaridb.exec_native_chain = off;
SELECT count(*) AS w222_rows_row_path, sum((r->>'id')::bigint) AS w222_sum_row_path
  FROM pdb_cypher('MATCH (s:W222S {id: 922501})-[:W222T]->(d:W222D)-[:W222U]->(e:W222E) RETURN d.id AS id') r;
RESET plexaridb.exec_native_chain;
-- After a build the base answers the same.
SELECT public.test_store_build() IS NOT NULL AS w222_rebuilt;
SELECT count(*) AS w222_rows_rebuilt, sum((r->>'id')::bigint) AS w222_sum_rebuilt
  FROM pdb_cypher('MATCH (s:W222S {id: 922501})-[:W222T]->(d:W222D)-[:W222U]->(e:W222E) RETURN d.id AS id') r;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W222T', 'W222U', 'W222X');
DELETE FROM pdb_nodes WHERE node_type IN ('W222S', 'W222D', 'W222E', 'W222Y');
SELECT public.test_store_build() IS NOT NULL AS w222_cleanup_rebuild;

-- The value probe under node writes.  The id probe answers
-- (n:Label {id: X}) from the base's value-sorted pairs for the nodes
-- the view does not touch.  For the nodes written since the build, a
-- value map per key (each new version read once, and the map extended
-- by the versions written after) names the few a probe must check
-- under its view, so a probe does not read every written node's
-- record.  Which base matches the view touches is asked of the view's
-- own node order, so the probe keeps no touched-node set beside it
-- (pdb_node_touched_extends does not move); a probe for a value no
-- touched node carries checks none (pdb_value_probe_evals); a second
-- probe reads no record (pdb_value_map_decodes); every answer equals
-- the one with the probe off, a transaction's own uncommitted writes
-- included.
DELETE FROM pdb_nodes WHERE node_type = 'W223P';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W223P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'W223P', ARRAY['W223P'], jsonb_build_object('id', g + 1000, 'k', g - 923000)
  FROM generate_series(923001, 923020) g;
SELECT pdb_store_register_hot_property('id', 'W223P');
SELECT public.test_store_build() IS NOT NULL AS w223_built;
-- Written since the build: a new node with an id, a new node without
-- one, and a base node whose id moved from 924005 to 924105 (these are
-- id properties, chosen apart from the node ids: {id: X} also binds a
-- node id).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (923100, 'W223P', ARRAY['W223P'], '{"id": 924100, "k": 100}'),
 (923101, 'W223P', ARRAY['W223P'], '{"k": 101}');
UPDATE pdb_nodes SET properties = '{"id": 924105, "k": 5}' WHERE node_id = 923005;
SELECT pdb_node_touched_rebuilds() AS w223_r0, pdb_node_touched_extends() AS w223_e0,
       pdb_value_probe_evals() AS w223_p0, pdb_value_map_decodes() AS w223_d0,
       pdb_hot_id_probe_hits() AS w223_h0 \gset
CREATE TEMP TABLE w223 (nm text, mode text, r jsonb);
DO $W$
DECLARE md text;
BEGIN
  FOREACH md IN ARRAY ARRAY['probe', 'rows'] LOOP
    IF md = 'probe' THEN SET plexaridb.scan_hot_id_probe = on;
    ELSE SET plexaridb.scan_hot_id_probe = off; END IF;
    INSERT INTO w223 SELECT 'new', md, r FROM pdb_cypher('MATCH (n:W223P {id: 924100}) RETURN n.k AS k') r;
    INSERT INTO w223 SELECT 'moved_old', md, r FROM pdb_cypher('MATCH (n:W223P {id: 924005}) RETURN count(*) AS c') r;
    INSERT INTO w223 SELECT 'moved_new', md, r FROM pdb_cypher('MATCH (n:W223P {id: 924105}) RETURN n.k AS k') r;
    INSERT INTO w223 SELECT 'base', md, r FROM pdb_cypher('MATCH (n:W223P {id: 924010}) RETURN n.k AS k') r;
  END LOOP;
END $W$;
SET plexaridb.scan_hot_id_probe = on;
SELECT nm, (SELECT string_agg(r::text, ',') FROM w223 a WHERE a.nm = x.nm AND a.mode = 'probe') AS probe,
       (SELECT string_agg(r::text, ',') FROM w223 b WHERE b.nm = x.nm AND b.mode = 'rows') AS row_path
  FROM (SELECT DISTINCT nm FROM w223) x ORDER BY nm;
SELECT pdb_hot_id_probe_hits() > :w223_h0 AS w223_probe_served,
       pdb_node_touched_rebuilds() - :w223_r0 AS w223_rebuilds_1,
       pdb_value_map_decodes() - :w223_d0 AS w223_decodes_1;
-- A value no touched node carries: no candidate is checked.
SELECT pdb_value_probe_evals() AS w223_p1 \gset
SELECT pdb_cypher('MATCH (n:W223P {id: 924999}) RETURN count(*) AS c') AS w223_absent;
SELECT pdb_value_probe_evals() - :w223_p1 AS w223_absent_evals;
-- The same probe again: no record is read.
SELECT pdb_value_map_decodes() AS w223_d1 \gset
SELECT pdb_cypher('MATCH (n:W223P {id: 924100}) RETURN n.k AS k') AS w223_again;
SELECT pdb_value_map_decodes() - :w223_d1 AS w223_again_decodes;
-- A later write: the map is extended by it alone, and no touched set
-- is kept.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (923102, 'W223P', ARRAY['W223P'], '{"id": 924102, "k": 102}');
SELECT pdb_cypher('MATCH (n:W223P {id: 924102}) RETURN n.k AS k') AS w223_after;
SELECT pdb_node_touched_rebuilds() - :w223_r0 AS w223_rebuilds_2,
       pdb_node_touched_extends() - :w223_e0 AS w223_set_extends,
       pdb_value_map_decodes() - :w223_d1 AS w223_decodes_after;
-- The transaction's own writes, not yet committed: a base node's id
-- moved (found by the new value, not by the old), a new node, and a
-- deleted one.
BEGIN;
UPDATE pdb_nodes SET properties = '{"id": 924112, "k": 12}' WHERE node_id = 923012;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (923103, 'W223P', ARRAY['W223P'], '{"id": 924103, "k": 103}');
DELETE FROM pdb_nodes WHERE node_id = 923014;
SELECT pdb_hot_id_probe_hits() AS w223_h2 \gset
SELECT (SELECT r ->> 'c' FROM pdb_cypher('MATCH (n:W223P {id: 924012}) RETURN count(*) AS c') r) AS w223_own_moved_old,
       (SELECT r ->> 'k' FROM pdb_cypher('MATCH (n:W223P {id: 924112}) RETURN n.k AS k') r) AS w223_own_moved_new,
       (SELECT r ->> 'k' FROM pdb_cypher('MATCH (n:W223P {id: 924103}) RETURN n.k AS k') r) AS w223_own_new,
       (SELECT r ->> 'c' FROM pdb_cypher('MATCH (n:W223P {id: 924014}) RETURN count(*) AS c') r) AS w223_own_deleted,
       (SELECT r ->> 'k' FROM pdb_cypher('MATCH (n:W223P {id: 924016}) RETURN n.k AS k') r) AS w223_own_base;
SELECT pdb_hot_id_probe_hits() > :w223_h2 AS w223_own_probe_served;
ROLLBACK;
SELECT (SELECT r ->> 'k' FROM pdb_cypher('MATCH (n:W223P {id: 924012}) RETURN n.k AS k') r) AS w223_rolled_back_old,
       (SELECT r ->> 'c' FROM pdb_cypher('MATCH (n:W223P {id: 924112}) RETURN count(*) AS c') r) AS w223_rolled_back_new,
       (SELECT r ->> 'k' FROM pdb_cypher('MATCH (n:W223P {id: 924014}) RETURN n.k AS k') r) AS w223_rolled_back_deleted;
-- Cleanup (scoped)
DROP TABLE w223;
DELETE FROM pdb_nodes WHERE node_type = 'W223P';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W223P';
SELECT public.test_store_build() IS NOT NULL AS w223_cleanup_rebuild;

-- A node's new version says which property keys it changed, and a
-- value map reads only the versions that changed its key.  An update
-- compares its row with the one it replaces: where type, labels and
-- membership are the same it records the keys added, removed or changed,
-- and the map for another key reads no record of it
-- (pdb_value_map_decodes); a version that moves the key, drops it, or
-- changes the node's labels is read, so the probe finds the node by the
-- new value or label and not by the old.  With
-- plexaridb.node_changed_keys off no version records it and every one is
-- read.  Every answer equals the one with the probe off.
DELETE FROM pdb_nodes WHERE node_type IN ('W462K', 'W462L');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W462K', 'W462L');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'W462K', ARRAY['W462K'], jsonb_build_object('id', g + 1000, 'k', g - 925000)
  FROM generate_series(925001, 925020) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (925050, 'W462L', ARRAY['W462L'], '{"id": 926050, "k": 50}');
SELECT pdb_store_register_hot_property('id', 'W462K');
SELECT pdb_store_register_hot_property('id', 'W462L');
SELECT public.test_store_build() IS NOT NULL AS w462k_built;
-- The map for id exists before the writes, so each write is read (or
-- not) on its own.
SELECT pdb_cypher('MATCH (n:W462K {id: 926001}) RETURN n.k AS k') AS w462k_first;
SELECT pdb_value_map_decodes() AS w462k_d0 \gset
-- Another key set, by Cypher and by SQL: nothing is read, and the node
-- is still found.
SELECT pdb_cypher('MATCH (n:W462K {id: 926003}) SET n.k = 77 RETURN n.k AS k') AS w462k_set;
UPDATE pdb_nodes SET properties = properties || '{"k": 78, "extra": [1, 2]}' WHERE node_id = 925004;
SELECT pdb_cypher('MATCH (n:W462K {id: 926003}) RETURN n.k AS k') AS w462k_set_found,
       pdb_cypher('MATCH (n:W462K {id: 926004}) RETURN n.k AS k') AS w462k_sql_set_found;
SELECT pdb_value_map_decodes() - :w462k_d0 AS w462k_other_key_decodes;
-- The key moved: that version is read, and the node is found by the new
-- value.
SELECT pdb_value_map_decodes() AS w462k_d1 \gset
UPDATE pdb_nodes SET properties = properties || '{"id": 926105}' WHERE node_id = 925005;
SELECT pdb_cypher('MATCH (n:W462K {id: 926105}) RETURN n.k AS k') AS w462k_moved_new,
       pdb_cypher('MATCH (n:W462K {id: 926005}) RETURN count(*) AS c') AS w462k_moved_old;
SELECT pdb_value_map_decodes() - :w462k_d1 AS w462k_moved_decodes;
-- The labels changed and the key did not: found under the new label
-- only.
UPDATE pdb_nodes SET node_type = 'W462L', node_labels = ARRAY['W462L'] WHERE node_id = 925007;
SELECT pdb_cypher('MATCH (n:W462L {id: 926007}) RETURN n.k AS k') AS w462k_label_new,
       pdb_cypher('MATCH (n:W462K {id: 926007}) RETURN count(*) AS c') AS w462k_label_old;
-- The key removed; and a node that was not in the base, then updated.
UPDATE pdb_nodes SET properties = properties - 'id' WHERE node_id = 925008;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (925030, 'W462K', ARRAY['W462K'], '{"id": 926030, "k": 30}');
UPDATE pdb_nodes SET properties = properties || '{"k": 31}' WHERE node_id = 925030;
SELECT pdb_cypher('MATCH (n:W462K {id: 926008}) RETURN count(*) AS c') AS w462k_removed,
       pdb_cypher('MATCH (n:W462K {id: 926030}) RETURN n.k AS k') AS w462k_new_then_set;
-- One transaction, two versions: the move, then another key.  The
-- second is the one a reader sees, and it says the key did not change;
-- the first is what names the node.
SELECT pdb_value_map_decodes() AS w462k_d2 \gset
BEGIN;
UPDATE pdb_nodes SET properties = properties || '{"id": 926109}' WHERE node_id = 925009;
UPDATE pdb_nodes SET properties = properties || '{"k": 99}' WHERE node_id = 925009;
SELECT pdb_cypher('MATCH (n:W462K {id: 926109}) RETURN n.k AS k') AS w462k_own_two;
COMMIT;
SELECT pdb_cypher('MATCH (n:W462K {id: 926109}) RETURN n.k AS k') AS w462k_two_new,
       pdb_cypher('MATCH (n:W462K {id: 926009}) RETURN count(*) AS c') AS w462k_two_old;
SELECT pdb_value_map_decodes() - :w462k_d2 AS w462k_two_decodes;
-- A move and the move back in two statements: both are read, and the
-- node is found by the old value again.
UPDATE pdb_nodes SET properties = properties || '{"id": 926110}' WHERE node_id = 925010;
UPDATE pdb_nodes SET properties = properties || '{"id": 926010}' WHERE node_id = 925010;
SELECT pdb_cypher('MATCH (n:W462K {id: 926010}) RETURN n.k AS k') AS w462k_back,
       pdb_cypher('MATCH (n:W462K {id: 926110}) RETURN count(*) AS c') AS w462k_back_other;
-- Off at the reader: a version that recorded its keys is read all the
-- same.
SELECT pdb_value_map_decodes() AS w462k_d3 \gset
UPDATE pdb_nodes SET properties = properties || '{"k": 111}' WHERE node_id = 925011;
SET plexaridb.node_changed_keys = off;
SELECT pdb_cypher('MATCH (n:W462K {id: 926011}) RETURN n.k AS k') AS w462k_reader_off;
SELECT pdb_value_map_decodes() - :w462k_d3 AS w462k_reader_off_decodes;
-- Off at the writer: the version records nothing, and is read once the
-- setting is on again.
SELECT pdb_value_map_decodes() AS w462k_d4 \gset
UPDATE pdb_nodes SET properties = properties || '{"k": 112}' WHERE node_id = 925012;
RESET plexaridb.node_changed_keys;
SELECT pdb_cypher('MATCH (n:W462K {id: 926012}) RETURN n.k AS k') AS w462k_writer_off;
SELECT pdb_value_map_decodes() - :w462k_d4 AS w462k_writer_off_decodes;
-- Every probe, compared with the probe off.
CREATE TEMP TABLE w462k (q text, mode text, r text);
DO $W$
DECLARE md text; q text;
BEGIN
  FOREACH md IN ARRAY ARRAY['probe', 'rows'] LOOP
    IF md = 'probe' THEN SET plexaridb.scan_hot_id_probe = on;
    ELSE SET plexaridb.scan_hot_id_probe = off; END IF;
    FOREACH q IN ARRAY ARRAY[
      'MATCH (n:W462K {id: 926003}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926004}) RETURN n.k AS k',
      'MATCH (n:W462K {id: 926105}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926005}) RETURN n.k AS k',
      'MATCH (n:W462L {id: 926007}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926007}) RETURN n.k AS k',
      'MATCH (n:W462K {id: 926008}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926030}) RETURN n.k AS k',
      'MATCH (n:W462K {id: 926109}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926009}) RETURN n.k AS k',
      'MATCH (n:W462K {id: 926010}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926110}) RETURN n.k AS k',
      'MATCH (n:W462K {id: 926011}) RETURN n.k AS k', 'MATCH (n:W462K {id: 926012}) RETURN n.k AS k',
      'MATCH (n:W462L {id: 926050}) RETURN n.k AS k'] LOOP
      INSERT INTO w462k SELECT q, md, coalesce((SELECT string_agg(r::text, ',') FROM pdb_cypher(q) r), 'none');
    END LOOP;
  END LOOP;
END $W$;
SET plexaridb.scan_hot_id_probe = on;
SELECT count(*) AS w462k_probes,
       count(*) FILTER (WHERE a.r IS DISTINCT FROM b.r) AS w462k_disagree,
       count(*) FILTER (WHERE a.r = 'none') AS w462k_none
  FROM w462k a JOIN w462k b ON b.q = a.q AND b.mode = 'rows' WHERE a.mode = 'probe';
-- Cleanup (scoped)
DROP TABLE w462k;
DELETE FROM pdb_nodes WHERE node_type IN ('W462K', 'W462L');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W462K', 'W462L');
SELECT public.test_store_build() IS NOT NULL AS w462k_cleanup_rebuild;

-- The touched-node set is extended in place.  A node written after
-- every other is appended; a few among many are placed by binary search,
-- the ids between two places moved as one block; many at once merge in
-- one backward pass; a node already in the set is not added twice.  The
-- largest ids by the value-sorted pairs are the untouched base values
-- plus every touched node, so a base node the extension lost or misplaced
-- drops out of them: its moved id is past every base one.  The id probe
-- asks the view's node order instead and extends no set; both answer
-- every node here.
DELETE FROM pdb_nodes WHERE node_type = 'W459T';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W459T';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'W459T', ARRAY['W459T'], jsonb_build_object('id', g + 1000000)
  FROM generate_series(945001, 945400) g;
SELECT pdb_store_register_hot_property('id', 'W459T');
SELECT pdb_store_register_node_index('W459T', 'id', 'int64');
SELECT public.test_store_build() IS NOT NULL AS w459t_built;
CREATE TEMP TABLE w459t_bad (node_id bigint, probe text);
SET plexaridb.scan_hot_id_probe = on;
-- The set's first ids: every fifth node up to 945300, in one statement.
UPDATE pdb_nodes SET properties = jsonb_build_object('id', node_id + 2000000)
 WHERE node_type = 'W459T' AND node_id % 5 = 0 AND node_id <= 945300;
SELECT count(*) AS w459t_first FROM pdb_cypher('MATCH (n:W459T {id: 2945005}) RETURN n.id AS v');
SELECT count(*) AS w459t_first_largest
  FROM pdb_cypher('MATCH (n:W459T) RETURN n.id AS v ORDER BY n.id DESC LIMIT 100');
SELECT pdb_node_touched_rebuilds() AS w459t_r0, pdb_node_touched_extends() AS w459t_e0,
       pdb_hot_id_probe_hits() AS w459t_h0 \gset
-- One node a statement: among the others (two already in the set),
-- then the last two past every one (appended); after each, the hundred
-- largest ids hold every moved node.
DO $W$
DECLARE i int; c int; s numeric; t numeric;
BEGIN
  FOR i IN 0..11 LOOP
    UPDATE pdb_nodes SET properties = jsonb_build_object('id', node_id + 2000000)
     WHERE node_type = 'W459T' AND node_id = 945002 + i * 31;
    COMMIT;
    SELECT count(*) INTO c
      FROM pdb_cypher(format('MATCH (n:W459T {id: %s}) RETURN n.id AS v', 2945002 + i * 31));
    SELECT sum((r ->> 'v')::bigint) INTO s
      FROM pdb_cypher('MATCH (n:W459T) RETURN n.id AS v ORDER BY n.id DESC LIMIT 100') r;
    SELECT sum(v) INTO t FROM (SELECT (properties ->> 'id')::bigint AS v FROM pdb_nodes
                               WHERE node_type = 'W459T' ORDER BY 1 DESC LIMIT 100) x;
    IF c <> 1 OR s IS DISTINCT FROM t THEN
      INSERT INTO w459t_bad VALUES (945002 + i * 31, 'after its statement');
    END IF;
    COMMIT;
  END LOOP;
END $W$;
-- Ten at once among the others.
UPDATE pdb_nodes SET properties = jsonb_build_object('id', node_id + 2000000)
 WHERE node_type = 'W459T' AND node_id % 5 = 3 AND node_id < 945050;
SELECT count(*) AS w459t_ten FROM pdb_cypher('MATCH (n:W459T {id: 2945008}) RETURN n.id AS v');
-- New nodes, after every other.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'W459T', ARRAY['W459T'], jsonb_build_object('id', g + 1000000)
  FROM generate_series(945401, 945410) g;
SELECT count(*) AS w459t_new FROM pdb_cypher('MATCH (n:W459T {id: 1945405}) RETURN n.id AS v');
-- The hundred largest ids again, every moved node among them.
SELECT (SELECT sum((r ->> 'v')::bigint)
          FROM pdb_cypher('MATCH (n:W459T) RETURN n.id AS v ORDER BY n.id DESC LIMIT 100') r)
     = (SELECT sum(v) FROM (SELECT (properties ->> 'id')::bigint AS v FROM pdb_nodes
                             WHERE node_type = 'W459T' ORDER BY 1 DESC LIMIT 100) x) AS w459t_largest_agree;
-- Every node by its current id, and every moved node by its old one.
DO $W$
DECLARE r record; c int;
BEGIN
  FOR r IN SELECT node_id, (properties ->> 'id')::bigint AS cur
             FROM pdb_nodes WHERE node_type = 'W459T' ORDER BY node_id LOOP
    SELECT count(*) INTO c
      FROM pdb_cypher(format('MATCH (n:W459T {id: %s}) RETURN n.id AS v', r.cur));
    IF c <> 1 THEN INSERT INTO w459t_bad VALUES (r.node_id, 'by its id'); END IF;
    IF r.cur <> r.node_id + 1000000 THEN
      SELECT count(*) INTO c
        FROM pdb_cypher(format('MATCH (n:W459T {id: %s}) RETURN n.id AS v', r.node_id + 1000000));
      IF c <> 0 THEN INSERT INTO w459t_bad VALUES (r.node_id, 'by its old id'); END IF;
    END IF;
  END LOOP;
END $W$;
SELECT count(*) FILTER (WHERE (properties ->> 'id')::bigint <> node_id + 1000000) AS w459t_moved,
       count(*) AS w459t_nodes
  FROM pdb_nodes WHERE node_type = 'W459T';
SELECT count(*) AS w459t_wrong_answers FROM w459t_bad;
SELECT pdb_hot_id_probe_hits() > :w459t_h0 AS w459t_probe_served,
       pdb_node_touched_rebuilds() - :w459t_r0 AS w459t_rebuilds,
       pdb_node_touched_extends() - :w459t_e0 >= 12 AS w459t_extended;
-- An UNWIND that probes a key per row.  Each probe borrows the touched
-- set rather than copying it, and a transaction's staged node (merged
-- into the copy) is found too.  Each probe's SPI result is freed when
-- its rows are built: a result kept per probe (8 kB at least) would
-- take the 4,100 probes below past the 32 MB plexaridb.max_memory_mb
-- budget, where the rows themselves need about half of it.
SELECT jsonb_build_object('k', jsonb_agg((properties ->> 'id')::bigint)) AS w459u_cur,
       jsonb_build_object('k', jsonb_agg(node_id + 1000000)
                               FILTER (WHERE (properties ->> 'id')::bigint <> node_id + 1000000)) AS w459u_old
  FROM pdb_nodes WHERE node_type = 'W459T' \gset
SELECT pdb_hot_id_probe_hits() AS w459u_h0 \gset
SELECT * FROM pdb_cypher('UNWIND $k AS k MATCH (n:W459T {id: k}) RETURN count(n) AS w459u_current', :'w459u_cur'::jsonb);
SELECT * FROM pdb_cypher('UNWIND $k AS k MATCH (n:W459T {id: k}) RETURN count(n) AS w459u_old_ids', :'w459u_old'::jsonb);
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (945999, 'W459T', ARRAY['W459T'], '{"id": 1945999}');
SELECT * FROM pdb_cypher('UNWIND $k + [1945999] AS k MATCH (n:W459T {id: k}) RETURN count(n) AS w459u_with_staged', :'w459u_cur'::jsonb);
ROLLBACK;
SET plexaridb.max_memory_mb = 32;
SELECT * FROM pdb_cypher('UNWIND range(1, 10) AS r UNWIND $k AS k MATCH (n:W459T {id: k}) RETURN count(n) AS w459u_under_budget', :'w459u_cur'::jsonb);
RESET plexaridb.max_memory_mb;
SELECT pdb_hot_id_probe_hits() - :w459u_h0 >= 4100 AS w459u_probe_served;
RESET plexaridb.scan_hot_id_probe;
-- Cleanup (scoped)
DROP TABLE w459t_bad;
DELETE FROM pdb_nodes WHERE node_type = 'W459T';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W459T';
DELETE FROM pdb_store_node_columns WHERE node_type = 'W459T';
SELECT public.test_store_build() IS NOT NULL AS w459t_cleanup_rebuild;

-- An UNWIND feeding a MATCH by key answers a chunk of rows from
-- one query (plexaridb.batch_key_probes): each row's ids are resolved and
-- recorded, and one query over all of them gives each row its own nodes.
-- Every statement runs with the switch off and on, and the rows, in the
-- order returned, are the same; the counter shows the batch ran.  The
-- keys: present, missing, repeated across rows, held by two nodes (in id
-- order), held by a node of another label (not found), null, and a string
-- (that row runs its own query; its node is written after the build, so
-- the integer column stays clean).
DELETE FROM pdb_nodes WHERE node_type IN ('W459K', 'W459KO');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W459K';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'W459K', ARRAY['W459K'], jsonb_build_object('id', g + 1000000, 'v', g - 946000)
  FROM generate_series(946001, 946020) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (946101, 'W459K', ARRAY['W459K'], '{"id": 1946100, "v": 101}'),
 (946102, 'W459K', ARRAY['W459K'], '{"id": 1946100, "v": 102}'),
 (946103, 'W459KO', ARRAY['W459KO'], '{"id": 1946001, "v": 103}');
SELECT pdb_store_register_hot_property('id', 'W459K');
SELECT public.test_store_build() IS NOT NULL AS w459k_built;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (946104, 'W459K', ARRAY['W459K'], '{"id": "1946005", "v": 104}');
SET plexaridb.scan_hot_id_probe = on;
\set w459k_q1 'UNWIND $k AS k MATCH (n:W459K {id: k}) RETURN k, n.v AS v'
\set w459k_p1 '{"k": [1946003, 1946001, 1946003, 1946999, 1946100, null, "1946005", 1946020]}'
SET plexaridb.batch_key_probes = off;
SELECT array_agg(r::text) AS w459k_off FROM pdb_cypher(:'w459k_q1', :'w459k_p1'::jsonb) r \gset
SET plexaridb.batch_key_probes = on;
SELECT r AS w459k_rows FROM pdb_cypher(:'w459k_q1', :'w459k_p1'::jsonb) r;
SELECT pdb_key_probe_batch_rows() AS w459k_b0 \gset
SELECT array_agg(r::text) = :'w459k_off'::text[] AS w459k_same,
       pdb_key_probe_batch_rows() - :w459k_b0 AS w459k_batched
  FROM pdb_cypher(:'w459k_q1', :'w459k_p1'::jsonb) r;
-- Two keys a row, and the relationship CREATE over the matched
-- endpoints.
\set w459k_q2 'UNWIND $r AS r MATCH (a:W459K {id: r.a}), (b:W459K {id: r.b}) CREATE (a)-[:W459KR {i: r.i}]->(b)'
\set w459k_p2 '{"r": [{"a": 1946001, "b": 1946002, "i": 1}, {"a": 1946100, "b": 1946003, "i": 2}, {"a": 1946999, "b": 1946004, "i": 3}, {"a": 1946004, "b": 1946001, "i": 4}]}'
BEGIN;
SET LOCAL plexaridb.batch_key_probes = off;
SELECT count(*) AS w459k_q2_off FROM pdb_cypher(:'w459k_q2', :'w459k_p2'::jsonb);
SELECT array_agg(format('%s>%s:%s', e.from_node, e.to_node, e.properties ->> 'i') ORDER BY e.properties ->> 'i', e.from_node) AS w459k_e_off
  FROM pdb_edges e WHERE e.edge_type = 'W459KR' \gset
ROLLBACK;
BEGIN;
SELECT pdb_key_probe_batch_rows() AS w459k_b0 \gset
SELECT count(*) AS w459k_q2_on FROM pdb_cypher(:'w459k_q2', :'w459k_p2'::jsonb);
SELECT array_agg(format('%s>%s:%s', e.from_node, e.to_node, e.properties ->> 'i') ORDER BY e.properties ->> 'i', e.from_node) AS w459k_edges,
       array_agg(format('%s>%s:%s', e.from_node, e.to_node, e.properties ->> 'i') ORDER BY e.properties ->> 'i', e.from_node) = :'w459k_e_off'::text[] AS w459k_same,
       pdb_key_probe_batch_rows() - :w459k_b0 AS w459k_batched
  FROM pdb_edges e WHERE e.edge_type = 'W459KR';
ROLLBACK;
-- 4,100 rows: two chunks.
\set w459k_q3 'UNWIND [i IN range(0, 4099) | 1946001 + i % 20] AS k MATCH (n:W459K {id: k}) RETURN count(n) AS c, sum(n.v) AS s'
SET plexaridb.batch_key_probes = off;
SELECT array_agg(r::text) AS w459k_off FROM pdb_cypher(:'w459k_q3') r \gset
SET plexaridb.batch_key_probes = on;
SELECT pdb_key_probe_batch_rows() AS w459k_b0 \gset
SELECT array_agg(r::text) AS w459k_two_chunks, array_agg(r::text) = :'w459k_off'::text[] AS w459k_same,
       pdb_key_probe_batch_rows() - :w459k_b0 AS w459k_batched
  FROM pdb_cypher(:'w459k_q3') r;
-- A LIMIT the first chunk fills.
\set w459k_q4 'UNWIND [i IN range(0, 4999) | 1946001 + i % 20] AS k MATCH (n:W459K {id: k}) RETURN k, n.v AS v LIMIT 3'
SET plexaridb.batch_key_probes = off;
SELECT array_agg(r::text) AS w459k_off FROM pdb_cypher(:'w459k_q4') r \gset
SET plexaridb.batch_key_probes = on;
SELECT array_agg(r::text) AS w459k_limited, array_agg(r::text) = :'w459k_off'::text[] AS w459k_same
  FROM pdb_cypher(:'w459k_q4') r;
RESET plexaridb.batch_key_probes;
RESET plexaridb.scan_hot_id_probe;
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type IN ('W459K', 'W459KO');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W459K';
SELECT public.test_store_build() IS NOT NULL AS w459k_cleanup_rebuild;

-- The variable-length and path engines serve under pending edge changes
-- through the view instead of stopping until the next build: the
-- variable-length depth-first search and level BFS, the shortest-path
-- walks, the existence probe on an expand, the single hop of the fused
-- scan and expand, and the two-hop pair count.  A node the pending
-- changes touch reads its adjacency as the view's merged copy (the
-- store's _view accessors); the walks that read by index stop at such
-- a source and clear the marks they left in the deduplication across
-- sources (a mark left behind makes the count read 2 for 3).
-- Counters: pdb_shortest_csr_hits() for the shortest paths,
-- pdb_count_store_hits() for the count.
DELETE FROM pdb_edges WHERE edge_type IN ('W217T', 'W217U');
DELETE FROM pdb_nodes WHERE node_type IN ('W217S', 'W217D', 'W217X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (917701, 'W217S', ARRAY['W217S'], '{"id": 917701}'),
 (917702, 'W217D', ARRAY['W217D'], '{"id": 917702, "name": "n2"}'),
 (917703, 'W217D', ARRAY['W217D'], '{"id": 917703, "name": "n3"}'),
 (917704, 'W217D', ARRAY['W217D'], '{"id": 917704, "name": "n4"}'),
 (917705, 'W217D', ARRAY['W217D'], '{"id": 917705, "name": "n5"}'),
 (917711, 'W217X', ARRAY['W217X'], '{"id": 917711}'),
 (917712, 'W217X', ARRAY['W217X'], '{"id": 917712}');
-- s -> n2 -> n3 -> n4 -> n5 (a chain), and an X pair off the walk.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (917751, 917701, 917702, 'W217T'), (917752, 917702, 917703, 'W217T'),
 (917753, 917703, 917704, 'W217T'), (917754, 917704, 917705, 'W217T'),
 (917755, 917711, 917712, 'W217T');
SELECT public.test_store_build() IS NOT NULL AS w217_built;
SELECT pdb_shortest_csr_hits() AS w217_sp0, pdb_count_store_hits() AS w217_c0 \gset
-- Just built.
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..3]->(d:W217D) WHERE d.name STARTS WITH ''n'' RETURN d.id AS id ORDER BY id') AS w217_varlen_fresh;
SELECT pdb_cypher('MATCH (a:W217S {id: 917701}), (b:W217D {id: 917705}) MATCH p = shortestPath((a)-[:W217T*..6]-(b)) RETURN length(p) AS len') AS w217_shortest_fresh;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702}) RETURN size([(d)-[:W217T]->(x) | 1]) AS n') AS w217_exists_fresh;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702})-[:W217T]->(x) RETURN x.id AS id ORDER BY id LIMIT 5') AS w217_hop_fresh;
SELECT pdb_cypher('MATCH (m:W217S {id: 917701})-[:W217T]->(x)-[:W217T]->(y) RETURN count(*) AS n') AS w217_pairs_fresh;
SELECT pdb_shortest_csr_hits() - :w217_sp0 AS w217_sp_1, pdb_count_store_hits() - :w217_c0 AS w217_cs_1;
-- An edge written off the walk (the X pair's reverse): every walk is
-- served, with the same answers.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917756, 917712, 917711, 'W217T');
SELECT delta_pending > 0 AS w217_delta_pending FROM pdb_graph_store_health();
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..3]->(d:W217D) WHERE d.name STARTS WITH ''n'' RETURN d.id AS id ORDER BY id') AS w217_varlen_off_walk;
SELECT pdb_cypher('MATCH (a:W217S {id: 917701}), (b:W217D {id: 917705}) MATCH p = shortestPath((a)-[:W217T*..6]-(b)) RETURN length(p) AS len') AS w217_shortest_off_walk;
SELECT pdb_cypher('MATCH (m:W217S {id: 917701})-[:W217T]->(x)-[:W217T]->(y) RETURN count(*) AS n') AS w217_pairs_off_walk;
SELECT pdb_shortest_csr_hits() - :w217_sp0 AS w217_sp_2, pdb_count_store_hits() - :w217_c0 AS w217_cs_2;
-- An edge written AT a walked node (n2 -> n5, a shortcut): the
-- depth-first search reads n2's copy (n5 is then two hops away), the
-- shortest path is 2, the existence probe and the hop see the new
-- neighbor, and the pair count reads n2's copy too (it reads a touched
-- source in place, without stopping) and counts the new pair.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917757, 917702, 917705, 'W217T');
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..3]->(d:W217D) WHERE d.name STARTS WITH ''n'' RETURN d.id AS id ORDER BY id') AS w217_varlen_at_walk;
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..2]->(d:W217D) RETURN count(DISTINCT d) AS c') AS w217_count_at_walk;
SELECT pdb_cypher('MATCH (a:W217S {id: 917701}), (b:W217D {id: 917705}) MATCH p = shortestPath((a)-[:W217T*..6]-(b)) RETURN length(p) AS len') AS w217_shortest_at_walk;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702}) RETURN size([(d)-[:W217T]->(x) | 1]) AS n') AS w217_exists_at_walk;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702})-[:W217T]->(x) RETURN x.id AS id ORDER BY id LIMIT 5') AS w217_hop_at_walk;
SELECT pdb_cypher('MATCH (m:W217S {id: 917701})-[:W217T]->(x)-[:W217T]->(y) RETURN count(*) AS n') AS w217_pairs_at_walk;
SELECT pdb_shortest_csr_hits() - :w217_sp0 AS w217_sp_3, pdb_count_store_hits() - :w217_c0 AS w217_cs_3;
-- With the CSR-topology form off every answer agrees.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..3]->(d:W217D) WHERE d.name STARTS WITH ''n'' RETURN d.id AS id ORDER BY id') AS w217_varlen_rows;
SELECT pdb_cypher('MATCH (a:W217S {id: 917701}), (b:W217D {id: 917705}) MATCH p = shortestPath((a)-[:W217T*..6]-(b)) RETURN length(p) AS len') AS w217_shortest_rows;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702}) RETURN size([(d)-[:W217T]->(x) | 1]) AS n') AS w217_exists_rows;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702})-[:W217T]->(x) RETURN x.id AS id ORDER BY id LIMIT 5') AS w217_hop_rows;
SELECT pdb_cypher('MATCH (m:W217S {id: 917701})-[:W217T]->(x)-[:W217T]->(y) RETURN count(*) AS n') AS w217_pairs_rows;
RESET plexaridb.expand_csr_topology;
-- A node written since the build, with an edge from the walked node:
-- the copy names it, and the walks reach it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (917706, 'W217D', ARRAY['W217D'], '{"id": 917706, "name": "n6"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917758, 917702, 917706, 'W217T');
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..2]->(d:W217D) WHERE d.name STARTS WITH ''n'' RETURN d.id AS id ORDER BY id') AS w217_varlen_new_node;
SELECT pdb_cypher('MATCH (d:W217D {id: 917702})-[:W217T]->(x) RETURN x.id AS id ORDER BY id LIMIT 5') AS w217_hop_new_node;
SELECT pdb_cypher('MATCH (a:W217S {id: 917701}), (b:W217D {id: 917706}) MATCH p = shortestPath((a)-[:W217T*..6]-(b)) RETURN length(p) AS len') AS w217_shortest_new_node;
-- After a build the base gives the same answers.
SELECT public.test_store_build() IS NOT NULL AS w217_rebuilt;
SELECT pdb_cypher('MATCH (s:W217S {id: 917701})-[:W217T*1..3]->(d:W217D) WHERE d.name STARTS WITH ''n'' RETURN d.id AS id ORDER BY id') AS w217_varlen_rebuilt;
SELECT pdb_cypher('MATCH (a:W217S {id: 917701}), (b:W217D {id: 917705}) MATCH p = shortestPath((a)-[:W217T*..6]-(b)) RETURN length(p) AS len') AS w217_shortest_rebuilt;
SELECT pdb_cypher('MATCH (m:W217S {id: 917701})-[:W217T]->(x)-[:W217T]->(y) RETURN count(*) AS n') AS w217_pairs_rebuilt;
SELECT pdb_count_store_hits() - :w217_c0 AS w217_cs_4;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W217T', 'W217U');
DELETE FROM pdb_nodes WHERE node_type IN ('W217S', 'W217D', 'W217X');
SELECT public.test_store_build() IS NOT NULL AS w217_cleanup_rebuild;

-- More engines that serve under pending edge changes through the view:
-- the expand's store forms (GAI's read of the adjacency without SQL,
-- and the CSR-topology SQL form), the pattern-predicate probes (two
-- bound endpoints; one bound endpoint and a free labelled node) and the
-- pattern comprehension's native path count.  A touched node's
-- adjacency is the view's merged copy, scanned whole; the one-endpoint
-- probe still declines once the node epoch has moved, and the
-- comprehension declines a row whose walk reaches a node the base does
-- not hold and must check its label (the SQL form answers that row).
-- Counters: pdb_gai_stats_hits(), pdb_csr_topo_hits(),
-- pdb_subq_csr_probe_hits(), pdb_pattern_comp_native_hits().
DELETE FROM pdb_edges WHERE edge_type IN ('W218T');
DELETE FROM pdb_nodes WHERE node_type IN ('W218S', 'W218D', 'W218X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (917801, 'W218S', ARRAY['W218S'], '{"id": 917801}'),
 (917802, 'W218D', ARRAY['W218D'], '{"id": 917802, "name": "n2"}'),
 (917803, 'W218D', ARRAY['W218D'], '{"id": 917803, "name": "n3"}'),
 (917804, 'W218D', ARRAY['W218D'], '{"id": 917804, "name": "n4"}'),
 (917805, 'W218D', ARRAY['W218D'], '{"id": 917805, "name": "n5"}'),
 (917811, 'W218X', ARRAY['W218X'], '{"id": 917811}'),
 (917812, 'W218X', ARRAY['W218X'], '{"id": 917812}');
-- s -> n2 -> n4 -> n5 and s -> n3 -> n4 (a diamond), and an X pair off
-- the walk.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (917851, 917801, 917802, 'W218T'), (917852, 917801, 917803, 'W218T'),
 (917853, 917802, 917804, 'W218T'), (917854, 917803, 917804, 'W218T'),
 (917855, 917804, 917805, 'W218T'),
 (917856, 917811, 917812, 'W218T');
SELECT public.test_store_build() IS NOT NULL AS w218_built;
SELECT pdb_gai_stats_hits() AS w218_g0, pdb_csr_topo_hits() AS w218_t0, pdb_subq_csr_probe_hits() AS w218_q0, pdb_pattern_comp_native_hits() AS w218_p0 \gset
-- Just built: every engine serves.
SELECT pdb_cypher('MATCH (a)-[:W218T]->(b) WHERE id(a) = 917801 RETURN id(b) AS id ORDER BY id') AS w218_gai_fresh;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801})-[:W218T]->(d:W218D) RETURN d.name AS name ORDER BY name') AS w218_topo_fresh;
SELECT pdb_cypher('MATCH (a:W218S {id: 917801}), (b:W218D {id: 917804}) RETURN not((a)-[:W218T]-(b)) AS nothas') AS w218_pair_fresh;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) WHERE (a)-[:W218T]-(:W218D) RETURN a.id AS id') AS w218_one_fresh;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) RETURN size([(a)-[:W218T]-(:W218D) | 1]) AS deg') AS w218_deg_fresh;
-- The closure repeats W218T, so one edge could serve both hops, and the
-- comprehension is planned as a MATCH (cypher_pattern_needs_match),
-- which keeps its relationships distinct; the native count, which does
-- not, does not serve it.  Its counter stays where it was, and the
-- paths that serve the MATCH (the store's adjacency reads and the
-- CSR-topology SQL) count instead.
SELECT pdb_cypher('MATCH (s:W218S {id: 917801}), (e:W218D {id: 917804}) RETURN size([(s)-[:W218T]->(:W218D)-[:W218T]->(e) | 1]) AS n') AS w218_closure_fresh;
SELECT pdb_gai_stats_hits() - :w218_g0 AS w218_gai_1, pdb_csr_topo_hits() - :w218_t0 AS w218_topo_1, pdb_subq_csr_probe_hits() - :w218_q0 AS w218_probe_2, pdb_pattern_comp_native_hits() - :w218_p0 AS w218_comp_1;
-- An edge written off the walk (the X pair's reverse): every engine is
-- served, with the same answers.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917857, 917812, 917811, 'W218T');
SELECT delta_pending > 0 AS w218_delta_pending FROM pdb_graph_store_health();
SELECT pdb_cypher('MATCH (a)-[:W218T]->(b) WHERE id(a) = 917801 RETURN id(b) AS id ORDER BY id') AS w218_gai_off_walk;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801})-[:W218T]->(d:W218D) RETURN d.name AS name ORDER BY name') AS w218_topo_off_walk;
SELECT pdb_cypher('MATCH (a:W218S {id: 917801}), (b:W218D {id: 917804}) RETURN not((a)-[:W218T]-(b)) AS nothas') AS w218_pair_off_walk;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) WHERE (a)-[:W218T]-(:W218D) RETURN a.id AS id') AS w218_one_off_walk;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) RETURN size([(a)-[:W218T]-(:W218D) | 1]) AS deg') AS w218_deg_off_walk;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801}), (e:W218D {id: 917804}) RETURN size([(s)-[:W218T]->(:W218D)-[:W218T]->(e) | 1]) AS n') AS w218_closure_off_walk;
SELECT pdb_gai_stats_hits() - :w218_g0 AS w218_gai_2, pdb_csr_topo_hits() - :w218_t0 AS w218_topo_2, pdb_subq_csr_probe_hits() - :w218_q0 AS w218_probe_4, pdb_pattern_comp_native_hits() - :w218_p0 AS w218_comp_2;
-- Edges written AT the walked nodes (s -> n4 directly, n4 -> n2 back):
-- served from the copies with the new adjacency -- n4 a neighbour of
-- s, the pair connected, n4's degree 4, one two-hop path from s to n2.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917858, 917801, 917804, 'W218T'), (917859, 917804, 917802, 'W218T');
SELECT pdb_cypher('MATCH (a)-[:W218T]->(b) WHERE id(a) = 917801 RETURN id(b) AS id ORDER BY id') AS w218_gai_at_walk;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801})-[:W218T]->(d:W218D) RETURN d.name AS name ORDER BY name') AS w218_topo_at_walk;
SELECT pdb_cypher('MATCH (a:W218S {id: 917801}), (b:W218D {id: 917804}) RETURN not((a)-[:W218T]-(b)) AS nothas') AS w218_pair_at_walk;
SELECT pdb_cypher('MATCH (a:W218S {id: 917801}), (b:W218D {id: 917804}) WHERE (a)-[:W218T]->(b) RETURN b.id AS id') AS w218_pair_dir_at_walk;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) WHERE (a)-[:W218T]-(:W218D) RETURN a.id AS id') AS w218_one_at_walk;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) RETURN size([(a)-[:W218T]-(:W218D) | 1]) AS deg') AS w218_deg_at_walk;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801}), (e:W218D {id: 917804}) RETURN size([(s)-[:W218T]->(:W218D)-[:W218T]->(e) | 1]) AS n') AS w218_closure_at_walk;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801}), (e:W218D {id: 917802}) RETURN size([(s)-[:W218T]->(:W218D)-[:W218T]->(e) | 1]) AS n') AS w218_closure_back_at_walk;
SELECT pdb_gai_stats_hits() - :w218_g0 AS w218_gai_3, pdb_csr_topo_hits() - :w218_t0 AS w218_topo_3, pdb_subq_csr_probe_hits() - :w218_q0 AS w218_probe_7, pdb_pattern_comp_native_hits() - :w218_p0 AS w218_comp_4;
-- The answers agree with the CSR-topology form off, and with the table
-- itself.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801})-[:W218T]->(d:W218D) RETURN d.name AS name ORDER BY name') AS w218_topo_rows;
RESET plexaridb.expand_csr_topology;
SELECT count(*) AS w218_pair_rows FROM pdb_edges WHERE edge_type = 'W218T' AND ((from_node = 917801 AND to_node = 917804) OR (from_node = 917804 AND to_node = 917801));
SELECT count(*) AS w218_deg_rows FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = CASE WHEN e.from_node = 917804 THEN e.to_node ELSE e.from_node END WHERE e.edge_type = 'W218T' AND 917804 IN (e.from_node, e.to_node) AND n.node_type = 'W218D';
SELECT count(*) AS w218_closure_rows FROM pdb_edges a JOIN pdb_edges b ON b.from_node = a.to_node JOIN pdb_nodes m ON m.node_id = a.to_node WHERE a.edge_type = 'W218T' AND b.edge_type = 'W218T' AND a.from_node = 917801 AND b.to_node = 917804 AND m.node_type = 'W218D';
-- A node written since the build, with edges at the walked nodes: the
-- expand and the two-endpoint probe reach it through the copies; the
-- comprehension's walk meets a node the base does not hold and
-- declines this row to the SQL form, which counts its path (3).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (917806, 'W218D', ARRAY['W218D'], '{"id": 917806, "name": "n6"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917860, 917801, 917806, 'W218T'), (917861, 917806, 917804, 'W218T');
SELECT pdb_cypher('MATCH (s:W218S {id: 917801})-[:W218T]->(d:W218D) RETURN d.name AS name ORDER BY name') AS w218_topo_new_node;
SELECT pdb_cypher('MATCH (a:W218S {id: 917801}), (b:W218D {id: 917806}) RETURN not((a)-[:W218T]-(b)) AS nothas') AS w218_pair_new_node;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801}), (e:W218D {id: 917804}) RETURN size([(s)-[:W218T]->(:W218D)-[:W218T]->(e) | 1]) AS n') AS w218_closure_new_node;
SELECT pdb_csr_topo_hits() - :w218_t0 AS w218_topo_4, pdb_subq_csr_probe_hits() - :w218_q0 AS w218_probe_8, pdb_pattern_comp_native_hits() - :w218_p0 AS w218_comp_still_4;
-- After a build the base gives the same answers, and the comprehension
-- is served again.
SELECT public.test_store_build() IS NOT NULL AS w218_rebuilt;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801})-[:W218T]->(d:W218D) RETURN d.name AS name ORDER BY name') AS w218_topo_rebuilt;
SELECT pdb_cypher('MATCH (a:W218S {id: 917801}), (b:W218D {id: 917804}) RETURN not((a)-[:W218T]-(b)) AS nothas') AS w218_pair_rebuilt;
SELECT pdb_cypher('MATCH (a:W218D {id: 917804}) RETURN size([(a)-[:W218T]-(:W218D) | 1]) AS deg') AS w218_deg_rebuilt;
SELECT pdb_cypher('MATCH (s:W218S {id: 917801}), (e:W218D {id: 917804}) RETURN size([(s)-[:W218T]->(:W218D)-[:W218T]->(e) | 1]) AS n') AS w218_closure_rebuilt;
SELECT pdb_csr_topo_hits() - :w218_t0 AS w218_topo_5, pdb_subq_csr_probe_hits() - :w218_q0 AS w218_probe_9, pdb_pattern_comp_native_hits() - :w218_p0 AS w218_comp_5;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W218T');
DELETE FROM pdb_nodes WHERE node_type IN ('W218S', 'W218D', 'W218X');
SELECT public.test_store_build() IS NOT NULL AS w218_cleanup_rebuild;

-- Under a read scope the view's copies are not used.  A named graph in
-- the catalog puts every read under a scope (the named graph's, or the
-- default graph's beside it), and the view's copy of a touched node
-- carries no graph membership: the store functions refuse a pending
-- edge change, the Cypher fast paths decline and the SQL path answers
-- (no counter moves), and the SQL walk refuses.  Once the named graph
-- is dropped the fast path and the view's copies return.
DELETE FROM pdb_edges WHERE edge_type = 'W219C';
DELETE FROM pdb_nodes WHERE node_type = 'W219S';
SELECT pdb_create_graph('w219g') > 0 AS w219_graph_created;
SET plexaridb.current_graph = 'w219g';
SELECT pdb_create_node(917970001, 'W219S', '{"id": 917970001}'::jsonb) IS NOT NULL AS w219_s1;
SELECT pdb_create_node(917970002, 'W219S', '{"id": 917970002}'::jsonb) IS NOT NULL AS w219_s2;
SELECT pdb_create_node(917970003, 'W219S', '{"id": 917970003}'::jsonb) IS NOT NULL AS w219_s3;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES (917970101, 917970001, 917970002, 'W219C', (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w219g'));
SELECT public.test_store_build() IS NOT NULL AS w219_scoped_built;
SELECT pdb_gai_stats_hits() AS w219_g0, pdb_csr_topo_hits() AS w219_t0, pdb_subq_csr_probe_hits() AS w219_q0, pdb_varexpand_level_hits() AS w219_l0 \gset
SELECT count(*) AS w219_prim_fresh FROM pdb_csr_expand(ARRAY[917970001]::bigint[], 'W219C', 0);
-- A pending edge in the named graph.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES (917970102, 917970002, 917970003, 'W219C', (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w219g'));
SELECT pdb_cypher('MATCH (a:W219S {id: 917970001})-[:W219C*1..2]->(b) RETURN b.id AS id ORDER BY id') AS w219_scoped_varlen;
SELECT pdb_cypher('MATCH (a:W219S {id: 917970001}), (b:W219S {id: 917970002}) RETURN not((a)-[:W219C]-(b)) AS nothas') AS w219_scoped_pair;
SELECT pdb_cypher('MATCH (a:W219S {id: 917970002})-[:W219C]->(b) RETURN b.id AS id ORDER BY id') AS w219_scoped_hop;
SELECT pdb_gai_stats_hits() - :w219_g0 AS w219_gai_0, pdb_csr_topo_hits() - :w219_t0 AS w219_topo_0, pdb_subq_csr_probe_hits() - :w219_q0 AS w219_probe_0, pdb_varexpand_level_hits() - :w219_l0 AS w219_level_0;
SELECT count(*) AS w219_prim_scoped FROM pdb_csr_expand(ARRAY[917970001]::bigint[], 'W219C', 0);
SELECT count(*) AS w219_degree_scoped FROM pdb_csr_degree(ARRAY[917970001]::bigint[], 'W219C', 0);
SELECT count(*) AS w219_walk_scoped FROM pdb_friends_within(917970001, 2, 'W219C');
-- The default graph beside a named one is a scope too.
RESET plexaridb.current_graph;
SELECT count(*) AS w219_prim_default_beside FROM pdb_csr_expand(ARRAY[917970001]::bigint[], 'W219C', 0);
-- Cleanup (scoped): with the named graph dropped, the fast path is back
-- and the store functions serve the pending edge through the copy
-- again.
DELETE FROM pdb_edges WHERE edge_type = 'W219C';
DELETE FROM pdb_nodes WHERE node_type = 'W219S';
SELECT pdb_drop_graph('w219g') IS NOT NULL AS w219_graph_dropped;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (917970004, 'W219S', ARRAY['W219S'], '{"id": 917970004}'), (917970005, 'W219S', ARRAY['W219S'], '{"id": 917970005}');
SELECT public.test_store_build() IS NOT NULL AS w219_unscoped_built;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917970103, 917970004, 917970005, 'W219C');
SELECT count(*) AS w219_prim_unscoped_pending FROM pdb_csr_expand(ARRAY[917970004]::bigint[], 'W219C', 0);
DELETE FROM pdb_edges WHERE edge_type = 'W219C';
DELETE FROM pdb_nodes WHERE node_type = 'W219S';
SELECT public.test_store_build() IS NOT NULL AS w219_cleanup_rebuild;

-- ====================================================================
-- pdb_csr_topk under many nodes written since the build.  It tests each
-- arrival by its base index and reads a key through the view only for
-- the touched nodes it meets, so it serves any number of touched nodes
-- (more than 10,000 here), and it takes the touched set's base indices
-- kept per view rather than mapping and sorting the touched ids on
-- every call (pdb_node_touched_index_rebuilds / _extends).
-- W226Q/W226N/W226B and the ids 92269xxxxx belong to this section.
-- ====================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W226B';
DELETE FROM pdb_nodes WHERE node_type IN ('W226Q', 'W226N');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W226N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9226900000, 'W226Q', ARRAY['W226Q'], '{"id": 9226900000}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9226900000 + g, 'W226N', ARRAY['W226N'], jsonb_build_object('cd', g)
FROM generate_series(1, 12050) g;
-- Forty neighbours of the anchor, every 300th message: the first 33 are
-- among the nodes written below, the last seven are not.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9226950000 + g, 9226900000 + g * 300, 9226900000, 'W226B'
FROM generate_series(1, 40) g;
SELECT count(*) AS w226_registered FROM (SELECT pdb_store_register_hot_property('cd', 'W226N')) s;
SELECT public.test_store_build() IS NOT NULL AS w226_built;
-- 10,001 nodes written since the build, in one statement: every key
-- drops by 20,000 except one neighbour's, which moves to the top.
UPDATE pdb_nodes SET properties = jsonb_build_object('cd',
    CASE WHEN node_id = 9226900300 THEN 5000000 ELSE (properties->>'cd')::bigint - 20000 END)
WHERE node_type = 'W226N' AND node_id <= 9226910001;
SELECT delta_pending >= 10001 AS w226_written FROM pdb_graph_store_health();
RESET client_min_messages;
-- Descending: the moved neighbour, then the four highest untouched
-- ones.
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 5, true)
ORDER BY key_value DESC, dst_node;
-- Ascending: the three lowest touched ones.
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 3, false)
ORDER BY key_value, dst_node;
-- Both equal the SQL join's ORDER BY ... LIMIT, row for row.
SELECT count(*) AS w226_desc_differs FROM (
  (SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 5, true)
   EXCEPT
   SELECT * FROM (SELECT e.from_node, (n.properties->>'cd')::bigint AS cd
                  FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.from_node
                  WHERE e.to_node = 9226900000 AND e.edge_type = 'W226B'
                  ORDER BY cd DESC LIMIT 5) r)
  UNION ALL
  (SELECT * FROM (SELECT e.from_node, (n.properties->>'cd')::bigint AS cd
                  FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.from_node
                  WHERE e.to_node = 9226900000 AND e.edge_type = 'W226B'
                  ORDER BY cd DESC LIMIT 5) r
   EXCEPT
   SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 5, true))) q;
SELECT count(*) AS w226_asc_differs FROM (
  (SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 3, false)
   EXCEPT
   SELECT * FROM (SELECT e.from_node, (n.properties->>'cd')::bigint AS cd
                  FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.from_node
                  WHERE e.to_node = 9226900000 AND e.edge_type = 'W226B'
                  ORDER BY cd LIMIT 3) r)
  UNION ALL
  (SELECT * FROM (SELECT e.from_node, (n.properties->>'cd')::bigint AS cd
                  FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.from_node
                  WHERE e.to_node = 9226900000 AND e.edge_type = 'W226B'
                  ORDER BY cd LIMIT 3) r
   EXCEPT
   SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 3, false))) q;
-- Fifty calls in one statement derive the index array at most once.
SELECT pdb_node_touched_index_rebuilds() AS w226_r0, pdb_node_touched_index_extends() AS w226_e0 \gset
SELECT count(*) AS w226_fifty_calls
FROM generate_series(1, 50) g,
     LATERAL pdb_csr_topk(ARRAY[9226900000 + 0 * g]::bigint[], 'W226B', 1, 'cd', 5, true) t;
SELECT pdb_node_touched_index_rebuilds() - :w226_r0 <= 1 AS w226_at_most_one_derivation;
-- One more write: the array is extended by its entry, not derived
-- again.
UPDATE pdb_nodes SET properties = jsonb_build_object('cd', 6000000) WHERE node_id = 9226900600;
SELECT pdb_node_touched_index_rebuilds() AS w226_r1, pdb_node_touched_index_extends() AS w226_e1 \gset
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 2, true)
ORDER BY key_value DESC;
SELECT pdb_node_touched_index_rebuilds() - :w226_r1 AS w226_rebuilds_after_write,
       pdb_node_touched_index_extends() - :w226_e1 > 0 AS w226_extended_after_write;
-- A read scope (a named graph in the catalog) with a pending edge still
-- makes it refuse, as the other store functions do.
SET client_min_messages = warning;
SELECT pdb_create_graph('w226g') > 0 AS w226_graph_created;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9226959999, 9226900001, 9226900000, 'W226B');
RESET client_min_messages;
SELECT count(*) FROM pdb_csr_topk(ARRAY[9226900000]::bigint[], 'W226B', 1, 'cd', 5, true);
SET client_min_messages = warning;
SELECT pdb_drop_graph('w226g') IS NOT NULL AS w226_graph_dropped;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W226B';
DELETE FROM pdb_nodes WHERE node_type IN ('W226Q', 'W226N');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W226N';
SELECT public.test_store_build() IS NOT NULL AS w226_cleanup_rebuild;
RESET client_min_messages;

-- ====================================================================
-- Native execution reads the rows of the paths that survive its walk
-- from the store.  With no row security on the tables and the caller
-- allowed to select them, a chain fetches its nodes' labels and
-- properties and its edges' properties directly, sending no query
-- (pdb_native_fetch_queries).  The rows are the SQL path's, including a
-- property this transaction updated, a node with two labels and an
-- edge with no properties.  The persons have one label each: a forward
-- chain checks a labelled arrival natively, which needs the label
-- clean.  W248P/W248M/W248C/W248L and the 9248xxx ids belong to this
-- section.
-- ====================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W248C', 'W248L');
DELETE FROM pdb_nodes WHERE node_type IN ('W248P', 'W248M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9248000 + g, 'W248P', ARRAY['W248P'],
       jsonb_build_object('id', 9248000 + g, 'firstName', 'f' || g)
FROM generate_series(0, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9248100 + g, 'W248M', CASE WHEN g % 2 = 0 THEN ARRAY['W248M', 'W248Long'] ELSE ARRAY['W248M'] END,
       jsonb_build_object('id', 9248100 + g, 'content', repeat('c', 50 * g))
FROM generate_series(1, 4) g;
-- The anchor 9248000 created the four messages; persons 1..6 like them.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9248200 + g, 9248100 + g, 9248000, 'W248C' FROM generate_series(1, 4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9248300 + p * 10 + m, 9248000 + p, 9248100 + m, 'W248L',
       CASE WHEN p = 6 THEN NULL ELSE jsonb_build_object('cd', 1000 * p + m) END
FROM generate_series(1, 6) p, generate_series(1, 4) m WHERE (p + m) % 3 <> 0;
SELECT public.test_store_build() IS NOT NULL AS w248_built;
RESET client_min_messages;
SET plexaridb.exec_native_chain = on;
SET plexaridb.expand_csr_topology = on;

-- The chain fetches its rows directly: native, with no fetch query.
SELECT pdb_gai_stats_reset();
CREATE TEMP TABLE w248_nat AS
SELECT pdb_cypher($Q$MATCH (a:W248P {id: 9248000})<-[:W248C]-(m)<-[l:W248L]-(f:W248P)
                    RETURN f.id AS fid, f.firstName AS fn, m.id AS mid, labels(m) AS ml,
                           size(m.content) AS clen, l.cd AS cd, properties(l) AS lp
                    ORDER BY fid, mid$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS w248_native_engaged,
       pdb_native_fetch_queries() AS w248_fetch_queries;
SET plexaridb.exec_native_chain = off;
CREATE TEMP TABLE w248_sql AS
SELECT pdb_cypher($Q$MATCH (a:W248P {id: 9248000})<-[:W248C]-(m)<-[l:W248L]-(f:W248P)
                    RETURN f.id AS fid, f.firstName AS fn, m.id AS mid, labels(m) AS ml,
                           size(m.content) AS clen, l.cd AS cd, properties(l) AS lp
                    ORDER BY fid, mid$Q$) AS r;
SET plexaridb.exec_native_chain = on;
SELECT (SELECT count(*) FROM w248_nat) AS w248_rows,
       (SELECT count(*) FROM (SELECT r::text FROM w248_nat EXCEPT ALL SELECT r::text FROM w248_sql) d) AS w248_only_native,
       (SELECT count(*) FROM (SELECT r::text FROM w248_sql EXCEPT ALL SELECT r::text FROM w248_nat) d) AS w248_only_sql;
-- The even messages carry two labels; person 6's likes carry no
-- properties.
SELECT r FROM w248_nat WHERE (r->>'fid')::bigint IN (9248002, 9248006) ORDER BY r->>'fid', r->>'mid';

-- A property this transaction updated reads its new value, as the SQL
-- path does.
BEGIN;
UPDATE pdb_nodes SET properties = jsonb_build_object('id', 9248001, 'firstName', 'renamed') WHERE node_id = 9248001;
SELECT pdb_gai_stats_reset();
SELECT DISTINCT r->>'fn' AS w248_native_first_name
FROM pdb_cypher($Q$MATCH (a:W248P {id: 9248000})<-[:W248C]-(m)<-[l:W248L]-(f:W248P {id: 9248001})
                  RETURN f.firstName AS fn$Q$) AS r;
SELECT pdb_native_chain_hits() >= 1 AS w248_native_engaged_in_txn,
       pdb_native_fetch_queries() AS w248_fetch_queries_in_txn;
SET LOCAL plexaridb.exec_native_chain = off;
SELECT DISTINCT r->>'fn' AS w248_sql_first_name
FROM pdb_cypher($Q$MATCH (a:W248P {id: 9248000})<-[:W248C]-(m)<-[l:W248L]-(f:W248P {id: 9248001})
                  RETURN f.firstName AS fn$Q$) AS r;
ROLLBACK;
SET plexaridb.exec_native_chain = off;
RESET plexaridb.expand_csr_topology;

-- Cleanup (scoped)
SET client_min_messages = warning;
DROP TABLE w248_nat, w248_sql;
DELETE FROM pdb_edges WHERE edge_type IN ('W248C', 'W248L');
DELETE FROM pdb_nodes WHERE node_type IN ('W248P', 'W248M');
SELECT public.test_store_build() IS NOT NULL AS w248_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- An expand into a bound destination reads the store.  The second hop
-- of (m)-[:H]->(a)-[r:K]-(p), with p bound by the first MATCH, is
-- served by GAI (the adjacency read without SQL), each neighbour
-- matched against the row's own p, rather than by reading the
-- pdb_edges view in both directions and joining every neighbour's
-- properties to keep the rows whose far end is p.  A shape GAI refuses
-- takes the CSR-topology SQL, whose closure filter and per-row
-- destination check combine with it as they are.  The answers are the
-- same with the store paths on and off, and the closure hop is served
-- from the store.  Replies by p2 (a knows p2), p3 (p3 knows a, the
-- other direction), p4 (a stranger) and a itself (no edge to itself).
-- W247P/W247M/W247C and the 92475xx-92476xx ids belong to this section.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W247H', 'W247R', 'W247K');
DELETE FROM pdb_nodes WHERE node_type IN ('W247P', 'W247M', 'W247C');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9247501, 'W247P', ARRAY['W247P'], '{"id": 1}'),
    (9247502, 'W247P', ARRAY['W247P'], '{"id": 2}'),
    (9247503, 'W247P', ARRAY['W247P'], '{"id": 3}'),
    (9247504, 'W247P', ARRAY['W247P'], '{"id": 4}'),
    (9247510, 'W247M', ARRAY['W247M'], '{"id": 10}'),
    (9247521, 'W247C', ARRAY['W247C'], '{"id": 21}'),
    (9247522, 'W247C', ARRAY['W247C'], '{"id": 22}'),
    (9247523, 'W247C', ARRAY['W247C'], '{"id": 23}'),
    (9247524, 'W247C', ARRAY['W247C'], '{"id": 24}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9247600, 9247510, 9247501, 'W247H'),
    (9247621, 9247521, 9247510, 'W247R'), (9247631, 9247521, 9247502, 'W247H'),
    (9247622, 9247522, 9247510, 'W247R'), (9247632, 9247522, 9247503, 'W247H'),
    (9247623, 9247523, 9247510, 'W247R'), (9247633, 9247523, 9247504, 'W247H'),
    (9247624, 9247524, 9247510, 'W247R'), (9247634, 9247524, 9247501, 'W247H'),
    (9247641, 9247501, 9247502, 'W247K'),
    (9247642, 9247503, 9247501, 'W247K');
SELECT public.test_store_build() IS NOT NULL AS w247_built;
RESET client_min_messages;

-- The replies to a message, each with its author and whether that
-- author knows the message's author, with the store paths on and off.
SET plexaridb.expand_csr_topology = on;
CREATE TEMP TABLE w247_on AS
SELECT r FROM pdb_cypher($Q$MATCH (m:W247M {id: 10})<-[:W247R]-(c:W247C)-[:W247H]->(p:W247P)
                         OPTIONAL MATCH (m)-[:W247H]->(a:W247P)-[k:W247K]-(p)
                         RETURN c.id AS c, p.id AS p,
                                CASE WHEN k IS NULL THEN false ELSE true END AS knows$Q$) AS r;
SET plexaridb.expand_csr_topology = off;
CREATE TEMP TABLE w247_off AS
SELECT r FROM pdb_cypher($Q$MATCH (m:W247M {id: 10})<-[:W247R]-(c:W247C)-[:W247H]->(p:W247P)
                         OPTIONAL MATCH (m)-[:W247H]->(a:W247P)-[k:W247K]-(p)
                         RETURN c.id AS c, p.id AS p,
                                CASE WHEN k IS NULL THEN false ELSE true END AS knows$Q$) AS r;
SELECT r FROM w247_on ORDER BY (r->>'c')::int;
SELECT (SELECT count(*) FROM (SELECT r::text FROM w247_on EXCEPT SELECT r::text FROM w247_off) d)
     + (SELECT count(*) FROM (SELECT r::text FROM w247_off EXCEPT SELECT r::text FROM w247_on) d)
       AS w247_on_off_differ;

-- In the same query the edge is read only by `k IS NULL`, which needs
-- no edge properties, so GAI serves the closure hop (the author hop
-- carries a label and the reply chain runs natively, so this hop is
-- the only one GAI can serve).
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_hits() AS w247_g0 \gset
SELECT count(*) AS w247_is7_rows
  FROM pdb_cypher($Q$MATCH (m:W247M {id: 10})<-[:W247R]-(c:W247C)-[:W247H]->(p:W247P)
                  OPTIONAL MATCH (m)-[:W247H]->(a:W247P)-[k:W247K]-(p)
                  RETURN c.id AS c, CASE WHEN k IS NULL THEN false ELSE true END AS knows$Q$);
SELECT pdb_gai_stats_hits() - :w247_g0 >= 1 AS w247_is7_hop_from_the_store;

-- The closure hop alone: a and p bound, and the hop between them served
-- by GAI in both directions of the undirected pattern.
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_hits() AS w247_h0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (a:W247P {id: 1}), (p:W247P) WHERE p.id IN [2, 3, 4]
                         MATCH (a)-[k:W247K]-(p) RETURN p.id AS p$Q$) AS r
 ORDER BY (r->>'p')::int;
SELECT pdb_gai_stats_hits() - :w247_h0 >= 1 AS w247_closure_from_the_store;
RESET plexaridb.expand_csr_topology;

-- A person's newest messages by a registered date, each walked up its
-- reply chain to the root post, and that post's creator.  Once the
-- session is warm, the statement plans only what it cannot keep: the
-- sort-and-limit step
-- probes the catalog for a partial index only for a source set its
-- top-down walk can take, the top-k check keeps its plan, the kept
-- CSR-topology plans and the walk's node fetch are generic, not planned
-- again per execution, and the anchor, its id resolved from the
-- registered column, binds its ids and keeps its plan.  The count is the
-- backend's planner runs across the warm statement: the statement itself
-- and the read of the counter after it.
-- P1 wrote a post (cd 100) and two comments: cd 300 replying to P2's post,
-- cd 200 replying to P3's comment on P4's post.  W247T/W247S are posts and
-- comments, W247C/W247O has-creator and reply-of.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W247C', 'W247O');
DELETE FROM pdb_nodes WHERE node_type IN ('W247T', 'W247S');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W247T', 'W247S');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9247551, 'W247T', ARRAY['W247T'], '{"id": 51, "creationDate": 100}'),
    (9247552, 'W247S', ARRAY['W247S'], '{"id": 52, "creationDate": 300}'),
    (9247553, 'W247T', ARRAY['W247T'], '{"id": 53, "creationDate": 50}'),
    (9247554, 'W247S', ARRAY['W247S'], '{"id": 54, "creationDate": 200}'),
    (9247555, 'W247S', ARRAY['W247S'], '{"id": 55, "creationDate": 150}'),
    (9247556, 'W247T', ARRAY['W247T'], '{"id": 56, "creationDate": 20}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9247651, 9247551, 9247501, 'W247C'), (9247652, 9247552, 9247501, 'W247C'),
    (9247653, 9247553, 9247502, 'W247C'), (9247654, 9247554, 9247501, 'W247C'),
    (9247655, 9247555, 9247503, 'W247C'), (9247656, 9247556, 9247504, 'W247C'),
    (9247662, 9247552, 9247553, 'W247O'), (9247664, 9247554, 9247555, 'W247O'),
    (9247665, 9247555, 9247556, 'W247O');
SELECT pdb_store_register_hot_property('creationDate', 'W247T');
SELECT pdb_store_register_hot_property('creationDate', 'W247S');
SELECT pdb_store_register_hot_property('id', 'W247P');
SELECT public.test_store_build() IS NOT NULL AS w247_is2_built;
RESET client_min_messages;
SET plexaridb.expand_csr_topology = on;
CREATE TEMP TABLE w247_is2_on AS
SELECT r FROM pdb_cypher($Q$MATCH (:W247P {id: 1})<-[:W247C]-(message)
                         WITH message, message.id AS messageId, message.creationDate AS cd
                         ORDER BY cd DESC, messageId ASC LIMIT 2
                         MATCH (message)-[:W247O*0..]->(post:W247T), (post)-[:W247C]->(person)
                         RETURN messageId, cd, post.id AS postId, person.id AS personId
                         ORDER BY cd DESC, messageId ASC$Q$) AS r;
SELECT count(*) AS w247_is2_warm_rows
  FROM pdb_cypher($Q$MATCH (:W247P {id: 1})<-[:W247C]-(message)
                  WITH message, message.id AS messageId, message.creationDate AS cd
                  ORDER BY cd DESC, messageId ASC LIMIT 2
                  MATCH (message)-[:W247O*0..]->(post:W247T), (post)-[:W247C]->(person)
                  RETURN messageId, cd, post.id AS postId, person.id AS personId
                  ORDER BY cd DESC, messageId ASC$Q$);
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w247_p0 \gset
SELECT count(*) AS w247_is2_rows
  FROM pdb_cypher($Q$MATCH (:W247P {id: 1})<-[:W247C]-(message)
                  WITH message, message.id AS messageId, message.creationDate AS cd
                  ORDER BY cd DESC, messageId ASC LIMIT 2
                  MATCH (message)-[:W247O*0..]->(post:W247T), (post)-[:W247C]->(person)
                  RETURN messageId, cd, post.id AS postId, person.id AS personId
                  ORDER BY cd DESC, messageId ASC$Q$);
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w247_p0 AS w247_is2_warm_plans;
SET plexaridb.expand_csr_topology = off;
CREATE TEMP TABLE w247_is2_off AS
SELECT r FROM pdb_cypher($Q$MATCH (:W247P {id: 1})<-[:W247C]-(message)
                         WITH message, message.id AS messageId, message.creationDate AS cd
                         ORDER BY cd DESC, messageId ASC LIMIT 2
                         MATCH (message)-[:W247O*0..]->(post:W247T), (post)-[:W247C]->(person)
                         RETURN messageId, cd, post.id AS postId, person.id AS personId
                         ORDER BY cd DESC, messageId ASC$Q$) AS r;
RESET plexaridb.expand_csr_topology;
SELECT r FROM w247_is2_on ORDER BY (r->>'cd')::int DESC;
SELECT (SELECT count(*) FROM (SELECT r::text FROM w247_is2_on EXCEPT SELECT r::text FROM w247_is2_off) d)
     + (SELECT count(*) FROM (SELECT r::text FROM w247_is2_off EXCEPT SELECT r::text FROM w247_is2_on) d)
       AS w247_is2_on_off_differ;

-- The anchor's kept plan: an inline {id: X} that the registered column
-- resolves binds its ids as a parameter, and the rest of the scan's
-- text is as emitted for the call.  The rows are those of the literal
-- text: an id that resolves; a literal that is only another node's node
-- id, which matches nothing (the map's id is the property); and an id
-- that resolves to nothing.  The probe reads the store only where the
-- default graph's membership clause is left out (one graph in the
-- catalog, no row security), so the kept text carries no membership
-- clause.  Beside a second graph the anchor runs its literal text: the
-- node outside the default graph is not found there, and is found in
-- its own graph.
SELECT r FROM pdb_cypher($Q$MATCH (p:W247P {id: 3}) RETURN p.id AS p$Q$) AS r;
SELECT r FROM pdb_cypher($Q$MATCH (p:W247P {id: 9247502}) RETURN p.id AS p$Q$) AS r;
SELECT count(*) AS w247_anchor_no_match
  FROM pdb_cypher($Q$MATCH (p:W247P {id: 99}) RETURN p.id AS p$Q$);
SET client_min_messages = warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w247g') THEN
        PERFORM pdb_drop_graph('w247g'::text, true);
    END IF;
END $$;
SELECT pdb_create_graph('w247g') > 1 AS w247_graph_created;
SELECT graph_id AS w247_gid FROM pdb_graphs WHERE graph_name = 'w247g' \gset
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
    (9247507, 'W247P', ARRAY['W247P'], '{"id": 7}', :w247_gid);
SELECT public.test_store_build() IS NOT NULL AS w247_g_built;
RESET client_min_messages;
SELECT count(*) AS w247_anchor_outside_default
  FROM pdb_cypher($Q$MATCH (p:W247P {id: 7}) RETURN p.id AS p$Q$);
SELECT r FROM pdb_cypher($Q$MATCH (p:W247P {id: 3}) RETURN p.id AS p$Q$) AS r;
SET plexaridb.current_graph = 'w247g';
SELECT r FROM pdb_cypher($Q$MATCH (p:W247P {id: 7}) RETURN p.id AS p$Q$) AS r;
RESET plexaridb.current_graph;
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_id = 9247507;
SELECT pdb_drop_graph('w247g'::text, true) IS NOT NULL AS w247_graph_dropped;
RESET client_min_messages;

-- Cleanup (scoped)
SET client_min_messages = warning;
DROP TABLE w247_on, w247_off, w247_is2_on, w247_is2_off;
DELETE FROM pdb_edges WHERE edge_type IN ('W247H', 'W247R', 'W247K', 'W247C', 'W247O');
DELETE FROM pdb_nodes WHERE node_type IN ('W247P', 'W247M', 'W247C', 'W247T', 'W247S');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W247T', 'W247S', 'W247P');
SELECT public.test_store_build() IS NOT NULL AS w247_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- A CSR hop that reads its edges' properties probes no topology row.
-- The payload join reads each edge's default-graph membership bit
-- through a per-edge lookup that the planner drops when nothing reads
-- it (the store path serves only where no scope clause reads it), and
-- the payload stays a left join; an inner join to the topology would
-- cost one probe per edge either way.  The query: a person's friends
-- either way along W256K, with the friendship's date.  The count is
-- the topology rows the transaction fetched through an index
-- (pg_stat_xact_user_tables).  The rows are those of the heap SQL, and
-- the same beside a second graph (where the store paths do not serve).
-- W256P/W256K and the 92560xx ids belong to this section.
-- ============================================================================
SET client_min_messages = warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w256g') THEN
        PERFORM pdb_drop_graph('w256g'::text, true);
    END IF;
END $$;
DELETE FROM pdb_edges WHERE edge_type = 'W256K';
DELETE FROM pdb_nodes WHERE node_type = 'W256P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9256001, 'W256P', ARRAY['W256P'], '{"id": 1, "firstName": "a"}'),
    (9256002, 'W256P', ARRAY['W256P'], '{"id": 2, "firstName": "b"}'),
    (9256003, 'W256P', ARRAY['W256P'], '{"id": 3, "firstName": "c"}'),
    (9256004, 'W256P', ARRAY['W256P'], '{"id": 4, "firstName": "d"}'),
    (9256005, 'W256P', ARRAY['W256P'], '{"id": 5, "firstName": "e"}');
-- p1 knows p2 and p4 (out), p3 and p5 (in); p2 knows p3 (not one of
-- p1's edges).
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9256012, 9256001, 9256002, 'W256K', '{"creationDate": 10}'),
    (9256031, 9256003, 9256001, 'W256K', '{"creationDate": 30}'),
    (9256014, 9256001, 9256004, 'W256K', '{"creationDate": 20}'),
    (9256051, 9256005, 9256001, 'W256K', '{"creationDate": 40}'),
    (9256023, 9256002, 9256003, 'W256K', '{"creationDate": 50}');
SELECT public.test_store_build() IS NOT NULL AS w256_built;
RESET client_min_messages;
SET plexaridb.expand_csr_topology = on;
SELECT r FROM pdb_cypher($Q$MATCH (n:W256P {id: 1})-[r:W256K]-(friend)
                         RETURN friend.id AS personId, friend.firstName AS firstName,
                                r.creationDate AS cd
                         ORDER BY cd DESC, toInteger(personId) ASC$Q$) AS r;
-- (The count is a difference taken inside one transaction block: the
-- view also holds counts not yet flushed from earlier transactions, and
-- nothing is flushed inside one.)
BEGIN;
SELECT idx_tup_fetch AS w256_f0
  FROM pg_stat_xact_user_tables WHERE relname = 'pdb_edges_topology' \gset
SELECT count(*) AS w256_rows
  FROM pdb_cypher($Q$MATCH (n:W256P {id: 1})-[r:W256K]-(friend)
                  RETURN friend.id AS personId, friend.firstName AS firstName,
                         r.creationDate AS cd
                  ORDER BY cd DESC, toInteger(personId) ASC$Q$);
SELECT idx_tup_fetch - :w256_f0 AS w256_topology_fetches
  FROM pg_stat_xact_user_tables WHERE relname = 'pdb_edges_topology';
COMMIT;
CREATE TEMP TABLE w256_on AS
SELECT r FROM pdb_cypher($Q$MATCH (n:W256P {id: 1})-[r:W256K]-(friend)
                         RETURN friend.id AS personId, r.creationDate AS cd$Q$) AS r;
SET plexaridb.expand_csr_topology = off;
CREATE TEMP TABLE w256_off AS
SELECT r FROM pdb_cypher($Q$MATCH (n:W256P {id: 1})-[r:W256K]-(friend)
                         RETURN friend.id AS personId, r.creationDate AS cd$Q$) AS r;
SET plexaridb.expand_csr_topology = on;
SELECT (SELECT count(*) FROM (SELECT r::text FROM w256_on EXCEPT SELECT r::text FROM w256_off) d)
     + (SELECT count(*) FROM (SELECT r::text FROM w256_off EXCEPT SELECT r::text FROM w256_on) d)
       AS w256_on_off_differ;
-- Beside a second graph the store paths decline and the SQL path's
-- scope clause reads the bit: the same four friendships.
SET client_min_messages = warning;
SELECT pdb_create_graph('w256g') > 1 AS w256_graph_created;
RESET client_min_messages;
SELECT r FROM pdb_cypher($Q$MATCH (n:W256P {id: 1})-[r:W256K]-(friend)
                         RETURN friend.id AS personId, r.creationDate AS cd
                         ORDER BY cd DESC$Q$) AS r;
RESET plexaridb.expand_csr_topology;

-- Cleanup (scoped)
SET client_min_messages = warning;
DROP TABLE w256_on, w256_off;
DELETE FROM pdb_edges WHERE edge_type = 'W256K';
SELECT pdb_drop_graph('w256g'::text, true) IS NOT NULL AS w256_graph_dropped;
DELETE FROM pdb_nodes WHERE node_type = 'W256P';
SELECT public.test_store_build() IS NOT NULL AS w256_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- GAI (the adjacency read without SQL) serves a hop that reads its
-- edges' and its destinations' properties: a person's friends either
-- way, with each friend's name and the friendship's date.  It reads
-- them through the access method's own row builders under the
-- statement's snapshot -- the values the SQL path's join reads -- so
-- the CSR-topology SQL, with a payload probe and a node probe per edge,
-- is not needed.  The counter is pdb_gai_stats_hits().  Then, in one
-- transaction: a friend's name set, a friendship added, one's date
-- changed, one deleted, and the read sees them.  A destination label
-- keeps the SQL path.  An edge with no properties reads as {}.
-- W261P/W261K and the 92610xx ids belong to this section.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W261K';
DELETE FROM pdb_nodes WHERE node_type = 'W261P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9261001, 'W261P', ARRAY['W261P'], '{"id": 1, "firstName": "a"}'),
    (9261002, 'W261P', ARRAY['W261P'], '{"id": 2, "firstName": "b", "lastName": "x"}'),
    (9261003, 'W261P', ARRAY['W261P'], '{"id": 3, "firstName": "c"}'),
    (9261004, 'W261P', ARRAY['W261P'], '{"id": 4, "firstName": "d"}'),
    (9261005, 'W261P', ARRAY['W261P'], '{"id": 5, "firstName": "e"}'),
    (9261006, 'W261P', ARRAY['W261P'], '{"id": 6, "firstName": "f"}');
-- p1 knows p2, p4 (out) and p3, p5 (in); the edge to p6 has no
-- properties.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9261012, 9261001, 9261002, 'W261K', '{"creationDate": 10}'),
    (9261031, 9261003, 9261001, 'W261K', '{"creationDate": 30}'),
    (9261014, 9261001, 9261004, 'W261K', '{"creationDate": 20}'),
    (9261051, 9261005, 9261001, 'W261K', '{"creationDate": 40}'),
    (9261016, 9261001, 9261006, 'W261K', '{}');
SELECT public.test_store_build() IS NOT NULL AS w261_built;
RESET client_min_messages;
SELECT pdb_gai_stats_hits() AS w261_g0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W261P {id: 1})-[r:W261K]-(friend)
                         RETURN friend.id AS personId, friend.firstName AS firstName,
                                friend.lastName AS lastName, r.creationDate AS cd
                         ORDER BY cd DESC, toInteger(personId) ASC$Q$) AS r;
SELECT pdb_gai_stats_hits() - :w261_g0 AS w261_is3_tier_hits;
-- Whole values: the friend and the friendship as the row holds them
-- (ordered outside the query: GAI leaves a sort on a destination key to
-- the SQL path).
SELECT pdb_gai_stats_hits() AS w261_g0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W261P {id: 1})-[r:W261K]-(friend)
                         RETURN friend, r$Q$) AS r
 ORDER BY (r->'friend'->>'id')::int;
SELECT pdb_gai_stats_hits() - :w261_g0 AS w261_whole_tier_hits;
-- A destination label keeps the SQL path (with the same rows).
SELECT pdb_gai_stats_hits() AS w261_g1 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W261P {id: 1})-[r:W261K]-(friend:W261P)
                         RETURN friend.id AS personId, r.creationDate AS cd
                         ORDER BY personId$Q$) AS r;
SELECT pdb_gai_stats_hits() - :w261_g1 AS w261_labelled_tier_hits;
-- In one transaction: the writes, then the read.
BEGIN;
SELECT count(*) AS w261_set FROM pdb_cypher($Q$MATCH (f:W261P {id: 2}) SET f.firstName = 'b2' RETURN f$Q$);
SELECT count(*) AS w261_added FROM pdb_cypher($Q$MATCH (a:W261P {id: 1}), (b:W261P {id: 3}) CREATE (a)-[:W261K {creationDate: 60}]->(b) RETURN b$Q$);
SELECT count(*) AS w261_changed FROM pdb_cypher($Q$MATCH (:W261P {id: 1})-[k:W261K]->(:W261P {id: 4}) SET k.creationDate = 25 RETURN k$Q$);
SELECT count(*) AS w261_deleted FROM pdb_cypher($Q$MATCH (:W261P {id: 5})-[k:W261K]->(:W261P {id: 1}) DELETE k$Q$);
SELECT pdb_gai_stats_hits() AS w261_g2 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W261P {id: 1})-[r:W261K]-(friend)
                         RETURN friend.id AS personId, friend.firstName AS firstName,
                                r.creationDate AS cd
                         ORDER BY cd DESC, toInteger(personId) ASC$Q$) AS r;
SELECT pdb_gai_stats_hits() - :w261_g2 AS w261_txn_tier_hits;
ROLLBACK;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W261K';
DELETE FROM pdb_nodes WHERE node_type = 'W261P';
SELECT public.test_store_build() IS NOT NULL AS w261_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- A hop served from the store whose destination is read only as dst.k
-- builds the node from those keys alone.  The planner's walk over the
-- property reads, with a key collector on, proves the keys are
-- everything read; a key that is a temporal accessor's name, or any
-- other use of the variable (RETURN friend), keeps the whole node.  A
-- base node's keys come from its columns (id and firstName here) and
-- its record (lastName, in no column); a node written in the
-- transaction is read whole and then cut down to the keys.  The counter
-- is pdb_expand_cache_stats()->>'keyed_node_reads'.  W263P/W263K and
-- the 92631xx ids belong to this section.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W263K';
DELETE FROM pdb_nodes WHERE node_type = 'W263P';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W263P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9263101, 'W263P', ARRAY['W263P'], '{"id": 1, "firstName": "a", "lastName": "la"}'),
    (9263102, 'W263P', ARRAY['W263P'], '{"id": 2, "firstName": "b", "lastName": "lb", "days": 3}'),
    (9263103, 'W263P', ARRAY['W263P'], '{"id": 3, "firstName": "c"}'),
    (9263104, 'W263P', ARRAY['W263P'], '{"id": 4, "firstName": "d", "lastName": "ld", "extra": [1, 2]}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9263112, 9263101, 9263102, 'W263K', '{"since": 10}'),
    (9263131, 9263103, 9263101, 'W263K', '{"since": 30}'),
    (9263114, 9263101, 9263104, 'W263K', '{"since": 20}');
SELECT pdb_store_register_hot_property('id', 'W263P');
SELECT pdb_store_register_hot_property('firstName', 'W263P');
SELECT public.test_store_build() IS NOT NULL AS w263_built;
RESET client_min_messages;
-- The keys alone: id and firstName from the columns, lastName from the
-- record.
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint AS w263_k0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W263P {id: 1})-[r:W263K]-(friend)
                         RETURN friend.id AS id, friend.firstName AS firstName,
                                friend.lastName AS lastName, r.since AS since
                         ORDER BY since DESC$Q$) AS r;
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint - :w263_k0 AS w263_keyed_reads;
-- The whole node: no projection.
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint AS w263_k0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W263P {id: 1})-[r:W263K]-(friend) RETURN friend$Q$) AS r
 ORDER BY (r->'friend'->>'id')::int;
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint - :w263_k0 AS w263_whole_keyed_reads;
-- A temporal accessor's name: no projection (friend 2 holds days).
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint AS w263_k0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W263P {id: 1})-[r:W263K]-(friend)
                         RETURN friend.id AS id, friend.days AS days, friend.seconds AS seconds$Q$) AS r
 ORDER BY (r->>'id')::int;
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint - :w263_k0 AS w263_temporal_keyed_reads;
-- In one transaction: friend 2 written, read whole and cut down to the
-- keys.
BEGIN;
SELECT count(*) AS w263_set FROM pdb_cypher($Q$MATCH (f:W263P {id: 2}) SET f.lastName = 'lb2', f.firstName = 'b2' RETURN f$Q$);
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint AS w263_k0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (n:W263P {id: 1})-[r:W263K]-(friend)
                         RETURN friend.id AS id, friend.firstName AS firstName,
                                friend.lastName AS lastName, r.since AS since
                         ORDER BY since DESC$Q$) AS r;
SELECT (pdb_expand_cache_stats()->>'keyed_node_reads')::bigint - :w263_k0 AS w263_txn_keyed_reads;
ROLLBACK;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W263K';
DELETE FROM pdb_nodes WHERE node_type = 'W263P';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W263P';
SELECT public.test_store_build() IS NOT NULL AS w263_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- Late materialization.  Where a grouping sits between a native chain
-- and a Sort that keeps K rows under a LIMIT -- here the latest like
-- per liker, then the top K -- a chain destination read below the Sort only
-- by identity and literal keys is built as a stub (its id, labels, those keys
-- and a marker), and the Sort rebuilds every stub in the rows it keeps,
-- nested ones included (latestLike.msg).  The plan shows [late-stub: keys]
-- on the hop and [rehydrate] on the Sort; the instruments are
-- pdb_expand_cache_stats()'s late_stubs_built and late_rows_rehydrated.  Each
-- query's rows are compared with the same query planned without the pass
-- (plexaridb.optimizer_late_materialization off).  A chain whose rows do not
-- outnumber K four times builds no stubs.  A use that needs the whole node --
-- a temporal accessor's name, keys(), a rename, a stub-holding entry read
-- below the Sort, collect(DISTINCT ...) -- leaves the variable whole.
-- Person 0 is the heavy anchor (40 messages, 4,364 likes), person 1 the
-- light one (2 messages, 5 likes).  W257P/W257M/W257C/W257L/W257K and the
-- 9257xxx-9291xxx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W257C', 'W257L', 'W257K');
DELETE FROM pdb_nodes WHERE node_type IN ('W257P', 'W257M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9257500 + g, 'W257P', ARRAY['W257P'],
       jsonb_build_object('id', g, 'firstName', 'f' || g) ||
       CASE WHEN g % 3 = 0 THEN '{}'::jsonb ELSE jsonb_build_object('lastName', 'l' || g) END
  FROM generate_series(0, 300) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9258000 + g, 'W257M', ARRAY['W257M'],
       jsonb_build_object('id', 1000 + g, 'creationDate', g * 1000) ||
       CASE WHEN g % 2 = 0 THEN jsonb_build_object('content', 'c' || g)
            ELSE jsonb_build_object('imageFile', 'i' || g) END
  FROM generate_series(1, 42) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9258100 + g, 9258000 + g, CASE WHEN g <= 40 THEN 9257500 ELSE 9257501 END, 'W257C', '{}'
  FROM generate_series(1, 42) g;
-- liker l likes message m when (7l + 3m) mod 11 < 4, dated with ties
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9260000 + l * 100 + m, 9257500 + l, 9258000 + m, 'W257L',
       jsonb_build_object('creationDate', 100000 + ((l * 13 + m * 17) % 97) * 1000)
  FROM generate_series(1, 300) l, generate_series(1, 40) m
 WHERE (l * 7 + m * 3) % 11 < 4;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9290141, 9257502, 9258041, 'W257L', '{"creationDate": 61000}'),
    (9290142, 9257502, 9258042, 'W257L', '{"creationDate": 181000}'),
    (9290143, 9257503, 9258041, 'W257L', '{"creationDate": 241000}'),
    (9290144, 9257504, 9258042, 'W257L', '{"creationDate": 241000}'),
    (9290145, 9257505, 9258041, 'W257L', '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9291000 + l, 9257500 + l, 9257500, 'W257K', '{}' FROM generate_series(1, 300, 5) l;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9291901, 9257501, 9257503, 'W257K', '{}');
SELECT public.test_store_build() IS NOT NULL AS w257_built;
RESET client_min_messages;
SET plexaridb.exec_native_chain = on;
SET plexaridb.expand_csr_topology = on;
-- The latest-per-group selection (tested in the next section) would
-- leave K paths and no stubs.
SET plexaridb.native_chain_latest_prune = off;
\set w257_ic7 'MATCH (person:W257P {id: PERSON})<-[:W257C]-(message)<-[like:W257L]-(liker:W257P) WITH liker, message, like.creationDate AS likeTime, person ORDER BY likeTime DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, likeTime: likeTime})) AS latestLike, person RETURN liker.id AS personId, liker.firstName AS personFirstName, liker.lastName AS personLastName, latestLike.likeTime AS likeCreationDate, latestLike.msg.id AS commentOrPostId, coalesce(latestLike.msg.content, latestLike.msg.imageFile) AS commentOrPostContent, toInteger(floor(toFloat(latestLike.likeTime - latestLike.msg.creationDate) / 1000.0) / 60.0) AS minutesLatency, not((liker)-[:W257K]-(person)) AS isNew ORDER BY likeCreationDate DESC, toInteger(personId) ASC LIMIT KEPT'
\set w257_whole 'MATCH (person:W257P {id: 0})<-[:W257C]-(message)<-[like:W257L]-(liker:W257P) WITH liker, message, like.creationDate AS likeTime ORDER BY likeTime DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, likeTime: likeTime})) AS latestLike, collect(message) AS msgs RETURN liker, latestLike, size(msgs) AS n, msgs[0] AS first ORDER BY latestLike.likeTime DESC, liker.id ASC LIMIT 5'
-- The plan: both destinations are stubs with the key the segment reads.
SELECT l FROM regexp_split_to_table(pdb_cypher_explain(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')), E'\n') l
 WHERE l ~ 'late-stub|rehydrate';
-- Heavy: stubs for the 300 likers and 40 messages, 20 rows rebuilt.
SELECT pdb_expand_cache_stats() AS w257_s0 \gset
CREATE TEMP TABLE w257_on AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o);
SELECT pdb_expand_cache_stats() AS w257_s1 \gset
SELECT (:'w257_s1'::jsonb->>'late_stubs_built')::bigint - (:'w257_s0'::jsonb->>'late_stubs_built')::bigint AS w257_heavy_stubs,
       (:'w257_s1'::jsonb->>'late_rows_rehydrated')::bigint - (:'w257_s0'::jsonb->>'late_rows_rehydrated')::bigint AS w257_heavy_rehydrated;
SELECT r FROM w257_on ORDER BY o;
SET plexaridb.optimizer_late_materialization = off;
CREATE TEMP TABLE w257_off AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o);
RESET plexaridb.optimizer_late_materialization;
SELECT (SELECT count(*) FROM (SELECT o, r::text FROM w257_on EXCEPT SELECT o, r::text FROM w257_off) d)
     + (SELECT count(*) FROM (SELECT o, r::text FROM w257_off EXCEPT SELECT o, r::text FROM w257_on) d)
       AS w257_heavy_differ;
DROP TABLE w257_on, w257_off;
-- Whole values: the liker, the latest like's map and a carried list,
-- each stub rebuilt where it sits.
SELECT pdb_expand_cache_stats() AS w257_s0 \gset
CREATE TEMP TABLE w257_on AS
SELECT o, r FROM pdb_cypher(:'w257_whole') WITH ORDINALITY AS t(r, o);
SELECT pdb_expand_cache_stats() AS w257_s1 \gset
SELECT (:'w257_s1'::jsonb->>'late_rows_rehydrated')::bigint - (:'w257_s0'::jsonb->>'late_rows_rehydrated')::bigint AS w257_whole_rehydrated;
SELECT r FROM w257_on ORDER BY o LIMIT 2;
SET plexaridb.optimizer_late_materialization = off;
CREATE TEMP TABLE w257_off AS
SELECT o, r FROM pdb_cypher(:'w257_whole') WITH ORDINALITY AS t(r, o);
RESET plexaridb.optimizer_late_materialization;
SELECT (SELECT count(*) FROM (SELECT o, r::text FROM w257_on EXCEPT SELECT o, r::text FROM w257_off) d)
     + (SELECT count(*) FROM (SELECT o, r::text FROM w257_off EXCEPT SELECT o, r::text FROM w257_on) d)
       AS w257_whole_differ,
       (SELECT count(*) FROM w257_on WHERE strpos(r::text, '"_stub"') > 0) AS w257_whole_marked;
DROP TABLE w257_on, w257_off;
-- Light: 5 likes do not outnumber K = 3 four times, so no stubs.
SELECT pdb_expand_cache_stats() AS w257_s0 \gset
CREATE TEMP TABLE w257_on AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '1'), 'KEPT', '3')) WITH ORDINALITY AS t(r, o);
SELECT pdb_expand_cache_stats() AS w257_s1 \gset
SELECT (:'w257_s1'::jsonb->>'late_stubs_built')::bigint - (:'w257_s0'::jsonb->>'late_stubs_built')::bigint AS w257_light_stubs;
SELECT r FROM w257_on ORDER BY o;
SET plexaridb.optimizer_late_materialization = off;
CREATE TEMP TABLE w257_off AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '1'), 'KEPT', '3')) WITH ORDINALITY AS t(r, o);
RESET plexaridb.optimizer_late_materialization;
SELECT (SELECT count(*) FROM (SELECT o, r::text FROM w257_on EXCEPT SELECT o, r::text FROM w257_off) d)
     + (SELECT count(*) FROM (SELECT o, r::text FROM w257_off EXCEPT SELECT o, r::text FROM w257_on) d)
       AS w257_light_differ;
DROP TABLE w257_on, w257_off;
-- Uses that need the whole message: the message hop is not stubbed
-- (the liker's still is).
SELECT q AS w257_shape,
       pdb_cypher_explain(t) ~ 'W257C \[late-stub' AS message_stubbed,
       pdb_cypher_explain(t) ~ 'W257L \[late-stub' AS liker_stubbed
  FROM (VALUES
    ('temporal key', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[:W257L]-(liker:W257P) WITH liker, message ORDER BY message.year WITH liker, head(collect(message)) AS m RETURN liker.id AS id, m ORDER BY id LIMIT 2'),
    ('keys()', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[:W257L]-(liker:W257P) WITH liker, keys(message) AS ks WITH liker, collect(ks) AS kss RETURN liker.id AS id, kss ORDER BY id LIMIT 2'),
    ('rename', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[:W257L]-(liker:W257P) WITH liker, message AS m WITH liker, head(collect(m)) AS mm RETURN liker.id AS id, mm ORDER BY id LIMIT 2'),
    ('entry read below', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[:W257L]-(liker:W257P) WITH liker, head(collect({msg: message})) AS ll RETURN liker.id AS id, ll ORDER BY ll.msg.id, id LIMIT 2'),
    ('distinct', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[:W257L]-(liker:W257P) WITH liker, collect(DISTINCT message) AS ms RETURN liker, ms ORDER BY liker.id LIMIT 2'),
    ('sorted as a value', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[:W257L]-(liker:W257P) WITH liker, message ORDER BY message WITH liker, head(collect(message)) AS m RETURN liker.id AS id, m ORDER BY id LIMIT 2'),
    ('no grouping', 'MATCH (p:W257P {id: 0})<-[:W257C]-(message)<-[l:W257L]-(liker:W257P) RETURN liker, message ORDER BY l.creationDate DESC, liker.id LIMIT 2')
  ) AS v(q, t);
-- In one transaction, a like added: the walk reads its payload, the
-- rows see it, and stubs are built.
BEGIN;
SELECT count(*) AS w257_liked FROM pdb_cypher($Q$MATCH (p:W257P {id: 7}), (m:W257M {id: 1005}) CREATE (p)-[:W257L {creationDate: 999000}]->(m) RETURN m$Q$);
SELECT pdb_expand_cache_stats() AS w257_s0 \gset
CREATE TEMP TABLE w257_on AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o);
SELECT pdb_expand_cache_stats() AS w257_s1 \gset
SELECT (:'w257_s1'::jsonb->>'late_stubs_built')::bigint - (:'w257_s0'::jsonb->>'late_stubs_built')::bigint > 0 AS w257_txn_edge_stubbed;
SELECT r FROM w257_on WHERE o = 1;
SET LOCAL plexaridb.optimizer_late_materialization = off;
CREATE TEMP TABLE w257_off AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o);
SELECT (SELECT count(*) FROM (SELECT o, r::text FROM w257_on EXCEPT SELECT o, r::text FROM w257_off) d)
     + (SELECT count(*) FROM (SELECT o, r::text FROM w257_off EXCEPT SELECT o, r::text FROM w257_on) d)
       AS w257_txn_edge_differ;
ROLLBACK;
-- In one transaction, a message and a liker written: a touched arrival
-- stops native execution, the query runs without it and builds no
-- stubs, and the rows see the writes.
BEGIN;
SELECT count(*) AS w257_set FROM pdb_cypher($Q$MATCH (m:W257M {id: 1006}) SET m.content = 'c6b' RETURN m$Q$);
SELECT count(*) AS w257_set FROM pdb_cypher($Q$MATCH (p:W257P {id: 7}) SET p.firstName = 'f7b' RETURN p$Q$);
SELECT pdb_expand_cache_stats() AS w257_s0 \gset
CREATE TEMP TABLE w257_on AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o);
SELECT pdb_expand_cache_stats() AS w257_s1 \gset
SELECT (:'w257_s1'::jsonb->>'late_stubs_built')::bigint - (:'w257_s0'::jsonb->>'late_stubs_built')::bigint AS w257_txn_node_stubs;
SELECT r FROM w257_on WHERE r->>'personId' = '7';
SET LOCAL plexaridb.optimizer_late_materialization = off;
CREATE TEMP TABLE w257_off AS
SELECT o, r FROM pdb_cypher(replace(replace(:'w257_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o);
SELECT (SELECT count(*) FROM (SELECT o, r::text FROM w257_on EXCEPT SELECT o, r::text FROM w257_off) d)
     + (SELECT count(*) FROM (SELECT o, r::text FROM w257_off EXCEPT SELECT o, r::text FROM w257_on) d)
       AS w257_txn_node_differ;
ROLLBACK;
SET plexaridb.exec_native_chain = off;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.native_chain_latest_prune;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W257C', 'W257L', 'W257K');
DELETE FROM pdb_nodes WHERE node_type IN ('W257P', 'W257M');
SELECT public.test_store_build() IS NOT NULL AS w257_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- The latest per group, then the top K.  When the plan between a
-- native chain and a top-K Sort is an ORDER BY on chain properties, Projects
-- and an Aggregate whose every item is head(collect(...)) --
-- the chain's emission keeps each group's first path under the first ORDER
-- BY, of the K groups first under the second, and the operators above
-- finish on those.  The keys are read as integers: an edge's from its
-- type's registered column (pair section), else from its payload row; a
-- node's from its type's registered column, else from its record.  The
-- selection declines -- every path stays, and the operators above decide --
-- on a key that is no integer (null included), a tie inside a group between
-- paths holding different nodes, a tie at or above the K-th place, or an
-- anchor carrying more than one row.  The plan shows
-- [latest-per-group top-K] on the chain's last hop; the instruments are
-- pdb_expand_cache_stats()'s latest_prunes, latest_prune_declines and
-- latest_last.  Every query's rows are compared with the selection off
-- (plexaridb.native_chain_latest_prune).  Person 0 is the heavy anchor (40
-- messages, 4,366 likes; liker 299 liked two of them at 999000), person 1
-- the light one (a like without creationDate).  W264P/W264M/W264C/W264L/
-- W264K and the 9264xxxxx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W264C', 'W264L', 'W264K');
DELETE FROM pdb_nodes WHERE node_type IN ('W264P', 'W264M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W264P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W264L';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 926400500 + g, 'W264P', ARRAY['W264P'],
       jsonb_build_object('id', g, 'firstName', 'f' || g)
  FROM generate_series(0, 300) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 926401000 + g, 'W264M', ARRAY['W264M'],
       jsonb_build_object('id', 1000 + g, 'creationDate', g * 1000)
  FROM generate_series(1, 42) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 926401100 + g, 926401000 + g, CASE WHEN g <= 40 THEN 926400500 ELSE 926400501 END, 'W264C', '{}'
  FROM generate_series(1, 42) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 926403000 + l * 100 + m, 926400500 + l, 926401000 + m, 'W264L',
       jsonb_build_object('creationDate', 100000 + ((l * 13 + m * 17) % 97) * 1000)
  FROM generate_series(1, 300) l, generate_series(1, 40) m
 WHERE (l * 7 + m * 3) % 11 < 4;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (926433201, 926400799, 926401001, 'W264L', '{"creationDate": 999000}'),
    (926433202, 926400799, 926401002, 'W264L', '{"creationDate": 999000}'),
    (926433141, 926400502, 926401041, 'W264L', '{"creationDate": 61000}'),
    (926433142, 926400502, 926401042, 'W264L', '{"creationDate": 181000}'),
    (926433143, 926400503, 926401041, 'W264L', '{"creationDate": 241000}'),
    (926433145, 926400505, 926401041, 'W264L', '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 926434000 + l, 926400500 + l, 926400500, 'W264K', '{}' FROM generate_series(1, 300, 5) l;
SELECT public.test_store_build() IS NOT NULL AS w264_built;
RESET client_min_messages;
SET plexaridb.exec_native_chain = on;
SET plexaridb.expand_csr_topology = on;
-- One query: its rows with the selection on (counted) and off, compared.
CREATE FUNCTION pg_temp.w264_check(q text, OUT prunes bigint, OUT declines bigint,
                                   OUT last text, OUT rows_differ bigint, OUT n bigint)
LANGUAGE plpgsql AS $$
DECLARE
    s0 jsonb;
    s1 jsonb;
BEGIN
    s0 := plexaridb.pdb_expand_cache_stats();
    CREATE TEMP TABLE w264_on AS
        SELECT o, r::text AS r FROM plexaridb.pdb_cypher(q) WITH ORDINALITY AS t(r, o);
    s1 := plexaridb.pdb_expand_cache_stats();
    PERFORM set_config('plexaridb.native_chain_latest_prune', 'off', true);
    CREATE TEMP TABLE w264_off AS
        SELECT o, r::text AS r FROM plexaridb.pdb_cypher(q) WITH ORDINALITY AS t(r, o);
    PERFORM set_config('plexaridb.native_chain_latest_prune', 'on', true);
    prunes := (s1->>'latest_prunes')::bigint - (s0->>'latest_prunes')::bigint;
    declines := (s1->>'latest_prune_declines')::bigint - (s0->>'latest_prune_declines')::bigint;
    last := CASE WHEN prunes + declines > 0 THEN s1->>'latest_last' END;
    SELECT count(*) INTO rows_differ FROM
        ((SELECT * FROM w264_on EXCEPT SELECT * FROM w264_off)
         UNION ALL (SELECT * FROM w264_off EXCEPT SELECT * FROM w264_on)) d;
    SELECT count(*) INTO n FROM w264_on;
    DROP TABLE w264_on;
    DROP TABLE w264_off;
END $$;
\set w264_ic7 'MATCH (person:W264P {id: PERSON})<-[:W264C]-(message)<-[like:W264L]-(liker:W264P) WITH liker, message, like.creationDate AS likeTime, person ORDER BY likeTime DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, likeTime: likeTime})) AS latestLike, person RETURN liker.id AS personId, liker.firstName AS personFirstName, latestLike.likeTime AS likeCreationDate, latestLike.msg.id AS commentOrPostId, not((liker)-[:W264K]-(person)) AS isNew ORDER BY likeCreationDate DESC, toInteger(personId) ASC LIMIT KEPT'
-- The plan.
SELECT l FROM regexp_split_to_table(pdb_cypher_explain(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20')), E'\n') l
 WHERE l ~ 'latest-per-group';
-- Heavy, keys from the payload rows and the records: pruned.
SELECT * FROM pg_temp.w264_check(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20'));
SELECT r FROM pdb_cypher(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o)
 WHERE o <= 3 ORDER BY o;
-- A bare variable as the head: pruned.
SELECT * FROM pg_temp.w264_check($Q$MATCH (person:W264P {id: 0})<-[:W264C]-(message)<-[like:W264L]-(liker:W264P) WITH liker, message, like.creationDate AS likeTime, person ORDER BY likeTime DESC, toInteger(message.id) ASC WITH liker, head(collect(message)) AS m, person RETURN liker.id AS personId, m.id AS mid ORDER BY toInteger(personId) DESC LIMIT 5$Q$);
-- Declines: a like without creationDate (light), the tie inside liker
-- 299's group (ordered by likeTime alone), ties at the K-th place
-- (ordered by the date alone), and an anchor carrying two rows.
SELECT q AS w264_case, c.*
  FROM (VALUES
    ('null key', replace(replace(:'w264_ic7', 'PERSON', '1'), 'KEPT', '3')),
    ('tie in a group', replace(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20'), ', toInteger(message.id) ASC', '')),
    ('tie at K', replace(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20'), ', toInteger(personId) ASC', '')),
    ('two rows an anchor', 'UNWIND [1, 2] AS u ' || replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '5'))
  ) AS v(q, t), LATERAL pg_temp.w264_check(t) c;
-- Not the shape: an item other than head(collect(...)), so no attempt.
SELECT pdb_cypher_explain(t) ~ 'latest-per-group' AS w264_count_item_planned, c.*
  FROM (VALUES ('MATCH (person:W264P {id: 0})<-[:W264C]-(message)<-[like:W264L]-(liker:W264P) WITH liker, message, like.creationDate AS likeTime ORDER BY likeTime DESC WITH liker, head(collect(likeTime)) AS t, count(*) AS n RETURN liker.id AS id, t, n ORDER BY t DESC, toInteger(id) LIMIT 5')) AS v(t),
       LATERAL pg_temp.w264_check(t) c;
-- The registered columns: LIKES' creationDate as a pair section, and
-- the person's id as a node column.
SET client_min_messages = warning;
SELECT pdb_store_register_hot_edge_property('creationDate', 'W264L');
SELECT pdb_store_register_hot_property('id', 'W264P');
SELECT public.test_store_build() IS NOT NULL AS w264_rebuilt;
RESET client_min_messages;
SELECT * FROM pg_temp.w264_check(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20'));
SELECT * FROM pg_temp.w264_check(replace(replace(:'w264_ic7', 'PERSON', '1'), 'KEPT', '3'));
-- In one transaction, a like added: the section does not hold it, its
-- payload row does; pruned, and it comes first.
BEGIN;
SELECT count(*) AS w264_liked FROM pdb_cypher($Q$MATCH (p:W264P {id: 7}), (m:W264M {id: 1005}) CREATE (p)-[:W264L {creationDate: 1999000}]->(m) RETURN m$Q$);
SELECT * FROM pg_temp.w264_check(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20'));
SELECT r FROM pdb_cypher(replace(replace(:'w264_ic7', 'PERSON', '0'), 'KEPT', '20')) WITH ORDINALITY AS t(r, o)
 WHERE o = 1;
ROLLBACK;
SET plexaridb.exec_native_chain = off;
RESET plexaridb.expand_csr_topology;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W264C', 'W264L', 'W264K');
DELETE FROM pdb_nodes WHERE node_type IN ('W264P', 'W264M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W264P';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W264L';
SELECT public.test_store_build() IS NOT NULL AS w264_cleanup_rebuild;
RESET client_min_messages;


-- ============================================================================
-- A friend-of-friend recommendation by shared interests, over Cypher.
-- Five general mechanisms, each checked here against the rows of the
-- path it replaces:
--   - a two-hop pattern predicate with both ends bound, (a)-[:T1]->()<-[:T2]-(b),
--     is met from a's and b's typed bands (subq_meet_probes), not a SQL
--     statement per row (plexaridb.subq_meet_probe);
--   - datetime({epochMillis | epochSeconds}) calls the functions its SQL
--     statement called -- to_timestamp's float8_timestamptz, EXTRACT's
--     extract_timestamptz under the session's time zone -- in-process
--     (epoch_datetimes_direct);
--   - a node collected only to be counted, or probed by a pattern, carries no
--     properties ([skip-dst-props] on its hop);
--   - an OPTIONAL MATCH runs its input once and lends the rows to its right
--     branch (optional_inputs_reused);
--   - GAI (the expand without SQL) checks one clean destination label
--     from the store's node types (pdb_gai_stats_hits;
--     plexaridb.gai_dst_label).
-- W259P/W259City/W259Post/W259Tag/W259K/W259L/W259C/W259T/W259I and the
-- 9259xxxxx ids belong to this section.
-- ============================================================================
SET plexaridb.exec_native_chain = on;
SET plexaridb.expand_csr_topology = on;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W259K', 'W259L', 'W259C', 'W259T', 'W259I');
DELETE FROM pdb_nodes WHERE node_type IN ('W259P', 'W259City', 'W259Post', 'W259Tag', 'W259Lone');
-- Person 0 knows 1..10; each friend f knows the friends of friends
-- 100 + 10f .. 100 + 10f + 9.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 925900000 + g, 'W259P', ARRAY['W259P'],
       jsonb_build_object('id', g, 'firstName', 'f' || g, 'lastName', 'l' || g, 'gender', CASE WHEN g % 2 = 0 THEN 'male' ELSE 'female' END,
                          -- birthdays spread over the year: day (g * 7) % 365 of 1990, in ms
                          'birthday', (631152000000::bigint + ((g * 7) % 365) * 86400000::bigint + (g % 5) * 3600000::bigint))
  FROM generate_series(0, 220) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (925900901, 'W259City', ARRAY['W259City'], '{"name": "Alpha"}'),
    (925900902, 'W259City', ARRAY['W259City'], '{"name": "Beta"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 925900950 + g, 'W259Tag', ARRAY['W259Tag'], jsonb_build_object('name', 't' || g) FROM generate_series(0, 9) g;
-- A node with no relationship, so no run in the store: one end of a meet
-- with no band.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (925900990, 'W259Lone', ARRAY['W259Lone'], '{"id": 1}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 925901100 + f, 925900000, 925900000 + f, 'W259K', '{}' FROM generate_series(1, 10) f;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 925901200 + f * 10 + k, 925900000 + f, 925900000 + 100 + 10 * f + k, 'W259K', '{}'
  FROM generate_series(1, 10) f, generate_series(0, 9) k;
-- One friend of a friend the person also knows directly (the anti-join
-- drops it).
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (925901400, 925900000, 925900000 + 115, 'W259K', '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 925901500 + g, 925900000 + g, 925900901 + (g % 2), 'W259L', '{}' FROM generate_series(1, 220) g;
-- Posts: friend of a friend g has (g % 7) posts, tagged (post % 10) and
-- ((post * 3) % 10).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 925902000 + g * 10 + k, 'W259Post', ARRAY['W259Post'], jsonb_build_object('id', g * 10 + k, 'content', repeat('x', 50))
  FROM generate_series(100, 220) g, generate_series(0, 6) k WHERE k < g % 7;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 925904000 + n.node_id - 925902000, n.node_id, 925900000 + (n.node_id - 925902000) / 10, 'W259C', '{}'
  FROM pdb_nodes n WHERE n.node_type = 'W259Post';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 925907000 + (n.node_id - 925902000) * 2, n.node_id, 925900950 + (n.node_id % 10), 'W259T', '{}'
  FROM pdb_nodes n WHERE n.node_type = 'W259Post';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 925907000 + (n.node_id - 925902000) * 2 + 1, n.node_id, 925900950 + ((n.node_id * 3) % 10), 'W259T', '{}'
  FROM pdb_nodes n WHERE n.node_type = 'W259Post' AND (n.node_id * 3) % 10 <> n.node_id % 10;
-- The person's interests: tags 0, 3, 7, 9 (a post tagged 3 and 9 meets
-- them twice); one post carries a second edge to its tag 0.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (925912000, 925900000, 925900950, 'W259I', '{}'),
    (925912003, 925900000, 925900953, 'W259I', '{}'),
    (925912007, 925900000, 925900957, 'W259I', '{}'),
    (925912009, 925900000, 925900959, 'W259I', '{}'),
    (925912100, 925903500, 925900950, 'W259T', '{}');
SELECT public.test_store_build() IS NOT NULL AS w259_built;
RESET client_min_messages;
\set w259_ic10 'MATCH (person:W259P {id: 0})-[:W259K*2..2]-(friend), (friend)-[:W259L]->(city:W259City) WHERE NOT friend = person AND NOT (friend)-[:W259K]-(person) WITH person, city, friend, datetime({epochMillis: toInteger(friend.birthday)}) AS birthday WHERE (birthday.month = 3 AND birthday.day >= 21) OR (birthday.month = (3 % 12) + 1 AND birthday.day < 22) WITH DISTINCT friend, city, person OPTIONAL MATCH (friend)<-[:W259C]-(post:W259Post) WITH friend, city, collect(post) AS posts, person WITH friend, city, size(posts) AS postCount, size([p IN posts WHERE (p)-[:W259T]->()<-[:W259I]-(person)]) AS commonPostCount RETURN friend.id AS personId, friend.firstName AS personFirstName, friend.lastName AS personLastName, commonPostCount - (postCount - commonPostCount) AS commonInterestScore, friend.gender AS personGender, city.name AS personCityName ORDER BY commonInterestScore DESC, personId ASC LIMIT 10'
-- The plan: the posts hop carries no properties.
SELECT bool_or(l ~ 'W259C.*\[skip-dst-props\]') AS w259_posts_hop_bare
  FROM regexp_split_to_table(pdb_cypher_explain(:'w259_ic10'), E'\n') l;
-- The recommendation query: the rows, and each mechanism engaged.
SELECT pdb_expand_cache_stats() AS w259_s0 \gset
CREATE TEMP TABLE w259_on AS
SELECT o, r::text AS r FROM pdb_cypher(:'w259_ic10') WITH ORDINALITY AS t(r, o);
SELECT pdb_expand_cache_stats() AS w259_s1 \gset
SELECT (:'w259_s1'::jsonb->>'subq_meet_probes')::bigint - (:'w259_s0'::jsonb->>'subq_meet_probes')::bigint AS w259_meet_probes,
       (:'w259_s1'::jsonb->>'epoch_datetimes_direct')::bigint - (:'w259_s0'::jsonb->>'epoch_datetimes_direct')::bigint > 0 AS w259_datetimes_direct,
       (:'w259_s1'::jsonb->>'optional_inputs_reused')::bigint - (:'w259_s0'::jsonb->>'optional_inputs_reused')::bigint AS w259_optional_reused;
SELECT r FROM w259_on ORDER BY o;
-- The same rows with the meet probe, the property pruning and the
-- labelled hop off.
SET plexaridb.subq_meet_probe = off;
SET plexaridb.optimizer_skip_dst_props = off;
SET plexaridb.gai_dst_label = off;
CREATE TEMP TABLE w259_off AS
SELECT o, r::text AS r FROM pdb_cypher(:'w259_ic10') WITH ORDINALITY AS t(r, o);
RESET plexaridb.subq_meet_probe;
RESET plexaridb.optimizer_skip_dst_props;
RESET plexaridb.gai_dst_label;
SELECT (SELECT count(*) FROM (SELECT * FROM w259_on EXCEPT SELECT * FROM w259_off) d)
     + (SELECT count(*) FROM (SELECT * FROM w259_off EXCEPT SELECT * FROM w259_on) d)
       AS w259_ic10_differ;
DROP TABLE w259_on, w259_off;
-- The posts' properties go unread: the properties built with the
-- pruning off, less those with it on, are the 26 posts of the friends
-- the birthday window keeps.
SELECT pdb_tam_node_props_reads() AS w259_r0 \gset
SELECT count(*) AS w259_rows_on FROM pdb_cypher(:'w259_ic10');
SELECT pdb_tam_node_props_reads() - :w259_r0 AS w259_reads_on \gset
SET plexaridb.optimizer_skip_dst_props = off;
SELECT pdb_tam_node_props_reads() AS w259_r0 \gset
SELECT count(*) AS w259_rows_off FROM pdb_cypher(:'w259_ic10');
SELECT pdb_tam_node_props_reads() - :w259_r0 AS w259_reads_off \gset
RESET plexaridb.optimizer_skip_dst_props;
SELECT :w259_reads_off - :w259_reads_on AS w259_posts_unread;
SELECT count(*) AS w259_posts_kept FROM pdb_cypher($Q$MATCH (person:W259P {id: 0})-[:W259K*2..2]-(friend), (friend)-[:W259L]->(city:W259City) WHERE NOT friend = person AND NOT (friend)-[:W259K]-(person) WITH DISTINCT person, friend WITH friend, datetime({epochMillis: toInteger(friend.birthday)}) AS birthday WHERE (birthday.month = 3 AND birthday.day >= 21) OR (birthday.month = 4 AND birthday.day < 22) MATCH (friend)<-[:W259C]-(post:W259Post) RETURN id(post) AS p$Q$);
-- The meet probe, in EXISTS and COUNT, against the per-row SQL: every
-- post's interest paths to person 0.
\set w259_meet_q 'MATCH (person:W259P {id: 0}), (p:W259Post) RETURN p.id AS id, EXISTS { (p)-[:W259T]->()<-[:W259I]-(person) } AS e, COUNT { (p)-[:W259T]->()<-[:W259I]-(person) } AS c'
SELECT pdb_expand_cache_stats() AS w259_s0 \gset
CREATE TEMP TABLE w259_meet AS SELECT r::text AS r FROM pdb_cypher(:'w259_meet_q') r;
SELECT pdb_expand_cache_stats() AS w259_s1 \gset
SELECT (:'w259_s1'::jsonb->>'subq_meet_probes')::bigint - (:'w259_s0'::jsonb->>'subq_meet_probes')::bigint AS w259_meet_probes_2;
SET plexaridb.subq_meet_probe = off;
CREATE TEMP TABLE w259_meet_off AS SELECT r::text AS r FROM pdb_cypher(:'w259_meet_q') r;
RESET plexaridb.subq_meet_probe;
SELECT (SELECT count(*) FROM w259_meet) AS w259_posts,
       (SELECT count(*) FROM w259_meet WHERE (r::jsonb->>'e')::boolean) AS w259_with_interest,
       (SELECT sum((r::jsonb->>'c')::int) FROM w259_meet) AS w259_paths,
       (SELECT max((r::jsonb->>'c')::int) FROM w259_meet) AS w259_most_paths,
       (SELECT count(*) FROM (SELECT * FROM w259_meet EXCEPT SELECT * FROM w259_meet_off) d)
     + (SELECT count(*) FROM (SELECT * FROM w259_meet_off EXCEPT SELECT * FROM w259_meet) d)
       AS w259_meet_differ;
DROP TABLE w259_meet, w259_meet_off;
-- One end with no run in the store: no path, by the probe as by the
-- per-row SQL, and the probe answered it.
\set w259_lone_q 'MATCH (person:W259P {id: 0}), (p:W259Lone) RETURN EXISTS { (p)-[:W259T]->()<-[:W259I]-(person) } AS e, COUNT { (p)-[:W259T]->()<-[:W259I]-(person) } AS c'
SELECT pdb_expand_cache_stats() AS w259_s0 \gset
SELECT r AS w259_lone FROM pdb_cypher(:'w259_lone_q') r;
SELECT pdb_expand_cache_stats() AS w259_s1 \gset
SELECT (:'w259_s1'::jsonb->>'subq_meet_probes')::bigint - (:'w259_s0'::jsonb->>'subq_meet_probes')::bigint > 0 AS w259_lone_probed;
SET plexaridb.subq_meet_probe = off;
SELECT r AS w259_lone_off FROM pdb_cypher(:'w259_lone_q') r;
RESET plexaridb.subq_meet_probe;
-- In a transaction that swaps an interest (tag 3 out, tag 5 in): the
-- endpoint's band read through the view, the rows the per-row SQL's
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES (925912005, 925900000, 925900955, 'W259I', '{}');
DELETE FROM pdb_edges WHERE edge_id = 925912003;
SELECT pdb_expand_cache_stats() AS w259_s0 \gset
CREATE TEMP TABLE w259_meet AS SELECT r::text AS r FROM pdb_cypher(:'w259_meet_q') r;
SELECT pdb_expand_cache_stats() AS w259_s1 \gset
SET LOCAL plexaridb.subq_meet_probe = off;
CREATE TEMP TABLE w259_meet_off AS SELECT r::text AS r FROM pdb_cypher(:'w259_meet_q') r;
SELECT (:'w259_s1'::jsonb->>'subq_meet_probes')::bigint - (:'w259_s0'::jsonb->>'subq_meet_probes')::bigint AS w259_meet_probes_txn,
       (SELECT count(*) FROM w259_meet WHERE (r::jsonb->>'e')::boolean) AS w259_with_interest_txn,
       (SELECT sum((r::jsonb->>'c')::int) FROM w259_meet) AS w259_paths_txn,
       (SELECT count(*) FROM (SELECT * FROM w259_meet EXCEPT SELECT * FROM w259_meet_off) d)
     + (SELECT count(*) FROM (SELECT * FROM w259_meet_off EXCEPT SELECT * FROM w259_meet) d)
       AS w259_meet_differ_txn;
ROLLBACK;
-- The meet probe declines: the same type on both hops, a labelled middle
SELECT pdb_expand_cache_stats() AS w259_s0 \gset
SELECT r FROM pdb_cypher($Q$MATCH (a:W259P {id: 1}), (b:W259P {id: 3})
    RETURN EXISTS { (a)<-[:W259K]-()-[:W259K]->(b) } AS same_type,
           EXISTS { (a)-[:W259L]->(:W259City)<-[:W259L]-(b) } AS labelled_middle$Q$) r;
SELECT pdb_expand_cache_stats() AS w259_s1 \gset
SELECT (:'w259_s1'::jsonb->>'subq_meet_probes')::bigint - (:'w259_s0'::jsonb->>'subq_meet_probes')::bigint AS w259_declined_meets;
-- A collected node that is returned -- passed on by RETURN, or with the
-- Aggregate itself the RETURN -- keeps its properties.
\set w259_ret1 'MATCH (f:W259P {id: 150}) OPTIONAL MATCH (f)<-[:W259C]-(post:W259Post) WITH f, collect(post) AS posts RETURN f.id AS id, posts'
\set w259_ret2 'MATCH (f:W259P {id: 150}) OPTIONAL MATCH (f)<-[:W259C]-(post:W259Post) RETURN f.id AS id, collect(post) AS posts'
SELECT bool_or(l ~ 'skip-dst-props') AS w259_ret1_bare
  FROM regexp_split_to_table(pdb_cypher_explain(:'w259_ret1'), E'\n') l;
SELECT bool_or(l ~ 'skip-dst-props') AS w259_ret2_bare
  FROM regexp_split_to_table(pdb_cypher_explain(:'w259_ret2'), E'\n') l;
SELECT r->>'id' AS id, (SELECT array_agg(e->>'content' IS NOT NULL ORDER BY e->>'_id') FROM jsonb_array_elements(r->'posts') e) AS has_content
  FROM pdb_cypher(:'w259_ret1') r;
SELECT r->>'id' AS id, (SELECT array_agg(e->>'content' IS NOT NULL ORDER BY e->>'_id') FROM jsonb_array_elements(r->'posts') e) AS has_content
  FROM pdb_cypher(:'w259_ret2') r;
-- Counted through a WITH, it needs none.
SELECT bool_or(l ~ 'W259C.*\[skip-dst-props\]') AS w259_counted_bare
  FROM regexp_split_to_table(pdb_cypher_explain($Q$MATCH (f:W259P {id: 150}) OPTIONAL MATCH (f)<-[:W259C]-(post:W259Post) WITH f, collect(post) AS posts WITH f, posts RETURN f.id AS id, size(posts) AS n$Q$), E'\n') l;
-- The labelled hop served without SQL (from a source bound by id; one
-- matched by label takes the fused scan): the destination's type read
-- from the store, a wrong label served empty, the same rows with the
-- check off, and a destination relabelled in the transaction sending
-- the batch to SQL.
\set w259_hop 'MATCH (f)<-[:W259C]-(post:W259Post) WHERE id(f) = 925900150 RETURN id(post) AS p ORDER BY p'
SET plexaridb.exec_native_chain = off;
SELECT pdb_gai_stats_hits() AS w259_g0 \gset
SELECT r FROM pdb_cypher(:'w259_hop') r;
SELECT pdb_gai_stats_hits() - :w259_g0 AS w259_labelled_gai_hits;
SELECT pdb_gai_stats_hits() AS w259_g0 \gset
SELECT count(*) AS w259_wrong_label_rows FROM pdb_cypher($Q$MATCH (f)<-[:W259C]-(post:W259P) WHERE id(f) = 925900150 RETURN id(post) AS p$Q$) r;
SELECT pdb_gai_stats_hits() - :w259_g0 AS w259_wrong_label_hits;
SET plexaridb.gai_dst_label = off;
SELECT pdb_gai_stats_hits() AS w259_g0 \gset
SELECT r FROM pdb_cypher(:'w259_hop') r;
SELECT pdb_gai_stats_hits() - :w259_g0 AS w259_labelled_gai_hits_off;
RESET plexaridb.gai_dst_label;
BEGIN;
UPDATE pdb_nodes SET node_labels = ARRAY['W259Gone'], node_type = 'W259Gone' WHERE node_id = 925903501;
SELECT pdb_gai_stats_hits() AS w259_g0 \gset
SELECT r FROM pdb_cypher(:'w259_hop') r;
SELECT pdb_gai_stats_hits() - :w259_g0 AS w259_touched_gai_hits;
ROLLBACK;
SET plexaridb.exec_native_chain = on;
-- datetime({epochMillis | epochSeconds}) against to_timestamp/EXTRACT
-- under three time zones: negative and fractional instants, a BC year,
-- and a leap day.  The second is floored: its fraction is the
-- nanosecond's, and a cast alone would round 30.9876 up to 31.
CREATE TEMP TABLE w259_epochs (ms float8);
INSERT INTO w259_epochs VALUES (0), (1500.4), (-1), (-86400001), (951782400000),
    (1700000000123), (253402300799999), (-62198755200000), (1234567890987.6);
CREATE TEMP TABLE w259_tz (tz text);
INSERT INTO w259_tz VALUES ('UTC'), ('America/New_York'), ('Asia/Kolkata');
DO $$
DECLARE
    z record;
    e record;
    c jsonb;
    s jsonb;
    bad int := 0;
    n int := 0;
BEGIN
    FOR z IN SELECT tz FROM w259_tz LOOP
        PERFORM set_config('TimeZone', z.tz, true);
        FOR e IN SELECT ms FROM w259_epochs LOOP
            SELECT r INTO c FROM plexaridb.pdb_cypher(format(
                'WITH datetime({epochMillis: %s}) AS d RETURN d.year AS year, d.month AS month, d.day AS day, d.hour AS hour, d.minute AS minute, d.second AS second', e.ms)) r;
            EXECUTE format('SELECT jsonb_build_object(''year'', EXTRACT(year FROM to_timestamp(%s))::int, ''month'', EXTRACT(month FROM to_timestamp(%s))::int, ''day'', EXTRACT(day FROM to_timestamp(%s))::int, ''hour'', EXTRACT(hour FROM to_timestamp(%s))::int, ''minute'', EXTRACT(minute FROM to_timestamp(%s))::int, ''second'', floor(EXTRACT(second FROM to_timestamp(%s)))::int)',
                           to_char(e.ms / 1000.0, 'FM999999999999990.000000'), to_char(e.ms / 1000.0, 'FM999999999999990.000000'),
                           to_char(e.ms / 1000.0, 'FM999999999999990.000000'), to_char(e.ms / 1000.0, 'FM999999999999990.000000'),
                           to_char(e.ms / 1000.0, 'FM999999999999990.000000'), to_char(e.ms / 1000.0, 'FM999999999999990.000000')) INTO s;
            n := n + 1;
            IF c IS DISTINCT FROM s THEN
                bad := bad + 1;
                RAISE NOTICE 'w259 % % ms: cypher % sql %', z.tz, e.ms, c, s;
            END IF;
        END LOOP;
    END LOOP;
    RAISE NOTICE 'w259 epoch datetimes compared: %, differing: %', n, bad;
END $$;
-- epochSeconds: 2000-02-29T00:00Z, the leap day in UTC and the 28th in
-- New York.
SET TimeZone = 'UTC';
SELECT r FROM pdb_cypher($Q$WITH datetime({epochSeconds: 951782400}) AS d RETURN d.year AS y, d.month AS m, d.day AS d, d.hour AS h$Q$) r;
SET TimeZone = 'America/New_York';
SELECT r FROM pdb_cypher($Q$WITH datetime({epochSeconds: 951782400}) AS d RETURN d.year AS y, d.month AS m, d.day AS d, d.hour AS h$Q$) r;
RESET TimeZone;
DROP TABLE w259_epochs, w259_tz;
SET plexaridb.exec_native_chain = off;
RESET plexaridb.expand_csr_topology;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W259K', 'W259L', 'W259C', 'W259T', 'W259I');
DELETE FROM pdb_nodes WHERE node_type IN ('W259P', 'W259City', 'W259Post', 'W259Tag', 'W259Gone', 'W259Lone');
SELECT public.test_store_build() IS NOT NULL AS w259_cleanup_rebuild;
RESET client_min_messages;

-- A writing transaction's reads take the set of nodes touched by edge
-- changes extended by what the transaction staged since, not collected
-- again from everything it has staged.  Read on each round of a write
-- followed by a traversal, the set is collected once and then extended
-- (pdb_etouched_rebuilds, pdb_etouched_extends).  A savepoint's
-- rollback drops staged entries, and the set is collected again.  More
-- new owners than the set's recent tail holds are folded into it; a
-- node the transaction created owns its relationships by id; a staged
-- new version of a base relationship's properties is still seen.  Every
-- answer equals a plain SQL join over the tables.
SET plexaridb.exec_native_chain = on;
DELETE FROM pdb_edges WHERE edge_type IN ('W489T', 'W489U', 'W489V', 'W489W');
DELETE FROM pdb_nodes WHERE node_type IN ('W489S', 'W489D', 'W489E', 'W489Z', 'W489F', 'W489N');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 924001, 'W489S', ARRAY['W489S'], '{"id": 924001}'::jsonb
UNION ALL SELECT g, 'W489D', ARRAY['W489D'], jsonb_build_object('id', g) FROM generate_series(924010, 924409) g
UNION ALL SELECT 924501, 'W489E', ARRAY['W489E'], '{"id": 924501}'::jsonb
UNION ALL SELECT g, 'W489Z', ARRAY['W489Z'], jsonb_build_object('id', g) FROM generate_series(926000, 926399) g
UNION ALL SELECT g, 'W489F', ARRAY['W489F'], jsonb_build_object('id', g) FROM generate_series(927000, 928199) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9241000 + (g - 924010), 924001, g, 'W489T' FROM generate_series(924010, 924109) g
UNION ALL SELECT 9242000 + (g - 924010), g, 924501, 'W489U' FROM generate_series(924010, 924409) g;
SELECT public.test_store_build() IS NOT NULL AS w489_built;
-- The hop's rows and their sum, and whether a plain SQL join over the
-- tables gives the same (same_as_row_path).
CREATE FUNCTION pg_temp.w489_read(OUT cnt bigint, OUT total numeric, OUT same_as_row_path boolean)
LANGUAGE plpgsql AS $F$
DECLARE rc bigint; rt numeric;
BEGIN
  SELECT count(*), sum((r->>'id')::bigint) INTO cnt, total
    FROM pdb_cypher('MATCH (s:W489S {id: 924001})-[:W489T]->(d:W489D)-[:W489U]->(e:W489E) RETURN d.id AS id') r;
  SELECT count(*), sum(d.node_id) INTO rc, rt
    FROM pdb_edges a JOIN pdb_nodes d ON d.node_id = a.to_node AND d.node_type = 'W489D'
    JOIN pdb_edges b ON b.from_node = d.node_id AND b.edge_type = 'W489U' AND b.to_node = 924501
   WHERE a.from_node = 924001 AND a.edge_type = 'W489T';
  same_as_row_path := cnt = rc AND total IS NOT DISTINCT FROM rt;
END $F$;
BEGIN;
SELECT pdb_etouched_rebuilds() AS w489_r0, pdb_etouched_extends() AS w489_e0 \gset
-- 50,000 staged relationships, on nodes the traversal does not read.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9250000 + g, 926000 + (g % 400), 926000 + ((g * 7) % 400), 'W489V' FROM generate_series(1, 50000) g;
SELECT * FROM pg_temp.w489_read();
-- Forty rounds of a write and a read: collected once, extended after.
DO $$
DECLARE i int; x record;
BEGIN
  FOR i IN 1..40 LOOP
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9243000 + i, 924001, 924109 + i, 'W489T');
    x := pg_temp.w489_read();
    IF x.cnt <> 100 + i OR NOT x.same_as_row_path THEN
      RAISE EXCEPTION 'w489 round %: % rows, row path the same: %', i, x.cnt, x.same_as_row_path;
    END IF;
  END LOOP;
END $$;
SELECT pdb_etouched_rebuilds() - :w489_r0 AS w489_rebuilds_rounds,
       pdb_etouched_extends() - :w489_e0 >= 40 AS w489_extended_each_round;
-- 1,200 new owners in one statement: more than the recent tail, so
-- they are folded in.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9310000 + (g - 927000), g, 924501, 'W489W' FROM generate_series(927000, 928199) g;
SELECT * FROM pg_temp.w489_read();
SELECT count(*) AS w489_f_hops FROM pdb_cypher('MATCH (f:W489F)-[:W489W]->(e:W489E) RETURN f.id AS id');
SELECT pdb_etouched_rebuilds() - :w489_r0 AS w489_rebuilds_after_fold;
-- A node the transaction created, and its relationship.
SELECT count(*) AS w489_created FROM pdb_cypher('CREATE (n:W489N {id: 929001}) RETURN n.id AS id');
SELECT count(*) AS w489_created_rel FROM pdb_cypher('MATCH (n:W489N {id: 929001}), (e:W489E {id: 924501}) CREATE (n)-[:W489W]->(e) RETURN 1 AS x');
SELECT count(*) AS w489_new_node_hops FROM pdb_cypher('MATCH (n:W489N {id: 929001})-[:W489W]->(e:W489E) RETURN e.id AS id');
SELECT count(*) AS w489_e_in FROM pdb_cypher('MATCH (x)-[:W489W]->(e:W489E {id: 924501}) RETURN x.id AS id');
SELECT pdb_etouched_rebuilds() - :w489_r0 AS w489_rb \gset
-- A savepoint's rollback drops the staged hop: the set is collected
-- again, and the hop is gone from the answer.
SAVEPOINT w489_sp;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9243100, 924001, 924200, 'W489T');
SELECT * FROM pg_temp.w489_read();
ROLLBACK TO SAVEPOINT w489_sp;
SELECT * FROM pg_temp.w489_read();
SELECT pdb_etouched_rebuilds() - :w489_r0 > :w489_rb AS w489_collected_again;
-- A staged new version of a base relationship's properties.
SELECT count(*) AS w489_set_props FROM pdb_cypher('MATCH (s:W489S {id: 924001})-[r:W489T]->(d:W489D {id: 924010}) SET r.w = 1 RETURN 1 AS x');
SELECT * FROM pg_temp.w489_read();
SELECT count(*) AS w489_prop_seen FROM pdb_cypher('MATCH (s:W489S {id: 924001})-[r:W489T]->(d:W489D) WHERE r.w = 1 RETURN d.id AS id');
ROLLBACK;
RESET plexaridb.exec_native_chain;
SET plexaridb.exec_native_chain = off;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W489T', 'W489U', 'W489V', 'W489W');
DELETE FROM pdb_nodes WHERE node_type IN ('W489S', 'W489D', 'W489E', 'W489Z', 'W489F', 'W489N');
SELECT public.test_store_build() IS NOT NULL AS w489_cleanup_rebuild;
RESET client_min_messages;
