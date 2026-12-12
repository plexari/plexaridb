# Isolation test: CSR rebuild concurrent with edge mutations
#
# A build moves into the new base only the delta entries every snapshot
# already sees and keeps the rest (delta_consume_prefix), so no write
# another session makes is lost across a rebuild:
#   1. s2 inserts an edge BEFORE s1 rebuilds: the edge is in the new base.
#   2. s2 inserts an edge AFTER s1 rebuilds: the edge is in the delta.
#   3. one edge each way.
#   4. s2's insert is uncommitted while s1 rebuilds: the build leaves it in
#      the delta, and once s2 commits the BFS reaches it.
#   5. s3 holds a REPEATABLE READ snapshot from before s2's committed
#      insert across s1's rebuild: s3 still does not reach the new edge,
#      and does once it starts again.
# In every one the store's BFS from the hub reaches each new edge once
# the reader's snapshot sees it.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 920000 AND 920099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 920000 AND 920099;

    INSERT INTO pdb_nodes (node_id, node_type)
    SELECT i, 'IsoCsrRebuild'
    FROM generate_series(920001, 920005) i;
}
setup
{
    -- Its own transaction: a build takes in committed writes only, and the
    -- nodes are store rows.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}
setup
{
    -- The edges stay delta rows, as they were when written beside the build.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 920000 + i, 920001, 920001 + i, 'csr_rebuild_edge'
    FROM generate_series(1, 4) i;
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 920000 AND 920099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 920000 AND 920099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
step s1_rebuild {
    SELECT pdb_graph_store_build() AS rebuilt;
}
step s1_bfs_count {
    SELECT array_length(pdb_graph_store_bfs(920001, 5), 1) AS reach;
}

session s2
step s2_begin { BEGIN; }
step s2_commit { COMMIT; }
step s2_add_edge_pre {
    INSERT INTO pdb_nodes (node_id, node_type) VALUES (920050, 'IsoCsrRebuild');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (920050, 920001, 920050, 'csr_rebuild_edge');
}
step s2_add_edge_post {
    INSERT INTO pdb_nodes (node_id, node_type) VALUES (920051, 'IsoCsrRebuild');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (920051, 920001, 920051, 'csr_rebuild_edge');
}

session s3
step s3_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s3_bfs_count {
    SELECT array_length(pdb_graph_store_bfs(920001, 5), 1) AS reach;
}
step s3_commit { COMMIT; }

# Scenario 1: the insert lands in pdb_edges before the rebuild; the new
# base holds it.  The hub and its 4 setup neighbors + 1 new = 6 reachable.
permutation s2_add_edge_pre s1_rebuild s1_bfs_count

# Scenario 2: rebuild first, then insert: the new edge is in the delta on
# top of the new base, and the BFS reads the two together.  5 + 1 = 6 (only
# s2_add_edge_post runs; the teardown and setup run again between
# permutations).
permutation s1_rebuild s2_add_edge_post s1_bfs_count

# Scenario 3: one edge inserted before the rebuild and one after; the BFS
# after the rebuild reaches both.  5 + 2 = 7 nodes.
permutation s2_add_edge_pre s1_rebuild s2_add_edge_post s1_bfs_count


# Scenario 4: the rebuild runs while s2's insert is uncommitted; after
# s2 commits, 6 reachable.
permutation s2_begin s2_add_edge_pre s1_rebuild s1_bfs_count s2_commit s1_bfs_count

# Scenario 5: a REPEATABLE READ snapshot across a committed insert and a
# rebuild: 5, 5, then 6.
permutation s3_rr s3_bfs_count s2_add_edge_pre s1_rebuild s3_bfs_count s3_commit s3_bfs_count
