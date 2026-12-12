# Two DETACH DELETEs of the two ends of opposite edges
#
# A Cypher node delete locks the node's row, then every incident edge row,
# then removes the edges.  The edges are locked by one statement in edge-id
# order, so the deleter of A and the deleter of B lock their shared edges
# (A->B, B->A) in the same order: whichever locks first, the other waits,
# and neither deadlocks.  Two lock statements, one per end, would take A->B
# first for A and B->A first for B.  Each permutation runs the two deletes
# at once; both finish, and every node and edge of the fixture is gone.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 9249510 AND 9249519;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9249500 AND 9249509;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9249500, 'DetachOpp', ARRAY['DetachOpp'], jsonb_build_object('k', 'a')),
           (9249501, 'DetachOpp', ARRAY['DetachOpp'], jsonb_build_object('k', 'b'));
}

setup
{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (9249510, 9249500, 9249501, 'DETACHOPP'),
           (9249511, 9249501, 9249500, 'DETACHOPP'),
           (9249512, 9249500, 9249500, 'DETACHOPP');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 9249510 AND 9249519;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9249500 AND 9249509;
}

session s1
step s1_begin   { BEGIN; }
step s1_detach  { SELECT r->>'nodes_deleted' AS nodes FROM pdb_cypher('MATCH (n:DetachOpp) WHERE n.k = ''a'' DETACH DELETE n') r; }
step s1_commit  { COMMIT; }

session s2
step s2_begin   { BEGIN; }
step s2_detach  { SELECT r->>'nodes_deleted' AS nodes FROM pdb_cypher('MATCH (n:DetachOpp) WHERE n.k = ''b'' DETACH DELETE n') r; }
step s2_commit  { COMMIT; }

session chk
step chk_left
{
    SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 9249500 AND 9249509) AS nodes_left,
           (SELECT count(*) FROM pdb_edges WHERE edge_id BETWEEN 9249510 AND 9249519) AS edges_left;
}

# A's deleter locks first; B's waits on the shared edges, then finds them gone.
permutation s1_begin s2_begin s1_detach s2_detach s1_commit s2_commit chk_left
# B's deleter locks first.
permutation s1_begin s2_begin s2_detach s1_detach s2_commit s1_commit chk_left
