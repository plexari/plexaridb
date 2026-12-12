# Removing a node's last graph membership under concurrent deletes
#
# A delete in a graph (pdb_delete_node_in_graph) removes that graph's
# membership and deletes the row itself (garbage collection, GC) when it was
# the last membership anywhere.  Two transactions each removing the same
# node's membership in DIFFERENT graphs must not both conclude "not last"
# (leaving a row that belongs to no graph) or both delete the row.  Each
# delete locks the node's row BEFORE it removes the membership and checks
# for the last one; these permutations assert exactly one GC and no row
# left without a graph, whichever side commits first.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SELECT CASE WHEN EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'gcrace_a')
                THEN pdb_drop_graph('gcrace_a'::text, true) END;
    SELECT CASE WHEN EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'gcrace_b')
                THEN pdb_drop_graph('gcrace_b'::text, true) END;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 46000 AND 46099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 46000 AND 46099;
    SELECT pdb_create_graph('gcrace_a');
    SELECT pdb_create_graph('gcrace_b');

    -- One node + one incident edge, both members of gcrace_a AND gcrace_b.
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (46001, 'GcRace', ARRAY['GcRace'], jsonb_build_object('k', 1)),
           (46002, 'GcRace', ARRAY['GcRace'], jsonb_build_object('k', 2));
    SELECT pdb_add_node_to_graph(46001, 'gcrace_a');
    SELECT pdb_add_node_to_graph(46002, 'gcrace_a');
    SELECT pdb_add_node_to_graph(46001, 'gcrace_b');
    SELECT pdb_add_node_to_graph(46002, 'gcrace_b');
    SELECT pdb_remove_node_from_graph(46001, 'default');
    SELECT pdb_remove_node_from_graph(46002, 'default');
    -- Both endpoints are out of the default graph, so the edge is born a
    -- member of gcrace_a and gcrace_b only.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (46010, 46001, 46002, 'GCRACEL');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 46000 AND 46099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 46000 AND 46099;
    SELECT pdb_drop_graph('gcrace_a'::text, true);
    SELECT pdb_drop_graph('gcrace_b'::text, true);
}

session s1
step s1_begin   { BEGIN; }
step s1_del_a   { SELECT pdb_delete_node_in_graph(46001, 'gcrace_a'); }
step s1_commit  { COMMIT; }

session s2
step s2_begin   { BEGIN; }
step s2_del_b   { SELECT pdb_delete_node_in_graph(46001, 'gcrace_b'); }
step s2_commit  { COMMIT; }

session chk
# Exactly one GC: the node row must be gone after both membership
# removals, and pdb_scope_check() reports no row without a graph in this
# spec's id range.
step chk_all {
    SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id = 46001) AS node_rows,
           (SELECT count(*) FROM pdb_node_graphs WHERE node_id = 46001) AS memberships,
           (SELECT count(*) FROM pdb_scope_check() c
             WHERE (c.kind = 'node' AND c.id BETWEEN 46000 AND 46099)
                OR (c.kind = 'edge' AND c.id BETWEEN 46000 AND 46099)) AS scopeless_residue;
}

# Interleaved: s2's delete blocks on s1's row lock, then completes after
# s1 commits — the second remover sees the first's committed scope
# removal and performs the GC.
permutation s1_begin s1_del_a s2_begin s2_del_b s1_commit s2_commit chk_all
# Reverse interleave.
permutation s2_begin s2_del_b s1_begin s1_del_a s2_commit s1_commit chk_all
# Sequential control.
permutation s1_begin s1_del_a s1_commit s2_begin s2_del_b s2_commit chk_all
