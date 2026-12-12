# Isolation test: node inserts, edge inserts and a node delete from three
# sessions, with transactions held open across the other sessions' steps.
# The base graph is a 10-node chain 6000 -> ... -> 6009.
#
#   - Node inserts and edge inserts that touch different nodes neither
#     wait on each other nor conflict: both commit.
#   - An edge insert naming a node another transaction is deleting waits
#     for that transaction.  If it commits, the edge is refused (its
#     endpoint is gone); if it rolls back, the edge is inserted.
#   - A node delete waits for an open transaction that inserted an edge
#     naming the node, then is refused, the edge naming it.
#   - A REPEATABLE READ transaction whose snapshot still holds the node
#     cannot add an edge to it after another session deleted it.
#
# s3_verify counts the nodes and edges left in the spec's id range.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 6000 AND from_node <= 6299;
    DELETE FROM pdb_nodes WHERE node_id >= 6000 AND node_id <= 6299;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'iso_write', ARRAY['iso_write']
    FROM generate_series(6000, 6009) i;

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 60000 + (i - 6000), i, i + 1, 'link'
    FROM generate_series(6000, 6008) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 6000 AND from_node <= 6299;
    DELETE FROM pdb_nodes WHERE node_id >= 6000 AND node_id <= 6299;
}

session s1
step s1_begin { BEGIN; }
step s1_add_nodes {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'iso_write', ARRAY['iso_write']
    FROM generate_series(6100, 6104) i;
}
step s1_commit { COMMIT; }

session s2
step s2_begin { BEGIN; }
step s2_rr {
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SELECT count(*) AS nodes FROM pdb_nodes WHERE node_id = 6009;
}
step s2_add_edges {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 60100 + (i - 6000), i, 6009, 'cross_link'
    FROM generate_series(6000, 6004) i;
}
step s2_commit { COMMIT; }

session s3
step s3_begin { BEGIN; }
step s3_delete_nodes {
    DELETE FROM pdb_edges WHERE from_node = 6009 OR to_node = 6009;
    DELETE FROM pdb_nodes WHERE node_id = 6009;
}
step s3_commit { COMMIT; }
step s3_rollback { ROLLBACK; }
step s3_verify {
    SELECT (SELECT count(*) FROM pdb_nodes
             WHERE node_id >= 6000 AND node_id <= 6299) AS nodes,
           (SELECT count(*) FROM pdb_edges
             WHERE from_node >= 6000 AND from_node <= 6299) AS edges;
}

# Disjoint writers, both open at once: neither waits.
permutation s1_begin s1_add_nodes s2_begin s2_add_edges s1_commit s2_commit s3_verify

# An edge insert waits on the delete of its endpoint, then is refused.
permutation s3_begin s3_delete_nodes s2_add_edges s3_commit s3_verify

# The same, but the delete rolls back: the edge insert goes through.
permutation s3_begin s3_delete_nodes s2_add_edges s3_rollback s3_verify

# A node delete waits on an open edge insert naming the node, then is
# refused.
permutation s2_begin s2_add_edges s3_delete_nodes s2_commit s3_verify

# A REPEATABLE READ snapshot that predates the delete cannot add an edge
# to the deleted node.
permutation s2_rr s3_delete_nodes s2_add_edges s2_commit s3_verify
