# Isolation test: a whole-graph algorithm answers for its caller's snapshot
#
# PageRank, betweenness, closeness, the triangle and clustering counts and
# the store-level pdb_graph_store_pagerank and pdb_graph_store_bfs compute
# over the graph store's base only when that base answers for the caller's
# snapshot (graph_store_answers_snapshot): nothing written since the build,
# and the base published before the snapshot was taken.  Here a REPEATABLE
# READ transaction takes its snapshot, another session writes a node and a
# relationship, rebuilds the store and commits; the new base holds a row the
# first transaction must not see, and its delta is empty.  Every answer
# inside the transaction, store path or SQL path, is its snapshot's (no
# 925004), and the next transaction sees the write.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE from_node BETWEEN 925000 AND 925099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoSnapGate', ARRAY['IsoSnapGate']
    FROM generate_series(925001, 925003) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (925001, 925002, 'ISO_SNAP_GATE'), (925002, 925003, 'ISO_SNAP_GATE');
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 925000 AND 925099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
step s1_begin
{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    -- The snapshot is taken by a read of the graph, which also fixes the
    -- store mapping the transaction reads (the access method's pin).
    SELECT count(*) AS nodes_at_snapshot FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;
}
step s1_read
{
    SELECT (SELECT count(*) FROM pdb_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 925000 AND 925099) AS pagerank_rows,
           (SELECT count(*) FROM pdb_betweenness_centrality(0, 0) WHERE node_id BETWEEN 925000 AND 925099) AS betweenness_rows,
           (SELECT count(*) FROM pdb_closeness_centrality(0) WHERE node_id BETWEEN 925000 AND 925099) AS closeness_rows,
           (SELECT count(*) FROM pdb_node_triangle_count(true, 0) WHERE node_id BETWEEN 925000 AND 925099) AS triangle_rows,
           (SELECT count(*) FROM pdb_clustering_coefficient(true, 0) WHERE node_id BETWEEN 925000 AND 925099) AS clustering_rows,
           (SELECT count(*) FROM pdb_graph_store_pagerank(0.85, 20, 0) WHERE node_id BETWEEN 925000 AND 925099) AS store_pagerank_rows,
           925004 = ANY (pdb_graph_store_bfs(925003, 2)) AS store_bfs_sees_925004;
}
# The snapshot is taken by a statement that reads no graph table: nothing is
# mapped or pinned until s1_read, which comes after the rebuild.
step s1_begin_unpinned
{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SELECT 1 AS snapshot_taken;
}
step s1_commit { COMMIT; }

session s2
step s2_write
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (925004, 'IsoSnapGate', ARRAY['IsoSnapGate']);
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (925003, 925004, 'ISO_SNAP_GATE');
}
# The build runs in its own transaction, after the write commits, so the
# base takes the write in.
step s2_build { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
# The same write, held open and then rolled back.
step s2_open
{
    BEGIN;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (925004, 'IsoSnapGate', ARRAY['IsoSnapGate']);
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (925003, 925004, 'ISO_SNAP_GATE');
}
step s2_abort { ROLLBACK; }

# s1 reads before and after s2's write and rebuild, in one snapshot, and once
# more after it commits.
permutation s1_begin s1_read s2_write s2_build s1_read s1_commit s1_read
# The same with the transaction's first graph read after the rebuild: the
# base it maps must still answer for its snapshot.
permutation s1_begin_unpinned s2_write s2_build s1_read s1_commit s1_read
# No rebuild: the write sits in the delta, so the base alone cannot answer and
# the readers take the snapshot graph.  The transaction's snapshot keeps it
# out, and the next transaction reads it.
permutation s1_begin s1_read s2_write s1_read s1_commit s1_read
permutation s1_begin_unpinned s2_write s1_read s1_commit s1_read
# Another session's open write is read by nobody, and a rollback leaves nothing.
permutation s1_read s2_open s1_read s2_abort s1_read
