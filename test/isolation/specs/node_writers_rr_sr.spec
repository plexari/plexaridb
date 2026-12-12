# Isolation test: node writers under REPEATABLE READ and SERIALIZABLE both commit
#
# Every transaction that commits a node write records itself for the node
# epoch, and its per-label count changes, at commit.  Each writer records
# them as rows it inserts, never as an UPDATE of one shared row, which
# would make two REPEATABLE READ or SERIALIZABLE node writers conflict at
# COMMIT whatever their labels (40001 on the shared row), so both commit.
#
# Each permutation: two writers take their snapshots, each inserts a node,
# both commit.  The reader then sees both nodes and both counts, the epoch
# stale (live <> built: two writers the base lacks), and after a build the
# epoch current and the count served from the store's per-label node
# counts.  Each permutation's store holds four nodes, as the one before it
# did: the per-label counts, cached per backend, are keyed on the store's
# build id too, or they would answer the previous store's count (2 for
# IsoWrA where 3 is right).

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (921001, 'IsoWrA', ARRAY['IsoWrA']),
           (921002, 'IsoWrB', ARRAY['IsoWrB']);
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

session w1
step w1_rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step w1_sr   { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS began; }
step w1_a    { INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (921011, 'IsoWrA', ARRAY['IsoWrA']); }
step w1_commit { COMMIT; }

session w2
step w2_rr   { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step w2_sr   { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS began; }
step w2_a    { INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (921012, 'IsoWrA', ARRAY['IsoWrA']); }
step w2_b    { INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (921022, 'IsoWrB', ARRAY['IsoWrB']); }
step w2_commit { COMMIT; }

session r
setup
{
    SET plexaridb.count_store_paths = on;
}
step r_check
{
    SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 921000 AND 921099) AS nodes,
           (SELECT count FROM pdb_label_counts WHERE label = 'IsoWrA') AS a_count,
           (SELECT count FROM pdb_label_counts WHERE label = 'IsoWrB') AS b_count,
           (SELECT live - built FROM pdb_store_node_epoch) AS writers_since_build;
    SELECT pdb_cypher('MATCH (n:IsoWrA) RETURN count(n) AS c') AS a_match;
}
step r_build
{
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
    SELECT live = built AS current FROM pdb_store_node_epoch;
    SELECT pdb_gai_stats_reset();
    SELECT pdb_cypher('MATCH (n:IsoWrA) RETURN count(n) AS c') AS a_match;
    SELECT pdb_count_store_hits() AS tally_hits;
}

# REPEATABLE READ, different labels.
permutation w1_rr w2_rr w1_a w2_b w1_commit w2_commit r_check r_build
# REPEATABLE READ, the same label.
permutation w1_rr w2_rr w1_a w2_a w1_commit w2_commit r_check r_build
# SERIALIZABLE, different labels.
permutation w1_sr w2_sr w1_a w2_b w1_commit w2_commit r_check r_build
# SERIALIZABLE, the same label.
permutation w1_sr w2_sr w1_a w2_a w1_commit w2_commit r_check r_build
