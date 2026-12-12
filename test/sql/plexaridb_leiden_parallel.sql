-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- pdb_leiden_communities — the setting for parallel local-move workers
--
-- Verifies that plexaridb.leiden_parallel_workers produces valid output
-- across worker settings: every run returns a partition that covers all
-- nodes exactly once.  The parallel path uses atomic updates on community
-- state with non-deterministic ordering across threads, so the community
-- *count* varies run-to-run (Leiden is order-sensitive); the test asserts
-- structural properties (every node assigned once, more than one
-- community) rather than an exact community count.
--
-- Built on a moderate (~1500-node) graph because the parallel path only
-- engages when the per-pass queue is >= 1000 nodes.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;

-- Scoped cleanup.  The label LpT is this test's own, so no other data is
-- touched.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_mem_project_list() WHERE projection_name='lpt_test') THEN
        PERFORM pdb_mem_project_drop('lpt_test');
    END IF;
END $$;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 955000 AND 970000;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 955000 AND 957000;

RESET client_min_messages;

-- Seed a 1500-node graph with planted-community structure: 10 clusters of
-- 150 nodes each, with ~5 intra-cluster edges per node and 750 noise
-- edges across clusters.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 955000 + i, 'LpT', ARRAY['LpT'], '{}'::jsonb
FROM generate_series(0, 1499) i;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 955000 + (i * 5 + e),
       955000 + i,
       955000 + ((i / 150) * 150 + ((i + e * 17) % 150)),
       'LpTE'
FROM generate_series(0, 1499) i, generate_series(1, 5) e
WHERE 955000 + i <> 955000 + ((i / 150) * 150 + ((i + e * 17) % 150));

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 965000 + i,
       955000 + i,
       955000 + ((i + 537) % 1500),
       'LpTE'
FROM generate_series(0, 749) i
WHERE 955000 + i <> 955000 + ((i + 537) % 1500);

SELECT pdb_mem_project('lpt_test',
    '{"node_types":"LpT","edge_types":"LpTE"}'::jsonb) IS NOT NULL AS projected;

-- ----------------------------------------------------------------------------
-- TEST 1: serial baseline — exact partition: 1500 distinct node_id rows.
--         (Serial mode is deterministic given fixed srandom(97) seed.)
-- ----------------------------------------------------------------------------
SET plexaridb.leiden_parallel_workers = 0;
SELECT COUNT(*) = 1500 AS serial_assigns_all_nodes,
       COUNT(DISTINCT node_id) = 1500 AS serial_unique_node_ids,
       COUNT(DISTINCT community_id) > 1 AS serial_more_than_one_community
FROM pdb_leiden_communities('lpt_test', 1.0::real, 0.01::real, 10);

-- ----------------------------------------------------------------------------
-- TEST 2: parallel workers — same structural invariants must hold across
--         worker counts even though exact community count is variable.
--         (The parallel mode with atomic updates is non-deterministic; the
--         test asserts that the output is still a valid partition.)
-- ----------------------------------------------------------------------------
SET plexaridb.leiden_parallel_workers = 2;
SELECT COUNT(*) = 1500 AS p2_assigns_all_nodes,
       COUNT(DISTINCT node_id) = 1500 AS p2_unique_node_ids,
       COUNT(DISTINCT community_id) > 1 AS p2_more_than_one_community
FROM pdb_leiden_communities('lpt_test', 1.0::real, 0.01::real, 10);

SET plexaridb.leiden_parallel_workers = 4;
SELECT COUNT(*) = 1500 AS p4_assigns_all_nodes,
       COUNT(DISTINCT node_id) = 1500 AS p4_unique_node_ids,
       COUNT(DISTINCT community_id) > 1 AS p4_more_than_one_community
FROM pdb_leiden_communities('lpt_test', 1.0::real, 0.01::real, 10);

SET plexaridb.leiden_parallel_workers = 8;
SELECT COUNT(*) = 1500 AS p8_assigns_all_nodes,
       COUNT(DISTINCT node_id) = 1500 AS p8_unique_node_ids,
       COUNT(DISTINCT community_id) > 1 AS p8_more_than_one_community
FROM pdb_leiden_communities('lpt_test', 1.0::real, 0.01::real, 10);

-- ----------------------------------------------------------------------------
-- TEST 3: the setting accepts its lowest value and 32, and RESET restores
--         the default.
-- ----------------------------------------------------------------------------
SET plexaridb.leiden_parallel_workers = 0;
SHOW plexaridb.leiden_parallel_workers;
SET plexaridb.leiden_parallel_workers = 32;
SHOW plexaridb.leiden_parallel_workers;
RESET plexaridb.leiden_parallel_workers;
SHOW plexaridb.leiden_parallel_workers;

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
SELECT pdb_mem_project_drop('lpt_test') IS NOT NULL AS dropped;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 955000 AND 970000;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 955000 AND 957000;
