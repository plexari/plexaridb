# Isolation test: an algorithm answers from the caller's snapshot, never
# from an adjacency an earlier call kept
#
# Each call of pdb_pagerank_stream reads its own adjacency under its own
# snapshot.  An adjacency kept in the backend and served to later calls
# with the same node set would hide another session's edge, committed
# between two calls, from that backend for its life, while a fresh backend
# saw it.
#
# Permutation 1 (READ COMMITTED): a call, another session's committed edge,
# a second call that sees it.  Permutation 2 (REPEATABLE READ): the second
# call inside the transaction keeps the transaction's snapshot, and a call
# after its commit sees the edge.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 9433111 AND 9433119;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9433101 AND 9433109;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 9433100 + g, 'I433N', ARRAY['I433N'] FROM generate_series(1, 4) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (9433111, 9433101, 9433102, 'I433E'),
        (9433112, 9433102, 9433103, 'I433E'),
        (9433113, 9433103, 9433101, 'I433E');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 9433111 AND 9433119;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9433101 AND 9433109;
}

session a
step a_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step a_stream
{
    SELECT string_agg(node_id || ':' || round(score::numeric, 4), ' ' ORDER BY node_id) AS scores
      FROM pdb_pagerank_stream(0.85, 20)
     WHERE node_id BETWEEN 9433101 AND 9433104;
}
step a_commit { COMMIT; }

session b
step b_edge   { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9433114, 9433104, 9433101, 'I433E'); }

# READ COMMITTED: the second call sees the committed edge.
permutation a_stream b_edge a_stream
# REPEATABLE READ: the transaction's snapshot, then the edge after COMMIT.
permutation a_rr a_stream b_edge a_stream a_commit a_stream
