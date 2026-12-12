-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- GraphView over a named graph projection
--
-- GraphView is the C interface graph algorithms read a graph through:
-- they call graphview_node_count and graphview_get_neighbors whatever
-- backs the handle.  This test opens one over a projection built by
-- pdb_mem_project (a named subgraph kept in its own CSR, compressed
-- sparse row, file) and checks its node count and neighbors, and that the
-- handle reports the projection missing before it is built and after it
-- is dropped.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;

-- Scoped cleanup
DELETE FROM pdb_edges WHERE edge_id BETWEEN 950000 AND 950099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 950000 AND 950099;

RESET client_min_messages;

-- Setup: 4 nodes, 4 directed edges
--   1 -> 2, 2 -> 3, 3 -> 4, 1 -> 3
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (950001, 'GVProj', ARRAY['GVProj']),
    (950002, 'GVProj', ARRAY['GVProj']),
    (950003, 'GVProj', ARRAY['GVProj']),
    (950004, 'GVProj', ARRAY['GVProj']);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (950001, 950001, 950002, 'GVProj_E'),
    (950002, 950002, 950003, 'GVProj_E'),
    (950003, 950003, 950004, 'GVProj_E'),
    (950004, 950001, 950003, 'GVProj_E');

-- ----------------------------------------------------------------------------
-- TEST 1: Projection doesn't exist before creation — view returns -1
-- ----------------------------------------------------------------------------

SELECT 'TEST 1: missing projection returns -1' AS test;
SELECT pdb_graphview_projection_node_count('gv_test') AS expect_neg_one;

-- ----------------------------------------------------------------------------
-- TEST 2: Create projection, then query through GraphView
-- ----------------------------------------------------------------------------

SELECT 'TEST 2: create projection' AS test;
SELECT (pdb_mem_project('gv_test', '{"node_types":"GVProj","edge_types":"GVProj_E"}'::jsonb)
        ->>'node_count')::int AS proj_node_count;

-- GraphView reports the same node count as the underlying projection
SELECT 'TEST 2: GraphView node_count matches' AS test;
SELECT pdb_graphview_projection_node_count('gv_test') AS gv_node_count;
-- Contract: 4

-- ----------------------------------------------------------------------------
-- TEST 3: GraphView neighbor lookup works
-- ----------------------------------------------------------------------------

SELECT 'TEST 3: node 950001 has 2 outgoing neighbors (950002, 950003)' AS test;
SELECT pdb_graphview_projection_neighbor_count('gv_test', 950001) AS nbr_count_950001;
-- Contract: 2

SELECT 'TEST 3: node 950003 has 1 outgoing neighbor (950004)' AS test;
SELECT pdb_graphview_projection_neighbor_count('gv_test', 950003) AS nbr_count_950003;
-- Contract: 1

SELECT 'TEST 3: node 950004 has 0 outgoing neighbors (sink)' AS test;
SELECT pdb_graphview_projection_neighbor_count('gv_test', 950004) AS nbr_count_950004;
-- Contract: 0

SELECT 'TEST 3: unknown node returns 0' AS test;
SELECT pdb_graphview_projection_neighbor_count('gv_test', 999999) AS nbr_count_unknown;
-- Contract: 0

-- ----------------------------------------------------------------------------
-- TEST 4: Drop projection, view stops working
-- ----------------------------------------------------------------------------

SELECT pdb_mem_project_drop('gv_test') AS drop_result;

SELECT 'TEST 4: after drop, view returns -1' AS test;
SELECT pdb_graphview_projection_node_count('gv_test') AS expect_neg_one;

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------

SET client_min_messages TO warning;

DELETE FROM pdb_edges WHERE edge_id BETWEEN 950000 AND 950099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 950000 AND 950099;
