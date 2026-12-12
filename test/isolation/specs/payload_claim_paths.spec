# Isolation test: a relationship's payload insert checked again at commit,
# on the paths a plain run seldom takes, and the payload writes made
# outside the table.
#
# A payload insert that a transaction could not mark (past the 256 marks it
# keeps) is checked again at commit against the writers that committed
# beside it.  The check reads a ring of recent claims, or the journal when
# the ring no longer reaches back; plexaridb.debug_claim_path = journal
# forces the journal.  An update or a removal of a payload committed in
# between is not a competing insert: the insert commits, as a plain table
# with a primary key on edge_id admits it.  A version written without
# saying whether it was an insert (debug_claim_path = unknown_kind, as an
# older writer) is counted as one, so that insert is refused: the check
# fails closed.
#
# Two inserts committed in one group publish: a group takes only a few
# entries, so each transaction spends its marks in a savepoint it rolls
# back, then inserts one payload unmarked.  With debug_claim_path =
# group_hold each commit waits on an advisory key session h holds, after
# joining its group, so both join one group and its leader refuses the
# second.  With the setting off the answers are the same.
#
# pdb_edge_props_write gives a relationship a payload or replaces it.  It
# takes the relationship's write lock and the payload's mark as the table's
# writers do: a table insert beside it waits and is refused, and a second
# call waits and applies on top, as an upsert on the plain table does.
#
# Each case runs against pdb_edge_payload and against the plain table
# iso_pc_ref, driven the same way.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'IsoPcR';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoPcN';
    DROP TABLE IF EXISTS iso_pc_ref, iso_pc_top;
}
setup
{
    CREATE TABLE iso_pc_top (edge_id bigint PRIMARY KEY);
    CREATE TABLE iso_pc_ref (edge_id bigint PRIMARY KEY REFERENCES iso_pc_top,
                             properties jsonb, weight real);
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9466500, 'IsoPcN', ARRAY['IsoPcN']), (9466501, 'IsoPcN', ARRAY['IsoPcN']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT g, 9466500, 9466501, 'IsoPcR'
      FROM generate_series(9466600, 9466601) g
    UNION ALL
    SELECT g, 9466500, 9466501, 'IsoPcR'
      FROM generate_series(9466700, 9467299) g;
    INSERT INTO iso_pc_top
    SELECT g FROM generate_series(9466600, 9466601) g
    UNION ALL
    SELECT g FROM generate_series(9466700, 9467299) g;
    INSERT INTO pdb_edge_payload (edge_id, properties)
    VALUES (9466600, jsonb_build_object('s', 'old'));
    INSERT INTO iso_pc_ref (edge_id, properties)
    VALUES (9466600, jsonb_build_object('s', 'old'));
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'IsoPcR';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoPcN';
    DROP TABLE IF EXISTS iso_pc_ref, iso_pc_top;
}

# Inserts past the marks, then the relationships under test.
session s1
step s1_begin      { BEGIN; }
step s1_journal    { SET LOCAL plexaridb.debug_claim_path = 'journal'; }
step s1_hold       { SET LOCAL plexaridb.debug_claim_path = 'group_hold'; }
step s1_bulk       { INSERT INTO pdb_edge_payload (edge_id, properties)
                     SELECT g, jsonb_build_object('b', 1) FROM generate_series(9466700, 9466999) g; }
step s1_bulk_ref   { INSERT INTO iso_pc_ref (edge_id, properties)
                     SELECT g, jsonb_build_object('b', 1) FROM generate_series(9466700, 9466999) g; }
step s1_spent      {
    SAVEPOINT spent;
    INSERT INTO pdb_edge_payload (edge_id, properties)
    SELECT g, jsonb_build_object('b', 1) FROM generate_series(9466700, 9466999) g;
    ROLLBACK TO SAVEPOINT spent;
}
step s1_spent_ref  {
    SAVEPOINT spent;
    INSERT INTO iso_pc_ref (edge_id, properties)
    SELECT g, jsonb_build_object('b', 1) FROM generate_series(9466700, 9466999) g;
    ROLLBACK TO SAVEPOINT spent;
}
step s1_ins_x      { INSERT INTO pdb_edge_payload (edge_id, properties)
                     VALUES (9466600, jsonb_build_object('s', 'T')); }
step s1_ins_x_ref  { INSERT INTO iso_pc_ref (edge_id, properties)
                     VALUES (9466600, jsonb_build_object('s', 'T')); }
step s1_ins_y      { INSERT INTO pdb_edge_payload (edge_id, properties)
                     VALUES (9466601, jsonb_build_object('s', 'A')); }
step s1_ins_y_ref  { INSERT INTO iso_pc_ref (edge_id, properties)
                     VALUES (9466601, jsonb_build_object('s', 'A')); }
step s1_commit     { COMMIT; }

# A second inserter, past its marks too.
session s2
step s2_begin      { BEGIN; }
step s2_hold       { SET LOCAL plexaridb.debug_claim_path = 'group_hold'; }
step s2_bulk       { INSERT INTO pdb_edge_payload (edge_id, properties)
                     SELECT g, jsonb_build_object('b', 2) FROM generate_series(9467000, 9467299) g; }
step s2_bulk_ref   { INSERT INTO iso_pc_ref (edge_id, properties)
                     SELECT g, jsonb_build_object('b', 2) FROM generate_series(9467000, 9467299) g; }
