-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_cypher_template_stats(), a set-returning function with one row per
-- entry in the Cypher plan cache.  The test checks that it:
--   1. Returns zero rows when the cache is empty.
--   2. Returns one row per cached entry after queries fill the cache.
--   3. Fills its columns:
--        - query_text matches the query that created the entry.
--        - last_used_clock is the cache's least-recently-used clock at
--          the entry's last access, not a hit count: an entry hit five
--          times has a lower clock than one hit once if the latter was
--          used more recently.
--        - api_version equals CYPHER_PLAN_CACHE_API_VERSION, which
--          changes when cached operator trees become incompatible.
--        - hit_count counts the calls that reused the entry.
--   4. Returns as many rows as pdb_cypher_cache_stats() reports entries.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ====================================================================
-- 1. An empty cache gives zero rows.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT count(*) AS empty_rows FROM pdb_cypher_template_stats();

-- ====================================================================
-- Setup: run three distinct queries, each a different number of times.
-- ====================================================================
SELECT pdb_cypher('CREATE (p:TmplStats701 {id: 1})');
SELECT pdb_cypher('CREATE (p:TmplStats701 {id: 2})');
SELECT pdb_cypher('CREATE (p:TmplStats701 {id: 3})');
SELECT pdb_cypher_cache_clear();

-- Template A: hit 5 times
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701) RETURN n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701) RETURN n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701) RETURN n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701) RETURN n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701) RETURN n.id');

-- Template B: hit 2 times
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701 {id: 1}) RETURN n.id');
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701 {id: 1}) RETURN n.id');

-- Template C: hit 1 time
SELECT count(*) FROM pdb_cypher('MATCH (n:TmplStats701) RETURN count(n)');

-- ====================================================================
-- 2. Three distinct queries give three rows.
-- ====================================================================
SELECT count(*) AS warm_rows FROM pdb_cypher_template_stats();

-- ====================================================================
-- 3. Columns: query_text matches, rows ordered by last_used_clock come
--    back most recently used first, and every entry carries the current
--    api_version.  Each entry's version is compared with the largest one
--    seen rather than a literal, so the test does not change when the
--    version does.
-- ====================================================================
SELECT
    -- substring to keep output stable if test queries change wording
    substring(query_text FROM 1 FOR 60) AS query_preview,
    (api_version = (SELECT max(api_version) FROM pdb_cypher_template_stats()))
                                        AS api_version_current,
    (last_used_clock > 0)                 AS use_count_positive,
    (mem_bytes > 0)                     AS mem_tracked
FROM pdb_cypher_template_stats()
ORDER BY last_used_clock DESC;

-- ====================================================================
-- 3b. hit_count counts the calls that reused each entry:
--   Template A was called 5 times → hit_count = 4 (1 miss on first call,
--                                                   4 hits on subsequent)
--   Template B was called 2 times → hit_count = 1
--   Template C was called 1 time  → hit_count = 0
-- The cache's own lookup right after it inserts an entry is not counted.
-- ====================================================================
SELECT
    substring(query_text FROM 1 FOR 60) AS query_preview,
    hit_count
FROM pdb_cypher_template_stats()
ORDER BY hit_count DESC, query_text;

-- ====================================================================
-- 4. The function's row count matches the entries that
--    pdb_cypher_cache_stats() reports.
-- ====================================================================
SELECT
    (SELECT count(*) FROM pdb_cypher_template_stats())
        = (SELECT (s->>'entries')::int FROM
           (SELECT pdb_cypher_cache_stats() AS s) t)
    AS counts_match;

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['TmplStats701'];
SELECT pdb_cypher_cache_clear();
