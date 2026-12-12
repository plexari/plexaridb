# Isolation test: a scan of a pdb_graph_am table under one snapshot
#
# Graph, vector, full-text and relational reads share one MVCC snapshot, so
# the store must answer tuple_satisfies_snapshot correctly for a concurrent
# reader.  The failure this spec guards against is not a slow answer but a
# silently wrong one, in the layer that decides which tuples a transaction
# can see.
#
# scan_begin calls graph_store_ensure_loaded(), which re-maps the store's
# base file whenever a newer build has replaced it.  tuple_satisfies_snapshot
# answers true for every base entry, which is sound for one base: every base
# entry predates the build's transaction horizon
# (graph_store_get_build_xid_horizon).  It
# says nothing about WHICH base a snapshot should read: a rebuild does not
# make old rows invisible, it replaces the base wholesale.  So a transaction
# pins the base it first maps, and while a backend holds the pin its
# mapping is never swapped, so a rebuild in another session cannot change
# what an open REPEATABLE READ transaction sees.  The pin needs no
# reference counting and no delayed unlink: the build publishes with
# rename(2), and the kernel keeps an unlinked inode alive while any mapping
# references it, so a reader that has not re-mapped keeps seeing consistent
# old data.
#
# The pin lasts for the TRANSACTION, not for one scan: every statement
# opens its own scan, so a pin released at scan_end would let
# graph_store_ensure_loaded() re-map between two statements of one
# transaction.  Inside the transaction the count stays the same; after
# commit a new transaction sees the new rows, as with a heap table.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 921000 AND 921099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoTamSnap', ARRAY['IsoTamSnap']
    FROM generate_series(921001, 921005) i;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 921000 + i, 921001, 921001 + i, 'iso_tam_snap'
    FROM generate_series(1, 4) i;
}

# The build runs in its own transaction, AFTER the inserts have committed:
# a build never publishes its own transaction's uncommitted rows into the
# shared base (they would be a dirty read for every other backend), so a
# build in the inserts' transaction leaves them in the delta -- a different
# scenario, pinned by tam_snapshot_compaction.spec.  This spec wants them
# in the BASE the reader maps.
setup
{
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 921000 AND 921099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup           { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_first   { SELECT count(*) AS first_read FROM pdb_edges_topology WHERE edge_id BETWEEN 921000 AND 921099; }
step s1_second  { SELECT count(*) AS second_read FROM pdb_edges_topology WHERE edge_id BETWEEN 921000 AND 921099; }
step s1_commit  { COMMIT; }

session s2
step s2_add_and_rebuild {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (921050, 'IsoTamSnap', ARRAY['IsoTamSnap']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (921050, 921001, 921050, 'iso_tam_snap');
    SELECT pdb_graph_store_build() AS rebuilt;
}

# s1 opens a snapshot and reads; s2 adds an edge and rebuilds the CSR; s1
# reads again INSIDE THE SAME TRANSACTION.
#
# Correct behaviour is first_read = second_read. Any difference is a
# non-repeatable read at the isolation level whose definition forbids one.
permutation s1_first s2_add_and_rebuild s1_second s1_commit