step s2_spent      {
    SAVEPOINT spent;
    INSERT INTO pdb_edge_payload (edge_id, properties)
    SELECT g, jsonb_build_object('b', 2) FROM generate_series(9467000, 9467299) g;
    ROLLBACK TO SAVEPOINT spent;
}
step s2_spent_ref  {
    SAVEPOINT spent;
    INSERT INTO iso_pc_ref (edge_id, properties)
    SELECT g, jsonb_build_object('b', 2) FROM generate_series(9467000, 9467299) g;
    ROLLBACK TO SAVEPOINT spent;
}
step s2_ins_y      { INSERT INTO pdb_edge_payload (edge_id, properties)
                     VALUES (9466601, jsonb_build_object('s', 'B')); }
step s2_ins_y_ref  { INSERT INTO iso_pc_ref (edge_id, properties)
                     VALUES (9466601, jsonb_build_object('s', 'B')); }
step s2_commit     { COMMIT; }

# Writers that commit beside s1: an update, an update written as an older
# writer would, and a removal.
session u
step u_upd         { UPDATE pdb_edge_payload SET properties = jsonb_build_object('s', 'U')
                      WHERE edge_id = 9466600; }
step u_upd_ref     { UPDATE iso_pc_ref SET properties = jsonb_build_object('s', 'U')
                      WHERE edge_id = 9466600; }
step u_upd_unknown {
    BEGIN;
    SET LOCAL plexaridb.debug_claim_path = 'unknown_kind';
    UPDATE pdb_edge_payload SET properties = jsonb_build_object('s', 'U') WHERE edge_id = 9466600;
    COMMIT;
}
step u_del         { DELETE FROM pdb_edge_payload WHERE edge_id = 9466600; }
step u_del_ref     { DELETE FROM iso_pc_ref WHERE edge_id = 9466600; }

# pdb_edge_props_write, and its counterpart on the plain table: an upsert.
session p1
step p1_begin      { BEGIN; }
step p1_write      { SELECT plexaridb.pdb_edge_props_write(9466601, jsonb_build_object('s', 'P1')); }
step p1_write_ref  { INSERT INTO iso_pc_ref (edge_id, properties)
                     VALUES (9466601, jsonb_build_object('s', 'P1'))
                     ON CONFLICT (edge_id) DO UPDATE SET properties = excluded.properties; }
step p1_commit     { COMMIT; }

session p2
step p2_begin      { BEGIN; }
step p2_write      { SELECT plexaridb.pdb_edge_props_write(9466601, jsonb_build_object('s', 'P2')); }
step p2_write_ref  { INSERT INTO iso_pc_ref (edge_id, properties)
                     VALUES (9466601, jsonb_build_object('s', 'P2'))
                     ON CONFLICT (edge_id) DO UPDATE SET properties = excluded.properties; }
step p2_commit     { COMMIT; }

# Holds the key group_hold waits on.
session h
step h_lock        { SELECT pg_advisory_lock(x'504442434C41494D'::bigint); }
step h_unlock      { SELECT pg_advisory_unlock(x'504442434C41494D'::bigint); }

session r
step r_read {
    SELECT edge_id, properties FROM pdb_edge_payload
     WHERE edge_id BETWEEN 9466600 AND 9466601 ORDER BY edge_id;
}
step r_ref {
    SELECT edge_id, properties FROM iso_pc_ref
     WHERE edge_id BETWEEN 9466600 AND 9466601 ORDER BY edge_id;
}

# The journal path: an update and a removal commit, then the insert; it
# commits.
permutation s1_begin s1_journal s1_bulk u_upd u_del s1_ins_x s1_commit r_read
permutation s1_begin s1_bulk_ref u_upd_ref u_del_ref s1_ins_x_ref s1_commit r_ref
# The same with the ring's path.
permutation s1_begin s1_bulk u_upd u_del s1_ins_x s1_commit r_read
# No removal: a payload stands, and the insert is refused at once.
permutation s1_begin s1_journal s1_bulk u_upd s1_ins_x s1_commit r_read
permutation s1_begin s1_bulk_ref u_upd_ref s1_ins_x_ref s1_commit r_ref
# An update written without its kind is counted: the insert is refused at
# commit (fails closed; the plain table admits it, as in the first case).
permutation s1_begin s1_journal s1_bulk u_upd_unknown u_del s1_ins_x s1_commit r_read
# One group publish of two inserts of one id, each made past the marks
# with little staged (a savepoint spent them and rolled its inserts back):
# the second is refused.
permutation s1_begin s1_hold s1_spent s1_ins_y s2_begin s2_hold s2_spent s2_ins_y h_lock s1_commit s2_commit h_unlock r_read
permutation s1_begin s1_spent_ref s1_ins_y_ref s2_begin s2_spent_ref s2_ins_y_ref s1_commit s2_commit r_ref
# The same with group_hold off: the same answers.
permutation s1_begin s1_spent s1_ins_y s2_begin s2_spent s2_ins_y s1_commit s2_commit r_read
# pdb_edge_props_write first, then a table insert: the insert waits and is
# refused.
permutation p1_begin p1_write s2_begin s2_ins_y p1_commit s2_commit r_read
permutation p1_begin p1_write_ref s2_begin s2_ins_y_ref p1_commit s2_commit r_ref
# A table insert first, then pdb_edge_props_write: it waits, then updates.
permutation s2_begin s2_ins_y p1_begin p1_write s2_commit p1_commit r_read
permutation s2_begin s2_ins_y_ref p1_begin p1_write_ref s2_commit p1_commit r_ref
# Two pdb_edge_props_write calls: the second waits and applies on top.
permutation p1_begin p1_write p2_begin p2_write p1_commit p2_commit r_read
permutation p1_begin p1_write_ref p2_begin p2_write_ref p1_commit p2_commit r_ref
