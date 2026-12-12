# Isolation test: an edge id is held by one relationship, across committers
#
# The topology refuses an id a live relationship holds, as a primary key
# would.  Two transactions can each insert one id while neither sees the
# other: one under REPEATABLE READ whose snapshot predates the other's
# commit, or two still open.  The insert checks the latest committed state
# and the writers still committing, and the commit checks what other
# transactions published since; so the second refuses, at its insert or at
# its commit, and the store keeps one relationship under the id.  Were
# both kept, the store would keep only one of them, and its endpoints would
# hold a relationship no statement could read or delete.
#
# A drawn id meets the same rule: a CREATE that draws an id a loader holds
# uncommitted writes it, and whichever commits second refuses.  A prepared
# transaction has published its rows and is still in progress: an insert
# of one of its ids refuses at once, and a draw passes over them.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type LIKE 'IsoEidc%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoEidc%';
}
setup
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9459200 + g, 'IsoEidcN', ARRAY['IsoEidcN'], jsonb_build_object('i', g)
      FROM generate_series(0, 3) g;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type LIKE 'IsoEidc%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoEidc%';
}

session a
step a_begin   { BEGIN; }
step a_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step a_ins     { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                 VALUES (9459290, 9459200, 9459201, 'IsoEidcA'); }
step a_create  { SELECT * FROM pdb_cypher('UNWIND [1, 2, 3] AS i MATCH (a:IsoEidcN), (b:IsoEidcN) WHERE a.i = 0 AND b.i = i CREATE (a)-[:IsoEidcA]->(b) RETURN b.i AS i'); }
step a_commit  { COMMIT; }

session b
step b_begin   { BEGIN; }
step b_ins     { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                 VALUES (9459290, 9459200, 9459202, 'IsoEidcB'); }
# Three ids just ahead of the sequence: the ones a CREATE draws next.
step b_load    { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                 SELECT s.last_value + g, 9459200, 9459203, 'IsoEidcB'
                   FROM pdb_edge_id_seq s, generate_series(1, 3) g; }
step b_commit  { COMMIT; }
step b_prepare { PREPARE TRANSACTION 'iso_eidc_b'; }
step b_finish  { COMMIT PREPARED 'iso_eidc_b'; }

# More committed inserts than the slot remembers by id (8,192): a commit
# that claimed before them reads the journal for what it missed.
session c
step c_flood   { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                 SELECT 9460000 + g, 9459201, 9459202, 'IsoEidcC'
                   FROM generate_series(1, 9000) g; }

session r
step r_check
{
    SELECT edge_type, count(*) AS edges, count(DISTINCT edge_id) AS ids
      FROM pdb_edges WHERE edge_type LIKE 'IsoEidc%' GROUP BY 1 ORDER BY 1;
    SELECT count(*) AS shared_ids FROM pdb_edges x JOIN pdb_edges y USING (edge_id)
     WHERE x.edge_type = 'IsoEidcA' AND y.edge_type = 'IsoEidcB';
    SELECT count(*) AS rows_for_one_id FROM pdb_edges_topology WHERE edge_id = 9459290;
}
# Every endpoint's relationships are readable, so each node deletes.
step r_detach  { SELECT count(*) AS detached FROM pdb_cypher('MATCH (n:IsoEidcN) DETACH DELETE n RETURN 1 AS x'); }

# A snapshot older than the other's commit: refused at the insert.
permutation a_rr b_begin b_ins b_commit a_ins a_commit r_check r_detach
# Both open: the second to commit refuses, either way round.
permutation a_begin b_begin a_ins b_ins a_commit b_commit r_check r_detach
permutation a_begin b_begin a_ins b_ins b_commit a_commit r_check r_detach
# A CREATE draws the ids a loader holds uncommitted: the second refuses.
permutation b_begin b_load a_begin a_create a_commit b_commit r_check r_detach
permutation b_begin b_load a_begin a_create b_commit a_commit r_check r_detach
# A prepared writer holds its ids: the insert refuses, the draw passes over.
permutation b_begin b_ins b_prepare a_begin a_ins a_commit b_finish r_check r_detach
permutation b_begin b_load b_prepare a_begin a_create a_commit b_finish r_check r_detach
# The other writer's insert is older than the slot remembers, or newer with
# the remembered run too long to trust: the second still refuses.
permutation a_begin b_begin a_ins b_ins a_commit c_flood b_commit r_check r_detach
permutation a_begin b_begin a_ins b_ins c_flood a_commit b_commit r_check r_detach
# And a commit with nothing to refuse goes through after as many.
permutation a_begin a_ins c_flood a_commit r_check r_detach
