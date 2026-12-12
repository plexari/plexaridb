# Isolation test: row locks on pdb_edges_topology, a pdb_graph_am table
#
# A store row has no header to write a locker into; FOR UPDATE / FOR SHARE
# take a transaction-scoped advisory lock on the edge id instead.  Two
# sessions locking the same edge serialize on it the way two heap lockers
# would: NOWAIT fails at once, a plain FOR UPDATE waits for the holder's
# COMMIT, and a row the holder deleted while the waiter waited is gone when
# the waiter gets the lock -- the waiter sees no row rather than a stale one.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 923000 AND 923099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 923000 AND 923099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoTamLock', ARRAY['IsoTamLock']
    FROM generate_series(923001, 923004) i;
}
setup
{
    -- Its own transaction: a build takes in committed writes only, and the
    -- nodes are store rows.
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}
setup
{
    -- The edges stay delta rows, as they were when written beside the build.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (923001, 923001, 923002, 'iso_tam_lock'),
           (923002, 923001, 923003, 'iso_tam_lock');
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 923000 AND 923099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 923000 AND 923099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup           { BEGIN; }
step s1_rr      { COMMIT; BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) AS seen FROM pdb_edges_topology WHERE edge_id BETWEEN 923000 AND 923099; }
step s1_lock    { SELECT edge_id FROM pdb_edges_topology WHERE edge_id = 923001 FOR UPDATE; }
step s1_lock_new { SELECT edge_id FROM pdb_edges_topology WHERE edge_id = 923050 FOR UPDATE; }
step s1_lock2   { SELECT edge_id, to_node FROM pdb_edges_topology WHERE edge_id = 923002 FOR UPDATE; }
step s1_delete  { DELETE FROM pdb_edges WHERE edge_id = 923001; }
step s1_commit  { COMMIT; }

session s2
step s2_nowait  { SELECT edge_id FROM pdb_edges_topology WHERE edge_id = 923001 FOR UPDATE NOWAIT; }
step s2_skip    { SELECT edge_id FROM pdb_edges_topology WHERE edge_id IN (923001, 923002) FOR UPDATE SKIP LOCKED; }
step s2_lock    { SELECT edge_id FROM pdb_edges_topology WHERE edge_id = 923001 FOR UPDATE; }
step s2_insert  { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                  VALUES (923050, 923002, 923004, 'iso_tam_lock'); }
step s2_move    { UPDATE pdb_edges SET to_node = 923004 WHERE edge_id = 923002; }

# s2 runs each statement in its own transaction.  NOWAIT fails while s1
# holds the edge; SKIP LOCKED returns the other edge; a plain FOR UPDATE
# waits and gets the row after s1's COMMIT.
permutation s1_lock s2_nowait s2_skip s2_lock s1_commit
# The waiter gets the lock after the holder deleted the edge: no row.
permutation s1_lock s2_lock s1_delete s1_commit
# An edge another session inserts after a REPEATABLE READ snapshot began is
# not lockable under that snapshot: FOR UPDATE finds no row, as on a heap.
permutation s1_rr s2_insert s1_lock_new s1_commit
# A row another session moved (an UPDATE of its endpoint, committed) is
# locked in its latest version under READ COMMITTED -- the lock returns the
# new endpoint -- and is a serialization failure under REPEATABLE READ.
permutation s2_move s1_lock2 s1_commit
permutation s1_rr s2_move s1_lock2 s1_commit
