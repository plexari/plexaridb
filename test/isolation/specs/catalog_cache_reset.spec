# Isolation test: a full cache reset in the middle of a Cypher statement
# does not turn the one-graph fast path off.
#
# When the shared invalidation queue overflows -- here, three rounds of a
# GRANT and REVOKE on every function of the extension's schema -- every
# backend in the middle of a statement loses its place and later takes a
# full cache reset.  The reset says nothing about the graph catalog, so a
# reader's store tier must still serve: the catalog is read again under
# the latest snapshot, and the answer stands when it is unchanged.
#
# The reader r stops with plexaridb.debug_store_pause = catalog_refreshed
# just after its statement resolved the graph catalog, on the advisory key
# session h holds (point 10 of the pause's key family), and takes the
# queued invalidations when h lets it go.  Each answer is printed with
# whether the store's row filter admitted nodes (served) and how many
# times it declined.
#
# Controls, which must decline: another session creates a graph and
# commits while r waits, so r's next answer may not take the one-graph
# path; once with the change's own message, and once with that message
# swallowed by the reset, the commit invisible to r's statement snapshot.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages = warning;
    DO $$ BEGIN
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pdb_test_ccr_iso') THEN
            DROP POLICY IF EXISTS iso_ccr_tenant ON plexaridb.pdb_nodes;
            DROP OWNED BY pdb_test_ccr_iso;
            DROP ROLE pdb_test_ccr_iso;
        END IF;
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pdb_test_ccr_flood') THEN
            DROP OWNED BY pdb_test_ccr_flood;
            DROP ROLE pdb_test_ccr_flood;
        END IF;
    END $$;
    CREATE ROLE pdb_test_ccr_iso;
    CREATE ROLE pdb_test_ccr_flood;
    SELECT plexaridb.pdb_grant_tenant_access('pdb_test_ccr_iso') IS NOT NULL AS granted;
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 934100 AND 934199;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 934000 AND 934099;
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (934001, 'IsoCcr', ARRAY['IsoCcr'], jsonb_build_object('tenant_id', 'ta')),
        (934002, 'IsoCcr', ARRAY['IsoCcr'], jsonb_build_object('tenant_id', 'ta')),
        (934003, 'IsoCcr', ARRAY['IsoCcr'], jsonb_build_object('tenant_id', 'tb')),
        (934004, 'IsoCcr', ARRAY['IsoCcr'], jsonb_build_object('tenant_id', 'ta'));
    INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (934101, 934001, 934002, 'ISO_CCR'),
        (934102, 934001, 934003, 'ISO_CCR'),
        (934103, 934002, 934004, 'ISO_CCR');
    SELECT plexaridb.pdb_enable_rls(enforce_tenant := false) IS NOT NULL AS rls_on;
    CREATE POLICY iso_ccr_tenant ON plexaridb.pdb_nodes AS RESTRICTIVE FOR SELECT
        TO pdb_test_ccr_iso
        USING (properties->'tenant_id' = to_jsonb('ta'::text));
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS built;  -- bare-build: the isolation database has no helper; a skipped build leaves the rows in the delta, which serves them too
}

teardown
{
    SET client_min_messages = warning;
    SELECT count(*) AS graphs_dropped FROM plexaridb.pdb_graphs WHERE graph_name = 'iso_ccr_graph'
       AND plexaridb.pdb_drop_graph('iso_ccr_graph') IS NOT NULL;
    DROP POLICY iso_ccr_tenant ON plexaridb.pdb_nodes;
    SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS rls_off;
    DELETE FROM plexaridb.pdb_edges WHERE edge_id BETWEEN 934100 AND 934199;
    DELETE FROM plexaridb.pdb_nodes WHERE node_id BETWEEN 934000 AND 934099;
    DROP OWNED BY pdb_test_ccr_iso;
    DROP ROLE pdb_test_ccr_iso;
    DROP OWNED BY pdb_test_ccr_flood;
    DROP ROLE pdb_test_ccr_flood;
    SELECT plexaridb.pdb_graph_store_build() IS NOT NULL AS rebuilt;  -- bare-build: the isolation database has no helper; teardown only
}

session r
setup
{
    RESET ROLE;     -- the connection is kept from the permutation before
    SET search_path = plexaridb, public;
    SET plexaridb.debug_store_pause = 'catalog_refreshed';
    -- The counters are the session's, and the connection outlives the
    -- permutation: each permutation counts from here.
    SELECT set_config('ccr.admitted0', pdb_expand_cache_stats() ->> 'store_filter_admitted', false),
           set_config('ccr.declines0', pdb_expand_cache_stats() ->> 'store_filter_declines', false);
    SET ROLE pdb_test_ccr_iso;
}
step r_walk
{
    SELECT coalesce(array_agg(x::text ORDER BY x::text), ARRAY[]::text[]) AS walk
      FROM pdb_cypher('MATCH (a)-[:ISO_CCR*1..2]->(c) WHERE id(a) = 934001 RETURN DISTINCT id(c)') x;
}
step r_stats
{
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint
             - current_setting('ccr.admitted0')::bigint > 0 AS served,
           (pdb_expand_cache_stats() ->> 'store_filter_declines')::bigint
             - current_setting('ccr.declines0')::bigint AS declines;
}

session h
step h_lock      { SELECT pg_advisory_lock(x'5044425041555345'::bigint + 10) IS NOT NULL AS held; }
step h_unlock    { SELECT pg_advisory_unlock(x'5044425041555345'::bigint + 10) AS released; }

# Overflows the shared invalidation queue: each round invalidates every
# function of the schema twice.
session f
setup { SET client_min_messages = warning; }
step f_flood
{
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_ccr_flood;
    REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_ccr_flood;
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_ccr_flood;
    REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_ccr_flood;
    GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO pdb_test_ccr_flood;
    REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_ccr_flood;
}

session g
setup { SET client_min_messages = warning; SET search_path = plexaridb, public; }
step g_graph     { SELECT pdb_create_graph('iso_ccr_graph') IS NOT NULL AS graph_created; }

# No pause held: the reader serves.
permutation r_walk r_stats
# A reset in the middle of the statement: still served.
permutation h_lock r_walk f_flood h_unlock r_stats
# A committed graph, its own message delivered: declines.
permutation h_lock r_walk g_graph h_unlock r_stats
# A committed graph whose message the reset swallowed, the commit invisible
# to the reader's statement snapshot: declines.
permutation h_lock r_walk g_graph f_flood h_unlock r_stats
