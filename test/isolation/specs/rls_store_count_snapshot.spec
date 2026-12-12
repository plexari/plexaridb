# Isolation test: a label count under row security, answered from the
# store's per-label node counts, answers for its caller's snapshot.
#
# A role under the extension's label policy counts a label from the
# store's per-type node counts when the policy admits or refuses every
# node of the type alike.  Those counts are the base's: here a REPEATABLE
# READ transaction takes its snapshot, another session writes a node of
# the label and rebuilds the store, so the new base holds a node the
# snapshot must not see while the node epoch says nothing was written
# since the build.  The count inside the transaction must be its
# snapshot's (the SQL form's, with plexaridb.store_row_filter off), so the
# store's counts decline and the count is read another way.  A
# transaction that begins after the build is served by them.
#
# The same for a count from the base's node groups (the policy judges
# each group of nodes once, not each node), under a tenant rule: another
# session moves a node to another tenant by UPDATE -- which leaves the
# node epoch where it was -- and rebuilds.  The snapshot older than the
# base counts the tenant's nodes as they were; a transaction after the
# move and before a build counts them as they are (the groups' own
# readiness check, graph_store_node_groups_ready, or a build the janitor
# ran since); one after the build is served by the groups.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DROP ROLE IF EXISTS pdb_test_rlsc_iso;
    DROP ROLE IF EXISTS pdb_test_rlsc_iso_g;
    CREATE ROLE pdb_test_rlsc_iso;
    CREATE ROLE pdb_test_rlsc_iso_g;
    SELECT plexaridb.pdb_grant_tenant_access('pdb_test_rlsc_iso') IS NOT NULL AS granted;
    SELECT plexaridb.pdb_grant_tenant_access('pdb_test_rlsc_iso_g') IS NOT NULL AS granted_g;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 926000 AND 926099;
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoRlsCount', ARRAY['IsoRlsCount']
    FROM generate_series(926001, 926003) i;
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoRlsGroup', ARRAY['IsoRlsGroup'], jsonb_build_object('tenant_id', 'ta')
    FROM generate_series(926011, 926013) i;
    SELECT plexaridb.pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS rls_on;
    CREATE POLICY iso_rlsc_group ON plexaridb.pdb_nodes AS RESTRICTIVE FOR SELECT
        TO pdb_test_rlsc_iso_g
        USING (properties->'tenant_id' = to_jsonb(current_setting('rlsc.tenant', true)));
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    SET client_min_messages = warning;
    DROP POLICY iso_rlsc_group ON plexaridb.pdb_nodes;
    SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS rls_off;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 926000 AND 926099;
    DROP OWNED BY pdb_test_rlsc_iso, pdb_test_rlsc_iso_g;
    DROP ROLE pdb_test_rlsc_iso, pdb_test_rlsc_iso_g;
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
setup { SET search_path = plexaridb, public; }
# The snapshot is taken by a statement that reads no graph table: nothing is
# mapped or pinned until the count, which comes after the rebuild.
step s1_begin
{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SET LOCAL ROLE pdb_test_rlsc_iso;
    SELECT 1 AS snapshot_taken;
}
step s1_count
{
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_before;
    SELECT r::text AS store_count FROM pdb_cypher('MATCH (n:IsoRlsCount) RETURN count(n)') r;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_after;
}
step s1_count_sql
{
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT r::text AS sql_count FROM pdb_cypher('MATCH (n:IsoRlsCount) RETURN count(n)') r;
    SET LOCAL plexaridb.store_row_filter = on;
}
step s1_commit { COMMIT; }
step s1_begin_g
{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SET LOCAL ROLE pdb_test_rlsc_iso_g;
    SET LOCAL rlsc.tenant = 'ta';
    SELECT 1 AS snapshot_taken;
}
step s1_count_g
{
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_before;
    SELECT r::text AS store_count FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_after;
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT r::text AS sql_count FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    SET LOCAL plexaridb.store_row_filter = on;
}
# Whether a build ran since the move is up to the janitor, so this step
# prints the counts alone, not whether the groups served them.
step s1_moved_g
{
    BEGIN;
    SET LOCAL ROLE pdb_test_rlsc_iso_g;
    SET LOCAL rlsc.tenant = 'ta';
    SELECT r::text AS store_count FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    SET LOCAL plexaridb.store_row_filter = off;
    SELECT r::text AS sql_count FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    SET LOCAL rlsc.tenant = 'tb';
    SELECT r::text AS sql_count_tb FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    SET LOCAL plexaridb.store_row_filter = on;
    SELECT r::text AS store_count_tb FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    COMMIT;
}
step s1_next_g
{
    BEGIN;
    SET LOCAL ROLE pdb_test_rlsc_iso_g;
    SET LOCAL rlsc.tenant = 'ta';
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_before;
    SELECT r::text AS store_count FROM pdb_cypher('MATCH (n:IsoRlsGroup) RETURN count(n)') r;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_after;
    COMMIT;
}
step s1_next
{
    BEGIN;
    SET LOCAL ROLE pdb_test_rlsc_iso;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_before;
    SELECT r::text AS store_count FROM pdb_cypher('MATCH (n:IsoRlsCount) RETURN count(n)') r;
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_counts')::bigint AS served_after;
    COMMIT;
}

session s2
setup { SET search_path = plexaridb, public; }
step s2_write
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (926004, 'IsoRlsCount', ARRAY['IsoRlsCount']);
}
step s2_move
{
    UPDATE pdb_nodes SET properties = jsonb_build_object('tenant_id', 'tb') WHERE node_id = 926011;
}
# The build runs in its own transaction, after the write commits, so the
# base takes the write in.
step s2_build { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }

# s1's snapshot predates the write and the base: both counts are 3, and
# the store's counts declined (served_after equals served_before).
permutation s1_begin s2_write s2_build s1_count s1_count_sql s1_commit
# A transaction that begins after the build is served by the store's
# counts (served_after moves) and counts the write.
permutation s1_next s2_write s2_build s1_next
# The node-group count: s1's snapshot predates the move and the base, so
# both counts are 3 and the groups declined.
permutation s1_begin_g s2_move s2_build s1_count_g s1_commit
# After the move, before or after a build: 2 for ta, 1 for tb, both paths.
permutation s2_move s1_moved_g
# After the build the groups serve the count (served_after moves).
permutation s1_next_g s2_move s2_build s1_next_g
