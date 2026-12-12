# Isolation test: betweenness centrality reads the graph under the calling
# transaction's snapshot while another session adds nodes and edges.  The
# graph is a 15-node star with a ring; the writer adds five nodes, each
# with an edge from the hub.
#
#   - A REPEATABLE READ transaction scores 15 nodes before and after the
#     writer commits, and 20 once it starts again.
#   - While the writer's transaction is open, another session scores 15.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 4000 AND from_node <= 4099;
    DELETE FROM pdb_nodes WHERE node_id >= 4000 AND node_id <= 4099;

    -- Create a small dense graph for betweenness centrality
    INSERT INTO pdb_nodes (node_id, node_type)
    SELECT i, 'iso_algmut'
    FROM generate_series(4000, 4014) i;

    -- Star topology from 4000 + ring among 4001-4014
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 40000 + (i - 4001), 4000, i, 'star'
    FROM generate_series(4001, 4014) i;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 40020 + (i - 4001), i, 4001 + ((i - 4001 + 1) % 14), 'ring'
    FROM generate_series(4001, 4014) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 4000 AND from_node <= 4099;
    DELETE FROM pdb_nodes WHERE node_id >= 4000 AND node_id <= 4099;
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_betweenness {
    SELECT count(*) AS scored
    FROM pdb_betweenness_centrality(1000)
    WHERE node_id BETWEEN 4000 AND 4099;
}
step s1_commit { COMMIT; }

session s2
step s2_begin { BEGIN; }
step s2_grow {
    INSERT INTO pdb_nodes (node_id, node_type)
    SELECT i, 'iso_algmut'
    FROM generate_series(4050, 4054) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 40050 + (i - 4050), 4000, i, 'new_link'
    FROM generate_series(4050, 4054) i;
}
step s2_commit { COMMIT; }

# The REPEATABLE READ snapshot keeps the graph it began with.
permutation s1_rr s1_betweenness s2_grow s1_betweenness s1_commit s1_betweenness

# An uncommitted write is not scored by another session.
permutation s2_begin s2_grow s1_betweenness s2_commit s1_betweenness
