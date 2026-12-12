-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The Cypher plan cache, which keeps planned operator trees
-- (CypherPlanCacheEntry in src/query/cypher/cypher_query.c), and how it
-- works beside the Expand SQL plan cache.  The test checks that:
--
--   1. Repeated identical queries hit the cache: hits grow, and misses
--      stay at one per distinct query.
--   2. Cache-disabled mode (plexaridb.cypher_plan_cache_size = 0)
--      produces byte-identical results to cache-enabled mode.
--   3. A write that bumps cypher_schema_generation makes the next lookup
--      of an existing entry treat it as stale and count a stale eviction.
--   4. The Cypher plan cache and the Expand step's cache of prepared SPI
--      plans work together: a query that uses both returns the same rows
--      as with both off, and both caches count hits.
--   5. The api_evictions counter stays at zero in normal use.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ====================================================================
-- Setup: a small graph that every test below reads
-- ====================================================================
SELECT pdb_cypher('CREATE (a:CompTest601 {id: 1, name: "alice"})');
SELECT pdb_cypher('CREATE (b:CompTest601 {id: 2, name: "bob"})');
SELECT pdb_cypher('CREATE (c:CompTest601 {id: 3, name: "carol"})');
SELECT pdb_cypher('MATCH (a:CompTest601 {id: 1}), (b:CompTest601 {id: 2}) CREATE (a)-[:CT601_LINK]->(b)');
SELECT pdb_cypher('MATCH (a:CompTest601 {id: 1}), (c:CompTest601 {id: 3}) CREATE (a)-[:CT601_LINK]->(c)');

-- ====================================================================
-- Test 1: repeated identical queries hit the Cypher plan cache.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

-- Five identical calls: the first misses the empty cache, the rest hit.
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id');
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id');
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id');
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id');
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id');

-- Expect: hits >= 4 (one miss for first call, 4 hits for the rest).
SELECT
    ((s->>'hits')::int >= 4)            AS hits_advanced,
    ((s->>'misses')::int >= 1)          AS misses_at_least_one,
    ((s->>'entries')::int >= 1)         AS at_least_one_entry
FROM (SELECT pdb_cypher_cache_stats() AS s) t;

-- ====================================================================
-- Test 2: with the caches off, the results are identical.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_expand_cache_clear();

-- With the plan cache on, at its default size of 32.
SET plexaridb.cypher_plan_cache_size = 32;
SET plexaridb.expand_force_path = 'auto';
SELECT pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id ORDER BY b.id') AS cached;

-- With the plan cache off and the Expand step forced to build its SQL
-- with the values written in, so it uses no cached SPI plan.
SET plexaridb.cypher_plan_cache_size = 0;
SET plexaridb.expand_force_path = 'dynamic';
SELECT pdb_cypher('MATCH (a:CompTest601 {id: 1}) MATCH (a)-[:CT601_LINK]->(b) RETURN b.id ORDER BY b.id') AS uncached;

-- Reset both
RESET plexaridb.cypher_plan_cache_size;
RESET plexaridb.expand_force_path;

-- ====================================================================
-- Test 3: a schema generation change makes cached entries stale.
--
-- The Cypher plan cache stamps each entry with cypher_schema_generation.
-- Constraint DDL (CREATE or DROP CONSTRAINT) and writes that create or
-- delete nodes or add or remove labels bump the generation.  A lookup
-- that finds an entry with an older generation rejects it and counts a
-- stale eviction.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

-- Warm the cache
SELECT count(*) FROM pdb_cypher('MATCH (n:CompTest601) RETURN n.name ORDER BY n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:CompTest601) RETURN n.name ORDER BY n.id');

-- The counters before the write.
SELECT
    'before_ddl' AS stage,
    (s->>'hits')::int             AS hits,
    (s->>'misses')::int           AS misses,
    (s->>'stale_evictions')::int  AS stale_evictions,
    (s->>'entries')::int          AS entries
FROM (SELECT pdb_cypher_cache_stats() AS s) t;

