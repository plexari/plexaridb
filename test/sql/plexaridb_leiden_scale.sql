-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- pdb_leiden_communities — every phase is linear in nodes plus edges
--
-- Two loops in leiden.c (the dendrogram's member collection and the
-- refinement's community bucketing) group nodes by community with a
-- counting sort.  A loop that scans every node once per community is
-- quadratic on a graph whose community count is a large fraction of its
-- node count.
--
-- The graph below is 80,000 nodes in 20,000 disjoint 4-cliques, so the
-- local-move phase finds about 20,000 communities: per-community loops
-- would cost 20,000 x 80,000 comparisons each, twice per iteration, while
-- the counting sort costs one pass.  The statement timeout is the
-- assertion: a quadratic loop in either place fails this test.
--
-- The graph lives inside one transaction that is rolled back: a DELETE
-- of this many rows runs every per-row maintenance trigger, which is slow
-- at this size, while a rollback discards the rows and the store's staged
-- changes
-- (gs_xact_callback, XACT_EVENT_ABORT) at no cost.  The projection is not
-- transactional and is dropped before the rollback.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_mem_project_list() WHERE projection_name='lsc_test') THEN
        PERFORM pdb_mem_project_drop('lsc_test');
    END IF;
END $$;

BEGIN;

-- 80,000 nodes: node 958000000 + i belongs to clique i / 4.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 958000000 + i, 'Lsc', ARRAY['Lsc'], '{}'::jsonb
FROM generate_series(0, 79999) i;
-- The edge insert's scope trigger joins the new rows against
-- pdb_node_graphs twice.  Planned on statistics that say the membership
-- table is nearly empty, that join can rebuild its hash side for every
-- outer row; statistics gathered inside the transaction see the 80,000
-- rows.
ANALYZE pdb_nodes;
ANALYZE pdb_node_graphs;

-- Each node links to the next member of its clique (a 4-cycle) and to
-- the member after that, so every clique is complete (6 edges, each
-- written once, undirected in the projection).
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 958000000 + i * 2 + e,
       958000000 + i,
       958000000 + (i / 4) * 4 + ((i % 4) + e + 1) % 4,
       'LscE'
FROM generate_series(0, 79999) i, generate_series(0, 1) e
WHERE (i % 4) + e + 1 < 4 OR e = 0;

SELECT pdb_mem_project('lsc_test',
    '{"node_types":"Lsc","edge_types":"LscE"}'::jsonb) IS NOT NULL AS projected;

-- The assertion: five seconds leaves the linear algorithm a wide margin
-- on a slow machine, while quadratic loops (3.2 billion comparisons per
-- iteration on this graph) do not finish inside it.
SET LOCAL statement_timeout = '5s';
SET LOCAL plexaridb.leiden_parallel_workers = 0;
SELECT COUNT(*) = 80000 AS assigns_all_nodes,
       COUNT(DISTINCT node_id) = 80000 AS unique_node_ids,
       COUNT(DISTINCT community_id) BETWEEN 16000 AND 24000 AS clique_scale_communities
FROM pdb_leiden_communities('lsc_test', 1.0::real, 0.01::real, 10);
-- Cleanup: the projection by hand, the rows by rollback.
SELECT pdb_mem_project_drop('lsc_test') IS NOT NULL AS dropped;
ROLLBACK;
SELECT count(*) AS rows_left FROM pdb_nodes WHERE node_type = 'Lsc';
RESET client_min_messages;
