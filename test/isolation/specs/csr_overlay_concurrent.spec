# Isolation test: the overlay reader sees edges written since the build,
# including one another session commits.
#
# With plexaridb.expand_use_graph_reader = 'auto', an Expand reads through
# the overlay reader (graph_reader_csr_overlay) when the delta holds
# changes: the base plus the edges written since it was built.  Where
# pdb_edges_topology is in the store, as the extension creates it, the
# reader reads a view under the statement's snapshot; where it is a heap
# table, it reads the base's run and then the edges whose xmin is newer
# than the build's horizon.
#
# Setup builds the store over five nodes, then writes four edges from the
# hub (node 921001), so the edges are delta rows.  s2 adds a new node and
# an edge to it from the hub:
#
#   - committed before s1 expands from the hub, s1 counts five neighbors;
#   - committed while s1 holds a REPEATABLE READ transaction, s1 counts
#     four until it starts again, then five;
#   - uncommitted, s1 counts four, then five after the commit.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 921000 AND 921099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoCsrOverlay', ARRAY['IsoCsrOverlay']
    FROM generate_series(921001, 921005) i;
}
setup
{
    -- Build the CSR, in its own transaction: a build takes in committed
    -- writes only, and the nodes are store rows.  This captures
    -- build_xid_horizon = current xid - 1.
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}
setup
{
    -- The edges stay delta rows, as they were when written beside the build.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 921000 + i, 921001, 921001 + i, 'overlay_edge'
    FROM generate_series(1, 4) i;

    -- Force GUCs into the configuration the overlay path needs.
    SET plexaridb.expand_use_graph_reader = 'auto';
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 921000 AND 921099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup        { SET plexaridb.expand_use_graph_reader = 'auto'; }
step s1_rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_commit { COMMIT; }
step s1_count_neighbors {
    SELECT count(*) AS neighbors
    FROM pdb_cypher(
        'MATCH (a:IsoCsrOverlay)-[:overlay_edge]->(b) '
        || 'WHERE id(a) = 921001 RETURN id(b) AS bid');
}

session s2
step s2_begin { BEGIN; }
step s2_commit { COMMIT; }
step s2_insert_committed {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (921050, 'IsoCsrOverlay', ARRAY['IsoCsrOverlay']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (921050, 921001, 921050, 'overlay_edge');
}

# s2 inserts and commits, then s1 reads: the four setup edges and s2's
# edge, five neighbors.
permutation s2_insert_committed s1_count_neighbors

# A REPEATABLE READ snapshot does not count the edge committed after it.
permutation s1_rr s1_count_neighbors s2_insert_committed s1_count_neighbors s1_commit s1_count_neighbors

# An uncommitted edge is not counted by another session.
permutation s2_begin s2_insert_committed s1_count_neighbors s2_commit s1_count_neighbors
