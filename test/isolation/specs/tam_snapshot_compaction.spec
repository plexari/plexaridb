# Isolation test: a pinned scan across ANOTHER session's compaction
#
# tam_snapshot_stability.spec pins the mapping so a rebuild cannot swap the
# BASE under an open snapshot.  This spec is the other half of a concurrent
# reader's snapshot answering what it saw: rows that live in the DELTA when
# the snapshot is taken.  A rebuild in another session folds them into a
# newer base and empties the shared buffer -- so a reader that kept its old
# base but read the delta from the buffer would lose every one of them.
#
# The buffer is a cache of the journal.  A mapping behind the slot's newest
# base reads its delta from the journal, from the position the MAPPED base
# recorded, so the old base plus the journal is exactly the store the
# snapshot saw.  If retention has pruned past that position the read fails
# closed (snapshot too old) rather than answering wrong.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 924000 AND 924099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 924000 AND 924099;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoTamComp', ARRAY['IsoTamComp']
    FROM generate_series(924001, 924005) i;
}

# A base that holds the nodes and none of the edges: the edges are inserted
# after it, and no build follows them, so they are delta rows when s1 reads.
setup
{
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

setup
{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 924000 + i, 924001, 924001 + i, 'iso_tam_comp'
    FROM generate_series(1, 4) i;
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 924000 AND 924099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 924000 AND 924099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup           { BEGIN ISOLATION LEVEL REPEATABLE READ; }
# The rows are delta rows: a delta row's address (its TID, with the high
# block bit set) names an edge by id, where a base row is addressed by its
# entry index.
step s1_first   { SELECT count(*) AS first_read,
                         count(*) FILTER (WHERE (ctid::text::point)[0] >= 2147483648) AS delta_rows
                    FROM pdb_edges_topology WHERE edge_id BETWEEN 924000 AND 924099; }
step s1_second  { SELECT count(*) AS second_read FROM pdb_edges_topology WHERE edge_id BETWEEN 924000 AND 924099; }
step s1_commit  { COMMIT; }
step s1_after   { SELECT count(*) AS after_commit FROM pdb_edges_topology WHERE edge_id BETWEEN 924000 AND 924099; }

session s2
step s2_add_and_rebuild {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (924050, 'IsoTamComp', ARRAY['IsoTamComp']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (924050, 924001, 924050, 'iso_tam_comp');
    SELECT pdb_graph_store_build() AS rebuilt;
}

permutation s1_first s2_add_and_rebuild s1_second s1_commit s1_after
