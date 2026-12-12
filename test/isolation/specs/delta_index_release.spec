# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Isolation test: a failed statement frees the delta index another
# session's build replaced.
#
# A backend keeps one index of the store's pending changes (the delta) in
# memory of its own, a "graph store delta index" context, and reuses it
# while the delta is unchanged.  When the delta changes while a view still
# reads the index, the next read builds a new index and the old one waits
# for its last reader to close.  If the statement fails first, nothing
# closes that reader, and transaction end must free the old index, or it
# stays in the backend's memory for the backend's life.
#
# s1's statement scans the store's edges, which holds a view of the index,
# and on the first row waits for an advisory lock g holds.  Meanwhile s2
# writes an edge, which changes the delta s1 reads, and tries a build of
# the store.  The build may not run: one already in progress (the
# janitor's) makes it a skip, and under load a transaction elsewhere can
# hold back what it would fold, so its result is not printed; the write
# alone replaces s1's index.  Then
# g lets s1 go on: s1 reads the edges again inside the same statement (a
# new index, the old one still held by the scan) and raises an error.
# Afterwards s1 holds as many index contexts as before the statement.
#
# The regress test plexaridb_graph_store covers a build inside the failing
# statement itself; a regress test has one session, so it cannot change the
# delta from another backend.  Nodes and relationships of type DirW are
# this spec's.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'DirW';
    DELETE FROM pdb_nodes WHERE node_type = 'DirW';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 9604000 + g, 'DirW', ARRAY['DirW'] FROM generate_series(1, 4) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (9604101, 9604001, 9604002, 'DirW'), (9604102, 9604001, 9604003, 'DirW');
    -- On the first row: wait for g, read the edges again, and fail.
    CREATE OR REPLACE FUNCTION public.dir_fail(i int) RETURNS int LANGUAGE plpgsql VOLATILE AS $f$
    DECLARE
        n bigint;
    BEGIN
        IF i = 1 THEN
            PERFORM pg_advisory_lock(9604);
            PERFORM pg_advisory_unlock(9604);
            SELECT count(*) INTO n FROM pdb_edges_topology;
            RAISE EXCEPTION 'dir_fail: the statement fails while its scan reads the delta';
        END IF;
        RETURN i;
    END $f$;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'DirW';
    DELETE FROM pdb_nodes WHERE node_type = 'DirW';
    DROP FUNCTION public.dir_fail(int);
}

session s1
setup { SET client_min_messages = warning; }
# The index is made by a first read, then counted.
step s1_warm
{
    SELECT count(*) >= 2 AS edges_read FROM pdb_edges_topology;
    CREATE TEMP TABLE dir_before AS
    SELECT count(*) AS n FROM pg_backend_memory_contexts WHERE name = 'graph store delta index';
}
step s1_fail { SELECT public.dir_fail((row_number() OVER ())::int) FROM pdb_edges_topology; }
step s1_kept
{
    SELECT (SELECT count(*) FROM pg_backend_memory_contexts
             WHERE name = 'graph store delta index') - n AS index_contexts_kept
      FROM dir_before;
}

session s2
setup { SET client_min_messages = warning; }
step s2_build
{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (9604103, 9604002, 9604004, 'DirW');
    DO $d$ BEGIN PERFORM pdb_graph_store_build(); END $d$;
}

session g
step g_hold    { SELECT pg_advisory_lock(9604) IS NOT NULL AS held; }
step g_release { SELECT pg_advisory_unlock(9604) AS released; }

permutation g_hold s1_warm s1_fail s2_build g_release s1_kept
