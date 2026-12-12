# A node delete racing a membership delete, under tenants
#
# Under plexaridb.tenant_id the membership guard judges every removed
# membership row by its node: the tenant's, another's, or gone.  A row
# whose node is gone passes only when this transaction deleted the node
# as the tenant's.  Here tenant ta deletes its own node (the cascade
# removes the node's membership in w403r) while tenant tb tries to remove
# that membership directly.  tb's delete waits on the membership row ta's
# cascade holds:
#   - ta rolls back: the node is back, and ta's; tb's removal is refused
#     and the membership stays;
#   - ta commits: the row is gone before tb reaches it; tb removes nothing
#     and is not refused for a node it never touched.
# A rolled-back delete leaves no record behind: ta's own later removal,
# after its delete rolled back, is judged against the node as it is.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SELECT CASE WHEN EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w403r')
                THEN pdb_drop_graph('w403r'::text, true) END;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9403201 AND 9403209;
    SELECT pdb_create_graph('w403r');
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9403201, 'W403Race', ARRAY['W403Race'], jsonb_build_object('tenant_id', 'ta'));
    SELECT pdb_add_node_to_graph(9403201, 'w403r');
}

teardown
{
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 9403201 AND 9403209;
    SELECT pdb_drop_graph('w403r'::text, true);
}

session ta
step ta_begin    { BEGIN; SET LOCAL plexaridb.tenant_id = 'ta'; }
step ta_del_node { DELETE FROM pdb_nodes WHERE node_id = 9403201; }
step ta_del_member { DELETE FROM pdb_node_graphs WHERE node_id = 9403201; }
step ta_savepoint { SAVEPOINT s; }
step ta_rollback_to { ROLLBACK TO SAVEPOINT s; }
step ta_commit   { COMMIT; }
step ta_rollback { ROLLBACK; }

session tb
step tb_begin    { BEGIN; SET LOCAL plexaridb.tenant_id = 'tb'; }
step tb_del_member { DELETE FROM pdb_node_graphs WHERE node_id = 9403201; }
step tb_commit   { COMMIT; }

session chk
step chk_all {
    SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id = 9403201) AS node_rows,
           (SELECT count(*) FROM pdb_node_graphs WHERE node_id = 9403201) AS memberships;
}

# ta's delete rolls back: tb's waiting removal of ta's membership is refused.
permutation ta_begin ta_del_node tb_begin tb_del_member ta_rollback tb_commit chk_all
# ta's delete commits: tb finds nothing to remove.
permutation ta_begin ta_del_node tb_begin tb_del_member ta_commit tb_commit chk_all
# ta's delete rolled back to a savepoint records nothing, and ta's own
# removal is then judged against the node, which is ta's: it passes.
permutation ta_begin ta_savepoint ta_del_node ta_rollback_to ta_del_member ta_commit chk_all
