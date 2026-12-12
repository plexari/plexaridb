# Isolation test: graph mutations beside PageRank and breadth-first search
# (BFS).  The graph is a 21-node chain; s1 adds node 5100 and an edge to it
# from node 5000.
#
#   - While s1's transaction is open, PageRank in s2 ranks 21 nodes and
#     BFS from 5000 in s3 does not reach 5100; after the commit, 22 and it
#     does.
#   - A REPEATABLE READ transaction in s2 ranks 21 before and after s1
#     commits, and 22 once it starts again.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 5000 AND from_node <= 5199;
    DELETE FROM pdb_nodes WHERE node_id >= 5000 AND node_id <= 5199;

    -- Create initial test graph
    INSERT INTO pdb_nodes (node_id, node_type)
    SELECT i, 'iso_mutation'
    FROM generate_series(5000, 5020) i;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 50000 + (i - 5000), i, i + 1, 'test_link'
    FROM generate_series(5000, 5018) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 5000 AND from_node <= 5199;
    DELETE FROM pdb_nodes WHERE node_id >= 5000 AND node_id <= 5199;
}

session s1
step s1_begin { BEGIN; }
step s1_add {
    INSERT INTO pdb_nodes (node_id, node_type)
    VALUES (5100, 'iso_mutation');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (50100, 5000, 5100, 'test_link');
}
step s1_commit { COMMIT; }

session s2
step s2_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s2_pagerank {
    SELECT count(*) AS ranked
    FROM pdb_pagerank(0.85, 10, 1000)
    WHERE node_id BETWEEN 5000 AND 5199;
}
step s2_commit { COMMIT; }

session s3
step s3_bfs {
    SELECT 5100 = ANY(pdb_bfs_traversal(5000, 1)) AS reaches_new_node;
}

# An open write is not seen by PageRank or BFS in other sessions.
permutation s1_begin s1_add s2_pagerank s3_bfs s1_commit s2_pagerank s3_bfs

# A REPEATABLE READ snapshot keeps the graph it began with.
permutation s2_rr s2_pagerank s1_add s2_pagerank s3_bfs s2_commit s2_pagerank
