# Isolation test: PageRank and breadth-first search (BFS) read the graph
# under the calling transaction's snapshot while another session writes
# to it.  The graph is a 30-node ring; the writer adds a 31st node with an
# edge from node 8000.
#
#   - A REPEATABLE READ transaction ranks 30 nodes before and after the
#     other session commits the new node, and 31 once it starts again.
#   - While the writer's transaction is open, a reader ranks 30 nodes and
#     its breadth-first search from node 8000 does not reach the new node;
#     the writer itself ranks 31.  After the commit both readers see it.
#
# Neither the readers nor the writer wait on each other: graph reads take
# no row locks.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 8000 AND from_node <= 8099;
    DELETE FROM pdb_nodes WHERE node_id >= 8000 AND node_id <= 8099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'iso_pagerank', ARRAY['iso_pagerank']
    FROM generate_series(8000, 8029) i;

    -- Ring edges: 8000 -> 8001 -> ... -> 8029 -> 8000.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 80000 + i, 8000 + i - 1, 8000 + (i % 30), 'link'
    FROM generate_series(1, 30) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 8000 AND from_node <= 8099;
    DELETE FROM pdb_nodes WHERE node_id >= 8000 AND node_id <= 8099;
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_rank {
    SELECT count(*) AS ranked
    FROM pdb_pagerank(0.85, 10, 1000)
    WHERE node_id BETWEEN 8000 AND 8099;
}
step s1_commit { COMMIT; }

session s2
step s2_begin { BEGIN; }
step s2_grow {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (8030, 'iso_pagerank', ARRAY['iso_pagerank']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (80031, 8000, 8030, 'link');
}
step s2_rank {
    SELECT count(*) AS ranked
    FROM pdb_pagerank(0.85, 10, 1000)
    WHERE node_id BETWEEN 8000 AND 8099;
}
step s2_commit { COMMIT; }

session s3
step s3_bfs {
    SELECT 8030 = ANY(pdb_bfs_traversal(8000, 1)) AS reaches_new_node;
}

# A REPEATABLE READ snapshot keeps ranking the ring it started with after
# the other session commits a new node; a new transaction ranks it.
permutation s1_rr s1_rank s2_grow s1_rank s1_commit s1_rank

# An uncommitted node is ranked by its writer only; the other sessions'
# PageRank and BFS see it once it commits.
permutation s2_begin s2_grow s2_rank s1_rank s3_bfs s2_commit s1_rank s3_bfs
