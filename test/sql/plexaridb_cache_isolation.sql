-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The Cypher plan cache must not change what a statement sees: a cached
-- plan runs afresh each time, so it sees every write made before it.
-- Covers: cache hit and miss in EXPLAIN, reading the session's own writes
--        through a cached plan, a cached write statement, the cache
--        statistics, parameters, and aliases in the cache key.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: replaces the estimated row counts in Cypher EXPLAIN output with N,
-- so the output does not depend on table statistics.
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- ====================================================================
-- Setup: clear cache and create test data
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('CREATE (n:CacheTest296 {name: "seed_node", val: 1})');

-- ====================================================================
-- Test 1: First query is cache miss, second is cache hit
-- ====================================================================
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN n.name AS name');
-- Second execution should hit cache
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN n.name AS name');

-- ====================================================================
-- Test 2: EXPLAIN shows cache hit/miss status
-- ====================================================================
SELECT pdb_cypher_cache_clear();
-- First run = miss
SELECT _test_cypher_explain('EXPLAIN MATCH (n:CacheTest296) RETURN n.name');
-- Second run = hit
SELECT _test_cypher_explain('EXPLAIN MATCH (n:CacheTest296) RETURN n.name');

-- ====================================================================
-- Test 3: Read-your-writes isolation within single session
-- Write data, then read it with the SAME cached query.
-- The cached plan must execute fresh and see the new data.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
-- Prime the cache with a read
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN n.name AS name ORDER BY n.name');
-- Write new data
SELECT pdb_cypher('CREATE (n:CacheTest296 {name: "added_node_1", val: 2})');
-- Same query (cache hit) must see the new node
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN n.name AS name ORDER BY n.name');

-- ====================================================================
-- Test 4: Write-read-write-read cycle with cached plan
-- ====================================================================
SELECT pdb_cypher('CREATE (n:CacheTest296 {name: "added_node_2", val: 3})');
-- Must see all 3 nodes
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN count(n) AS cnt');

-- ====================================================================
-- Test 5: DELETE + cached read must see deletion
-- ====================================================================
SELECT pdb_cypher('MATCH (n:CacheTest296 {name: "added_node_2"}) DELETE n');
-- Must see only 2 nodes now
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN count(n) AS cnt');

-- ====================================================================
-- Test 6: SET property + cached read must see update
-- ====================================================================
SELECT pdb_cypher('MATCH (n:CacheTest296 {name: "seed_node"}) SET n.val = 99');
-- Must see updated value
SELECT pdb_cypher('MATCH (n:CacheTest296 {name: "seed_node"}) RETURN n.val AS val');

-- ====================================================================
-- Test 7: Write query caching — cached CREATE must actually create
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('CREATE (n:CacheTest296 {name: "batch_1"})');
-- Second call with same CREATE (cache hit) must create another node
SELECT pdb_cypher('CREATE (n:CacheTest296 {name: "batch_1"})');
-- Must see 2 nodes with name "batch_1"
SELECT pdb_cypher('MATCH (n:CacheTest296 {name: "batch_1"}) RETURN count(n) AS cnt');

-- ====================================================================
-- Test 8: Cache clear resets all stats
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher_cache_stats();

-- ====================================================================
-- Test 9: Parameterized queries — different params, same cached plan
-- ====================================================================
SELECT pdb_cypher('MATCH (n:CacheTest296) WHERE n.name = $name RETURN n.val AS val',
                  '{"name": "seed_node"}'::jsonb);
SELECT pdb_cypher('MATCH (n:CacheTest296) WHERE n.name = $name RETURN n.val AS val',
                  '{"name": "added_node_1"}'::jsonb);

-- ====================================================================
-- Cleanup
-- ====================================================================
SELECT pdb_cypher('MATCH (n:CacheTest296) DELETE n');
SELECT pdb_cypher('MATCH (n:CacheTest296) RETURN count(n) AS cnt');

-- ====================================================================
-- Alias-only differences must not share a cached plan.  A shared plan
-- returns the first-seen alias as the JSONB output key for both.
-- ====================================================================
SELECT pdb_cypher('CREATE (:CacheAliasT), (:CacheAliasT)');
SELECT pdb_cypher('MATCH (n:CacheAliasT) RETURN count(n) AS first_alias');
SELECT pdb_cypher('MATCH (n:CacheAliasT) RETURN count(n) AS second_alias');
SELECT pdb_cypher('MATCH (n:CacheAliasT) DELETE n');
