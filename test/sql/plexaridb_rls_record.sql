-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The row-security record and its lock.
--
-- pdb_enable_rls and pdb_enable_user_isolation record what they set up in
-- pdb_rls_record, which pg_dump carries; the policies, switches and
-- triggers themselves are not carried.  While the record names anything
-- the catalog lacks, every role but a superuser is refused the graph.  A
-- logical restore is reproduced here by dropping a recorded policy by
-- hand; test/tap/t/072_rls_record_restore.pl runs a real pg_dump.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w667_t, pdb_test_w667_b;
RESET client_min_messages;
CREATE ROLE pdb_test_w667_t;
CREATE ROLE pdb_test_w667_b BYPASSRLS;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SELECT current_user AS w667_owner \gset

-- The policies and triggers on the graph tables before any feature runs:
-- the install-time ones, which CREATE EXTENSION makes again on a restore.
CREATE TEMP TABLE w667_install AS
SELECT c.relname || '/' || p.polname AS entry
  FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.relnamespace = 'plexaridb'::regnamespace
UNION ALL
SELECT c.relname || '/' || t.tgname
  FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
 WHERE c.relnamespace = 'plexaridb'::regnamespace AND NOT t.tgisinternal;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9667001, 'W667P', ARRAY['W667P'], '{"name": "alpha one", "tenant_id": "t1"}'),
    (9667002, 'W667P', ARRAY['W667P'], '{"name": "beta two", "tenant_id": "t1"}'),
    (9667003, 'W667P', ARRAY['W667P'], '{"name": "gamma three", "tenant_id": "t2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (9667101, 9667001, 9667002, 'W667K'),
    (9667102, 9667002, 9667003, 'W667K');
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (9667001, ARRAY[1, 0, 0]::real[]), (9667002, ARRAY[0, 1, 0]::real[]);
SELECT pdb_fulltext_create_index('nodes', 'w667_names', ARRAY['name']);
-- A built store, so the readers that judge a tenant's policies themselves
-- (counts, hops, algorithms) are in play.
SELECT public.test_store_build() AS built;

-- No feature on: nothing is recorded and nothing is locked.
SELECT count(*) AS records FROM pdb_rls_record;
SELECT count(*) AS unmet FROM pdb_rls_record_unmet();

SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_tenant := true, revoke_aux := true) IS NOT NULL AS rls_on;
SELECT pdb_enable_user_isolation(true) IS NOT NULL AS isolation_on;
SELECT pdb_grant_tenant_access(r) IS NOT NULL AS granted
  FROM unnest(ARRAY['pdb_test_w667_t', 'pdb_test_w667_b']) r;
RESET client_min_messages;

-- Each feature's row, with its arguments and its entries.
SELECT feature, enforce_tenant, tenant_role_prefix, revoke_aux,
       cardinality(policies) > 0 AS has_policies, cardinality(triggers) > 0 AS has_triggers
  FROM pdb_rls_record ORDER BY feature;
SELECT count(*) AS unmet FROM pdb_rls_record_unmet();

-- Every policy and trigger the two features leave on the graph tables is
-- recorded by one of them: a new one the record's patterns miss fails here.
SELECT e.entry AS unrecorded
  FROM (SELECT c.relname || '/' || p.polname AS entry
          FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
         WHERE c.relnamespace = 'plexaridb'::regnamespace
        UNION ALL
        SELECT c.relname || '/' || t.tgname
          FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
         WHERE c.relnamespace = 'plexaridb'::regnamespace AND NOT t.tgisinternal) e
 WHERE e.entry NOT IN (SELECT entry FROM w667_install)
   AND e.entry NOT IN (SELECT unnest(policies || triggers) FROM pdb_rls_record)
 ORDER BY 1;
-- and nothing recorded is an install-time policy or trigger
SELECT entry AS recorded_install_time
  FROM (SELECT unnest(policies || triggers) AS entry FROM pdb_rls_record) r
 WHERE entry IN (SELECT entry FROM w667_install);

-- The tenant's baseline, unlocked: each read below answers.
SET ROLE pdb_test_w667_t;
SELECT count(*) AS tenant_nodes FROM pdb_nodes WHERE node_type = 'W667P';
SELECT r AS tenant_cypher FROM pdb_cypher('MATCH (n:W667P) RETURN count(n) AS c') r;
RESET ROLE;

