# Isolation test: one payload per relationship, across committers.
#
# A relationship's payload row is unique on edge_id, as a primary key would
# make it.  Each case runs twice: against pdb_edge_payload, and against a
# plain table with a primary key on edge_id, driven the same way.  The two
# must agree on which statement fails, with what, and on the row left.
#
# Two inserts of one id: the second waits for the first's transaction and
# is refused when it commits, inserts when it rolls back.  Under REPEATABLE
# READ a payload committed after the snapshot is still a duplicate.  Past
# the 256 marks a transaction keeps, an insert does not wait: of two such
# inserts the second to commit is refused, at its commit rather than its
# insert (the plain table refuses at the insert), and the row left is the
# same.  The pdb_edges view's update path locks the relationship, then
# updates or inserts the payload: under READ COMMITTED the second writer
# applies on top, under REPEATABLE READ it is refused.  An insert after
# another transaction's delete waits for it, then inserts.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'IsoPlR';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoPlN';
    DROP TABLE IF EXISTS iso_pl_top, iso_pl_ref;
}
setup
{
    CREATE TABLE iso_pl_top (edge_id bigint PRIMARY KEY);
    CREATE TABLE iso_pl_ref (edge_id bigint PRIMARY KEY REFERENCES iso_pl_top,
                             properties jsonb, weight real);
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9465500, 'IsoPlN', ARRAY['IsoPlN']), (9465501, 'IsoPlN', ARRAY['IsoPlN']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT g, 9465500, 9465501, 'IsoPlR'
      FROM generate_series(9465600, 9465602) g
    UNION ALL
    SELECT g, 9465500, 9465501, 'IsoPlR'
      FROM generate_series(9465700, 9466299) g;
    INSERT INTO iso_pl_top
    SELECT g FROM generate_series(9465600, 9465602) g
    UNION ALL
    SELECT g FROM generate_series(9465700, 9466299) g;
    UPDATE pdb_edges SET properties = jsonb_build_object('s', 'old') WHERE edge_id = 9465602;
    INSERT INTO iso_pl_ref VALUES (9465602, jsonb_build_object('s', 'old'), NULL);
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'IsoPlR';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoPlN';
    DROP TABLE IF EXISTS iso_pl_ref, iso_pl_top;
}

session s1
step s1_begin    { BEGIN; }
step s1_ins      { INSERT INTO pdb_edge_payload (edge_id, properties, weight)
                   VALUES (9465600, jsonb_build_object('s', 'A'), 2.0); }
step s1_ref      { INSERT INTO iso_pl_ref VALUES (9465600, jsonb_build_object('s', 'A'), 2.0); }
step s1_bulk     { INSERT INTO pdb_edge_payload (edge_id, properties)
                   SELECT g, jsonb_build_object('b', 1) FROM generate_series(9465700, 9465999) g; }
step s1_bulk_ref { INSERT INTO iso_pl_ref (edge_id, properties)
                   SELECT g, jsonb_build_object('b', 1) FROM generate_series(9465700, 9465999) g; }
step s1_view     { UPDATE pdb_edges SET properties = jsonb_build_object('s', 'A') WHERE edge_id = 9465601; }
step s1_view_ref {
    SELECT 1 AS locked FROM iso_pl_top WHERE edge_id = 9465601 FOR UPDATE;
    UPDATE iso_pl_ref SET properties = jsonb_build_object('s', 'A') WHERE edge_id = 9465601;
    INSERT INTO iso_pl_ref (edge_id, properties)
    SELECT 9465601, jsonb_build_object('s', 'A')
     WHERE NOT EXISTS (SELECT 1 FROM iso_pl_ref WHERE edge_id = 9465601);
}
step s1_del      { DELETE FROM pdb_edge_payload WHERE edge_id = 9465602; }
step s1_del_ref  { DELETE FROM iso_pl_ref WHERE edge_id = 9465602; }
step s1_reins    { INSERT INTO pdb_edge_payload (edge_id, properties)
                   VALUES (9465602, jsonb_build_object('s', 'mine')); }
step s1_reins_ref { INSERT INTO iso_pl_ref (edge_id, properties)
                    VALUES (9465602, jsonb_build_object('s', 'mine')); }
step s1_commit   { COMMIT; }
step s1_rollback { ROLLBACK; }

session s2
step s2_begin    { BEGIN; }
step s2_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step s2_ins      { INSERT INTO pdb_edge_payload (edge_id, properties, weight)
                   VALUES (9465600, jsonb_build_object('s', 'B'), 3.0); }
