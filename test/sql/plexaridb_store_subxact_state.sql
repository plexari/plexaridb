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
-- Two things keep to that:
--
--   1. A TRUNCATE of the graph cannot be rolled back, so it is refused
--      wherever it could be: the graph is whole after each refusal, and a
--      TRUNCATE that runs on its own empties it.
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
-- 1. A TRUNCATE that something after it could roll back: in a transaction
--    block, after a savepoint, beside another statement in one message, in a
--    function, a DO block, a procedure and another table's trigger, and of
--    the relationships with the nodes.  Every form is refused with the graph whole.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (9347001, 'V347A', ARRAY['V347A']), (9347002, 'V347A', ARRAY['V347A']);
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (9347001, 9347002, 'V347A_REL');
SELECT public.test_store_build() IS NOT NULL AS built;
CREATE VIEW v347_graph AS
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'V347A') AS nodes,
       (SELECT count(*) FROM pdb_edges WHERE edge_type = 'V347A_REL') AS edges;
BEGIN;
TRUNCATE pdb_nodes CASCADE;
ROLLBACK;
SELECT * FROM v347_graph;
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9347003, 'V347A', ARRAY['V347A']);
SAVEPOINT s;
TRUNCATE pdb_edges_topology, pdb_edge_payload, pdb_nodes CASCADE;
ROLLBACK TO s;
COMMIT;
SELECT * FROM v347_graph;
TRUNCATE pdb_nodes\; SELECT 1/0 AS fails;
SELECT 1 AS first\; TRUNCATE pdb_nodes;
CREATE FUNCTION v347_truncate() RETURNS void LANGUAGE plpgsql AS $$ BEGIN TRUNCATE pdb_nodes; END $$;
CREATE PROCEDURE v347_truncate_proc() LANGUAGE plpgsql AS $$ BEGIN TRUNCATE pdb_nodes; END $$;
SELECT v347_truncate();
CALL v347_truncate_proc();
DO $$ BEGIN TRUNCATE pdb_nodes; END $$;
CREATE TABLE v347_other (i int);
CREATE FUNCTION v347_other_trigger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN TRUNCATE plexaridb.pdb_nodes; RETURN NULL; END $$;
CREATE TRIGGER v347_other_truncate AFTER TRUNCATE ON v347_other
    FOR EACH STATEMENT EXECUTE FUNCTION v347_other_trigger();
TRUNCATE v347_other;
\connect -
SELECT * FROM v347_graph;
-- Deleting the rows, unlike the TRUNCATE, does roll back.
BEGIN;
DELETE FROM plexaridb.pdb_edges;
DELETE FROM plexaridb.pdb_nodes;
SELECT * FROM v347_graph;
ROLLBACK;
SELECT * FROM v347_graph;
-- On its own it runs.
TRUNCATE pdb_nodes CASCADE;
SELECT * FROM v347_graph;
DROP VIEW v347_graph;
DROP TABLE v347_other;
DROP FUNCTION v347_other_trigger();
DROP FUNCTION v347_truncate();
DROP PROCEDURE v347_truncate_proc();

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
--    backend's mapping goes with them.  A cursor of this session that reads
--    one of them lives in a transaction, so the TRUNCATE is refused there
--    and the cursor reads on.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (9347291, 'V347C', ARRAY['V347C']), (9347292, 'V347C', ARRAY['V347C']);
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (9347291, 9347292, 'V347C_REL');
BEGIN;
DECLARE c347 CURSOR FOR SELECT from_node FROM pdb_edges_topology WHERE from_node = 9347291;
FETCH 1 FROM c347;
SAVEPOINT c;
TRUNCATE pdb_nodes CASCADE;
ROLLBACK TO c;
FETCH 1 FROM c347;
ROLLBACK;
SELECT count(*) AS relationship_kept FROM pdb_edges_topology WHERE from_node = 9347291;