-- The record is not the tenant's to write, grant or not.
SET ROLE pdb_test_w667_t;
\set VERBOSITY terse
SELECT count(*) FROM pdb_rls_record;
INSERT INTO pdb_rls_record (feature) VALUES ('user_isolation');
UPDATE pdb_rls_record SET policies = '{}';
DELETE FROM pdb_rls_record;
TRUNCATE pdb_rls_record;
SELECT * FROM pdb_rls_reapply();
SELECT pdb_rls_record_forget('rls');
SELECT pdb_rls_record_forget_all();
SELECT * FROM pdb_rls_record_unmet();
\set VERBOSITY default
RESET ROLE;

-- A record entry must name a graph table.
\set VERBOSITY terse
UPDATE pdb_rls_record SET policies = policies || ARRAY['pg_class/p'] WHERE feature = 'rls';
UPDATE pdb_rls_record SET triggers = triggers || ARRAY['pdb_rls_record/t'] WHERE feature = 'rls';
\set VERBOSITY default

-- Lose one recorded policy, as a restore loses all of them.
DROP POLICY pdb_node_tenant_policy ON pdb_nodes;
SELECT * FROM pdb_rls_record_unmet();

-- The superuser is not locked.
SELECT count(*) AS superuser_nodes FROM pdb_nodes WHERE node_type = 'W667P';

-- The tenant is refused at every way into the graph: the access method's
-- scans, fetches and writes, and each reader of the graph store.
SET ROLE pdb_test_w667_t;
\set VERBOSITY terse
SELECT count(*) FROM pdb_nodes;
SELECT count(*) FROM pdb_edges;
SELECT count(*) FROM pdb_edge_payload;
SELECT * FROM pdb_nodes WHERE ctid = '(0,1)';
SELECT node_id FROM pdb_nodes WHERE node_id = 9667001;
SELECT node_id FROM pdb_nodes WHERE node_id = 9667001 FOR UPDATE;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9667009, 'W667P', ARRAY['W667P'], '{"tenant_id": "t1"}');
UPDATE pdb_nodes SET properties = '{}' WHERE node_id = 9667001;
DELETE FROM pdb_nodes WHERE node_id = 9667001;
-- the embeddings' install-time policy reads the node table
SELECT count(*) FROM pdb_node_embeddings;
SELECT r FROM pdb_cypher('MATCH (n:W667P) RETURN count(n) AS c') r;
SELECT r FROM pdb_cypher('MATCH (a)-[:W667K]->(b) RETURN id(b) AS b') r;
SELECT r FROM pdb_cypher('CREATE (:W667P {tenant_id: "t1"})') r;
SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY['name'], 'alpha');
SELECT node_id FROM pdb_vector_search(ARRAY[1, 0, 0]::real[], 2);
SELECT count(*) FROM pdb_pagerank(0.85, 20, 10);
SELECT pdb_bfs_traversal(9667001, 2);
\set VERBOSITY default
RESET ROLE;

-- A parallel plan whose leader does not read: with the leader not
-- participating, a single-copy Gather runs its scan in a worker only, and
-- the leader never opens the table.  The worker asks the lock itself.  The
-- first query shows the role gets that plan, the second that it is
-- refused.  The context line is hidden: when no worker is free the leader
-- runs the plan itself, and refuses it the same way; that the worker asks
-- is held by scripts/check-am-rls-lock.sh.  The role is the BYPASSRLS
-- one: the tenant's policies call functions that keep its plans out of
-- parallel workers, and the lock refuses both roles alike.
CREATE FUNCTION public.w667_plan_parallel(q text) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
    line text;
    gather boolean := false;
    scan boolean := false;
BEGIN
    FOR line IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
        gather := gather OR line LIKE '%Gather%';
        scan := scan OR line LIKE '%Seq Scan on pdb_nodes%';
    END LOOP;
    RETURN gather AND scan;
END $$;
SET parallel_leader_participation = off;
SET debug_parallel_query = on;
SET ROLE pdb_test_w667_b;
SELECT public.w667_plan_parallel(
    'SELECT count(*) FROM pdb_nodes WHERE node_type = ''W667P''')
    AS parallel_plan;
\set SHOW_CONTEXT never
SELECT count(*) FROM pdb_nodes WHERE node_type = 'W667P';
\set SHOW_CONTEXT errors
RESET ROLE;
RESET debug_parallel_query;
RESET parallel_leader_participation;

-- ANALYZE runs as a superuser past the lock, so while the record is not
-- met it gathers no value from the graph: pg_stats shows a table's values
-- to whoever may read the table when row security is off on it.
ANALYZE pdb_nodes;
SELECT count(*) AS node_value_stats FROM pg_stats
 WHERE schemaname = 'plexaridb' AND tablename = 'pdb_nodes';

