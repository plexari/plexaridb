# Isolation test: a row leaving the default graph while another session
# drops the last named graph
#
# While the default graph is the only graph and no row has left it, reads
# skip the membership filter.  The first row to leave it sets the marker in
# pdb_default_graph_partial; a catalog delete that leaves one graph clears
# the marker again when no row is outside the default graph.  That clear
# must not miss a departure still in flight: a departing transaction holds
# the marker table until it ends, so the drop waits for it, then sees the
# departed row and keeps the marker.  The marker is already set here, so
# the departure writes nothing and only its lock stands between the two.
#
# The second permutation is the control: with no departure the same drop
# clears the marker, so the first one's kept marker is the departure's.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926900 AND 926999;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoDepart', ARRAY['IsoDepart'] FROM generate_series(926901, 926902) i;
    UPDATE pdb_nodes SET in_default = false WHERE node_id = 926902;
    UPDATE pdb_nodes SET in_default = true WHERE node_id = 926902;
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926900 AND 926999;
    DELETE FROM pdb_graphs WHERE graph_name = 'iso_depart';
}

session remover
step r_begin    { BEGIN; }
step r_out      { SELECT pdb_remove_node_from_graph(926901, 'default') IS NOT NULL AS removed; }
step r_commit   { COMMIT; }

session dropper
setup           { SET client_min_messages = warning; }
step d_create   { SELECT pdb_create_graph('iso_depart') > 1 AS created; }
step d_drop     { DELETE FROM pdb_graphs WHERE graph_name = 'iso_depart'; }
step d_check    { SELECT (SELECT count(*) FROM pdb_default_graph_partial) AS marker,
                         (SELECT count(*) FROM pdb_cypher('MATCH (n:IsoDepart) RETURN n', jsonb_build_object())) AS visible; }

# The drop waits for the departure, then keeps the marker; the departed
# node is hidden.
permutation d_create r_begin r_out d_drop r_commit d_check
# Control: nothing departs, the drop clears the marker, both nodes read.
permutation d_create d_drop d_check
