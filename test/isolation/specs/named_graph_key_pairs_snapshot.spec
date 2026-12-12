# Isolation test: a lookup by a property value in the default graph, under a
# snapshot older than the store's base, in a catalog with a named graph
#
# A scan with an equality on a declared key asks the store which nodes hold
# the value and keeps its own conditions as the check.  The base leaves out a
# node that was outside the default graph when the build read it, and holds
# each node's value as the build read it.  A REPEATABLE READ transaction that
# began before a node left the default graph, or before its value changed,
# still sees the node as it was.  A build folds in only the changes every
# live snapshot sees, so such a node stays one the store checks under the
# reader's snapshot, and the transaction finds it after the build as before.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_nodes WHERE node_id BETWEEN 927000 AND 927099;
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoKeyPairs';
    SELECT pdb_create_graph('iso_key_pairs_other') IS NOT NULL AS named_graph
     WHERE NOT EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'iso_key_pairs_other');

    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoKeyPairs', ARRAY['IsoKeyPairs'], jsonb_build_object('k', i - 927000)
    FROM generate_series(927001, 927005) i;
    SELECT pdb_store_register_node_index('IsoKeyPairs', 'k', 'int64');
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;  -- bare-build: the isolation database has no helper
}

teardown
{
    BEGIN;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 927000 AND 927099;
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoKeyPairs';
    COMMIT;
    SELECT pdb_drop_graph('iso_key_pairs_other'::text, true) IS NOT NULL AS dropped;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;  -- bare-build: the isolation database has no helper; teardown only
}

session s1
step s1_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_snap   { SELECT count(*) AS graphs FROM pdb_graphs WHERE graph_name = 'iso_key_pairs_other'; }
step s1_read   { SELECT r::text AS found FROM pdb_cypher('MATCH (n:IsoKeyPairs) WHERE n.k = 3 RETURN n.k AS k') r; }
step s1_commit { COMMIT; }

session s2
# The build's notice counts the database's rows, which other specs change.
setup          { SET client_min_messages = warning; }
step s2_leave  { UPDATE pdb_nodes SET in_default = false WHERE node_id = 927003; }
step s2_change { UPDATE pdb_nodes SET properties = jsonb_build_object('k', 4) WHERE node_id = 927003; }
step s2_build  {
    SELECT pdb_graph_store_build() IS NOT NULL AS built;  -- bare-build: the isolation database has no helper
}

# READ COMMITTED: the node is found, and is not once it has left, before
# and after the build that folds the departure in.
permutation s1_read s2_leave s1_read s2_build s1_read
# REPEATABLE READ: the snapshot was taken before the node left, so the
# transaction finds it, though the base it reads was built afterwards.
permutation s1_rr s1_snap s2_leave s2_build s1_read s1_commit s1_read
# REPEATABLE READ: the snapshot was taken before the value changed, so the
# transaction still finds the node by its old value, though the base it
# reads was built afterwards and holds the new one.
permutation s1_rr s1_snap s2_change s2_build s1_read s1_commit s1_read
