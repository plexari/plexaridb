# Isolation test: the delta under a snapshot
#
# A scan of pdb_edges_topology reads the base, the fold segments and the
# delta as ONE row set, and every delta entry carries its writer's transaction id, so the
# scan's snapshot decides it the way it decides a heap row.  An edge another
# session writes through pdb_edges is not a row for a REPEATABLE READ
# transaction that began before the write committed, and a base edge that
# session deletes stays one -- until the transaction ends, when a fresh
# snapshot reads the new state.  No rebuild is involved: the base is the same
# file throughout, and the difference is entirely the delta's visibility.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoTamDelta', ARRAY['IsoTamDelta']
    FROM generate_series(922001, 922006) i;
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
    SELECT 922000 + i, 922001, 922001 + i, 'iso_tam_delta'
    FROM generate_series(1, 4) i;
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup           { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_seq     { SET LOCAL enable_indexscan = off; SET LOCAL enable_bitmapscan = off;
                  SELECT count(*) AS seq_rows FROM pdb_edges_topology WHERE from_node = 922001; }
step s1_idx     { SET LOCAL enable_seqscan = off;
                  SELECT count(*) AS idx_rows FROM pdb_edges_topology WHERE from_node = 922001; }
step s1_commit  { COMMIT; }
step s1_after   { SELECT count(*) AS after_rows FROM pdb_edges_topology WHERE from_node = 922001; }

session s2
step s2_write {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922050, 922001, 922006, 'iso_tam_delta'),
           (922051, 922001, 922005, 'iso_tam_delta');
    DELETE FROM pdb_edges WHERE edge_id = 922002;
}

# s1 reads under its snapshot; s2 adds two edges and deletes one, committed;
# s1 reads again by a sequential scan and by an index scan INSIDE THE SAME
# TRANSACTION and sees the same
# four; after it commits a new snapshot reads five.
permutation s1_seq s1_idx s2_write s1_seq s1_idx s1_commit s1_after
