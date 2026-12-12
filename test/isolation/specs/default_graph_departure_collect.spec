# Isolation test: a departure the delete collects needs no marker; one a
# concurrent named-graph insert keeps does
#
# A Cypher DELETE in the default graph that removes a row's default
# membership by an UPDATE (every caller's route while a named graph exists)
# registers the row first.  The departure trigger skips a registered row,
# and after the row's collection the delete records the marker only if the
# row still exists outside the default graph.  The marker keeps readers
# filtering on in_default, so a row that outlived its collection without it
# would be read as a default-graph member.
#
# s3 adds the node to the named graph in a transaction still open when s1's
# delete reaches it, so s1 waits on the node.  When s3 commits, the
# collection finds the node held by the named graph: it stays there,
# outside the default graph, and the marker is recorded.  When s3 rolls
# back, the node is collected and the marker stays empty.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoDepCol';
    SELECT count(pdb_drop_graph(graph_name)) FROM pdb_graphs WHERE graph_name = 'iso_dep_col';
}
setup
{
    SELECT pdb_default_graph_rederive();
}
setup
{
    SELECT pdb_create_graph('iso_dep_col') > 1 AS created;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoDepCol', ARRAY['IsoDepCol'] FROM generate_series(961891, 961892) i;
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type = 'IsoDepCol';
    SELECT count(pdb_drop_graph(graph_name)) FROM pdb_graphs WHERE graph_name = 'iso_dep_col';
}

session s1
step s1_delete    { SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:IsoDepCol) DELETE n'); }

session s2
step s2_marker    { SELECT count(*) AS marker FROM pdb_default_graph_partial; }
step s2_rows
{
    SELECT node_id, in_default,
           pdb_node_in_graph_id(node_id, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'iso_dep_col')) AS in_named
      FROM pdb_nodes WHERE node_type = 'IsoDepCol' ORDER BY node_id;
}

session s3
step s3_begin     { BEGIN; }
step s3_join      { SELECT pdb_add_node_to_graph(961892, 'iso_dep_col') IS NOT NULL AS added; }
step s3_commit    { COMMIT; }
step s3_rollback  { ROLLBACK; }

permutation s2_marker s3_begin s3_join s1_delete s3_commit s2_rows s2_marker
permutation s2_marker s3_begin s3_join s1_delete s3_rollback s2_rows s2_marker
