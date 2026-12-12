# A restricted relationship insert racing the removal of its named-graph hold
#
# A relationship whose two ends are outside the default graph leaves it when
# it is inserted (the scope trigger flips its bit).  For a session a scope
# setting confines, that is allowed only while a named graph holds the
# relationship: a row of pdb_edge_scope.  The trigger's settle reads the
# hold and locks it FOR KEY SHARE, so a concurrent removal of the hold
# cannot pass the check unseen:
#   - the removal comes first and commits: the insert waits on the row,
#     then finds it gone, and is refused;
#   - the removal comes first and rolls back: the insert finds the hold and
#     is accepted;
#   - the insert comes first: the removal waits on the insert's lock until
#     the insert commits.
# The hold here is committed before either session starts, so another
# transaction can remove it.  A hold the inserting statement writes itself
# is invisible to every other transaction until it commits, and is held
# without a lock.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SELECT CASE WHEN EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w625h')
                THEN pdb_drop_graph('w625h'::text, true) END;
    DELETE FROM pdb_edges_topology WHERE edge_id IN (9625100, 9625101);
    DELETE FROM pdb_edge_scope WHERE edge_id IN (9625100, 9625101);
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9625001 AND 9625002;
    SELECT pdb_create_graph('w625h') > 1 AS graph_created;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9625001, 'W625H', ARRAY['W625H'], jsonb_build_object('tenant_id', 'ta')),
           (9625002, 'W625H', ARRAY['W625H'], jsonb_build_object('tenant_id', 'ta'));
    UPDATE pdb_nodes SET in_default = false WHERE node_id IN (9625001, 9625002);
    INSERT INTO pdb_edge_scope (edge_id, graph_id)
    SELECT v.id, graph_id FROM pdb_graphs, (VALUES (9625100), (9625101)) v(id)
     WHERE graph_name = 'w625h';
}

teardown
{
    DELETE FROM pdb_edges_topology WHERE edge_id IN (9625100, 9625101);
    DELETE FROM pdb_edge_scope WHERE edge_id IN (9625100, 9625101);
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9625001 AND 9625002;
    SELECT pdb_drop_graph('w625h'::text, true);
}

session tenant
step t_begin   { BEGIN; SET LOCAL plexaridb.tenant_id = 'ta'; }
step t_insert  {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    VALUES (9625101, 9625001, 9625002, 'W625_H', jsonb_build_object('tenant_id', 'ta'));
}
step t_insert_two {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    VALUES (9625100, 9625001, 9625002, 'W625_H', jsonb_build_object('tenant_id', 'ta')),
           (9625101, 9625001, 9625002, 'W625_H', jsonb_build_object('tenant_id', 'ta'));
}
step t_commit  { COMMIT; }

session admin
step a_begin    { BEGIN; }
step a_unhold   { DELETE FROM pdb_edge_scope WHERE edge_id = 9625101; }
step a_drop     { SELECT pdb_drop_graph('w625h'::text, true) AS dropped; }
step a_commit   { COMMIT; }
step a_rollback { ROLLBACK; }

session chk
step chk_all {
    SELECT (SELECT count(*) FROM pdb_edges_topology WHERE edge_id IN (9625100, 9625101)) AS relationships,
           (SELECT bool_and(NOT in_default) FROM pdb_edges_topology WHERE edge_id IN (9625100, 9625101)) AS outside_default,
           (SELECT count(*) FROM pdb_edge_scope WHERE edge_id IN (9625100, 9625101)) AS holds;
}

# The removal commits while the insert waits on the hold: the insert is refused.
permutation a_begin a_unhold t_begin t_insert a_commit t_commit chk_all
# The removal rolls back: the insert finds the hold and is accepted.
permutation a_begin a_unhold t_begin t_insert a_rollback t_commit chk_all
# The insert holds the row first: the removal waits for its commit.
permutation t_begin t_insert a_begin a_unhold t_commit a_commit chk_all
# One statement inserts two relationships and the second's hold is removed
# first: the statement waits on that hold and is refused, though the first
# is held.
permutation a_begin a_unhold t_begin t_insert_two a_commit t_commit chk_all
# The graph is dropped while the insert waits on its hold: the drop takes
# the hold with it, and the insert is refused.
permutation a_begin a_drop t_begin t_insert a_commit t_commit chk_all
