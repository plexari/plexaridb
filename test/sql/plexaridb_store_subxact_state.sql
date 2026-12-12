-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- What the graph store does at COMMIT follows the savepoints inside the
-- transaction
-- ==============================================================================
-- Two things follow the savepoints:
--
--   1. A TRUNCATE of the graph empties the transaction's staging and
--      lowers the open savepoints' watermarks with it, so a ROLLBACK TO a
--      savepoint taken before the TRUNCATE discards the writes made after it.
--   2. A drop of the edge topology table arms the unlinking of the store's
--      files at COMMIT; a ROLLBACK TO that undoes the drop disarms it, so
--      the commit leaves the store of a table that still exists.
--
-- And one thing is tied to an OID, not a name (3): the drop hook knows
-- the extension's topology by its OID, so dropping another table called
-- pdb_edges_topology on the graph access method leaves the store alone.
--
-- The test owns its database: it empties the graph.  The drop cases drop a
-- table of its own, v347s.pdb_edges_topology -- a heap moved onto the graph
-- access method by a catalog edit, in this database only, since no table
-- but the extension's own can be created on it.  It is not the topology:
-- through every savepoint form below, and dropped for good (3), the store
-- reads back whole.  The extension's own topology is never dropped here;
-- its drop in a savepoint, rolled back and committed, is TAP's
-- (002_crash_recovery.pl, in a cluster of its own).  V347A/V347B and the
-- 9347xxx ids are its own.
-- ==============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ------------------------------------------------------------------------------
-- 1. A TRUNCATE inside a savepoint.  A write before the savepoint puts its
--    watermark above zero; the TRUNCATE empties the staging; a write after
--    it is rolled back to the savepoint and must not reach the commit.
--    (A TRUNCATE is not transactional for the store: the rows it emptied do
--    not come back with the rollback.)
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9347001, 'V347A', ARRAY['V347A']);
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9347002, 'V347A', ARRAY['V347A']);
SAVEPOINT s;
TRUNCATE pdb_nodes CASCADE;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9347003, 'V347A', ARRAY['V347A']);
ROLLBACK TO s;
COMMIT;
\connect -
SELECT count(*) AS written_after_truncate_committed
  FROM pdb_nodes WHERE node_id = 9347003;

-- ------------------------------------------------------------------------------
-- 2. A drop of the topology table rolled back by a savepoint.  The store
--    holds committed nodes; after each form, a fresh backend reads them
--    back and the table is still there.
-- ------------------------------------------------------------------------------
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT 9347100 + g, 'V347B', ARRAY['V347B'] FROM generate_series(1, 5) g;
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;
CREATE SCHEMA v347s;
CREATE TABLE v347s.pdb_edges_topology (
    edge_id      BIGINT NOT NULL,
    from_node    BIGINT NOT NULL,
    to_node      BIGINT NOT NULL,
    edge_type_id SMALLINT NOT NULL,
    graph_id     INTEGER NOT NULL DEFAULT 1,
    in_default   BOOLEAN NOT NULL DEFAULT true
);
UPDATE pg_class SET relam = (SELECT oid FROM pg_am WHERE amname = 'pdb_graph_am')
 WHERE oid = 'v347s.pdb_edges_topology'::regclass;

-- ROLLBACK TO the savepoint the drop ran in
BEGIN;
SAVEPOINT s;
DROP TABLE v347s.pdb_edges_topology;
ROLLBACK TO s;
COMMIT;
\connect -
SELECT count(*) AS nodes_after_rollback_to,
       to_regclass('v347s.pdb_edges_topology') IS NOT NULL AS table_kept
  FROM pdb_nodes WHERE node_labels && ARRAY['V347B'];

-- a PL/pgSQL exception block
DO $$ BEGIN
    BEGIN
        DROP TABLE v347s.pdb_edges_topology;
        RAISE EXCEPTION 'v347';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
END $$;
\connect -
SELECT count(*) AS nodes_after_exception_block,
       to_regclass('v347s.pdb_edges_topology') IS NOT NULL AS table_kept
  FROM pdb_nodes WHERE node_labels && ARRAY['V347B'];

-- dropped in an inner savepoint that is released, then the outer rolled back
BEGIN;
SAVEPOINT a;
SAVEPOINT b;
DROP TABLE v347s.pdb_edges_topology;
RELEASE b;
ROLLBACK TO a;
COMMIT;
\connect -
SELECT count(*) AS nodes_after_release_then_outer_rollback,
       to_regclass('v347s.pdb_edges_topology') IS NOT NULL AS table_kept
  FROM pdb_nodes WHERE node_labels && ARRAY['V347B'];

-- dropped at the outer level, an inner savepoint rolled back (the drop
-- stands), then the outer rolled back (it does not)
BEGIN;
SAVEPOINT a;
DROP TABLE v347s.pdb_edges_topology;
SAVEPOINT b;
ROLLBACK TO b;
SELECT to_regclass('v347s.pdb_edges_topology') IS NULL AS dropped_after_inner_rollback;
ROLLBACK TO a;
COMMIT;
\connect -
SELECT count(*) AS nodes_after_outer_rollback,
       to_regclass('v347s.pdb_edges_topology') IS NOT NULL AS table_kept
  FROM pdb_nodes WHERE node_labels && ARRAY['V347B'];

-- ------------------------------------------------------------------------------
-- 3. The same-named table's drop, committed: it is not the topology, and a
--    fresh backend reads the store back whole, the extension's table in
--    place.
-- ------------------------------------------------------------------------------
DROP TABLE v347s.pdb_edges_topology;
\connect -
SELECT count(*) AS nodes_after_same_name_drop,
       to_regclass('v347s.pdb_edges_topology') IS NULL AS same_name_gone,
       to_regclass('plexaridb.pdb_edges_topology') IS NOT NULL AS topology_kept
  FROM pdb_nodes WHERE node_labels && ARRAY['V347B'];

-- ------------------------------------------------------------------------------
-- 4. A TRUNCATE of the nodes empties the relationships' tables too, and this
--    backend's mapping goes with them: refused while a cursor of this session
--    reads one of them, as a TRUNCATE of that table itself is.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (9347291, 'V347C', ARRAY['V347C']), (9347292, 'V347C', ARRAY['V347C']);
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (9347291, 9347292, 'V347C_REL');
BEGIN;
DECLARE c347 CURSOR FOR SELECT from_node FROM pdb_edges_topology WHERE from_node = 9347291;
FETCH 1 FROM c347;
TRUNCATE pdb_nodes CASCADE;
ROLLBACK;
SELECT count(*) AS relationship_kept FROM pdb_edges_topology WHERE from_node = 9347291;
