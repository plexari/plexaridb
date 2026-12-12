# Isolation test: a policy that tests membership with a sub-select, under
# the store's row filter, reads the membership table under the statement's
# snapshot, as the SQL form does.
#
# The role's node policy admits a node when its tenant is in the role's
# rows of a membership table.  The store's row filter runs that sub-select
# once per statement and judges each node against the set it returned; the
# sub-select's plan is kept across statements, its value never.  Another
# session adds a membership row between two reads of one transaction:
#
#   - in READ COMMITTED each statement takes a new snapshot, so the second
#     read sees the new tenant's nodes;
#   - in REPEATABLE READ the transaction keeps its first snapshot, so the
#     second read does not.
#
# Each read prints the hop with the filter on (builds_after one past
# builds_before: the filter was built for it) and with it off (the SQL form); the two must agree.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DROP ROLE IF EXISTS pdb_test_rlsm_iso;
    CREATE ROLE pdb_test_rlsm_iso;
    SELECT plexaridb.pdb_grant_tenant_access('pdb_test_rlsm_iso') IS NOT NULL AS granted;
    DROP SCHEMA IF EXISTS rlsm_iso CASCADE;
    CREATE SCHEMA rlsm_iso;
    GRANT USAGE ON SCHEMA rlsm_iso TO pdb_test_rlsm_iso;
    CREATE TABLE rlsm_iso.memberships (tenant text, member name);
    GRANT SELECT ON rlsm_iso.memberships TO pdb_test_rlsm_iso;
    INSERT INTO rlsm_iso.memberships VALUES ('t1', 'pdb_test_rlsm_iso');
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 926200 AND 926299;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 926200 AND 926299;
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (926201, 'IsoRlsMember', ARRAY['IsoRlsMember'], jsonb_build_object('tenant_id', 't1')),
        (926202, 'IsoRlsMember', ARRAY['IsoRlsMember'], jsonb_build_object('tenant_id', 't1')),
        (926203, 'IsoRlsMember', ARRAY['IsoRlsMember'], jsonb_build_object('tenant_id', 't2')),
        (926204, 'IsoRlsMember', ARRAY['IsoRlsMember'], jsonb_build_object('tenant_id', 't2'));
    INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 926210 + g, 926201, 926201 + g, 'IsoRlsMemberK' FROM generate_series(1, 3) g;
    SELECT plexaridb.pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS rls_on;
    CREATE POLICY iso_rlsm ON plexaridb.pdb_nodes AS RESTRICTIVE FOR SELECT
        TO pdb_test_rlsm_iso
        USING ((properties ->> 'tenant_id') IN
               (SELECT tenant FROM rlsm_iso.memberships WHERE member = current_user));
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    SET client_min_messages = warning;
    DROP POLICY iso_rlsm ON plexaridb.pdb_nodes;
    SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS rls_off;
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 926200 AND 926299;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 926200 AND 926299;
    DROP SCHEMA rlsm_iso CASCADE;
    DROP OWNED BY pdb_test_rlsm_iso;
    DROP ROLE pdb_test_rlsm_iso;
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup { SET search_path = plexaridb, public; }
step s1_rc_begin
{
    BEGIN ISOLATION LEVEL READ COMMITTED;
    SET LOCAL ROLE pdb_test_rlsm_iso;
}
# The snapshot is taken by a statement that reads no graph table.
step s1_rr_begin
{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SET LOCAL ROLE pdb_test_rlsm_iso;
    SELECT 1 AS snapshot_taken;
}
step s1_read
{
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS builds_before;
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), 'none') AS store_hop
      FROM pdb_cypher('MATCH (a)-[:IsoRlsMemberK]->(b) WHERE id(a) = 926201 RETURN id(b)') r;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS builds_after;
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), 'none') AS sql_hop
      FROM pdb_cypher('MATCH (a)-[:IsoRlsMemberK]->(b) WHERE id(a) = 926201 RETURN id(b)') r;
    SET LOCAL plexaridb.store_row_filter = on;
}
step s1_commit { COMMIT; }

session s2
setup { SET search_path = plexaridb, public; }
step s2_join { INSERT INTO rlsm_iso.memberships VALUES ('t2', 'pdb_test_rlsm_iso'); }

# READ COMMITTED: the first read sees tenant t1's node, the second also
# tenant t2's two, on the store and in the SQL form alike.
permutation s1_rc_begin s1_read s2_join s1_read s1_commit
# REPEATABLE READ: both reads see tenant t1's node alone.
permutation s1_rr_begin s1_read s2_join s1_read s1_commit
