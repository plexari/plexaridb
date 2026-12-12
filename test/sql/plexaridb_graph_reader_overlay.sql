-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The overlay graph reader, checked against the other readers while the
-- delta holds an edge the base does not.
--
-- The overlay reader returns a node's neighbors from the graph store's
-- base plus the edges written since the base was built.  Cypher's Expand
-- uses it under plexaridb.expand_use_graph_reader = 'auto' when the delta
-- holds changes and Expand's own store read cannot answer; with the
-- setting at 'off' (the default) or 'csr', Expand answers the same
-- request another way.  The reader may change how rows are read, never
-- which rows come back.
--
-- The test:
--   1. Builds the store with three edges out of p1.
--   2. Adds a fourth edge p1 -> p5 after the build, so it is in the delta.
--   3. Calls the readers directly: the overlay reader returns all four
--      neighbors, the same set as the heap reader's SELECT, while the
--      base-only reader returns three.
--   4. Runs Expands from p1 with the setting at 'off', 'csr' and 'auto',
--      and checks that all three return the same rows.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ====================================================================
-- Setup: four nodes and three edges out of p1.  The store is built before
-- the fourth edge is added, so that edge is in the delta.
-- ====================================================================
SELECT pdb_cypher('CREATE (n:M3Overlay {name:''p1''})');
SELECT pdb_cypher('CREATE (n:M3Overlay {name:''p2''})');
SELECT pdb_cypher('CREATE (n:M3Overlay {name:''p3''})');
SELECT pdb_cypher('CREATE (n:M3Overlay {name:''p4''})');
SELECT pdb_cypher('MATCH (a:M3Overlay {name:''p1''}), (b:M3Overlay {name:''p2''}) CREATE (a)-[:M3O_LINK]->(b)');
SELECT pdb_cypher('MATCH (a:M3Overlay {name:''p1''}), (c:M3Overlay {name:''p3''}) CREATE (a)-[:M3O_LINK]->(c)');
SELECT pdb_cypher('MATCH (a:M3Overlay {name:''p1''}), (d:M3Overlay {name:''p4''}) CREATE (a)-[:M3O_LINK]->(d)');

-- Build the store now, while it holds three edges.
SELECT public.test_store_build() AS build_ok_3edges;

-- Add p5 and the edge p1 -> p5 after the build, so the edge is one the
-- base does not hold and the overlay reader must add.
SELECT pdb_cypher('CREATE (n:M3Overlay {name:''p5''})');
SELECT pdb_cypher('MATCH (a:M3Overlay {name:''p1''}), (e:M3Overlay {name:''p5''}) CREATE (a)-[:M3O_LINK]->(e)');

-- The CREATE above is a write through the topology's access method, so
-- it is in the delta already, which is the precondition for the overlay
-- path.  Adding the edge to the delta by hand as well would make a second,
-- phantom edge, since the store is the table's only copy.

-- Confirm the delta is not empty, the condition for the overlay path.
SELECT (delta_pending > 0) AS delta_non_empty
FROM (SELECT (string_to_array(
                  substring(pdb_graph_store_info() FROM 'delta_pending=([0-9]+)'),
                  ',')::bigint[])[1] AS delta_pending) s;

-- Capture p1's id for the direct reader tests.
WITH ids AS (
    SELECT properties->>'name' AS k, node_id
    FROM pdb_nodes
    WHERE node_labels && ARRAY['M3Overlay']
)
SELECT
    (SELECT node_id FROM ids WHERE k = 'p1') AS p1_id
\gset

-- ====================================================================
-- 1. The overlay reader, called directly, returns all four edges: three
--    from the base and one from the delta, each once.
-- ====================================================================
SELECT count(*) AS overlay_neighbor_count
FROM pdb_graph_reader_test_overlay(:p1_id, 'M3O_LINK');

-- The overlay reader returns the same neighbors as the heap reader's
-- SELECT, which sees all four.
SELECT
    (SELECT array_agg(neighbor ORDER BY neighbor)
     FROM pdb_graph_reader_test_heap(:p1_id, 'M3O_LINK'))
    IS NOT DISTINCT FROM
    (SELECT array_agg(neighbor ORDER BY neighbor)
     FROM pdb_graph_reader_test_overlay(:p1_id, 'M3O_LINK'))
    AS overlay_matches_heap;

-- The base-only reader misses the new edge (three, not four), so the
-- fourth neighbor above came from the overlay reader's delta read.
SELECT count(*) AS csr_alone_count
FROM pdb_graph_reader_test_csr(:p1_id, 'M3O_LINK');

-- ====================================================================
-- 2. A helper that runs one Cypher query with the setting at 'off',
-- 'csr' and 'auto' and returns whether all three gave the same rows.
-- ====================================================================
CREATE OR REPLACE FUNCTION m3o_diff(query TEXT) RETURNS BOOLEAN
LANGUAGE plpgsql AS $$
DECLARE
    off_ids    BIGINT[];
    csr_ids    BIGINT[];
    auto_ids   BIGINT[];
BEGIN
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'off', false);
    SELECT array_agg((r->>'b._id')::bigint ORDER BY (r->>'b._id')::bigint)
    INTO off_ids FROM pdb_cypher(query) AS r;

    PERFORM set_config('plexaridb.expand_use_graph_reader', 'csr', false);
    SELECT array_agg((r->>'b._id')::bigint ORDER BY (r->>'b._id')::bigint)
    INTO csr_ids FROM pdb_cypher(query) AS r;

    PERFORM set_config('plexaridb.expand_use_graph_reader', 'auto', false);
    SELECT array_agg((r->>'b._id')::bigint ORDER BY (r->>'b._id')::bigint)
    INTO auto_ids FROM pdb_cypher(query) AS r;

    PERFORM set_config('plexaridb.expand_use_graph_reader', 'off', false);

    RETURN off_ids IS NOT DISTINCT FROM csr_ids
       AND off_ids IS NOT DISTINCT FROM auto_ids;
END
$$;

-- ====================================================================
-- 3. An outgoing Expand from one node while the delta is not empty:
--    all three settings return the same four neighbors.
-- ====================================================================
SELECT m3o_diff(
    'MATCH (a:M3Overlay {name:''p1''})-[:M3O_LINK]->(b) RETURN b._id'
) AS m3o_link_agrees;

-- ====================================================================
-- 4. The same Expand with no relationship type agrees too.
-- ====================================================================
SELECT m3o_diff(
    'MATCH (a:M3Overlay {name:''p1''})-->(b) RETURN b._id'
) AS m3o_wildcard_agrees;

-- ====================================================================
-- 5. p2 has no outgoing M3O_LINK edges, so every setting returns zero
--    rows.
-- ====================================================================
SELECT m3o_diff(
    'MATCH (a:M3Overlay {name:''p2''})-[:M3O_LINK]->(b) RETURN b._id'
) AS m3o_empty_agrees;

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m3o_diff(TEXT);
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['M3Overlay']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M3Overlay'];
