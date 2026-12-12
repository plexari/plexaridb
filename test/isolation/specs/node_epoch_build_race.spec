# Isolation test: the node epoch a build stamps
#
# A build stamps pdb_store_node_epoch.built to say its base holds every
# committed node write, which lets a label count be answered from the
# base's per-label counts.  It must stamp the epoch it read before it takes
# the delta changes into the new base, and every writer that commits after
# that read must leave the epoch ahead of the stamp.  The bump
# is one per committing transaction, made at its commit, so it cannot be
# skipped by a writer that found the store already stale.  s2 and s3 hold the
# epoch row FOR UPDATE so the build's stamp waits on them, which lands their
# commits between the build's prefix and its stamp deterministically.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_nodes WHERE node_id BETWEEN 924000 AND 924099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoEpochStamp', ARRAY['IsoEpochStamp']
    FROM generate_series(924001, 924003) i;
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    -- The delete commits before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 924000 AND 924099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup
{
    SET plexaridb.expand_csr_topology = on;
    SET plexaridb.count_store_paths = on;
}
step s1_build { SELECT pdb_graph_store_build() AS rebuilt; }
step s1_check
{
    SELECT live = built AS certified FROM pdb_store_node_epoch;
    SELECT pdb_gai_stats_reset();
    SELECT pdb_cypher('MATCH (n:IsoEpochStamp) RETURN count(n) AS c') AS c;
    SELECT pdb_count_store_hits() AS tally_hits;
}

session s2
step s2_insert
{
    BEGIN;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (924050, 'IsoEpochStamp', ARRAY['IsoEpochStamp']);
    SELECT live IS NOT NULL AS row_held FROM pdb_store_node_epoch FOR UPDATE;
}
step s2_commit { COMMIT; }
step s2_first
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (924060, 'IsoEpochStamp', ARRAY['IsoEpochStamp']);
}

session s3
step s3_insert
{
    BEGIN;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (924051, 'IsoEpochStamp', ARRAY['IsoEpochStamp']);
    SELECT live IS NOT NULL AS row_held FROM pdb_store_node_epoch FOR UPDATE;
}
step s3_commit { COMMIT; }

# The writer commits while the build waits at the stamp.  The base lacks its
# node, so the epoch stays stale and the count comes from the table: 4
# (tally_hits is 0).
permutation s2_insert s1_build s2_commit s1_check
# A first writer already made the store stale; a second writer commits while
# the build waits at the stamp.  Its bump is not skipped for the store being
# stale already, so the epoch stays stale and the count is 5.
permutation s2_first s3_insert s1_build s3_commit s1_check
# No writer: the build stamps the current epoch, and the base's per-label
# count answers 3 (tally_hits is 1).
permutation s1_build s1_check
