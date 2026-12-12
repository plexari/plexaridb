-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- The graph store's WAL resource manager is registered
-- ==============================================================================
-- The graph store holds the edge topology, and no heap table holds a
-- second copy, so every change published to the delta is written to WAL
-- through a custom resource manager: until the next build, the store's
-- journal and its WAL records are the only copy of a write, and redo
-- appends each record to the journal.
--
-- This test asserts what pg_regress can see: the resource manager is
-- registered, the setting's default and scope, and that a rolled-back write
-- leaves no edge behind.  A redo routine is only evidence once it has run
-- during recovery, so the emit-and-replay path is asserted by the crash
-- tests.
--
-- pg_regress cannot crash the server; the TAP tests 002_crash_recovery.pl
-- and 018_store_recovery.pl kill one and check that the committed edges
-- come back through redo.
--
-- pg_waldump shows these records as rmgr custom137 with the description
-- UNKNOWN (10): 0x10 is XLOG_PDB_CSR_DELTA, and the standalone binary
-- cannot call the resource manager's rm_identify because the extension is
-- not loaded into it.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- The resource manager is registered and is NOT builtin.  Custom ids are
-- 128..255 and are not centrally allocated; a collision with another
-- extension raises at postmaster start rather than corrupting anything.
SELECT rm_id, rm_name, rm_builtin
FROM pg_get_wal_resource_managers()
WHERE rm_name = 'pdb_csr';

-- On by default: the access method refuses to write with it off, and each
-- staged mutation costs one WAL record.
SELECT name, setting, context
FROM pg_settings WHERE name = 'plexaridb.csr_wal_enabled';

-- NOT toggled here: the setting is PGC_SIGHUP, so a session cannot change it.
-- That is deliberate rather than an oversight -- a mixture of backends logging
-- and not logging would produce a WAL stream that does not describe the delta.
-- What a pg_regress test can assert is that the machinery is registered and
-- that the default is on; the emit-and-replay path is verified in
-- 002_crash_recovery.pl and 018_store_recovery.pl, which crash a cluster.
--
-- The V80Node label, the V80Knows type and the 980xxx id block are this
-- test's own.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (980001, 'V80Node', ARRAY['V80Node'], '{}'::jsonb),
    (980002, 'V80Node', ARRAY['V80Node'], '{}'::jsonb),
    (980003, 'V80Node', ARRAY['V80Node'], '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (980001, 980001, 980002, 'V80Knows'),
    (980002, 980002, 980003, 'V80Knows');

SELECT public.test_store_build() AS built;
SELECT array_length(pdb_graph_store_bfs(980001, 3), 1) >= 3 AS traversal_unchanged;

-- The WAL write happens at PRE_COMMIT, so an aborted transaction logs nothing
-- and redo never has to reason about visibility.  The delta also publishes
-- its staged entries at PRE_COMMIT, so the two agree about what committed.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (980050, 'V80Node', ARRAY['V80Node'], '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (980050, 980001, 980050, 'V80Knows');
ROLLBACK;

-- The rolled-back edge is not visible in pdb_edges.
SELECT count(*) AS rolled_back_edge_in_heap
FROM pdb_edges WHERE edge_id = 980050;

RESET plexaridb.csr_wal_enabled;

-- Cleanup: scoped to this test's own label and id block.
DELETE FROM pdb_edges WHERE edge_type = 'V80Knows';
DELETE FROM pdb_nodes WHERE node_type = 'V80Node';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V80%';

-- Rebuild so the next test does not inherit this fixture's store.  Return
-- value not asserted: it is false on an otherwise-empty database and true when
-- other tests' rows are present, so asserting it would make this test
-- order-dependent, and the suite must pass in any order.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
