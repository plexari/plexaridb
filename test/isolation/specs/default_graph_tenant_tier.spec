# Isolation test: one tenant's delete leaves the store tiers to another
#
# Under user isolation a tenant's Cypher delete in the default graph takes
# the row out of the default graph by an UPDATE and collects it.  A row
# collected that way needs no departure marker; the marker would turn the
# store's single-graph tiers off for every session of the database, and a
# store rebuild would not turn them back on.
#
# Tenant alice (user isolation: plexaridb.current_user_id, row security)
# deletes her own node and its relationship.  Tenant tb (scoped by
# plexaridb.tenant_id, which is not row security, so its reads may use a
# tier; alice's own reads never do) reads its relationship and the hop
# tier's counter (pdb_gai_stats_hits) says whether a tier served it:
#   - while alice's delete is uncommitted, the tier serves;
#   - once it commits it declines until the next build: under user
#     isolation her delete first takes the relationship out of the default
#     graph by an UPDATE, which the store holds as a delete and an add of
#     the same relationship id, and a pending add of an id the base holds
#     keeps a scoped reader off the store (the base's property columns
#     could answer for the id);
#   - after the build it serves again, and the marker is empty throughout.
# The second permutation runs the delete as the superuser, which deletes
# the row: the store holds the topology delete and the tombstone of the
# relationship's properties, and the scoped hop reads beside them.  The
# third runs it in an open transaction, read before and after its commit.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoTenTier';
    DO $$ BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'v619_iso_alice') THEN
            CREATE ROLE v619_iso_alice;
        END IF;
    END $$;
    SELECT pdb_grant_tenant_access('v619_iso_alice') IS NOT NULL AS granted;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (961931, 'IsoTenTier', ARRAY['IsoTenTier'], jsonb_build_object('k', 1, 'creator_id', 'alice')),
        (961932, 'IsoTenTier', ARRAY['IsoTenTier'], jsonb_build_object('k', 2, 'creator_id', 'alice')),
        (961933, 'IsoTenTier', ARRAY['IsoTenTier'], jsonb_build_object('k', 3, 'tenant_id', 'tb')),
        (961934, 'IsoTenTier', ARRAY['IsoTenTier'], jsonb_build_object('k', 4, 'tenant_id', 'tb'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
        (961941, 961931, 961932, 'IsoTenTierK', jsonb_build_object('creator_id', 'alice')),
        (961942, 961933, 961934, 'IsoTenTierK', jsonb_build_object('tenant_id', 'tb'));
    -- A build of the store.  The janitor builds in this database on its own
    -- schedule, and a build that finds one in progress is skipped (it
    -- returns false), so this one tries again until its own build has run.
    CREATE OR REPLACE FUNCTION public.iso_ten_tier_build() RETURNS boolean LANGUAGE plpgsql AS $f$
    BEGIN
        FOR i IN 1..600 LOOP
            IF pdb_graph_store_build() THEN  -- bare-build: the retry helper's own call
                RETURN true;
            END IF;
            PERFORM pg_sleep(0.1);
        END LOOP;
        RETURN false;
    END $f$;
}
setup
{
    SELECT pdb_default_graph_rederive() AS whole;
}
setup
{
    SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_on;
}
setup
{
    SELECT public.iso_ten_tier_build() AS built;
}

teardown
{
    SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_off;
    DELETE FROM pdb_edges WHERE edge_type = 'IsoTenTierK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoTenTier';
    DROP FUNCTION public.iso_ten_tier_build();
}

session alice
step a_begin
{
    BEGIN;
    SET LOCAL plexaridb.current_user_id = 'alice';
    SET LOCAL ROLE v619_iso_alice;
}
step a_delete     { SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:IsoTenTier) WHERE n.k = 1 DETACH DELETE n'); }
step a_commit     { COMMIT; }

session su
step s_begin      { BEGIN; }
step s_delete     { SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:IsoTenTier) WHERE n.k = 1 DETACH DELETE n'); }
step s_commit     { COMMIT; }
step s_build      { SELECT public.iso_ten_tier_build() AS built; }

session tb
setup
{
    SET plexaridb.exec_native_chain = off;
    SET plexaridb.tenant_id = 'tb';
}
step tb_read
{
    SELECT pdb_gai_stats_reset();
    SELECT r AS hop FROM pdb_cypher('MATCH (a)-[:IsoTenTierK]->(b:IsoTenTier) WHERE id(a) = 961933 RETURN b.k AS k') r;
    SELECT pdb_gai_stats_hits() > 0 AS tier_served;
}
step tb_marker    { SELECT count(*) AS marker FROM pdb_default_graph_partial; }

permutation tb_read a_begin a_delete tb_read a_commit tb_read s_build tb_read tb_marker
permutation tb_read s_delete tb_read s_build tb_read tb_marker
permutation tb_read s_begin s_delete tb_read s_commit tb_read s_build tb_read tb_marker
