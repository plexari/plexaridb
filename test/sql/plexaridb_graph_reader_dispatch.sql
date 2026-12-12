-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher Expand through the GraphReader interface, against the Expand's
-- own read of the store.
--
-- With plexaridb.expand_use_graph_reader = 'csr' an Expand reads neighbors
-- through graph_reader_csr; with 'off' (the default) it reads them inline
-- through GAI (graph adjacency index).  The two give the same rows.
--
-- The setting changes only the shapes that the inline GAI read takes (the
-- can_use_gai check); every other shape, and every query with the setting
-- 'off', is unaffected.
--
-- Each query runs twice, once per setting, and the two sorted lists of
-- destination ids are compared, so the test does not depend on which ids
-- the setup's nodes drew.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ====================================================================
-- Setup: small graph with multiple edge types and directions.
-- ====================================================================
SELECT pdb_cypher('CREATE (n:RDispatch2 {id: 1})');
SELECT pdb_cypher('CREATE (n:RDispatch2 {id: 2})');
SELECT pdb_cypher('CREATE (n:RDispatch2 {id: 3})');
SELECT pdb_cypher('CREATE (n:RDispatch2 {id: 4})');   -- isolated node
SELECT pdb_cypher('MATCH (a:RDispatch2 {id: 1}), (b:RDispatch2 {id: 2}) CREATE (a)-[:RD2_LIKES]->(b)');
SELECT pdb_cypher('MATCH (a:RDispatch2 {id: 1}), (c:RDispatch2 {id: 3}) CREATE (a)-[:RD2_LIKES]->(c)');
SELECT pdb_cypher('MATCH (a:RDispatch2 {id: 1}), (b:RDispatch2 {id: 2}) CREATE (a)-[:RD2_FOLLOWS]->(b)');
SELECT pdb_cypher('MATCH (b:RDispatch2 {id: 2}), (c:RDispatch2 {id: 3}) CREATE (b)-[:RD2_LIKES]->(c)');

SELECT public.test_store_build();

-- ====================================================================
-- rdispatch_diff runs a Cypher query twice, inline and through the reader,
-- and returns true when the sorted destination ids agree.
-- ====================================================================
CREATE OR REPLACE FUNCTION rdispatch_diff(query TEXT) RETURNS BOOLEAN
LANGUAGE plpgsql AS $$
DECLARE
    inline_ids   BIGINT[];
    reader_ids   BIGINT[];
BEGIN
    -- The inline read
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'off', false);
    SELECT array_agg((r->>'b._id')::bigint ORDER BY (r->>'b._id')::bigint)
    INTO inline_ids
    FROM pdb_cypher(query) AS r;

    -- The GraphReader read
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'csr', false);
    SELECT array_agg((r->>'b._id')::bigint ORDER BY (r->>'b._id')::bigint)
    INTO reader_ids
    FROM pdb_cypher(query) AS r;

    -- Reset
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'off', false);

    -- Both NULL (zero rows) is agreement; otherwise equality
    RETURN inline_ids IS NOT DISTINCT FROM reader_ids;
END
$$;

-- ====================================================================
-- 1. Single-source RIGHT-direction Expand.
-- ====================================================================
SELECT rdispatch_diff(
    'MATCH (a:RDispatch2 {id: 1})-[:RD2_LIKES]->(b) RETURN b._id'
) AS right_likes_agrees;

-- ====================================================================
-- 2. Single-source LEFT-direction Expand (incoming).
-- ====================================================================
SELECT rdispatch_diff(
    'MATCH (a:RDispatch2 {id: 2})<-[:RD2_LIKES]-(b) RETURN b._id'
) AS left_likes_agrees;

-- ====================================================================
-- 3. Wildcard edge type — should enumerate both LIKES and FOLLOWS.
-- ====================================================================
SELECT rdispatch_diff(
    'MATCH (a:RDispatch2 {id: 1})-->(b) RETURN b._id'
) AS wildcard_agrees;

-- ====================================================================
-- 4. Isolated source — both modes return 0 rows.
-- ====================================================================
SELECT rdispatch_diff(
    'MATCH (a:RDispatch2 {id: 4})-[:RD2_LIKES]->(b) RETURN b._id'
) AS isolated_agrees;

-- ====================================================================
-- 5. Different edge type filter.
-- ====================================================================
SELECT rdispatch_diff(
    'MATCH (a:RDispatch2 {id: 1})-[:RD2_FOLLOWS]->(b) RETURN b._id'
) AS follows_agrees;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION rdispatch_diff(TEXT);
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['RDispatch2']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['RDispatch2'];
