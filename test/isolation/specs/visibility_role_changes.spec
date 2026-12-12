# Isolation test: kept row-security plans and role changes in other sessions
#
# The store's row filter keeps the plan of a policy's sub-select across
# statements.  Roles are shared by every database of the cluster, so a role
# created, dropped or granted anywhere reaches this session.  A change that
# does not touch the reading role's attributes or memberships keeps the plan
# (the second read reuses it); a membership granted to the reading role, or
# BYPASSRLS given to it, plans again, and the read follows the change.
#
# A view a policy's sub-select reads is expanded with its owner as the role
# its tables are read as.  Here the view's owner bypasses row security on
# the membership table, so the reader sees its tenant's nodes; when the
# owner loses BYPASSRLS, the membership table's own policy hides every row
# from it, and a plan kept from before would still read them unfiltered:
# the reader must see nothing.
#
# The database's owner is the one member of pg_database_owner, by
# pg_database.datdba rather than a membership row.  A membership table that
# hides its rows from pg_database_owner shows them to the reader until the
# database is given to the reader; after that the reader must see nothing.
#
# isolation-interleave: none -- what is tested is a change another session
# commits between two of the reader's statements, which reaches the reader
# as an invalidation; nothing is held open across another session's step.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages TO warning;
    DROP ROLE IF EXISTS iso_vr_reader;
    DROP ROLE IF EXISTS iso_vr_other;
    DROP ROLE IF EXISTS iso_vr_group;
    DROP ROLE IF EXISTS iso_vr_viewer;
    CREATE ROLE iso_vr_reader;
    CREATE ROLE iso_vr_viewer BYPASSRLS;
    SELECT pdb_grant_tenant_access('iso_vr_reader') IS NOT NULL;
    DROP SCHEMA IF EXISTS iso_vr CASCADE;
    CREATE SCHEMA iso_vr;
    GRANT USAGE ON SCHEMA iso_vr TO iso_vr_reader;
    CREATE TABLE iso_vr.memberships (tenant text, member name);
    INSERT INTO iso_vr.memberships VALUES ('t1', 'iso_vr_reader');
    GRANT SELECT ON iso_vr.memberships TO iso_vr_reader;
    CREATE TABLE iso_vr.owner_members (tenant text, member name);
    INSERT INTO iso_vr.owner_members VALUES ('t1', 'iso_vr_reader');
    ALTER TABLE iso_vr.owner_members ENABLE ROW LEVEL SECURITY;
    CREATE POLICY iso_vr_all ON iso_vr.owner_members FOR SELECT TO PUBLIC USING (true);
    CREATE POLICY iso_vr_not_dbo ON iso_vr.owner_members AS RESTRICTIVE FOR SELECT TO pg_database_owner USING (false);
    GRANT SELECT ON iso_vr.owner_members TO iso_vr_reader;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoVo';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (9621201, 'IsoVo', ARRAY['IsoVo'], jsonb_build_object('tenant_id', 't1')),
        (9621202, 'IsoVo', ARRAY['IsoVo'], jsonb_build_object('tenant_id', 't1'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (9621210, 9621201, 9621202, 'ISO_VO');
    CREATE TABLE iso_vr.hidden_members (tenant text, member name);
    INSERT INTO iso_vr.hidden_members VALUES ('t1', 'iso_vr_reader');
    ALTER TABLE iso_vr.hidden_members ENABLE ROW LEVEL SECURITY;
    CREATE POLICY iso_vr_none ON iso_vr.hidden_members FOR SELECT USING (false);
    GRANT USAGE ON SCHEMA iso_vr TO iso_vr_viewer;
    GRANT SELECT ON iso_vr.hidden_members TO iso_vr_viewer;
    CREATE VIEW iso_vr.members_view AS SELECT tenant, member FROM iso_vr.hidden_members;
    ALTER VIEW iso_vr.members_view OWNER TO iso_vr_viewer;
    GRANT SELECT ON iso_vr.members_view TO iso_vr_reader;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoVw';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (9621101, 'IsoVw', ARRAY['IsoVw'], jsonb_build_object('tenant_id', 't1')),
        (9621102, 'IsoVw', ARRAY['IsoVw'], jsonb_build_object('tenant_id', 't1'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (9621110, 9621101, 9621102, 'ISO_VW');
    DELETE FROM pdb_nodes WHERE node_type = 'IsoVr';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (9621001, 'IsoVr', ARRAY['IsoVr'], jsonb_build_object('tenant_id', 't1')),
        (9621002, 'IsoVr', ARRAY['IsoVr'], jsonb_build_object('tenant_id', 't1')),
        (9621003, 'IsoVr', ARRAY['IsoVr'], jsonb_build_object('tenant_id', 't2'));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (9621010, 9621001, 9621002, 'ISO_VR'), (9621011, 9621001, 9621003, 'ISO_VR');
    SELECT pdb_enable_rls(enforce_tenant := false) IS NOT NULL;
    DROP POLICY IF EXISTS iso_vr_p ON pdb_nodes;
    CREATE POLICY iso_vr_p ON pdb_nodes AS RESTRICTIVE FOR SELECT TO iso_vr_reader
        USING (CASE WHEN node_type = 'IsoVo'
                    THEN (properties ->> 'tenant_id') IN (SELECT tenant FROM iso_vr.owner_members WHERE member = current_user)
                    WHEN node_type = 'IsoVw'
                    THEN (properties ->> 'tenant_id') IN (SELECT tenant FROM iso_vr.members_view WHERE member = current_user)
                    ELSE (properties ->> 'tenant_id') IN (SELECT tenant FROM iso_vr.memberships WHERE member = current_user) END);
}

setup
{
    -- A build of the store.  The janitor builds in this database on its own
    -- schedule, and a build that finds one in progress is skipped (it
    -- returns false), so this one tries again until its own build has run.
    CREATE OR REPLACE FUNCTION public.iso_vr_build() RETURNS boolean LANGUAGE plpgsql AS $f$
    BEGIN
        FOR i IN 1..600 LOOP
            IF pdb_graph_store_build() THEN  -- bare-build: the retry helper's own call
                RETURN true;
            END IF;
            PERFORM pg_sleep(0.1);
        END LOOP;
        RETURN false;
    END $f$;
    SELECT public.iso_vr_build() AS built;
}

teardown
{
    SET client_min_messages TO warning;
    DO $$ BEGIN EXECUTE format('ALTER DATABASE %I OWNER TO %I', current_database(), session_user); END $$;
    DROP POLICY IF EXISTS iso_vr_p ON pdb_nodes;
    SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS rls_off;
    DELETE FROM pdb_edges WHERE edge_type IN ('ISO_VR', 'ISO_VW', 'ISO_VO');
    DELETE FROM pdb_nodes WHERE node_type IN ('IsoVr', 'IsoVw', 'IsoVo');
    DROP SCHEMA IF EXISTS iso_vr CASCADE;
    DROP FUNCTION IF EXISTS public.iso_vr_build();
    DROP OWNED BY iso_vr_reader;
    DROP ROLE IF EXISTS iso_vr_reader;
    DROP ROLE IF EXISTS iso_vr_other;
    DROP ROLE IF EXISTS iso_vr_group;
    DROP OWNED BY iso_vr_viewer;
    DROP ROLE IF EXISTS iso_vr_viewer;
}

session reader
setup           { SET ROLE iso_vr_reader; }
step r_read     { SELECT count(*) AS seen FROM plexaridb.pdb_cypher('MATCH (a)-[:ISO_VR]->(b) WHERE id(a) = 9621001 RETURN id(b)'); }
step r_mark     { SELECT set_config('iso_vr.k0', plexaridb.pdb_expand_cache_stats() ->> 'store_filter_plans_kept', false) IS NOT NULL AS marked; }
step r_view     { SELECT count(*) AS seen FROM plexaridb.pdb_cypher('MATCH (a)-[:ISO_VW]->(b) WHERE id(a) = 9621101 RETURN id(b)'); }
step r_owner    { SELECT count(*) AS seen FROM plexaridb.pdb_cypher('MATCH (a)-[:ISO_VO]->(b) WHERE id(a) = 9621201 RETURN id(b)'); }
step r_reused   { SELECT (plexaridb.pdb_expand_cache_stats() ->> 'store_filter_plans_kept')::bigint > current_setting('iso_vr.k0')::bigint AS plan_reused; }

session admin
step a_other    { CREATE ROLE iso_vr_other; DROP ROLE iso_vr_other; }
step a_grant    { CREATE ROLE iso_vr_group; GRANT iso_vr_group TO iso_vr_reader; }
step a_bypass   { ALTER ROLE iso_vr_reader BYPASSRLS; }
step a_unbypass_view { ALTER ROLE iso_vr_viewer NOBYPASSRLS; }
step a_db_owner { DO $$ BEGIN EXECUTE format('ALTER DATABASE %I OWNER TO iso_vr_reader', current_database()); END $$; }

# An unrelated role created and dropped between two reads: the plan is reused.
permutation r_read r_mark a_other r_read r_reused
# A membership granted to the reader: planned again.
permutation r_read r_mark a_grant r_read r_reused
# BYPASSRLS given to the reader: planned again, and it sees every row.
permutation r_read r_mark a_bypass r_read r_reused
# The view's owner loses BYPASSRLS after the plan is kept: the reader then
# sees nothing (the owner's digest is held once the plan names it).
permutation r_view r_view r_mark r_view r_reused a_unbypass_view r_view
# The database is given to the reader after the plan is kept: the reader is
# then pg_database_owner's member, and sees nothing.
permutation r_owner r_owner r_mark r_owner r_reused a_db_owner r_owner
