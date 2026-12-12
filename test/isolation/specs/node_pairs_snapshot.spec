# Isolation test: a node index lookup in the store under a snapshot
#
# A node index registered in the store (pdb_store_register_node_index)
# keeps, in the base, (value, node id) pairs sorted by value.
# pdb_store_node_lookup answers from those pairs for every node the delta
# has not changed since the build, and from the node's version that the
# statement's view sees for the rest (the touched nodes), so it is exact
# under the statement's snapshot: another session's
# uncommitted write is not returned; its committed write is under READ
# COMMITTED, and is not under a REPEATABLE READ snapshot taken before the
# commit, until that transaction ends.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoPairs';

    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoPairs', ARRAY['IsoPairs'], jsonb_build_object('n', i - 925000)
    FROM generate_series(925001, 925005) i;
    SELECT pdb_store_register_node_index('IsoPairs', 'n', 'int64');
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoPairs';
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
step s1_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_read   { SELECT array_agg(n ORDER BY n) AS ids FROM pdb_store_node_lookup('IsoPairs', 'n', 3, 10) n; }
step s1_commit { COMMIT; }

session s2
step s2_begin  { BEGIN; }
step s2_write  {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (925010, 'IsoPairs', ARRAY['IsoPairs'], jsonb_build_object('n', 7));
    UPDATE pdb_nodes SET properties = jsonb_build_object('n', 8) WHERE node_id = 925003;
    DELETE FROM pdb_nodes WHERE node_id = 925004;
}
step s2_commit { COMMIT; }

# READ COMMITTED: the write is invisible until it commits, then visible.
permutation s2_begin s2_write s1_read s2_commit s1_read
# REPEATABLE READ: a snapshot taken before the commit keeps its answer.
permutation s1_rr s1_read s2_begin s2_write s2_commit s1_read s1_commit s1_read
