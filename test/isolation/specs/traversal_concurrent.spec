# Isolation test: shortest path, breadth-first search (BFS) and
# depth-first search (DFS) read the graph under the calling transaction's
# snapshot while another session deletes edges.  The graph is a 20-node
# chain 7000 -> ... -> 7019 with two shortcut edges, 7000 -> 7010 and
# 7005 -> 7015; with them the shortest path from 7000 to 7019 holds 11
# nodes, without them all 20.
#
#   - A REPEATABLE READ transaction finds the 11-node path before and
#     after the other session commits the shortcuts' delete, and its BFS
#     still reaches 7010 in one hop; once it starts again the path is the
#     whole chain and 7010 is out of reach.
#   - While the delete is uncommitted, the deleting session already walks
#     the long path, the other sessions still walk the short one; after
#     the commit every session walks the long one.
#
# Readers never wait on the delete: graph reads take no row locks.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 7000 AND from_node <= 7099;
    DELETE FROM pdb_nodes WHERE node_id >= 7000 AND node_id <= 7099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'iso_traversal', ARRAY['iso_traversal']
    FROM generate_series(7000, 7019) i;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 70000 + (i - 7000), i, i + 1, 'link'
    FROM generate_series(7000, 7018) i;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (70020, 7000, 7010, 'shortcut'),
           (70021, 7005, 7015, 'shortcut');
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 7000 AND from_node <= 7099;
    DELETE FROM pdb_nodes WHERE node_id >= 7000 AND node_id <= 7099;
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_path {
    SELECT array_length(pdb_find_shortest_path(7000, 7019), 1) AS path_nodes;
}
step s1_bfs {
    SELECT 7010 = ANY(pdb_bfs_traversal(7000, 1)) AS reaches_7010;
}
step s1_commit { COMMIT; }

session s2
step s2_begin { BEGIN; }
step s2_cut { DELETE FROM pdb_edges WHERE edge_id IN (70020, 70021); }
step s2_path {
    SELECT array_length(pdb_find_shortest_path(7000, 7019), 1) AS path_nodes;
}
step s2_commit { COMMIT; }

session s3
step s3_dfs {
    SELECT 7010 = ANY(pdb_dfs_traversal(7000, 1)) AS reaches_7010;
}

# A REPEATABLE READ snapshot keeps the shortcuts the other session deleted
# and committed; a new transaction does not.
permutation s1_rr s1_path s1_bfs s2_cut s1_path s1_bfs s1_commit s1_path s1_bfs

# An uncommitted delete changes the deleting session's walks only.
permutation s2_begin s2_cut s2_path s1_path s3_dfs s2_commit s1_path s3_dfs
