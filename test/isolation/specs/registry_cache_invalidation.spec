# Isolation test: a registry change reaches a session that kept the old answer
#
# The statement triggers on pdb_nodes keep, per backend, what the property
# registries and the full-text index registry say.  s2 writes a node first,
# so it holds "nothing registered" for both.  s1 then registers a hot
# property and a full-text index.  A commit is visible before its
# invalidations are sent, so a registering transaction holds node writers
# off until it ends: s2's next write waits for s1, then bumps the property
# epoch and writes the document, having run no other statement in between.
# An update of a registry row that changes no registered key (the build
# settling a column's kind) holds nobody off.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_id = 925501;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (925501, 'IsoRegCache', ARRAY['IsoRegCache'], jsonb_build_object('k', 0, 'bio', 'none'));
    INSERT INTO pdb_store_node_columns (node_type, prop_key, kind)
    VALUES ('IsoRegCache', 'unwritten', 'auto');
    CREATE TABLE IF NOT EXISTS iso_regcache_epoch (at text PRIMARY KEY, epoch bigint);
    DELETE FROM iso_regcache_epoch;
}

teardown
{
    SELECT pdb_fulltext_drop_index('iso_regcache_ft');
    DELETE FROM pdb_store_hot_properties WHERE node_type = 'IsoRegCache';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoRegCache';
    DELETE FROM pdb_nodes WHERE node_id = 925501;
    DROP TABLE IF EXISTS iso_regcache_epoch;
}

session s1
step s1_begin { BEGIN; }
step s1_register
{
    INSERT INTO pdb_store_hot_properties (prop_key, node_type) VALUES ('k', 'IsoRegCache');
    SELECT pdb_fulltext_create_index('nodes', 'iso_regcache_ft', ARRAY['bio']);
}
step s1_settle_kind
{
    UPDATE pdb_store_node_columns SET kind = 'int64'
     WHERE node_type = 'IsoRegCache' AND prop_key = 'unwritten';
}
step s1_commit { COMMIT; }

session s2
step s2_write1
{
    INSERT INTO iso_regcache_epoch SELECT 'start', epoch FROM pdb_store_prop_epoch;
    UPDATE pdb_nodes SET properties = jsonb_build_object('k', 1, 'bio', 'first') WHERE node_id = 925501;
    SELECT p.epoch - e.epoch AS epoch_moved
      FROM pdb_store_prop_epoch p, iso_regcache_epoch e WHERE e.at = 'start';
}
step s2_write2
{
    UPDATE pdb_nodes SET properties = jsonb_build_object('k', 2, 'bio', 'second lighthouse') WHERE node_id = 925501;
}
step s2_read
{
    SELECT p.epoch - e.epoch AS epoch_moved
      FROM pdb_store_prop_epoch p, iso_regcache_epoch e WHERE e.at = 'start';
    SELECT document @@ to_tsquery('english', 'lighthouse') AS document_current
      FROM pdb_node_fulltext WHERE nid = 925501 AND index_name = 'iso_regcache_ft';
}

# The write waits for the registration and then sees it.
permutation s2_write1 s1_begin s1_register s2_write2 s1_commit s2_read
# Registered and committed between two of s2's statements.
permutation s2_write1 s1_begin s1_register s1_commit s2_write2 s2_read
# A settled kind changes no key: the write does not wait, and nothing moves.
permutation s2_write1 s1_begin s1_settle_kind s2_write2 s2_read s1_commit
