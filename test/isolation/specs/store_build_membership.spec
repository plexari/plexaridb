# Isolation test: a relationship's default-graph bit, written while another
# session builds the store
#
# An UPDATE of pdb_edges.in_default stages the edge's old version out and
# its new version in.  A build that runs while the write is uncommitted
# holds it back; the build after the commit folds it.  Through both, the
# bit stays on the edge it was written to: the column reads it, and a
# default-graph walk follows exactly the edges that carry it, outgoing and
# incoming alike.  Every node's run mixes outgoing and incoming entries,
# so the build's run sort moves entries and each entry's membership has to
# move with it.
#
# Two permutations, one per direction of the bit: 926802->926803 goes out
# of the default graph, and 926803->926801 (out since the setup) comes back.
# A named graph exists for the length of each permutation: with the default
# graph alone in the catalog every row reads as a member and the walks do
# not consult the bit.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926800 AND 926899
                             OR to_node BETWEEN 926800 AND 926899;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926800 AND 926899;
    DO $$ BEGIN
        PERFORM pdb_create_graph('iso_build_member')
          WHERE NOT EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'iso_build_member');
    END $$;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoBuildMember', ARRAY['IsoBuildMember']
    FROM generate_series(926801, 926803) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (926801, 926802, 'ISO_BUILD_MEMBER'), (926802, 926803, 'ISO_BUILD_MEMBER'),
           (926803, 926801, 'ISO_BUILD_MEMBER');
    UPDATE pdb_edges SET in_default = false WHERE from_node = 926803 AND to_node = 926801;
}
# The build runs in its own transaction, so it takes in the committed
# setup rows.
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926800 AND 926899
                             OR to_node BETWEEN 926800 AND 926899;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926800 AND 926899;
    COMMIT;
    DO $$ BEGIN
        PERFORM pdb_drop_graph('iso_build_member'::text, true)
          WHERE EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'iso_build_member');
    END $$;
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session writer
step w_begin    { BEGIN; }
step w_out      { UPDATE pdb_edges SET in_default = false
                   WHERE from_node = 926802 AND to_node = 926803; }
step w_back     { UPDATE pdb_edges SET in_default = true
                   WHERE from_node = 926803 AND to_node = 926801; }
step w_commit   { COMMIT; }

session builder
step b_build    { SELECT pdb_graph_store_build() IS NOT NULL AS built; }
step b_read
{
    SET plexaridb.current_graph = 'default';
    SELECT string_agg(from_node || '>' || to_node || ':' || in_default, ' '
                      ORDER BY from_node) AS bits,
           (SELECT array_agg(x ORDER BY x)
              FROM unnest(pdb_bfs_traversal(926801, 3, 'outgoing')) x) AS out_from_801,
           (SELECT array_agg(x ORDER BY x)
              FROM unnest(pdb_bfs_traversal(926801, 1, 'incoming')) x) AS in_to_801,
           (SELECT array_agg(x ORDER BY x)
              FROM unnest(pdb_bfs_traversal(926803, 1, 'incoming')) x) AS in_to_803
      FROM pdb_edges_topology
     WHERE from_node BETWEEN 926800 AND 926899;
}

permutation w_begin w_out b_build b_read w_commit b_read b_build b_read
permutation w_begin w_back b_build b_read w_commit b_read b_build b_read
