# Row security on the graph tables follows the policies that remain: each
# feature (pdb_enable_rls, user isolation) drops only its own policies and
# then settles, under a lock both take.  A REPEATABLE READ transaction
# whose snapshot was taken before another session enabled pdb_enable_rls
# waits for that session's lock, and when it settles it must count the
# policies committed meanwhile -- the probe reads the catalog as it
# stands, not the transaction's snapshot -- or it would switch row
# security off under them.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DO $$ BEGIN
        PERFORM plexaridb.pdb_disable_rls();
        PERFORM plexaridb.pdb_disable_user_isolation();
        PERFORM plexaridb.pdb_enable_user_isolation();
    END $$;
}

teardown
{
    SET client_min_messages = warning;
    DO $$ BEGIN
        PERFORM plexaridb.pdb_disable_user_isolation();
        PERFORM plexaridb.pdb_disable_rls();
    END $$;
}

session s1
setup           { SET client_min_messages = warning; SET search_path = plexaridb, public; }
step s1_begin   { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS snapshot_taken; }
step s1_off     { SELECT pdb_disable_user_isolation() IS NOT NULL AS user_isolation_off; }
step s1_commit  { COMMIT; }

session s2
setup           { SET client_min_messages = warning; SET search_path = plexaridb, public; }
step s2_begin   { BEGIN; }
step s2_rls     { SELECT pdb_enable_rls() IS NOT NULL AS rls_on; }
step s2_commit  { COMMIT; }
step s2_state   { SELECT relname, relrowsecurity, relforcerowsecurity FROM pg_class
                  WHERE oid IN ('plexaridb.pdb_nodes'::regclass, 'plexaridb.pdb_edges_topology'::regclass,
                                'plexaridb.pdb_edge_payload'::regclass)
                  ORDER BY relname; }

# s1's snapshot predates s2's policies; s1's switch-off waits for s2's lock
# and settles after s2 commits: pdb_enable_rls's policies remain, so row
# security stays on and forced on every graph table.
permutation s1_begin s2_begin s2_rls s1_off s2_commit s1_commit s2_state
