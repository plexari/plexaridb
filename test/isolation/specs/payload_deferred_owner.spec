# A payload row may be written before its relationship (the pdb_edges
# view's flush does); at commit the store resolves it against the
# relationship this transaction created.  Only that one: a relationship
# another transaction committed meanwhile under the same id is not this
# payload's.  Were it attached to whichever transaction committed that id
# first, a session could write properties onto another tenant's
# relationship by planting them at its id.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'ISO359_REL';
    DELETE FROM pdb_nodes WHERE node_type = 'Iso359';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
      (9359501, 'Iso359', ARRAY['Iso359'], jsonb_build_object()),
      (9359502, 'Iso359', ARRAY['Iso359'], jsonb_build_object());
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'ISO359_REL';
    DELETE FROM pdb_nodes WHERE node_type = 'Iso359';
}

session s1
step s1_begin   { BEGIN; }
step s1_plant   { INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (93595001, jsonb_build_object('planted', true)); }
step s1_commit  { COMMIT; }

session s2
step s2_edge    { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
                  VALUES (93595001, 9359501, 9359502, 'ISO359_REL', jsonb_build_object()); }
step s2_build   { SET plexaridb.csr_neighbor_ids = on; SELECT pdb_graph_store_build() AS built; }
step s2_read    { SELECT edge_id, properties FROM pdb_edges WHERE edge_id = 93595001; }

# s2 creates the relationship and commits while s1's payload waits for its
# own: s1's commit is refused, and the relationship keeps no planted
# property.
permutation s1_begin s1_plant s2_edge s1_commit s2_read
# The same once a rebuild has moved s2's relationship into the base with its
# edge ids (plexaridb.csr_neighbor_ids on): the commit's check does not take
# the committed relationship in the base for the payload's own.
permutation s1_begin s1_plant s2_edge s2_build s1_commit s2_read