-- A role with BYPASSRLS is refused too: the lock is the database's state.
-- Row security does not stop its COPY, so the bulk insert is reached.
SET ROLE pdb_test_w667_b;
\set VERBOSITY terse
SELECT count(*) FROM pdb_nodes;
COPY pdb_nodes (node_id, node_type, node_labels, properties) FROM stdin;
9667010	W667P	{W667P}	{"tenant_id": "t1"}
\.
\set VERBOSITY default
RESET ROLE;

-- A security-definer function a superuser owns runs for its caller's
-- outer role, so it does not carry the caller past the lock.
CREATE FUNCTION public.w667_definer_count() RETURNS BIGINT
LANGUAGE sql SECURITY DEFINER SET search_path = plexaridb, pg_catalog
AS $$ SELECT count(*) FROM pdb_nodes WHERE node_type = 'W667P' $$;
GRANT EXECUTE ON FUNCTION public.w667_definer_count() TO pdb_test_w667_t;
SELECT public.w667_definer_count() AS superuser_definer;
SET ROLE pdb_test_w667_t;
\set VERBOSITY terse
SELECT public.w667_definer_count();
\set VERBOSITY default
RESET ROLE;

-- A recorded trigger disabled or dropped locks too.
SET client_min_messages = warning;
SELECT count(*) AS unmet_after_reapply FROM pdb_rls_reapply();
RESET client_min_messages;
ALTER TABLE pdb_nodes DISABLE TRIGGER aa_pdb_node_user_guard;
SELECT * FROM pdb_rls_record_unmet();
ALTER TABLE pdb_nodes ENABLE REPLICA TRIGGER aa_pdb_node_user_guard;
SELECT * FROM pdb_rls_record_unmet();
ALTER TABLE pdb_nodes ENABLE TRIGGER aa_pdb_node_user_guard;
SELECT count(*) AS unmet FROM pdb_rls_record_unmet();

-- Re-applied, the tenant reads what it read before the loss.
SET ROLE pdb_test_w667_t;
SELECT count(*) AS tenant_nodes FROM pdb_nodes WHERE node_type = 'W667P';
SELECT r AS tenant_cypher FROM pdb_cypher('MATCH (n:W667P) RETURN count(n) AS c') r;
RESET ROLE;

-- Forgetting a record lifts its lock on purpose; the other feature's
-- record still holds.
DROP POLICY pdb_node_tenant_policy ON pdb_nodes;
DROP POLICY pdb_node_user_base ON pdb_nodes;
SELECT kind, entry FROM pdb_rls_record_unmet() ORDER BY entry;
SELECT pdb_rls_record_forget('rls') AS forgot;
SELECT kind, entry FROM pdb_rls_record_unmet() ORDER BY entry;
SELECT pdb_rls_record_forget_all() AS forgot_all;
SELECT count(*) AS records FROM pdb_rls_record;
SELECT count(*) AS unmet FROM pdb_rls_record_unmet();

-- A tenant role prefix holding a quote is recorded as a value and passed
-- back as one.
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_tenant := true, enforce_role_backstop := true,
                      tenant_role_prefix := 'te''n"ant_') IS NOT NULL AS rls_on;
SELECT pdb_enable_user_isolation(true) IS NOT NULL AS isolation_on;
RESET client_min_messages;
SELECT tenant_role_prefix FROM pdb_rls_record WHERE feature = 'rls';
DROP POLICY pdb_node_role_backstop ON pdb_nodes;
SELECT kind, entry FROM pdb_rls_record_unmet();
SET client_min_messages = warning;
SELECT count(*) AS unmet_after_reapply FROM pdb_rls_reapply();
RESET client_min_messages;
SELECT tenant_role_prefix FROM pdb_rls_record WHERE feature = 'rls';

-- Disabling a feature removes its record.
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_off;
SELECT pdb_disable_rls() IS NOT NULL AS rls_off;
RESET client_min_messages;
SELECT count(*) AS records FROM pdb_rls_record;

-- cleanup
DROP FUNCTION public.w667_definer_count();
DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 9667001 AND 9667099;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9667101 AND 9667199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9667001 AND 9667099;
SELECT pdb_fulltext_drop_index('w667_names');
REVOKE ALL ON ALL TABLES IN SCHEMA plexaridb FROM pdb_test_w667_t, pdb_test_w667_b;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA plexaridb FROM pdb_test_w667_t, pdb_test_w667_b;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA plexaridb FROM pdb_test_w667_t, pdb_test_w667_b;
REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w667_t, pdb_test_w667_b;
DROP FUNCTION public.w667_plan_parallel(text);
DROP OWNED BY pdb_test_w667_t, pdb_test_w667_b;
DROP ROLE pdb_test_w667_t, pdb_test_w667_b;
