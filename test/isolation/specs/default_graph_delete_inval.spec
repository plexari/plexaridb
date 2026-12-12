# Isolation test: a delete in the default graph deletes its rows when an
# invalidation of the graph catalog reaches it between them
#
# While the default graph is the only graph and no row has left it, a
# Cypher DELETE in the default graph deletes the row.  Readers cache that
# answer for the statement, and their cache answers no once any
# invalidation of pdb_graphs reaches the backend -- also a full cache
# reset, which a backend takes when other databases fill the shared
# invalidation queue.  A delete that took that no for a named graph would
# remove the rows' default membership instead (in_default = false), and the
# departure that writes would keep the store's single-graph path off for
# every session of the database.  The delete asks the catalog again instead.
#
# s1's DETACH DELETE stops before its second node at
# plexaridb.debug_store_pause = delete_row, on the advisory lock s2 holds.
#
# The first permutation: s2 commits a write of pdb_graphs that changes
# nothing, whose invalidation s1 takes when the pause ends.  The rows are
# gone, the marker stays empty and the store's health says the database is
# whole.
#
# The second: s2 commits a real named graph holding the last node.  The
# delete must see it -- a delete that missed it would take the row, and its
# membership of the named graph, with it -- so that node only leaves the
# default graph and stays in the named one; the departure is recorded.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoDelInval';
    SELECT pdb_default_graph_rederive();
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoDelInval', ARRAY['IsoDelInval'] FROM generate_series(961831, 961834) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (961841, 961831, 961832, 'IsoDelInvalR'), (961842, 961833, 961834, 'IsoDelInvalR');
}

teardown
{
    SELECT count(pdb_drop_graph(graph_name)) FROM pdb_graphs WHERE graph_name = 'iso_del_inval';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoDelInval';
}

session s1
step s1_pause     { SET plexaridb.debug_store_pause = 'delete_row'; }
step s1_delete    { SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:IsoDelInval) DETACH DELETE n'); }
step s1_reset     { RESET plexaridb.debug_store_pause; }

session s2
step s2_marker
{
    SELECT count(*) AS marker FROM pdb_default_graph_partial;
    SELECT default_graph_partial FROM pdb_graph_store_health();
}
step s2_hold      { SELECT pg_advisory_lock(x'5044425041555345'::bigint + 9) IS NOT NULL AS held; }
step s2_inval     { UPDATE pdb_graphs SET graph_name = graph_name WHERE graph_id = 1; }
step s2_named
{
    SELECT pdb_create_graph('iso_del_inval') > 1 AS created;
    SELECT pdb_add_node_to_graph(961834, 'iso_del_inval') IS NOT NULL AS added;
}
step s2_release   { SELECT pg_advisory_unlock(x'5044425041555345'::bigint + 9) AS released; }
step s2_rows
{
    SELECT node_id, in_default,
           pdb_node_in_graph_id(node_id, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'iso_del_inval')) AS in_named
      FROM pdb_nodes WHERE node_type = 'IsoDelInval' ORDER BY node_id;
}

permutation s2_marker s2_hold s1_pause s1_delete s2_inval s2_release s1_reset s2_rows s2_marker
permutation s2_hold s1_pause s1_delete s2_named s2_release s1_reset s2_rows s2_marker
