# Isolation test: a relationship CREATE draws its ids past a loader's
#
# A loader that names its relationship ids leaves the sequence behind them.
# A Cypher CREATE draws each id with pdb_next_edge_id(), which passes over
# every id a live relationship holds -- committed after the CREATE's
# snapshot was taken, too.  So a CREATE under REPEATABLE READ whose snapshot
# predates the loader's commit writes its rows without a duplicate id,
# whether it writes them in one statement (plexaridb.create_edge_batch) or
# one a row.  A check of the id under the statement's snapshot (NOT EXISTS)
# would not see the loader's rows, and the insert would fail.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type LIKE 'IsoEid%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoEid%';
}
setup
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9459100 + g, 'IsoEidN', ARRAY['IsoEidN'], jsonb_build_object('i', g)
      FROM generate_series(0, 3) g;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type LIKE 'IsoEid%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'IsoEid%';
}

session c
step c_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS began; }
step c_batch   { SELECT * FROM pdb_cypher('UNWIND [1, 2, 3] AS i MATCH (a:IsoEidN), (b:IsoEidN) WHERE a.i = 0 AND b.i = i CREATE (a)-[:IsoEidC]->(b) RETURN b.i AS i'); }
step c_row     { SET LOCAL plexaridb.create_edge_batch = off;
                 SELECT * FROM pdb_cypher('UNWIND [1, 2, 3] AS i MATCH (a:IsoEidN), (b:IsoEidN) WHERE a.i = 0 AND b.i = i CREATE (a)-[:IsoEidC]->(b) RETURN b.i AS i'); }
step c_commit  { COMMIT; }

# Three ids just ahead of the sequence, committed while c's snapshot is open.
session l
step l_load
{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT s.last_value + g, n.node_id, n.node_id, 'IsoEidL'
      FROM pdb_edge_id_seq s, generate_series(1, 3) g,
           (SELECT 9459100::bigint AS node_id) n;
}

session r
step r_check
{
    SELECT edge_type, count(*) AS edges, count(DISTINCT edge_id) AS ids
      FROM pdb_edges WHERE edge_type LIKE 'IsoEid%' GROUP BY 1 ORDER BY 1;
    SELECT count(*) AS shared_ids FROM pdb_edges c JOIN pdb_edges l USING (edge_id)
     WHERE c.edge_type = 'IsoEidC' AND l.edge_type = 'IsoEidL';
}

# One statement for the rows, then one a row: both pass over the loader's ids.
permutation c_rr l_load c_batch c_commit r_check
permutation c_rr l_load c_row c_commit r_check
