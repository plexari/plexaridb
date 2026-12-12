# Isolation test: row security on a topology graph's source, under concurrency
#
# For a role a policy restricts, a node whose source row the policy hides is no
# node, and a relationship with such a node at an end is no relationship.  The
# source is read under the statement's snapshot, so a change that moves a row
# into the role's view shows once committed under READ COMMITTED, at the next
# statement, and not before; a REPEATABLE READ transaction keeps what it began
# with.  The order placed by customer 2 shows with the customer.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages TO warning;
    DROP TABLE IF EXISTS public.iso_tr_ord;
    DROP TABLE IF EXISTS public.iso_tr_cust;
    CREATE TABLE public.iso_tr_cust (id INT PRIMARY KEY, tenant TEXT NOT NULL, name TEXT);
    CREATE TABLE public.iso_tr_ord (id INT PRIMARY KEY, cust_id INT REFERENCES public.iso_tr_cust (id), tenant TEXT NOT NULL);
    INSERT INTO public.iso_tr_cust VALUES (1, 'a', 'ann'), (2, 'b', 'bob');
    INSERT INTO public.iso_tr_ord VALUES (10, 2, 'a');
    DO $$ BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'iso_tr_a') THEN
            CREATE ROLE iso_tr_a NOLOGIN;
        END IF;
    END $$;
}

setup
{
    SELECT plexaridb.pdb_grant_tenant_access('iso_tr_a') IS NOT NULL AS granted;
    GRANT SELECT ON public.iso_tr_cust, public.iso_tr_ord TO iso_tr_a;
    ALTER TABLE public.iso_tr_cust ENABLE ROW LEVEL SECURITY;
    ALTER TABLE public.iso_tr_ord ENABLE ROW LEVEL SECURITY;
    CREATE POLICY iso_tr_cust_a ON public.iso_tr_cust FOR SELECT TO iso_tr_a USING (tenant = 'a');
    CREATE POLICY iso_tr_ord_a ON public.iso_tr_ord FOR SELECT TO iso_tr_a USING (tenant = 'a');
}

setup
{
    SELECT nodes_synced FROM plexaridb.pdb_mapped_graph_create_topology('iso_tr', 'public.iso_tr_cust', ARRAY['id'], 'IsoTrCust');
    SELECT nodes_synced FROM plexaridb.pdb_mapped_graph_create_topology('iso_tr', 'public.iso_tr_ord', ARRAY['id'], 'IsoTrOrd');
    SELECT plexaridb.pdb_mapped_graph_add_relation('iso_tr', 'public.iso_tr_ord', ARRAY['cust_id'], 'public.iso_tr_cust', 'ISO_TR_PLACED_BY') IS NOT NULL AS related;
}

teardown
{
    SET client_min_messages TO warning;
    SELECT plexaridb.pdb_mapped_graph_drop('iso_tr');
    DROP TABLE IF EXISTS public.iso_tr_ord;
    DROP TABLE IF EXISTS public.iso_tr_cust;
    DROP OWNED BY iso_tr_a;
    DROP ROLE IF EXISTS iso_tr_a;
}

session s1
step s1_begin  { BEGIN; }
step s1_show   { UPDATE public.iso_tr_cust SET tenant = 'a' WHERE id = 2; }
step s1_hide   { UPDATE public.iso_tr_cust SET tenant = 'b' WHERE id = 1; }
step s1_commit { COMMIT; }

session s2
setup          { SET plexaridb.current_graph = 'iso_tr'; SET ROLE iso_tr_a; }
step s2_rr     { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s2_read   { SELECT * FROM plexaridb.pdb_cypher('MATCH (c:IsoTrCust) OPTIONAL MATCH (o:IsoTrOrd)-[:ISO_TR_PLACED_BY]->(c) RETURN c.name AS name, count(o) AS orders ORDER BY name'); }
step s2_commit { COMMIT; }

# READ COMMITTED: bob shows, with his order, only once the move commits.
permutation s2_read s1_begin s1_show s2_read s1_commit s2_read
# REPEATABLE READ keeps the view it began with until it ends.
permutation s2_rr s2_read s1_begin s1_show s1_commit s2_read s2_commit s2_read
# A committed move out of the role's view hides ann at the next statement.
permutation s2_read s1_begin s1_hide s1_commit s2_read
