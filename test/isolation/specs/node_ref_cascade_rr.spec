# Isolation test: the reference rule's cascade under REPEATABLE READ
#
# A node's delete takes the rows that name it in the side tables (here
# pdb_node_embeddings) with it, as an ON DELETE CASCADE foreign key would.
# Like a foreign key's cascade, it deletes under the latest snapshot and
# cross-checks the transaction's: under REPEATABLE READ a row another
# transaction committed after the snapshot is not left behind as an
# orphan; the deleting transaction fails with a serialization failure, as
# a foreign key's cascade does.  Under READ COMMITTED the cascade takes the
# row.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (925001, 'IsoRefCascade', ARRAY['IsoRefCascade']);
}

teardown
{
    DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 925000 AND 925099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 925000 AND 925099;
}

session s1
step s1_rr    { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) AS seen FROM pdb_node_embeddings WHERE nid = 925001; }
step s1_rc    { BEGIN; SELECT count(*) AS seen FROM pdb_node_embeddings WHERE nid = 925001; }
step s1_del   { DELETE FROM pdb_nodes WHERE node_id = 925001; }
step s1_commit { COMMIT; }

session s2
step s2_embed { INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (925001, ARRAY[1.0, 2.0]::real[]); }
step s2_check
{
    SELECT count(*) AS nodes FROM pdb_nodes WHERE node_id = 925001;
    SELECT count(*) AS embeddings FROM pdb_node_embeddings WHERE nid = 925001;
}

# REPEATABLE READ: the embedding committed after s1's snapshot; the cascade
# would have to delete a row the transaction cannot see, so the delete fails
# rather than orphaning it.  The node and its embedding both survive.
permutation s1_rr s2_embed s1_del s1_commit s2_check
# READ COMMITTED: the cascade sees the latest state and takes the row.
permutation s1_rc s2_embed s1_del s1_commit s2_check
