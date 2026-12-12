# A relationship's properties may be inserted, under row security, only for
# a relationship the role sees, or for an id that names no relationship
# apart from the transaction's own writes under the statement's snapshot
# (pdb_edge_committed) -- which the store attaches to the transaction's own
# relationship or refuses at commit.  Another session creating, and then
# deleting, the relationship around the planter's snapshot never lets the
# properties attach to it: under READ COMMITTED and REPEATABLE READ, before
# the snapshot, after it, or across it.  The planter is a role that the role
# backstop (pdb_enable_rls(enforce_role_backstop := true)) holds to tenant
# pa, with no tenant set; the relationship is tenant pb's.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DO $$ BEGIN
        PERFORM plexaridb.pdb_disable_user_isolation();
        PERFORM plexaridb.pdb_disable_rls();
    END $$;
    DELETE FROM pdb_edges WHERE edge_type = 'ISO359P_REL';
    DELETE FROM pdb_nodes WHERE node_type = 'Iso359P';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
      (9359603, 'Iso359P', ARRAY['Iso359P'], jsonb_build_object('tenant_id', 'pb')),
      (9359604, 'Iso359P', ARRAY['Iso359P'], jsonb_build_object('tenant_id', 'pb'));
}

setup
{
    SET client_min_messages = warning;
    DROP ROLE IF EXISTS tenant_pa;
    CREATE ROLE tenant_pa;
    SELECT plexaridb.pdb_grant_tenant_access('tenant_pa') IS NOT NULL;
    DO $$ BEGIN PERFORM plexaridb.pdb_enable_rls(enforce_role_backstop := true); END $$;
}

teardown
{
    SET client_min_messages = warning;
    DO $$ BEGIN PERFORM plexaridb.pdb_disable_rls(); END $$;
    DELETE FROM pdb_edges WHERE edge_type = 'ISO359P_REL';
    DELETE FROM pdb_nodes WHERE node_type = 'Iso359P';
    DROP OWNED BY tenant_pa;
    DROP ROLE tenant_pa;
}

session s1
setup           { SET search_path = plexaridb, public; SET ROLE tenant_pa; }
step s1_rc      { BEGIN; }
step s1_rr      { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS snapshot_taken; }
step s1_plant   { INSERT INTO pdb_edge_payload (edge_id, properties)
                  VALUES (93596001, jsonb_build_object('planted', true)); }
step s1_commit  { COMMIT; }

session s2
setup           { SET search_path = plexaridb, public; }
step s2_create  { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
                  VALUES (93596001, 9359603, 9359604, 'ISO359P_REL', jsonb_build_object()); }
step s2_delete  { DELETE FROM pdb_edges WHERE edge_id = 93596001; }
step s2_read    { SELECT edge_id, properties FROM pdb_edge_payload WHERE edge_id = 93596001; }

# READ COMMITTED: created and deleted before the plant -- the id names
# nothing under the statement's snapshot, so the store holds the properties
# for the transaction's own relationship and refuses them at commit.
permutation s1_rc s2_create s2_delete s1_plant s1_commit s2_read
# READ COMMITTED: the relationship exists at the plant -- refused there.
permutation s1_rc s2_create s1_plant s2_delete s1_commit s2_read
# REPEATABLE READ: created and deleted after the snapshot -- refused at commit.
permutation s1_rr s2_create s2_delete s1_plant s1_commit s2_read
# REPEATABLE READ: created before the snapshot, deleted after it -- the
# snapshot still sees it, so refused at the plant.
permutation s2_create s1_rr s2_delete s1_plant s1_commit s2_read
# REPEATABLE READ: created after the snapshot and kept -- refused at commit,
# not attached to the other session's relationship.
permutation s1_rr s2_create s1_plant s1_commit s2_read
