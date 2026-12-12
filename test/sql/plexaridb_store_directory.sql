-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- The CSR store lives somewhere durable, and where it lives is configurable
-- ==============================================================================
-- A store under /tmp would have three problems:
--
--   1. /tmp is a directory other software may clean.  systemd-tmpfiles removes
--      files untouched for 10 days by default, and when that takes a LIVE
--      store the graph reads as EMPTY while pdb_edges is untouched: "graph
--      store not built", with every edge still in the heap.  No error.  The
--      janitor does not recover it either -- graph_store_is_stale() reads a
--      shared-memory flag set by WRITES, and an out-of-band deletion never
--      sets it.
--   2. Store files are keyed by MyDatabaseId, and files left behind by
--      dropped databases would build up in a directory nobody manages,
--      each as large as its graph was.
--   3. Where /tmp is tmpfs, the store would be RAM rather than disk.
--
-- Defaulting under the data directory removes all three.  A diagnostic for
-- (1) cannot key on "no file, but a build recorded": that state is NOT
-- abnormal, because graph_store_build() on an empty database deliberately
-- unlinks the file.  Keeping the file out of /tmp needs no such
-- distinction.
--
-- WHAT THIS ASSERTS, AND WHY IT IS INDIRECT: the setting is PGC_POSTMASTER, so a
-- test cannot change it -- backends map the store at startup and a mid-session
-- change would leave different backends reading different files.  What is
-- checkable from SQL is that the setting exists with the right context and
-- that a store builds and reads under whatever it resolves to.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- The setting exists and is restart-only.  If the context ever loosens, a
-- session could point itself at a different store than its neighbours.
SELECT name, context, boot_val = '' AS defaults_to_empty
FROM pg_settings WHERE name = 'plexaridb.store_directory';

-- An empty setting means <data_directory>/pdb_csr rather than a literal
-- empty path; DataDir is not known when the setting is registered, so the
-- default cannot be baked into the string.
SELECT current_setting('plexaridb.store_directory') = '' AS empty_means_pgdata;

-- V79 label and the 979xxx id block are this test's own.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (979001, 'V79Node', ARRAY['V79Node'], '{}'::jsonb),
    (979002, 'V79Node', ARRAY['V79Node'], '{}'::jsonb),
    (979003, 'V79Node', ARRAY['V79Node'], '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (979001, 979001, 979002, 'V79Knows'),
    (979002, 979002, 979003, 'V79Knows');

-- Builds and reads from wherever the setting resolves to.  This part fails
-- if the build cannot write under that path, or if the build's temporary
-- file and its rename(2) target sit on different filesystems.
SELECT public.test_store_build() AS built;
SELECT (pdb_graph_store_info() LIKE 'nodes=%') AS store_loaded;
SELECT array_length(pdb_graph_store_bfs(979001, 3), 1) >= 3 AS traversal_works;

-- Cleanup: scoped to this test's own label and id block.
DELETE FROM pdb_edges WHERE edge_type = 'V79Knows';
DELETE FROM pdb_nodes WHERE node_type = 'V79Node';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V79%';

-- Rebuild so the store no longer holds this fixture's rows.  The return
-- value is not asserted: it is false on an otherwise-empty database and
-- true when other rows are present, so it depends on what else the
-- database holds.
SELECT public.test_store_build() IS NOT NULL AS csr_rebuild_attempted;
