# Isolation test: graph projection beside queries and writes.  Verifies
# pdb_graph_project and pdb_graph_project_drop don't deadlock when another
# session is querying the graph, and that a projection is built from the
# projecting transaction's snapshot: a node another session has not
# committed is not projected (20 nodes); projected again after the
# commit, it is (21).

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_type = 'PROJ_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoProj';

    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT 9100 + i, 'IsoProj',
           jsonb_build_object('name', 'proj_' || i, 'score', i * 10)
    FROM generate_series(1, 20) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 9100 + i);

    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 91000 + i, 9100 + i, 9100 + i + 1, 'PROJ_LINK'
    FROM generate_series(1, 19) i;

    SELECT pdb_graph_project_drop('iso_proj_test');
}

teardown
{
    SELECT pdb_graph_project_drop('iso_proj_test');
    DELETE FROM pdb_edges WHERE edge_type = 'PROJ_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoProj';
}

session s1
step s1_project {
    SELECT (pdb_graph_project('iso_proj_test',
        jsonb_build_object('node_types', jsonb_build_array('IsoProj'), 'edge_types', jsonb_build_array('PROJ_LINK'))
    ))->>'node_count' AS nodes;
}
step s1_drop_project {
    SELECT pdb_graph_project_drop('iso_proj_test');
}

session s2
step s2_begin { BEGIN; }
step s2_commit { COMMIT; }
step s2_query {
    SELECT count(*) AS cnt FROM pdb_nodes WHERE node_type = 'IsoProj';
}
step s2_add_node {
    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT 9199, 'IsoProj', jsonb_build_object('name', 'extra')
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = 9199);
}

permutation s1_project s2_query s1_drop_project
permutation s2_add_node s1_project s2_query
permutation s1_project s2_add_node s1_drop_project s2_query
permutation s2_begin s2_add_node s1_project s2_query s2_commit s1_drop_project s1_project
