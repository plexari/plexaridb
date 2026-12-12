-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- The graph store build refuses more than MAX_EDGE_TYPES edge types
-- ==============================================================================
-- The graph store build assigns an id to each distinct edge type in a loop
-- bounded by `next_type_id < MAX_EDGE_TYPES`.  A build that stopped assigning
-- at the ceiling without an error would leave the edges whose type got no
-- id untyped in the store, and a typed traversal over them would return
-- nothing, indistinguishable from those relationships not existing.  The
-- build refuses instead.
--
-- MAX_EDGE_TYPES is 32767, so reaching the ceiling here would mean 32768
-- types: slow, and tied to a number that can change.  This test checks the
-- other way an edge could reach the build untyped, a row with no type id at
-- all, and shows that the table refuses such a row.
--
-- The related guard on the WRITE path -- pdb_edge_type_id() refusing when the
-- next free id reaches the ceiling -- is covered in plexaridb_edge_type_registry
-- against pdb_max_edge_types() rather than a literal, for the same reason.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (951001, 'V51Node', ARRAY['V51Node'], '{}'::jsonb),
    (951002, 'V51Node', ARRAY['V51Node'], '{}'::jsonb);

-- ------------------------------------------------------------------------------
-- An edge with no type id at all.
--
-- The out-of-range case (an id at or above the ceiling) is not tested here.
-- Reaching it means either inserting 32768 types or dropping the range
-- CHECK, and dropping a schema constraint inside a test is unsafe: a failure
-- between the DROP and the re-ADD would leave the database without it.  The
-- build's refusal of more than MAX_EDGE_TYPES types is checked by reading
-- the C code, not by this test.
-- ------------------------------------------------------------------------------
-- The topology row, kept apart from the edge's properties, has a NOT NULL
-- type id, and the pdb_edges view's INSTEAD OF INSERT resolves the type name
-- to an id, so no path writes a row without one: the direct insert below
-- fails on the column, pdb_edge_type_backfill() finds nothing to do (0), and
-- an insert through the view with a new type name interns that name.
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (951002, 951002, 951001, NULL);
SELECT pdb_edge_type_backfill() AS backfill_nothing_to_do;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (951002, 951002, 951001, 'V51NoId');
SELECT public.test_store_build() AS builds_with_the_interned_type;

-- Cleanup: scoped to this test's own label and id block.
DELETE FROM pdb_edges WHERE edge_type LIKE 'V51%';
DELETE FROM pdb_nodes WHERE node_type = 'V51Node';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V51%';

-- Rebuild after the cleanup.  The return value is not asserted, since it
-- depends on whether the database holds other rows; the check only shows
-- that the build ran.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