step s2_ref      { INSERT INTO iso_pl_ref VALUES (9465600, jsonb_build_object('s', 'B'), 3.0); }
step s2_bulk     { INSERT INTO pdb_edge_payload (edge_id, properties)
                   SELECT g, jsonb_build_object('b', 2) FROM generate_series(9466000, 9466299) g; }
step s2_bulk_ref { INSERT INTO iso_pl_ref (edge_id, properties)
                   SELECT g, jsonb_build_object('b', 2) FROM generate_series(9466000, 9466299) g; }
step s2_view     { UPDATE pdb_edges SET properties = jsonb_build_object('s', 'B') WHERE edge_id = 9465601; }
step s2_view_ref {
    SELECT 1 AS locked FROM iso_pl_top WHERE edge_id = 9465601 FOR UPDATE;
    UPDATE iso_pl_ref SET properties = jsonb_build_object('s', 'B') WHERE edge_id = 9465601;
    INSERT INTO iso_pl_ref (edge_id, properties)
    SELECT 9465601, jsonb_build_object('s', 'B')
     WHERE NOT EXISTS (SELECT 1 FROM iso_pl_ref WHERE edge_id = 9465601);
}
step s2_ins_del  { INSERT INTO pdb_edge_payload (edge_id, properties)
                   VALUES (9465602, jsonb_build_object('s', 'new')); }
step s2_ins_del_ref { INSERT INTO iso_pl_ref (edge_id, properties)
                      VALUES (9465602, jsonb_build_object('s', 'new')); }
step s2_commit   { COMMIT; }

# A writer of another relationship, still open while the others check.
session s4
step s4_begin    { BEGIN; }
step s4_other    { INSERT INTO pdb_edge_payload (edge_id, properties)
                   VALUES (9466299, jsonb_build_object('o', 1)); }
step s4_other_ref { INSERT INTO iso_pl_ref (edge_id, properties)
                    VALUES (9466299, jsonb_build_object('o', 1)); }
step s4_commit   { COMMIT; }

session s3
step s3_read {
    SELECT edge_id, properties, weight FROM pdb_edge_payload
     WHERE edge_id BETWEEN 9465600 AND 9465602 ORDER BY edge_id;
}
step s3_ref {
    SELECT edge_id, properties, weight FROM iso_pl_ref
     WHERE edge_id BETWEEN 9465600 AND 9465602 ORDER BY edge_id;
}

# Two inserts: the second waits, then is refused.
permutation s1_begin s1_ins s2_begin s2_ins s1_commit s2_commit s3_read
permutation s1_begin s1_ref s2_begin s2_ref s1_commit s2_commit s3_ref
# The first rolls back: the second inserts.
permutation s1_begin s1_ins s2_begin s2_ins s1_rollback s2_commit s3_read
permutation s1_begin s1_ref s2_begin s2_ref s1_rollback s2_commit s3_ref
# REPEATABLE READ, the first committed after the second's snapshot.
permutation s2_rr s1_begin s1_ins s1_commit s2_ins s2_commit s3_read
permutation s2_rr s1_begin s1_ref s1_commit s2_ref s2_commit s3_ref
# Past the marks: no wait; the second to commit is refused.
permutation s1_begin s1_bulk s2_begin s2_bulk s1_ins s2_ins s1_commit s2_commit s3_read
permutation s1_begin s1_bulk_ref s2_begin s2_bulk_ref s1_ref s2_ref s1_commit s2_commit s3_ref
# The view's update path, READ COMMITTED: the second applies on top.
permutation s1_begin s1_view s2_begin s2_view s1_commit s2_commit s3_read
permutation s1_begin s1_view_ref s2_begin s2_view_ref s1_commit s2_commit s3_ref
# The view's update path, REPEATABLE READ: the second is refused.
permutation s2_rr s1_begin s1_view s2_view s1_commit s2_commit s3_read
permutation s2_rr s1_begin s1_view_ref s2_view_ref s1_commit s2_commit s3_ref
# An insert after another's delete waits for it, then inserts.
permutation s1_begin s1_del s2_begin s2_ins_del s1_commit s2_commit s3_read
permutation s1_begin s1_del_ref s2_begin s2_ins_del_ref s1_commit s2_commit s3_ref
# A committed delete, then an insert, with another writer open: the
# removal is not a claim, so the insert commits.
permutation s4_begin s4_other s1_begin s1_del s1_commit s2_begin s2_ins_del s2_commit s4_commit s3_read
permutation s4_begin s4_other_ref s1_begin s1_del_ref s1_commit s2_begin s2_ins_del_ref s2_commit s4_commit s3_ref
# One transaction removes the payload and gives the relationship another.
permutation s1_begin s1_del s1_reins s1_commit s3_read
permutation s1_begin s1_del_ref s1_reins_ref s1_commit s3_ref