-- A CREATE that adds a node bumps cypher_schema_generation, as any write
-- that creates or deletes nodes or changes labels does.
SELECT pdb_cypher('CREATE (d:CompTest601 {id: 4, name: "dave"})');

-- The same query as before misses: its entry is stale.
SELECT count(*) FROM pdb_cypher('MATCH (n:CompTest601) RETURN n.name ORDER BY n.id');

-- The counters after: stale_evictions has advanced by at least one.
SELECT
    'after_ddl' AS stage,
    (s->>'hits')::int             AS hits,
    (s->>'misses')::int           AS misses,
    ((s->>'stale_evictions')::int >= 1) AS stale_evictions_advanced
FROM (SELECT pdb_cypher_cache_stats() AS s) t;

-- ====================================================================
-- Test 4: the Cypher plan cache and the Expand SQL plan cache together.
--
-- An undirected Expand from many source nodes uses:
--   - the Cypher plan cache, which keeps the planned tree after the
--     first call;
--   - the Expand step's cache of prepared SPI plans, which this shape
--     can use: it is undirected, has no closure and pushes no WHERE.
-- Both caches count hits on the repeated calls, and the rows match those
-- with both caches off.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_expand_cache_clear();

-- Three identical calls: both caches fill on the first and hit on the
-- second and third.
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601) MATCH (a)-[:CT601_LINK]-(b:CompTest601) RETURN a.id, b.id ORDER BY a.id, b.id');
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601) MATCH (a)-[:CT601_LINK]-(b:CompTest601) RETURN a.id, b.id ORDER BY a.id, b.id');
SELECT count(*) FROM pdb_cypher('MATCH (a:CompTest601) MATCH (a)-[:CT601_LINK]-(b:CompTest601) RETURN a.id, b.id ORDER BY a.id, b.id');

-- Both caches show hits.
SELECT
    'cypher_plan_cache' AS layer,
    ((s->>'hits')::int >= 2)   AS hits_advanced,
    (s->>'entries')::int       AS entries
FROM (SELECT pdb_cypher_cache_stats() AS s) t;

SELECT
    'expand_spi_cache' AS layer,
    ((s->>'hits')::int >= 2)   AS hits_advanced,
    (s->>'entries')::int       AS entries
FROM (SELECT pdb_expand_cache_stats() AS s) t;

-- The same query with both caches off returns the same rows.
SET plexaridb.cypher_plan_cache_size = 0;
SET plexaridb.expand_force_path = 'dynamic';
SELECT pdb_cypher('MATCH (a:CompTest601) MATCH (a)-[:CT601_LINK]-(b:CompTest601) RETURN a.id, b.id ORDER BY a.id, b.id') AS uncached_path;
RESET plexaridb.cypher_plan_cache_size;
RESET plexaridb.expand_force_path;

-- ====================================================================
-- Test 5: the cache's API version stamp.
--
-- pdb_cypher_cache_stats() reports api_evictions, the count of entries
-- rejected because their api_version stamp differs from the compiled
-- CYPHER_PLAN_CACHE_API_VERSION, which changes when cached operator trees
-- become incompatible with the code.
--
-- The test checks that the field exists and stays zero after a normal
-- cache fill, since every entry is stamped with the running version.  A
-- mismatch can only be made by changing the constant and recompiling, so
-- a SQL test cannot reach that path; an entry stamped wrongly (an
-- uninitialized api_version, say) would show here as a nonzero count.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

-- Fill the cache with repeated calls, so a wrong stamp would show in
-- api_evictions.
SELECT count(*) FROM pdb_cypher('MATCH (n:CompTest601) RETURN n.id ORDER BY n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:CompTest601) RETURN n.id ORDER BY n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:CompTest601) RETURN n.id ORDER BY n.id');

SELECT
    (s ? 'api_evictions')                AS field_exposed,
    (s->>'api_evictions')::int           AS api_evictions,
    ((s->>'hits')::int >= 2)             AS cache_still_works
FROM (SELECT pdb_cypher_cache_stats() AS s) t;

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['CompTest601']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['CompTest601'];
SELECT pdb_cypher_cache_clear();
SELECT pdb_expand_cache_clear();
