# The row-security record's lock reaches a session that is already
# connected.  pg_dump carries the record of what pdb_enable_rls set up but
# not the policies, so a restored database holds a record its catalog does
# not meet, and every role but a superuser is refused the graph until a
# superuser applies the setup again.  The lock is judged once a statement,
# not once a session: a tenant connected before a recorded policy went
# missing is refused at its next statement, and admitted again at the
# statement after pdb_rls_reapply().  A policy cannot go missing under a
# transaction that has read the graph: DROP POLICY waits for that
# transaction's lock on the table, so the tenant's open transaction reads
# on under its policies and the drop lands after it ends.  Losing the
# policy is reproduced by dropping it.  No node carries the label the
# tenant counts, so an admitted read answers 0 and a refused one raises.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DO $$ BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pdb_test_w667_iso') THEN
            CREATE ROLE pdb_test_w667_iso;
        END IF;
        PERFORM plexaridb.pdb_disable_user_isolation();
        PERFORM plexaridb.pdb_enable_rls();
        PERFORM plexaridb.pdb_grant_tenant_access('pdb_test_w667_iso');
    END $$;
}

teardown
{
    SET client_min_messages = warning;
    DO $$ BEGIN
        PERFORM plexaridb.pdb_disable_rls();
        PERFORM plexaridb.pdb_rls_record_forget_all();
    END $$;
    REVOKE ALL ON ALL TABLES IN SCHEMA plexaridb FROM pdb_test_w667_iso;
    REVOKE ALL ON ALL SEQUENCES IN SCHEMA plexaridb FROM pdb_test_w667_iso;
    REVOKE ALL ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_w667_iso;
    REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w667_iso;
    DROP OWNED BY pdb_test_w667_iso;
    DROP ROLE pdb_test_w667_iso;
}

session tenant
setup           { SET search_path = plexaridb, public; SET ROLE pdb_test_w667_iso; }
step t_read     { SELECT count(*) AS read FROM pdb_nodes WHERE node_type = 'W667Iso'; -- label-absent: the step shows admission or refusal, not rows
}
step t_begin    { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step t_end      { ROLLBACK; }

session admin
setup           { SET client_min_messages = warning; SET search_path = plexaridb, public; }
step a_lose     { DROP POLICY pdb_node_tenant_policy ON pdb_nodes; }
step a_reapply  { SELECT count(*) AS unmet FROM pdb_rls_reapply(); }

permutation t_read a_lose t_read a_reapply t_read
permutation t_begin t_read a_lose t_read t_end a_reapply t_read
