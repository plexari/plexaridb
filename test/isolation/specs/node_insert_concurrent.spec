# Isolation test: concurrent node inserts.
#
# A node insert takes a lock on its node id's stripe (a range of ids) in a
# mode that only a delete or a FOR UPDATE conflicts with, and marks its id
# with a transaction-scoped advisory lock on that exact id.  So bulk
# inserts of different ids neither wait on each other nor deadlock, and two
# inserts of one id make one node: the second waits on the first's mark and
# is refused (or inserts when the first rolled back).  A transaction keeps
# at most 256 marks; an insert past them is unmarked, and of two such
# inserts of one id the second to commit is refused.  A delete and a
# reinsert of one id still serialize on the stripe lock.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'W460I';
}

setup
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9460900, 'W460I', ARRAY['W460I']);
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type = 'W460I';
}

session s1
step s1_begin { BEGIN; }
step s1_bulk {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT pdb_next_node_id(), 'W460I', ARRAY['W460I'] FROM generate_series(1, 3000);
}
step s1_bulk_explicit {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 9461000 + 2 * i, 'W460I', ARRAY['W460I'] FROM generate_series(1, 3000) i;
}
step s1_one {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9460500, 'W460I', ARRAY['W460I']);
}
step s1_delete { DELETE FROM pdb_nodes WHERE node_id = 9460900; }
step s1_commit { COMMIT; }
step s1_rollback { ROLLBACK; }

session s2
step s2_begin { BEGIN; }
step s2_bulk {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT pdb_next_node_id(), 'W460I', ARRAY['W460I'] FROM generate_series(1, 3000);
}
step s2_bulk_explicit {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 9461001 + 2 * i, 'W460I', ARRAY['W460I'] FROM generate_series(1, 3000) i;
}
step s2_one {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9460500, 'W460I', ARRAY['W460I']);
}
step s2_late {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9467000, 'W460I', ARRAY['W460I']);
}
step s2_reinsert {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9460900, 'W460I', ARRAY['W460I']);
}
step s2_commit { COMMIT; }

session s3
step s3_count {
    SELECT count(*) AS nodes, count(DISTINCT node_id) AS ids
      FROM pdb_nodes WHERE node_type = 'W460I';
}
step s3_one {
    SELECT count(*) AS copies FROM pdb_nodes WHERE node_id = 9460500;
}
step s3_late {
    SELECT count(*) AS copies FROM pdb_nodes WHERE node_id = 9467000;
}

# Bulk inserts of drawn ids, interleaved: neither waits, both commit.
permutation s1_begin s1_bulk s2_begin s2_bulk s1_commit s2_commit s3_count
# Bulk inserts of interleaved explicit ids, so the two share every stripe:
# neither waits, both commit.
permutation s1_begin s1_bulk_explicit s2_begin s2_bulk_explicit s2_commit s1_commit s3_count
# One id twice: the second waits on the first's mark, and is refused.
permutation s1_begin s1_one s2_begin s2_one s1_commit s2_commit s3_one
# One id twice, the first rolled back: the second inserts the node.
permutation s1_begin s1_one s2_begin s2_one s1_rollback s2_commit s3_one
# An id that a bulk insert wrote past its 256 marks (its row 3,000),
# inserted by another transaction: no wait, and the second commit is
# refused.
permutation s1_begin s1_bulk_explicit s2_begin s2_late s1_commit s2_commit s3_late
# An insert past its own transaction's marks still waits on an id another
# transaction holds marked; then it is refused, or inserts when the holder
# rolls back.
permutation s1_begin s1_one s2_begin s2_bulk_explicit s2_one s1_commit s2_commit s3_one
permutation s1_begin s1_one s2_begin s2_bulk_explicit s2_one s1_rollback s2_commit s3_one
# A delete then a reinsert of one id: the insert waits for the delete.
permutation s1_begin s1_delete s2_begin s2_reinsert s1_commit s2_commit s3_count
