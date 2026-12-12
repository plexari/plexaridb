# Isolation test: a change-log consumer beside concurrent node writes.
# Every committed change is delivered once, in commit order: a transaction
# that drew a lower seq_id and commits after one with a higher seq_id is
# delivered in the next batch, not skipped; a batch smaller than the
# pending changes leaves the rest for the next poll; a poll repeated before
# its commit delivers the same batch again.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoCdc';
    DELETE FROM pdb_cdc_log WHERE entity_type = 'IsoCdc';
    DELETE FROM pdb_cdc_offsets WHERE consumer_group = 'iso_test';
}

# The consumer starts in its own transaction, after the cleanup above
# committed, so it is delivered only what the steps write.
setup
{
    SELECT pdb_cdc_consumer_start('iso_test', 'nodes');
}

teardown
{
    DELETE FROM pdb_cdc_log WHERE entity_type = 'IsoCdc';
    DELETE FROM pdb_cdc_offsets WHERE consumer_group = 'iso_test';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoCdc';
}

session s1
step s1_poll {
    SELECT op, entity_id FROM pdb_cdc_poll('iso_test', 'nodes', 100)
     WHERE entity_type = 'IsoCdc';
}
step s1_poll2 {
    SELECT op, entity_id FROM pdb_cdc_poll('iso_test', 'nodes', 2)
     WHERE entity_type = 'IsoCdc';
}
step s1_commit {
    SELECT pdb_cdc_commit('iso_test', 'nodes',
                          (SELECT pending_seq FROM pdb_cdc_offsets
                            WHERE consumer_group = 'iso_test' AND topic = 'nodes'));
}
step s1_status {
    SELECT topic, lag FROM pdb_cdc_status('iso_test');
}

session s2
step s2_begin { BEGIN; }
step s2_insert {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (4001, 'IsoCdc', ARRAY['IsoCdc'], jsonb_build_object('name', 'early'));
}
step s2_commit { COMMIT; }

session s3
step s3_insert {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 4100 + i, 'IsoCdc', ARRAY['IsoCdc'], jsonb_build_object('name', 'cdc_' || i)
      FROM generate_series(1, 5) i;
}
step s3_update {
    UPDATE pdb_nodes SET properties = jsonb_set(properties, ARRAY['updated'], 'true')
     WHERE node_type = 'IsoCdc' AND node_id > 4100;
}

# a lower seq_id committed after a higher one: delivered in the next batch
permutation s2_begin s2_insert s3_insert s1_poll s1_commit s2_commit s1_poll s1_commit s1_status
# a batch of two over five pending, and a poll repeated before its commit
permutation s3_insert s1_poll2 s1_poll2 s1_commit s1_poll2 s1_commit s1_poll2 s1_commit s1_poll s1_status
# an update after the inserts: one transaction's rows after the other's
permutation s3_insert s3_update s1_poll s1_commit s1_status
