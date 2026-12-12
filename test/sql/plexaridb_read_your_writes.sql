-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- A writing transaction sees its own uncommitted edges on the CSR
-- (compressed sparse row) fast path
-- ==============================================================================
-- Changes are published to the delta at PRE_COMMIT: they are staged in
-- backend-local memory (gs_staged) and reach the shared slot only when the
-- transaction commits, so no other session ever sees an edge that was
-- rolled back.  The writer's own view must still include its staged,
-- uncommitted changes; a read that ignored gs_staged would make
--
--     BEGIN; INSERT edge; SELECT pdb_graph_store_bfs(...)
--
-- return reach 2 where 3 is correct.  Cypher's fast paths would not be
-- exposed to this: their checks fall back to SQL, and the heap always
-- shows a transaction its own rows.
--
-- The guard is at two levels.  gs_delta_snapshot appends the backend's staged
-- tail to every delta merge, and graph_store_delta_count() includes it -- so
-- every "may the CSR alone serve this query" gate (Cypher's, BFS's
-- delta_empty) answers correctly inside a writing transaction, without
-- each check having to look at the staged changes itself.
--
-- Other backends' staged entries remain invisible by design: they are
-- uncommitted, and showing them would expose edges that may roll back.
-- The isolation specs delta_rollback_phantom.spec and
-- tam_snapshot_stability.spec check that across sessions.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- V86 label and the 986xxx id block are this test's own.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 986000+g, 'V86Node', ARRAY['V86Node'], '{}'::jsonb
FROM generate_series(1, 10) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (986001, 986001, 986002, 'V86Knows');

SET client_min_messages = warning;
SELECT public.test_store_build() AS built;
SET client_min_messages = notice;

-- Baseline: one committed neighbour, reach = self + 1.
SELECT array_length(pdb_graph_store_bfs(986001, 1), 1) AS reach_baseline;

-- ------------------------------------------------------------------------------
-- Inside a writing transaction: the new edge is visible to the writer's own
-- CSR reads BEFORE commit, so the reach is 3, not 2.
-- ------------------------------------------------------------------------------
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (986050, 'V86Node', ARRAY['V86Node'], '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (986050, 986001, 986050, 'V86Knows');

SELECT array_length(pdb_graph_store_bfs(986001, 1), 1) AS reach_own_write;

ROLLBACK;

-- ------------------------------------------------------------------------------
-- After ROLLBACK the staged entries are discarded with the transaction:
-- reach returns to baseline within the same session.
-- ------------------------------------------------------------------------------
SELECT array_length(pdb_graph_store_bfs(986001, 1), 1) AS reach_after_rollback;

-- Cleanup: scoped to this test's own label and id block.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V86Knows';
DELETE FROM pdb_nodes WHERE node_type = 'V86Node';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V86%';
SET client_min_messages = notice;

-- Rebuild so the store holds no rows of this test.  The return value is
-- not asserted: it is false on an otherwise-empty database and true when
-- other rows are present, so asserting it would tie the answer to what
-- else the database holds.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
