# Isolation test: the last base node assembled, kept, and another session's build
#
# A write reads one node several times a row, so the store keeps the last node it
# assembled from the base (plexaridb.base_node_memo).  The memo is stamped with
# the mapped base.  Here s1 reads a base node's properties (the memo now holds
# them), s2 changes the node, commits and rebuilds the store, and s1 reads the
# node again: it maps the new base, and the stamp no longer matches, so the read
# is the new base's container, not the memo's.  The same with the memo off.
#
# isolation-interleave: none -- the memo is the reading session's own, kept
# between its statements; what is tested is that a later read in that session
# sees another session's committed change and rebuild, so the steps run in turn.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoMemoNode';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (954801, 'IsoMemoNode', ARRAY['IsoMemoNode'], jsonb_build_object('name', 'before')),
           (954802, 'IsoMemoNode', ARRAY['IsoMemoNode'], jsonb_build_object('name', 'other'));
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type = 'IsoMemoNode';
}

session s1
step s1_read     { SELECT pdb_node_props_read(954801) ->> 'name' AS name; }
step s1_memo_off { SET plexaridb.base_node_memo = off; }

session s2
step s2_change   { UPDATE pdb_nodes SET properties = jsonb_build_object('name', 'after') WHERE node_id = 954801; }
step s2_build    { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }

permutation s1_read s2_change s2_build s1_read
permutation s1_memo_off s1_read s2_change s2_build s1_read
