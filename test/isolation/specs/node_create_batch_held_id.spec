# Isolation test: a node CREATE's batch meets an id another transaction holds
#
# A node CREATE over many rows draws its ids from pdb_node_id_seq in row
# order and writes them in one statement (plexaridb.create_node_batch).  A
# loader that names node ids can hold the next of them.  The sequence hands
# each session a block of ids, so the next ids are the CREATE's session's:
# it draws one first (c_peek) and the loader names the ones after it.
# When the loader has committed (after the CREATE's snapshot was taken),
# the CREATE passes over those ids, because the insert's own check finds
# them.  When the loader has not committed yet, the insert waits for it and
# then refuses the id: the batched statement writes nothing, and the CREATE
# writes its rows one at a time under free ids, as it does with the batch
# switched off.  Either way no CREATE row is lost or doubled, and none
# shares the loader's ids.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoNid%';
    CREATE TABLE iso_nid_next (id bigint);
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoNid%';
    DROP TABLE iso_nid_next;
}

session c
# The session's next id is the one after this draw.
step c_peek    { INSERT INTO iso_nid_next SELECT pdb_next_node_id(); }
step c_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step c_rc      { BEGIN; SELECT 1 AS began; }
step c_batch   { SELECT * FROM pdb_cypher('UNWIND [1, 2, 3, 4] AS i CREATE (n:IsoNidC) SET n.i = i RETURN n.i AS i'); }
step c_row     { SET LOCAL plexaridb.create_node_batch = off;
                 SELECT * FROM pdb_cypher('UNWIND [1, 2, 3, 4] AS i CREATE (n:IsoNidC) SET n.i = i RETURN n.i AS i'); }
step c_commit  { COMMIT; }

# The second and third ids the CREATE's session draws next.
session l
step l_begin   { BEGIN; }
step l_load
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT n.id + g, 'IsoNidL', ARRAY['IsoNidL'], jsonb_build_object()
      FROM iso_nid_next n, generate_series(2, 3) g;
}
step l_commit  { COMMIT; }

session r
step r_check
{
    SELECT node_type, count(*) AS nodes, count(DISTINCT node_id) AS ids,
           array_agg((properties->>'i')::int ORDER BY node_id) FILTER (WHERE node_type = 'IsoNidC') AS i_by_id
      FROM pdb_nodes WHERE node_type LIKE 'IsoNid%' GROUP BY 1 ORDER BY 1;
    SELECT count(*) AS shared_ids FROM pdb_nodes c JOIN pdb_nodes l USING (node_id)
     WHERE c.node_type = 'IsoNidC' AND l.node_type = 'IsoNidL';
}

# The loader commits after the CREATE's snapshot: once with the batch, and
# once with plexaridb.create_node_batch off (one row at a time).
permutation c_peek c_rr l_begin l_load l_commit c_batch c_commit r_check
permutation c_peek c_rr l_begin l_load l_commit c_row c_commit r_check
# The loader has not committed when the CREATE writes: the CREATE waits for
# it, then writes its rows under other ids.
permutation c_peek c_rc l_begin l_load c_batch l_commit c_commit r_check
