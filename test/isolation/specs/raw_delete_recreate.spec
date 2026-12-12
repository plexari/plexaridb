# Raw-SQL delete-then-recreate with stable ids, below the Cypher API: an
# edge always references a live node row.
#
# A trigger on pdb_nodes (pdb_nodes_delete_guard) makes a raw node delete
# with live edges fail with an error, and recreating a stable id can never
# resurrect or double earlier edges: the edge rows must have been removed
# first, so re-adding the node to a graph finds no edge to put in scope.
#
# isolation-interleave: none -- the test is the order a raw delete must take
# (edges, then the node, then the recreate and re-add), each step committed
# before the next; no two of them are meant to overlap.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 47000 AND 47099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 47000 AND 47099;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (47001, 'RawDR', ARRAY['RawDR'], jsonb_build_object('k', 1)),
           (47002, 'RawDR', ARRAY['RawDR'], jsonb_build_object('k', 2));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (47010, 47001, 47002, 'RAWDRL');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 47000 AND 47099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 47000 AND 47099;
}

session s1
# A raw node delete with a live edge fails; the error's hint names DETACH
# DELETE and pdb_purge_node().
step s1_del_node_dirty { DELETE FROM pdb_nodes WHERE node_id = 47001; }
# The order a raw delete must take: edges first, then the node.
step s1_del_edges     { DELETE FROM pdb_edges WHERE from_node = 47001 OR to_node = 47001; }
step s1_del_node      { DELETE FROM pdb_nodes WHERE node_id = 47001; }
step s1_recreate      {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (47001, 'RawDR', ARRAY['RawDR'], jsonb_build_object('k', 1));
}

session s2
step s2_readd { SELECT pdb_add_node_to_graph(47001, 'default') AS edges_joined; }

session chk
step chk_all {
    SELECT (SELECT count(*) FROM pdb_edges
             WHERE edge_id BETWEEN 47000 AND 47099) AS edge_rows,
           (SELECT count(*) FROM pdb_edge_scope
             WHERE edge_id BETWEEN 47000 AND 47099) AS scope_rows,
           (SELECT count(*) FROM pdb_nodes
             WHERE node_id = 47001) AS node_rows;
}

# The delete with an edge fails; edges first, then the node, succeeds; the
# node recreated and re-added to the default graph from another session
# brings back no edge (zero edge rows, zero pdb_edge_scope rows).
permutation s1_del_node_dirty s1_del_edges s1_del_node s1_recreate s2_readd chk_all
