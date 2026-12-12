-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tenant-isolation enforcement: tenants cannot bypass their own
-- security GUCs at session scope.
--
-- The three security-locked GUCs are:
--   plexaridb.tenant_id           — row-level security (RLS) by the string
--                                   properties->'tenant_id'
--   plexaridb.current_user_id     — RLS by properties->>'creator_id'
--   plexaridb.allowed_operations  — Cypher write-operation gating
--
-- A check_hook rejects PGC_S_SESSION SETs unless the caller is a
-- superuser; without it a tenant could SET plexaridb.tenant_id =
-- 'other_tenant' at session scope and read other tenants' rows.
-- Per-role / per-database defaults (set by the DBA via ALTER ROLE /
-- ALTER DATABASE) still work.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- User isolation's creator helpers read a relationship's properties from
-- the store (raising unless pdb_edge_payload is the store's table).  With
-- no base the pending changes are the whole store: they answer from them.
-- A copy of the template publishes an empty base on its first read, so the
-- block turns that off to read with none.  93594xx ids are this block's.
SET search_path = plexaridb, public;
SET plexaridb.store_first_base = off;
SELECT pdb_graph_store_info() AS v359f_store;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9359401, 'V359F', ARRAY['V359F'], '{}'), (9359402, 'V359F', ARRAY['V359F'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359411, 9359401, 9359402, 'V359FR', '{"creator_id": "bob"}'),
    (9359412, 9359401, 9359402, 'V359FR', '{"creator_id": "alice"}'),
    (9359413, 9359401, 9359402, 'V359FR', '{}');
SET plexaridb.current_user_id = 'alice';
SELECT e AS edge_id, pdb_edge_creator_admits(e) AS admits, pdb_edge_creator_owns(e) AS owns
  FROM unnest(ARRAY[9359411, 9359412, 9359413]::bigint[]) e ORDER BY 1;
RESET plexaridb.current_user_id;
SELECT pdb_edge_committed(9359411) AS v359f_committed;
DELETE FROM pdb_edges WHERE edge_type = 'V359FR';
DELETE FROM pdb_nodes WHERE node_type = 'V359F';
RESET plexaridb.store_first_base;
RESET search_path;

-- Superuser SET works (control case)
SET plexaridb.tenant_id = 'admin_tenant';
SHOW plexaridb.tenant_id;
RESET plexaridb.tenant_id;

SET plexaridb.current_user_id = 'admin';
SHOW plexaridb.current_user_id;
RESET plexaridb.current_user_id;

SET plexaridb.allowed_operations = 'all';
SHOW plexaridb.allowed_operations;
RESET plexaridb.allowed_operations;

-- Non-superuser SET is rejected
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_tenant;
RESET client_min_messages;
CREATE ROLE pdb_test_tenant LOGIN;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_tenant;

-- The non-superuser SETs below fail with permission denied.  Each runs in
-- DO + EXCEPTION, which captures the error class without aborting the
-- test's transaction.
SET ROLE pdb_test_tenant;

DO $$ BEGIN
    BEGIN
        EXECUTE 'SET plexaridb.tenant_id = ''evil''';
        RAISE NOTICE 'unexpected: SET tenant_id succeeded';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'expected: SET tenant_id rejected';
    END;
END $$;

DO $$ BEGIN
    BEGIN
        EXECUTE 'SET plexaridb.current_user_id = ''evil''';
        RAISE NOTICE 'unexpected: SET current_user_id succeeded';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'expected: SET current_user_id rejected';
    END;
END $$;

DO $$ BEGIN
    BEGIN
        EXECUTE 'SET plexaridb.allowed_operations = ''all''';
        RAISE NOTICE 'unexpected: SET allowed_operations succeeded';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'expected: SET allowed_operations rejected';
    END;
END $$;

-- Even with the role's default set via ALTER ROLE, the role cannot
-- override it at session scope.  (Note: SET ROLE does NOT re-apply
-- per-role defaults — those are connection-time only — but the
-- session-scope SET-rejection invariant must hold regardless.)
RESET ROLE;
ALTER ROLE pdb_test_tenant SET plexaridb.tenant_id = 'tenant_a';
SET ROLE pdb_test_tenant;
DO $$ BEGIN
    BEGIN
        EXECUTE 'SET plexaridb.tenant_id = ''tenant_b''';
        RAISE NOTICE 'unexpected: tenant escalated past role default';
    EXCEPTION WHEN insufficient_privilege THEN
        RAISE NOTICE 'expected: session SET rejected for security GUC';
    END;
END $$;

-- Cleanup
RESET ROLE;
ALTER ROLE pdb_test_tenant RESET ALL;
REVOKE USAGE ON SCHEMA plexaridb FROM pdb_test_tenant;
DROP ROLE pdb_test_tenant;

-- ====================================================================
-- Node side tables follow their node's row security.
--
-- pdb_nodes' policies never reach another table, so a table keyed by a
-- node id (the nid column) needs row security of its own, or a role
-- granted it reads every node's rows; so do the membership junctions,
-- keyed by a node or an edge.  The rule: every such table has row
-- security enabled and a policy.
-- ====================================================================
SELECT c.relname, c.relrowsecurity AS row_security,
       EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid = c.oid) AS has_policy
  FROM pg_class c
  JOIN pg_namespace ns ON ns.oid = c.relnamespace
 WHERE ns.nspname = 'plexaridb' AND c.relkind = 'r'
   AND (EXISTS (SELECT 1 FROM pg_attribute a
                 WHERE a.attrelid = c.oid AND a.attname = 'nid' AND NOT a.attisdropped)
        OR c.relname IN ('pdb_node_graphs', 'pdb_edge_scope'))
 ORDER BY c.relname;

-- A node's embedding is readable and writable only with its node.  The
-- role holds the grants pdb_grant_tenant_access makes on these tables,
-- written out because that function also grants a table a fresh install
-- does not have.
DELETE FROM pdb_nodes WHERE node_type = 'TenIsoEmb';
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES
    (971001, 'TenIsoEmb', '{"tenant_id": "ten_a", "creator_id": "alice"}', ARRAY['TenIsoEmb']),
    (971002, 'TenIsoEmb', '{"tenant_id": "ten_b", "creator_id": "bob"}', ARRAY['TenIsoEmb']),
    (971003, 'TenIsoEmb', '{"tenant_id": "ten_a", "creator_id": "bob", "shared": "true"}', ARRAY['TenIsoEmb']);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (971001, ARRAY[1, 0, 0]::real[]),
    (971002, ARRAY[0, 1, 0]::real[]),
    (971003, ARRAY[0, 0, 1]::real[]);

SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_emb_tenant;
RESET client_min_messages;
CREATE ROLE pdb_test_emb_tenant;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_emb_tenant;
GRANT SELECT, INSERT, UPDATE, DELETE ON pdb_nodes, pdb_node_embeddings
    TO pdb_test_emb_tenant;

-- Tenant mode: plexaridb.tenant_id scopes the embeddings with the nodes,
-- and the embedding table is forced along with pdb_nodes.  (The enable
-- and disable calls drop policies IF EXISTS; their skip notices depend on
-- what ran before, so they are silenced.)
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SELECT relforcerowsecurity AS embeddings_forced
  FROM pg_class WHERE oid = 'pdb_node_embeddings'::regclass;
SELECT polname FROM pg_policy
 WHERE polrelid = 'pdb_node_embeddings'::regclass ORDER BY polname;
SET plexaridb.tenant_id = 'ten_a';
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_emb_tenant;
-- ten_a's two embeddings, not ten_b's
SELECT nid FROM pdb_node_embeddings WHERE nid BETWEEN 971001 AND 971003 ORDER BY nid;
-- a search ranks only what the tenant sees: [0,1,0] is ten_b's own vector
SELECT node_id FROM pdb_ann_search(ARRAY[0, 1, 0]::real[], 5, 'cosine') ORDER BY node_id;
-- another tenant's embedding cannot be changed, removed, or written...
UPDATE pdb_node_embeddings SET embedding = ARRAY[1, 1, 1]::real[] WHERE nid = 971002;
DELETE FROM pdb_node_embeddings WHERE nid = 971002;
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (971002, ARRAY[1, 1, 1]::real[])
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
-- ...while the tenant's own can
UPDATE pdb_node_embeddings SET embedding = ARRAY[0.5, 0.5, 0]::real[] WHERE nid = 971001;
RESET ROLE;
-- A read-only session reads embeddings but cannot write them.
SET plexaridb.allowed_operations = 'read';
SET ROLE pdb_test_emb_tenant;
SELECT count(*) AS readable FROM pdb_node_embeddings WHERE nid = 971001;
UPDATE pdb_node_embeddings SET embedding = ARRAY[1, 0, 0]::real[] WHERE nid = 971001;
RESET ROLE;
SELECT nid, embedding FROM pdb_node_embeddings
 WHERE nid IN (971001, 971002) ORDER BY nid;
SET client_min_messages = warning;
SELECT pdb_disable_rls();
RESET client_min_messages;
SELECT relforcerowsecurity AS embeddings_forced
  FROM pg_class WHERE oid = 'pdb_node_embeddings'::regclass;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;

-- User isolation: a user can change her own node's embedding, not one on
-- a node another user created, even a shared node she can see.
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_emb_tenant;
SELECT nid FROM pdb_node_embeddings WHERE nid BETWEEN 971001 AND 971003 ORDER BY nid;
UPDATE pdb_node_embeddings SET embedding = ARRAY[1, 0, 0]::real[] WHERE nid = 971001;
UPDATE pdb_node_embeddings SET embedding = ARRAY[1, 0, 0]::real[] WHERE nid = 971003;
DELETE FROM pdb_node_embeddings WHERE nid = 971003;
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (971003, ARRAY[1, 0, 0]::real[])
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation();
RESET client_min_messages;
RESET plexaridb.current_user_id;
SELECT nid, embedding FROM pdb_node_embeddings
 WHERE nid IN (971001, 971003) ORDER BY nid;
SELECT relforcerowsecurity AS embeddings_forced
  FROM pg_class WHERE oid = 'pdb_node_embeddings'::regclass;

-- Cleanup: the node delete takes the embeddings with it.
DELETE FROM pdb_nodes WHERE node_type = 'TenIsoEmb';
SELECT count(*) AS embeddings_left FROM pdb_node_embeddings
 WHERE nid BETWEEN 971001 AND 971003;
REVOKE ALL ON pdb_nodes, pdb_node_embeddings FROM pdb_test_emb_tenant;
REVOKE USAGE ON SCHEMA plexaridb FROM pdb_test_emb_tenant;
DROP ROLE pdb_test_emb_tenant;

-- ====================================================================
-- A role set up only by pdb_grant_tenant_access uses the graph, and
-- cannot fire the owner's maintenance functions at will.
--
-- The grant succeeds even without pdb_error_codes (a runtime module's
-- table).  The role's node and edge writes and its Cypher queries work,
-- because the code that maintains or reads internal tables
-- (pdb_view_change_log, pdb_edge_type_counts, pdb_label_counts) runs as
-- the owner, not as the caller.  The owner's maintenance functions are
-- not executable by PUBLIC: PostgreSQL checks EXECUTE on a trigger
-- function only at CREATE TRIGGER, so a role that could execute the count
-- store's truncate reset could attach it to a temp table of its own and
-- zero every tenant's counts.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w165;
RESET client_min_messages;
CREATE ROLE pdb_test_w165;
-- Without pdb_error_codes (a fresh install has none), the grant still succeeds.
BEGIN;
ALTER TABLE pdb_error_codes RENAME TO pdb_error_codes_w165;
SELECT pdb_grant_tenant_access('pdb_test_w165') IS NOT NULL AS granted_without_error_codes;
ROLLBACK;
SELECT pdb_grant_tenant_access('pdb_test_w165') IS NOT NULL AS granted;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.tenant_id = 'ten_w165';
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_w165;
-- Writes: nodes, an edge of a type never seen before, and a delete.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9165001, 'W165N', ARRAY['W165N'], '{"tenant_id": "ten_w165"}'),
    (9165002, 'W165N', ARRAY['W165N'], '{"tenant_id": "ten_w165"}'),
    (9165003, 'W165N', ARRAY['W165N'], '{"tenant_id": "ten_w165"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9165101, 9165001, 9165002, 'W165_NEW_TYPE', '{"tenant_id": "ten_w165"}');
DELETE FROM pdb_nodes WHERE node_id = 9165003;
-- Reads: a Cypher label query, a SQL label predicate, and a vector search.
SELECT r FROM pdb_cypher('MATCH (a:W165N)-[:W165_NEW_TYPE]->(b:W165N) RETURN id(a) AS a, id(b) AS b') r;
SELECT count(*) AS w165_label_predicate FROM pdb_nodes WHERE node_labels @> ARRAY['W165N'];
SELECT count(*) AS w165_vector_search
  FROM pdb_vector_search(ARRAY[0.1, 0.2, 0.3]::real[], 5, 'cosine');
-- Still withheld: reading the count store directly, and attaching the
-- owner's maintenance functions to a table of the tenant's own.
\set VERBOSITY terse
SELECT count(*) FROM pdb_label_counts;
CREATE TEMP TABLE w165_mine (x int);
CREATE TRIGGER w165_wipe AFTER TRUNCATE ON w165_mine
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_derived_truncate_reset();
\set VERBOSITY default
DROP TABLE w165_mine;
RESET ROLE;
-- The tables the writes maintain changed: the new type has an id, and the
-- label count holds the two nodes left.
SELECT type_id IS NOT NULL AS w165_type_registered
  FROM pdb_edge_type_counts WHERE edge_type = 'W165_NEW_TYPE';
SELECT count AS w165_label_count FROM pdb_label_counts WHERE label = 'W165N';
-- The general rule: no SECURITY DEFINER trigger function in the schema,
-- the runtime modules' and the add-ons' included, is executable by PUBLIC
-- or by a tenant.
SELECT p.oid::regprocedure AS executable_definer_trigger
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace
   AND p.prosecdef AND p.prorettype = 'trigger'::regtype
   AND (has_function_privilege('public', p.oid, 'EXECUTE')
        OR has_function_privilege('pdb_test_w165', p.oid, 'EXECUTE'))
 ORDER BY 1;
-- The sequences the tenant may draw from or read, by PostgreSQL's own
-- answer over every sequence in the schema: the node and relationship id
-- sequences and the virtual ids' sequence, no other.  The audit log's and
-- the module tables' sequences are drawn by their owners' functions; a
-- tenant drawing them would leave gaps or exhaust them.
SELECT c.relname AS tenant_sequence
  FROM pg_class c
 WHERE c.relnamespace = 'plexaridb'::regnamespace AND c.relkind = 'S'
   AND (has_sequence_privilege('pdb_test_w165', c.oid, 'USAGE')
        OR has_sequence_privilege('pdb_test_w165', c.oid, 'SELECT')
        OR has_sequence_privilege('pdb_test_w165', c.oid, 'UPDATE'))
 ORDER BY 1;
SET ROLE pdb_test_w165;
-- The tenant's own writes still draw their ids: a Cypher CREATE of two
-- nodes and a relationship, and a virtual node.
SELECT r AS created FROM pdb_cypher($$
    CREATE (a:W165N {tenant_id: 'ten_w165'})-[:W165_NEW_TYPE {tenant_id: 'ten_w165'}]->
           (b:W165N {tenant_id: 'ten_w165'})
    RETURN id(a) > 0 AND id(b) > 0 AS ids_drawn$$) r;
SELECT (apoc_create_vnode(ARRAY['W165V']) ->> 'id')::bigint < 0 AS virtual_id_drawn;
-- A sequence of the schema's own tables is refused.
\set VERBOSITY terse
SELECT nextval('plexaridb.pdb_graphs_graph_id_seq');
\set VERBOSITY default
RESET ROLE;
-- Cleanup (scoped)
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;
DELETE FROM pdb_edges WHERE edge_type = 'W165_NEW_TYPE';
DELETE FROM pdb_nodes WHERE node_type = 'W165N';
DROP OWNED BY pdb_test_w165;
DROP ROLE pdb_test_w165;

-- ====================================================================
-- Row security scopes every write, not only reads.
--
-- WITH CHECK alone cannot restrict a DELETE, which never evaluates it, so
-- the write policies also carry USING clauses: a read-only session deletes
-- nothing it can see.  INSERT checks the tenant, so a tenant cannot write
-- rows tagged for another.  A DELETE that reads no column (no WHERE) needs
-- no SELECT rights, so no select policy applies to it; the DELETE policies
-- alone keep a tenant's bare DELETE to its own rows.  Under user isolation
-- a user cannot delete another user's shared node, and the forced payload
-- table has a permissive policy, so an edge's properties read back.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w239;
RESET client_min_messages;
CREATE ROLE pdb_test_w239;
SELECT pdb_grant_tenant_access('pdb_test_w239') IS NOT NULL AS granted;
DELETE FROM pdb_edges WHERE edge_type = 'W239_REL';
DELETE FROM pdb_nodes WHERE node_type = 'W239N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9239001, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239a"}'),
    (9239002, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239a"}'),
    (9239003, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239a"}'),
    (9239011, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239b"}'),
    (9239012, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239101, 9239001, 9239002, 'W239_REL', '{"tenant_id": "ten_w239a"}'),
    (9239111, 9239011, 9239012, 'W239_REL', '{"tenant_id": "ten_w239b"}');
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.tenant_id = 'ten_w239a';

-- A read-only session deletes nothing: not a node, not an edge, through
-- the topology or the view.
SET plexaridb.allowed_operations = 'read';
SET ROLE pdb_test_w239;
SELECT count(*) AS w239_visible FROM pdb_nodes WHERE node_type = 'W239N';
DELETE FROM pdb_nodes WHERE node_id = 9239003;
DELETE FROM pdb_edges_topology WHERE edge_id = 9239101;
DELETE FROM pdb_edges WHERE edge_id = 9239101;
RESET ROLE;
SELECT count(*) AS w239_read_only_node_kept FROM pdb_nodes WHERE node_id = 9239003;
SELECT count(*) AS w239_read_only_edge_kept FROM pdb_edges_topology WHERE edge_id = 9239101;

-- A tenant writes only into its own space: a node or an edge tagged for
-- another tenant is refused, an update cannot move a row out, an edge
-- cannot name another tenant's node (with or without properties, through
-- the view or the topology), and the tenant's own writes go through.  An
-- untagged node is stamped with the session's tenant.
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_w239;
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9239020, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239b"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9239021, 'W239N', ARRAY['W239N'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239120, 9239001, 9239003, 'W239_REL', '{"tenant_id": "ten_w239b"}');
UPDATE pdb_nodes SET properties = '{"tenant_id": "ten_w239b"}' WHERE node_id = 9239003;
UPDATE pdb_edges SET properties = '{"tenant_id": "ten_w239b"}' WHERE edge_id = 9239101;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239130, 9239011, 9239012, 'W239_REL', '{"tenant_id": "ten_w239a"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239131, 9239001, 9239011, 'W239_REL', '{}');
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
SELECT 9239132, 9239011, 9239012, type_id, 1, true
  FROM pdb_edge_type_counts WHERE edge_type = 'W239_REL';
UPDATE pdb_edges SET to_node = 9239011 WHERE edge_id = 9239101;
UPDATE pdb_edges_topology SET to_node = 9239011 WHERE edge_id = 9239101;
-- Cypher writes through the same tables: an untagged CREATE is stamped
SELECT * FROM pdb_cypher('CREATE (n:W239N {name: ''w239_untagged''}) RETURN n.name');
\set VERBOSITY default
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9239004, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239a"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239102, 9239001, 9239004, 'W239_REL', '{"tenant_id": "ten_w239a"}');
RESET ROLE;
SELECT node_id, properties->>'tenant_id' AS tenant
  FROM pdb_nodes WHERE node_type = 'W239N' ORDER BY node_id;
SELECT edge_id, properties->>'tenant_id' AS tenant
  FROM pdb_edges WHERE edge_type = 'W239_REL' ORDER BY edge_id;

-- A bare DELETE reads no column, so no select policy applies to it: the
-- tenant's DELETE policies alone scope it to the tenant's rows.  (Rolled
-- back; the edges go first, or the node guard refuses the nodes.)
BEGIN;
SET LOCAL ROLE pdb_test_w239;
DELETE FROM pdb_edges_topology;
DELETE FROM pdb_nodes;
RESET ROLE;
SELECT node_id FROM pdb_nodes WHERE node_type = 'W239N' ORDER BY node_id;
SELECT edge_id FROM pdb_edges_topology WHERE edge_id BETWEEN 9239101 AND 9239120 ORDER BY edge_id;
ROLLBACK;

-- An edge without properties between the tenant's own nodes is written,
-- and is the tenant's by its endpoints: visible to it, tag or none.
SET ROLE pdb_test_w239;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239103, 9239002, 9239004, 'W239_REL', '{}');
SELECT count(*) AS w239_untagged_edge_seen FROM pdb_edges WHERE edge_id = 9239103;
RESET ROLE;
SELECT count(*) AS w239_untagged_edge_written FROM pdb_edges_topology WHERE edge_id = 9239103;

-- The permissive variant scopes writes the same way while a tenant is set.
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := false) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET ROLE pdb_test_w239;
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9239022, 'W239N', ARRAY['W239N'], '{"tenant_id": "ten_w239b"}');
\set VERBOSITY default
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;
-- disabling removes every policy the enable created
SELECT c.relname, p.polname FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
 ORDER BY 1, 2;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;

-- User isolation: a user deletes only what it may change, and reads and
-- writes its own edges' properties.
DELETE FROM pdb_edges WHERE edge_type = 'W239_REL';
DELETE FROM pdb_nodes WHERE node_type = 'W239N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9239201, 'W239N', ARRAY['W239N'], '{"creator_id": "bob", "shared": "true"}'),
    (9239202, 'W239N', ARRAY['W239N'], '{"creator_id": "alice"}'),
    (9239203, 'W239N', ARRAY['W239N'], '{"creator_id": "alice"}'),
    (9239204, 'W239N', ARRAY['W239N'], '{"creator_id": "alice"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9239301, 9239203, 9239204, 'W239_REL', '{"creator_id": "alice", "since": 2020}'),
    (9239302, 9239203, 9239204, 'W239_REL', '{"creator_id": "bob", "shared": "true"}');
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w239;
-- bob's shared node and edge are visible, and stay: deleting either
-- raises (neither is alice's)
SELECT node_id FROM pdb_nodes WHERE node_type = 'W239N' ORDER BY node_id;
DELETE FROM pdb_nodes WHERE node_id = 9239201;
DELETE FROM pdb_edges_topology WHERE edge_id = 9239302;
-- alice's own node goes
DELETE FROM pdb_nodes WHERE node_id = 9239202;
-- alice's own edge reads back its properties, and takes a write
SELECT edge_id, properties FROM pdb_edges WHERE edge_id = 9239301;
UPDATE pdb_edges SET properties = '{"creator_id": "alice", "since": 2021}' WHERE edge_id = 9239301;
RESET ROLE;
SELECT node_id FROM pdb_nodes WHERE node_type = 'W239N' ORDER BY node_id;
SELECT edge_id, properties FROM pdb_edges WHERE edge_type = 'W239_REL' ORDER BY edge_id;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;
RESET client_min_messages;
RESET plexaridb.current_user_id;
SELECT c.relname, p.polname FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
 ORDER BY 1, 2;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W239_REL';
DELETE FROM pdb_nodes WHERE node_type = 'W239N';
DROP OWNED BY pdb_test_w239;
DROP ROLE pdb_test_w239;

-- ============================================================================
-- The edge view's buffer serves every role in the session.
--
-- pdb_edges buffers a statement's rows in a session temp table.  The
-- extension owns that table, not the session's first edge writer, so any
-- role the session takes -- SET ROLE, or SET SESSION AUTHORIZATION in a
-- pooled connection -- can write edges through the view.  A table of that
-- name the extension did not create is refused, by the row triggers and by
-- the flush of a statement that buffered nothing.  W242N/W242K and the
-- 9245xxx ids are this section's own.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w242a;
DROP ROLE IF EXISTS pdb_test_w242b;
RESET client_min_messages;
CREATE ROLE pdb_test_w242a;
CREATE ROLE pdb_test_w242b;
SELECT pdb_grant_tenant_access('pdb_test_w242a') IS NOT NULL AS granted_a;
SELECT pdb_grant_tenant_access('pdb_test_w242b') IS NOT NULL AS granted_b;
DELETE FROM pdb_edges WHERE edge_type = 'W242K';
DELETE FROM pdb_nodes WHERE node_type = 'W242N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9245500 + g, 'W242N', ARRAY['W242N'], '{}'::jsonb FROM generate_series(1, 4) g;
-- the superuser writes an edge first, through the view
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9245601, 9245501, 9245502, 'W242K');
-- then a tenant role: insert, update and delete through the view
SET ROLE pdb_test_w242a;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9245602, 9245502, 9245503, 'W242K', '{"by": "a"}');
UPDATE pdb_edges SET properties = '{"by": "a", "v": 2}' WHERE edge_id = 9245602;
DELETE FROM pdb_edges WHERE edge_id = 9245601;
-- and a second tenant role on the same session
RESET ROLE;
SET ROLE pdb_test_w242b;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9245603, 9245503, 9245504, 'W242K', '{"by": "b"}');
RESET ROLE;
SELECT edge_id, from_node, to_node, properties FROM pdb_edges
 WHERE edge_type = 'W242K' ORDER BY edge_id;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W242K';
DELETE FROM pdb_nodes WHERE node_type = 'W242N';
DROP OWNED BY pdb_test_w242a;
DROP OWNED BY pdb_test_w242b;
DROP ROLE pdb_test_w242a;
DROP ROLE pdb_test_w242b;

-- ============================================================================
-- A tenant role writes through Cypher, in the default graph and in a
-- named graph, and through SQL into a named graph.
--
-- A role granted only the graph tables can write, because Cypher's CREATE
-- and MERGE do not write the membership junction tables as the caller:
-- the inserts' own statement triggers write the junction rows as the
-- owner, as they do for SQL.  In a named graph the mapped guards, which
-- read their mapping tables, also run as the owner, so a plain SQL insert
-- passes them.  W243P/W243K and the 9246xxx ids are this section's own.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w243;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w243g') THEN
        PERFORM pdb_drop_graph('w243g'::text, true);
    END IF;
END $$;
RESET client_min_messages;
CREATE ROLE pdb_test_w243;
SELECT pdb_grant_tenant_access('pdb_test_w243') IS NOT NULL AS granted;
SELECT pdb_create_graph('w243g') > 1 AS named_graph_created;
SELECT graph_id AS w243_gid FROM pdb_graphs WHERE graph_name = 'w243g' \gset
-- the default graph: CREATE and MERGE of nodes and edges, and SET
SET ROLE pdb_test_w243;
SELECT count(*) AS w243_created FROM pdb_cypher('CREATE (a:W243P {name: ''a''})-[:W243K]->(b:W243P {name: ''b''}) RETURN a.name');
SELECT count(*) AS w243_merged FROM pdb_cypher('MERGE (m:W243P {name: ''m''}) RETURN m.name');
SELECT count(*) AS w243_merged_edge FROM pdb_cypher('MATCH (a:W243P {name: ''a''}), (m:W243P {name: ''m''}) MERGE (a)-[:W243K]->(m) RETURN 1');
SELECT count(*) AS w243_set FROM pdb_cypher('MATCH (m:W243P {name: ''m''}) SET m.age = 3 RETURN m.age');
RESET ROLE;
-- a named graph: Cypher, and a plain SQL insert past the mapped guard
SET plexaridb.current_graph = 'w243g';
SET ROLE pdb_test_w243;
SELECT count(*) AS w243_named_created FROM pdb_cypher('CREATE (n:W243P {name: ''n''})-[:W243K]->(o:W243P {name: ''o''}) RETURN n.name');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
VALUES (9246001, 'W243P', ARRAY['W243P'], '{"name": "sql"}', :w243_gid);
RESET ROLE;
RESET plexaridb.current_graph;
-- What was written, and the memberships the triggers recorded.
SELECT properties->>'name' AS name, in_default
  FROM pdb_nodes WHERE node_type = 'W243P' ORDER BY 1;
SELECT n.properties->>'name' AS member_of_w243g
  FROM pdb_node_graphs ng JOIN pdb_graphs g USING (graph_id)
  JOIN pdb_nodes n USING (node_id)
 WHERE g.graph_name = 'w243g' AND n.node_type = 'W243P' ORDER BY 1;
SELECT count(*) AS w243_edges, count(*) FILTER (WHERE in_default) AS w243_default_edges
  FROM pdb_edges WHERE edge_type = 'W243K';
SELECT count(*) AS w243_scoped_to_w243g
  FROM pdb_edge_scope s JOIN pdb_graphs g USING (graph_id)
  JOIN pdb_edges e USING (edge_id)
 WHERE g.graph_name = 'w243g' AND e.edge_type = 'W243K';
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W243K';
DELETE FROM pdb_nodes WHERE node_type = 'W243P';
SELECT pdb_drop_graph('w243g'::text, true) IS NOT NULL AS w243_graph_dropped;
RESET client_min_messages;
DROP OWNED BY pdb_test_w243;
DROP ROLE pdb_test_w243;

-- ============================================================================
-- A tenant role reads and deletes in a named graph, under its own
-- policies.
--
-- The membership junction tables follow their node or edge: they have row
-- security from install, are forced with the graph tables and given the
-- operation and creator rules by the two enable functions, and a tenant
-- may read and delete their rows.  A delete in a named graph removes the
-- membership and, when it was the row's last, collects the row (deletes
-- the node or edge itself), as the caller: a read-only session removes
-- nothing, a user cannot remove another user's shared node, and a tenant
-- sees no membership of another tenant's rows.  The collection looks up
-- the topology by each end of the edge.  W244P/W244K and the 9247xxx ids
-- are this section's own.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w244;
DELETE FROM pdb_edges WHERE edge_type = 'W244K';
DELETE FROM pdb_nodes WHERE node_type = 'W244P';
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w244g') THEN
        PERFORM pdb_drop_graph('w244g'::text, true);
    END IF;
END $$;
RESET client_min_messages;
CREATE ROLE pdb_test_w244;
SELECT pdb_grant_tenant_access('pdb_test_w244') IS NOT NULL AS granted;
SELECT pdb_create_graph('w244g') > 1 AS named_graph_created;
SELECT graph_id AS w244_gid FROM pdb_graphs WHERE graph_name = 'w244g' \gset
-- In the named graph: a -> b, c (tenant A), x (tenant B), s (bob's, shared),
-- u (alice's), e1 -> e2 (for the collection); d is in the default graph.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
    (9247001, 'W244P', ARRAY['W244P'], '{"name": "a", "tenant_id": "ten_w244a"}', :w244_gid),
    (9247002, 'W244P', ARRAY['W244P'], '{"name": "b", "tenant_id": "ten_w244a"}', :w244_gid),
    (9247003, 'W244P', ARRAY['W244P'], '{"name": "c", "tenant_id": "ten_w244a"}', :w244_gid),
    (9247011, 'W244P', ARRAY['W244P'], '{"name": "x", "tenant_id": "ten_w244b"}', :w244_gid),
    (9247021, 'W244P', ARRAY['W244P'], '{"name": "s", "creator_id": "bob", "shared": "true"}', :w244_gid),
    (9247022, 'W244P', ARRAY['W244P'], '{"name": "u", "creator_id": "alice"}', :w244_gid),
    (9247031, 'W244P', ARRAY['W244P'], '{"name": "e1"}', :w244_gid),
    (9247032, 'W244P', ARRAY['W244P'], '{"name": "e2"}', :w244_gid),
    (9247041, 'W244P', ARRAY['W244P'], '{"name": "d"}', 1);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id, properties) VALUES
    (9247101, 9247001, 9247002, 'W244K', :w244_gid, '{"tenant_id": "ten_w244a"}'),
    (9247131, 9247031, 9247032, 'W244K', :w244_gid, '{}');

-- A tenant role with no row security on reads the named graph, MERGE finds
-- the node it has, DELETE and DETACH DELETE remove and collect, and a
-- DETACH DELETE in the default graph collects too.
SET plexaridb.current_graph = 'w244g';
SET ROLE pdb_test_w244;
SELECT pdb_cypher('MATCH (n:W244P) WHERE n.name IN [''a'', ''b'', ''c'', ''x''] RETURN n.name AS name ORDER BY name') AS w244_tenant_reads;
SELECT count(*) AS w244_merged FROM pdb_cypher('MERGE (c:W244P {name: ''c''}) RETURN c.name');
SELECT count(*) AS w244_deleted FROM pdb_cypher('MATCH (c:W244P {name: ''c''}) DELETE c');
SELECT count(*) AS w244_detached FROM pdb_cypher('MATCH (a:W244P {name: ''a''}) DETACH DELETE a');
RESET ROLE;
RESET plexaridb.current_graph;
SET ROLE pdb_test_w244;
SELECT count(*) AS w244_default_detached FROM pdb_cypher('MATCH (d:W244P {name: ''d''}) DETACH DELETE d');
RESET ROLE;
SELECT properties->>'name' AS w244_left FROM pdb_nodes WHERE node_type = 'W244P' ORDER BY 1;
SELECT count(*) AS w244_c_nodes FROM pdb_nodes WHERE node_id = 9247003;
SELECT edge_id AS w244_edges_left FROM pdb_edges WHERE edge_type = 'W244K' ORDER BY 1;

-- In tenant mode the tenant sees only its own rows' memberships, and a
-- read-only session's delete of one removes nothing (a Cypher delete under
-- 'read' is refused before it reaches the table).
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.tenant_id = 'ten_w244a';
SET plexaridb.allowed_operations = 'read';
SET plexaridb.current_graph = 'w244g';
SET ROLE pdb_test_w244;
SELECT count(*) AS w244_memberships_seen FROM pdb_node_graphs WHERE graph_id = :w244_gid;
DELETE FROM pdb_node_graphs WHERE node_id = 9247002;
RESET ROLE;
RESET plexaridb.current_graph;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;
SELECT count(*) AS w244_b_still_member FROM pdb_node_graphs WHERE node_id = 9247002;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;

-- Under user isolation alice cannot remove bob's shared node from the graph
-- (the membership guard refuses it with an error, for every role), and
-- removes her own.
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET plexaridb.current_graph = 'w244g';
SET ROLE pdb_test_w244;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher('MATCH (s:W244P {name: ''s''}) DETACH DELETE s');
\set VERBOSITY default
SELECT count(*) FROM pdb_cypher('MATCH (u:W244P {name: ''u''}) DETACH DELETE u');
RESET ROLE;
RESET plexaridb.current_graph;
RESET plexaridb.current_user_id;
SELECT properties->>'name' AS w244_user_left FROM pdb_nodes
 WHERE node_id IN (9247021, 9247022) ORDER BY 1;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;
RESET client_min_messages;

-- The delete and its collection look up the topology by each end, even with
-- the planner pushed toward a scan: e1 loses its last membership and is
-- collected with its edge, opening no topology scan.
SET random_page_cost = 1000000;
SELECT pdb_tam_topology_scans() AS w244_t0 \gset
SELECT pdb_delete_node_in_graph(9247031, 'w244g') AS w244_collected;
SELECT pdb_tam_topology_scans() - :w244_t0 AS w244_collection_topology_scans;
RESET random_page_cost;
SELECT count(*) AS w244_e1_edge_left FROM pdb_edges_topology WHERE edge_id = 9247131;

-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W244K';
DELETE FROM pdb_nodes WHERE node_type = 'W244P';
SELECT pdb_drop_graph('w244g'::text, true) IS NOT NULL AS w244_graph_dropped;
RESET client_min_messages;
DROP OWNED BY pdb_test_w244;
DROP ROLE pdb_test_w244;

-- ============================================================================
-- Under row security the native chain does not run.  The native chain
-- (plexaridb.exec_native_chain) walks a chain of hops in C over the store
-- instead of compiling it to SQL.  Read from the store, a chain's nodes and
-- edges would skip the caller's policies, so the chain declines whenever
-- row security restricts the caller (the next section checks every tier)
-- and the SQL path answers under the policies; the chain's own direct
-- fetch keeps its row-security check behind that gate.  Tenant mode never
-- reaches the chain (its node predicate keeps the traversal in SQL); user
-- isolation, whose creator rule is row security alone, reaches the gate.
-- W248P/W248M/W248C/W248L and the 9248xxx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w248;
DELETE FROM pdb_edges WHERE edge_type IN ('W248C', 'W248L');
DELETE FROM pdb_nodes WHERE node_type IN ('W248P', 'W248M');
RESET client_min_messages;
CREATE ROLE pdb_test_w248;
SELECT pdb_grant_tenant_access('pdb_test_w248') IS NOT NULL AS granted;
-- alice's anchor has m1 (alice's) and m2 (bob's); f1 (alice's) likes both,
-- and f2 (bob's) likes m1.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9248400, 'W248P', ARRAY['W248P'], '{"id": 9248400, "creator_id": "alice"}'),
    (9248401, 'W248P', ARRAY['W248P'], '{"id": 9248401, "creator_id": "alice"}'),
    (9248402, 'W248P', ARRAY['W248P'], '{"id": 9248402, "creator_id": "bob"}'),
    (9248411, 'W248M', ARRAY['W248M'], '{"id": 9248411, "creator_id": "alice"}'),
    (9248412, 'W248M', ARRAY['W248M'], '{"id": 9248412, "creator_id": "bob"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9248421, 9248411, 9248400, 'W248C', '{"creator_id": "alice"}'),
    (9248422, 9248412, 9248400, 'W248C', '{"creator_id": "bob"}'),
    (9248431, 9248401, 9248411, 'W248L', '{"cd": 1, "creator_id": "alice"}'),
    (9248432, 9248401, 9248412, 'W248L', '{"cd": 2, "creator_id": "bob"}'),
    (9248433, 9248402, 9248411, 'W248L', '{"cd": 3, "creator_id": "bob"}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w248_built;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w248;
SET plexaridb.exec_native_chain = on;
SELECT pdb_native_chain_hits() AS w248_h0 \gset
-- alice sees f1's like of m1 and nothing else: m2 and f2 are bob's
SELECT * FROM pdb_cypher($Q$MATCH (a:W248P {id: 9248400})<-[:W248C]-(m)<-[l:W248L]-(f:W248P)
                    RETURN f.id AS fid, m.id AS mid, l.cd AS cd$Q$) AS w248_rows;
SELECT pdb_native_chain_hits() - :w248_h0 = 0 AS w248_chain_declined;
RESET ROLE;
RESET plexaridb.current_user_id;
RESET plexaridb.exec_native_chain;
RESET plexaridb.expand_csr_topology;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W248C', 'W248L');
DELETE FROM pdb_nodes WHERE node_type IN ('W248P', 'W248M');
SELECT public.test_store_build() IS NOT NULL AS w248_cleanup_rebuild;
RESET client_min_messages;
DROP OWNED BY pdb_test_w248;
DROP ROLE pdb_test_w248;

-- ============================================================================
-- Under row security every store-backed read takes its SQL form.
-- The store holds every row and applies no policy, so while row security
-- restricts the caller on a graph table each Cypher tier declines (the
-- shared CSR (compressed sparse row) gates and the membership junction
-- fast path), an edge count keeps the
-- join to its far node (a policy can hide the node while the topology still
-- shows its edge), and a direct store reader -- the pdb_csr_* primitives,
-- the store's walks -- refuses.  Owners and superusers bypass row security
-- and keep the store paths.  Each read below is run under user isolation
-- beside the plain SQL answer under the same policies, then under the
-- operations rule alone (which hides nothing: the answers must stay whole),
-- then in tenant mode with the tenant's writes pending, then as the
-- superuser.  W250P/W250M/W250T/W250C/W250L/W250K/W250T_NEW and the 9250xxx
-- ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w250;
DELETE FROM pdb_edges WHERE edge_type IN ('W250C', 'W250L', 'W250K', 'W250T_NEW');
DELETE FROM pdb_nodes WHERE node_type IN ('W250P', 'W250M', 'W250T');
RESET client_min_messages;
CREATE ROLE pdb_test_w250;
SELECT pdb_grant_tenant_access('pdb_test_w250') IS NOT NULL AS granted;
-- The anchor (alice's) has m1 (alice's) and m2 (bob's); f1 (alice's) likes
-- both, f2 (bob's) likes m1, and the anchor knows f1 and f2.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9250400, 'W250P', ARRAY['W250P'], '{"id": 9250400, "creator_id": "alice"}'),
    (9250401, 'W250P', ARRAY['W250P'], '{"id": 9250401, "creator_id": "alice"}'),
    (9250402, 'W250P', ARRAY['W250P'], '{"id": 9250402, "creator_id": "bob"}'),
    (9250411, 'W250M', ARRAY['W250M'], '{"id": 9250411, "creator_id": "alice"}'),
    (9250412, 'W250M', ARRAY['W250M'], '{"id": 9250412, "creator_id": "bob"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9250421, 9250411, 9250400, 'W250C', '{"creator_id": "alice"}'),
    (9250422, 9250412, 9250400, 'W250C', '{"creator_id": "bob"}'),
    (9250431, 9250401, 9250411, 'W250L', '{"cd": 1, "creator_id": "alice"}'),
    (9250432, 9250401, 9250412, 'W250L', '{"cd": 2, "creator_id": "bob"}'),
    (9250433, 9250402, 9250411, 'W250L', '{"cd": 3, "creator_id": "bob"}'),
    (9250441, 9250400, 9250401, 'W250K', '{"creator_id": "alice"}'),
    (9250442, 9250400, 9250402, 'W250K', '{"creator_id": "bob"}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w250_built;
RESET client_min_messages;
SET plexaridb.expand_csr_topology = on;
SET plexaridb.exec_native_chain = on;

-- A role that does not own the tables, with no policy enabled on them,
-- keeps the store paths: the membership junction tables' own policies do
-- not count.
SET ROLE pdb_test_w250;
SELECT pdb_native_chain_hits() AS w250_hp \gset
SELECT count(*) AS w250_plain_chain_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[l:W250L]-(f:W250P) RETURN f.id, m.id, l.cd$Q$);
SELECT pdb_native_chain_hits() - :w250_hp >= 1 AS w250_plain_chain_ran;
SELECT count(*) AS w250_plain_expand FROM pdb_csr_expand(ARRAY[9250400]::bigint[], 'W250K', 0);
RESET ROLE;

SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w250;

-- The SQL answers alice's policies give.
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'W250P') AS w250_sql_persons,
       (SELECT count(*) FROM pdb_edges e JOIN pdb_nodes m ON m.node_id = e.from_node
         WHERE e.to_node = 9250400 AND e.edge_type = 'W250C') AS w250_sql_messages,
       (SELECT count(*) FROM pdb_edges e JOIN pdb_nodes f ON f.node_id = e.to_node
         WHERE e.from_node = 9250400 AND e.edge_type = 'W250K') AS w250_sql_knows;

-- Each Cypher read equals them, and no store tier serves any of them.
SELECT pdb_native_chain_hits() AS w250_h0, pdb_count_store_hits() AS w250_c0 \gset
SELECT count(*) AS w250_chain_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[l:W250L]-(f:W250P) RETURN f.id, m.id, l.cd$Q$);
SELECT r AS w250_count_m FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m) RETURN count(m) AS c$Q$) r;
SELECT r AS w250_distinct_count FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m) RETURN count(DISTINCT m) AS c$Q$) r;
SELECT r AS w250_grouped_count FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m) RETURN a.id AS id, count(m) AS c$Q$) r;
SELECT r AS w250_topn_degree FROM pdb_cypher($Q$MATCH (a:W250P)<-[:W250C]-(m) RETURN a.id AS id, count(m) AS c ORDER BY c DESC LIMIT 1$Q$) r;
SELECT r AS w250_chained_count FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[:W250L]-(f) RETURN count(*) AS c$Q$) r;
SELECT r AS w250_label_count FROM pdb_cypher($Q$MATCH (n:W250P) RETURN count(n) AS c$Q$) r;
SELECT r AS w250_edge_type_count FROM pdb_cypher($Q$MATCH ()-[r:W250C]->() RETURN count(r) AS c$Q$) r;
SELECT r AS w250_triple_count FROM pdb_cypher($Q$MATCH (:W250M)-[r:W250C]->(:W250P) RETURN count(r) AS c$Q$) r;
SELECT count(*) AS w250_one_hop_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})-[:W250K]->(f) RETURN f.id$Q$);
SELECT r AS w250_count_subquery FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400}) RETURN COUNT { (a)-[:W250K]->() } AS c$Q$) r;
SELECT r AS w250_comprehension FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400}) RETURN size([(a)-[:W250K]->(f) | f]) AS c$Q$) r;
SELECT count(*) AS w250_varlength_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})-[:W250K*1..2]->(f) RETURN f.id$Q$);
SELECT pdb_native_chain_hits() - :w250_h0 = 0 AS w250_no_chain,
       pdb_count_store_hits() - :w250_c0 = 0 AS w250_no_count_store;

-- The direct store readers refuse.
\set VERBOSITY terse
SELECT count(*) FROM pdb_csr_expand(ARRAY[9250400]::bigint[], 'W250K', 0);
SELECT count(*) FROM pdb_csr_degree(ARRAY[9250400]::bigint[], 'W250K', 0);
SELECT count(*) FROM pdb_csr_topk(ARRAY[9250400]::bigint[], 'W250K', 0, 'id', 1);
SELECT count(*) FROM pdb_friends_within(9250400, 2, 'W250K');
SELECT pdb_find_shortest_path(9250400::bigint, 9250402::bigint, 'W250K');
SELECT pdb_graph_store_bfs(9250400, 2);
SELECT pdb_graph_store_run(9250400);
-- So do the readers of bob's message by id: its properties, its labels,
-- and the label's members.
SELECT pdb_node_props_read(9250412);
SELECT pdb_edge_props_read(9250422);
SELECT pdb_node_has_label(9250412, 'W250M');
SELECT count(*) FROM pdb_label_nodes('W250M');
SELECT count(*) FROM pdb_store_label_counts();
\set VERBOSITY default

-- The algorithms take their SQL forms, not the store (which would refuse
-- them, as above): one called on the store directly and one through the
-- graph view.  Those forms read the undirected edge view, which is
-- security_invoker and granted with the tenant's tables, so they answer
-- under alice's policies: there is no W250K triangle, and the anchor and f1
-- share one neighbour (m1, through alice's edges; bob's m2 would make two).
\set VERBOSITY terse
SELECT pdb_triangle_count_typed('W250K') AS w250_triangles;
SELECT pdb_common_neighbors(9250400, 9250401) AS w250_common_neighbors;
SELECT count(*) AS w250_undirected_rows FROM pdb_edges_undirected
 WHERE edge_type IN ('W250C', 'W250L', 'W250K');
\set VERBOSITY default

-- A distinct count down a chain from an anchor: the store walk from the
-- anchor that serves this shape declines too.
SELECT r AS w250_hub_count FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[:W250L]-(f) RETURN count(DISTINCT f) AS c$Q$) r;

-- With an edge write of alice's own in the store's delta (committed, not yet
-- in the base), the tiers that would merge it with the base decline as
-- well: their check answers no rather than refusing the query.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9250443, 9250401, 9250400, 'W250K', '{"creator_id": "alice"}');
SELECT count(*) AS w250_delta_one_hop_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250401})-[:W250K]->(b:W250P) RETURN id(b)$Q$);
SELECT count(*) AS w250_delta_chain_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[l:W250L]-(f:W250P) RETURN f.id, m.id, l.cd$Q$);
SELECT r AS w250_delta_count_m FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m) RETURN count(m) AS c$Q$) r;
RESET ROLE;
RESET plexaridb.current_user_id;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;
SELECT public.test_store_build() IS NOT NULL AS w250_rebuilt;

-- The operations rule alone hides nothing, so every answer stays whole.
-- A policy applies to the role, so the store answers only through the
-- statement's row filter, which judges each node for the role: the native
-- chain runs only where that filter was built.
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := false, enforce_operations := true)
       IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.allowed_operations = 'read';
SET ROLE pdb_test_w250;
SELECT pdb_native_chain_hits() AS w250_h1 \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint AS w250_b1 \gset
SELECT count(*) AS w250_ops_chain_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[l:W250L]-(f:W250P) RETURN f.id, m.id, l.cd$Q$);
SELECT pdb_native_chain_hits() - :w250_h1 AS w250_hd \gset
SELECT (pdb_expand_cache_stats() ->> 'store_filter_builds')::bigint - :w250_b1 AS w250_bd \gset
SELECT r AS w250_ops_count_m FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m) RETURN count(m) AS c$Q$) r;
SELECT r AS w250_ops_label_count FROM pdb_cypher($Q$MATCH (n:W250P) RETURN count(n) AS c$Q$) r;
SELECT :w250_hd > 0 AS w250_ops_chain_ran, :w250_bd > 0 AS w250_ops_filter_built,
       :w250_hd = 0 OR :w250_bd > 0 AS w250_ops_chain_only_under_filter;
SET plexaridb.store_row_filter = off;
SELECT pdb_native_chain_hits() AS w250_h1 \gset
SELECT count(*) AS w250_ops_chain_rows_sql FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[l:W250L]-(f:W250P) RETURN f.id, m.id, l.cd$Q$);
SELECT pdb_native_chain_hits() - :w250_h1 = 0 AS w250_ops_no_chain_without_filter;
RESET plexaridb.store_row_filter;
\set VERBOSITY terse
SELECT count(*) FROM pdb_csr_expand(ARRAY[9250400]::bigint[], 'W250K', 0);
\set VERBOSITY default

-- In tenant mode, with the tenant's own writes in the store's delta (nodes,
-- an edge of a type the store has never seen, a delete), the Expand's check
-- for merging them with the base answers no rather than refusing the query.
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.tenant_id = 'ten_w250';
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_w250;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9250601, 'W250T', ARRAY['W250T'], '{"tenant_id": "ten_w250"}'),
    (9250602, 'W250T', ARRAY['W250T'], '{"tenant_id": "ten_w250"}'),
    (9250603, 'W250T', ARRAY['W250T'], '{"tenant_id": "ten_w250"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9250691, 9250601, 9250602, 'W250T_NEW', '{"tenant_id": "ten_w250"}');
DELETE FROM pdb_nodes WHERE node_id = 9250603;
SELECT r AS w250_tenant_rows FROM pdb_cypher('MATCH (a:W250T)-[:W250T_NEW]->(b:W250T) RETURN id(a) AS a, id(b) AS b') r;
RESET ROLE;
RESET plexaridb.tenant_id;
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w250_rebuilt_after_tenant;
RESET client_min_messages;

-- The superuser bypasses row security and keeps the store: the native chain
-- runs and the primitive answers, on the same tables with the policies on.
RESET ROLE;
SELECT pdb_native_chain_hits() AS w250_h2 \gset
SELECT count(*) AS w250_owner_chain_rows FROM pdb_cypher($Q$MATCH (a:W250P {id: 9250400})<-[:W250C]-(m)<-[l:W250L]-(f:W250P) RETURN f.id, m.id, l.cd$Q$);
SELECT pdb_native_chain_hits() - :w250_h2 >= 1 AS w250_owner_chain_ran;
SELECT count(*) AS w250_owner_expand FROM pdb_csr_expand(ARRAY[9250400]::bigint[], 'W250K', 0);

-- A role switch inside one transaction is seen: the store's read scope,
-- resolved for the superuser, is not reused for the role.
BEGIN;
SELECT count(*) AS w250_txn_owner_expand FROM pdb_csr_expand(ARRAY[9250400]::bigint[], 'W250K', 0);
SET LOCAL ROLE pdb_test_w250;
\set VERBOSITY terse
SELECT count(*) FROM pdb_csr_expand(ARRAY[9250400]::bigint[], 'W250K', 0);
\set VERBOSITY default
ROLLBACK;
RESET plexaridb.allowed_operations;
RESET plexaridb.exec_native_chain;
RESET plexaridb.expand_csr_topology;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W250C', 'W250L', 'W250K', 'W250T_NEW');
DELETE FROM pdb_nodes WHERE node_type IN ('W250P', 'W250M', 'W250T');
SELECT public.test_store_build() IS NOT NULL AS w250_cleanup_rebuild;
RESET client_min_messages;
DROP OWNED BY pdb_test_w250;
DROP ROLE pdb_test_w250;

-- ============================================================================
-- The store's write and maintenance entry points are the owner's.
-- They write the store directly and apply no policy, so a role that could
-- call them could rewrite or empty rows its policies hide.  Each is revoked
-- from PUBLIC, and the tenant grant withholds every function withheld from
-- PUBLIC except _pdb_edge_type_register, which a writer of a new edge type
-- needs.  The role's own writes
-- go through the tables, whose access method calls the C functions, and keep
-- working.  W254P/W254K/W254NEW and the 9254xxx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w254;
DELETE FROM pdb_edges WHERE edge_type IN ('W254K', 'W254NEW');
DELETE FROM pdb_nodes WHERE node_type = 'W254P';
RESET client_min_messages;
CREATE ROLE pdb_test_w254;
SELECT pdb_grant_tenant_access('pdb_test_w254') IS NOT NULL AS granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9254700, 'W254P', ARRAY['W254P'], '{"creator_id": "alice", "v": "a"}'),
    (9254701, 'W254P', ARRAY['W254P'], '{"creator_id": "bob", "v": "b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9254790, 9254700, 9254701, 'W254K', '{"creator_id": "alice"}');

-- The tenant holds none of them, nor any other function withheld from
-- PUBLIC; it keeps the edge-type registration function, and the reads.
SELECT count(*) FILTER (WHERE has_function_privilege('pdb_test_w254', p.oid, 'EXECUTE'))
           AS w254_writers_held,
       count(*) AS w254_writers
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace
   AND p.proname IN ('pdb_node_props_write', 'pdb_node_props_delete',
                     'pdb_edge_props_write', 'pdb_edge_props_delete',
                     'pdb_graph_store_delta_add', 'pdb_graph_store_delta_remove',
                     'pdb_graph_store_note_edge_update', 'pdb_graph_store_truncate',
                     'pdb_graph_store_build', 'pdb_graph_store_rebuild',
                     'pdb_graph_store_minor_fold', 'pdb_graph_store_segment_plant',
                     'pdb_graph_store_stage_capacity_selftest',
                     'pdb_graph_store_segment_selftest');
SELECT count(*) AS w254_withheld_but_held
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace
   AND p.proacl IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) a
                    WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE')
   AND has_function_privilege('pdb_test_w254', p.oid, 'EXECUTE')
   AND p.proname <> '_pdb_edge_type_register';
SELECT has_function_privilege('pdb_test_w254', '_pdb_edge_type_register(text)', 'EXECUTE')
           AS w254_registrar_held,
       has_function_privilege('pdb_test_w254', 'pdb_cypher(text,jsonb)', 'EXECUTE')
           AS w254_cypher_held;

SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w254;
\set VERBOSITY terse
-- A direct call is refused,
SELECT pdb_node_props_write(9254701, '{"creator_id": "bob", "v": "via-store"}');
SELECT pdb_graph_store_delta_add(9254701, 9254700, 'W254K', 9254799);
SELECT pdb_graph_store_build();  -- bare-build: the refusal is the assertion
-- and the trigger function cannot be attached to a table of the role's own.
CREATE TEMP TABLE w254_own (x int);
CREATE TRIGGER w254_own_trunc AFTER TRUNCATE ON w254_own
    FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_store_truncate();
\set VERBOSITY default
-- The role's own writes through the tables succeed, a new edge type
-- included.
UPDATE pdb_nodes SET properties = '{"creator_id": "alice", "v": "a2"}' WHERE node_id = 9254700;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9254702, 'W254P', ARRAY['W254P'], '{"creator_id": "alice", "v": "c"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9254791, 9254700, 9254702, 'W254NEW', '{"creator_id": "alice"}');
SELECT count(*) AS w254_cypher_write FROM pdb_cypher($Q$MATCH (a:W254P {v: 'a2'}) SET a.w = 1 RETURN a$Q$);
RESET ROLE;
RESET plexaridb.current_user_id;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;
RESET client_min_messages;

-- bob's node is unchanged, alice's writes landed, and the edge the direct
-- delta_add call tried to plant does not exist.
SELECT node_id, properties->>'v' AS v, properties->>'w' AS w
  FROM pdb_nodes WHERE node_type = 'W254P' ORDER BY node_id;
SELECT edge_id, edge_type FROM pdb_edges
 WHERE edge_type IN ('W254K', 'W254NEW') OR edge_id = 9254799 ORDER BY edge_id;
-- The superuser keeps every one.
SELECT bool_and(has_function_privilege(current_user, p.oid, 'EXECUTE')) AS w254_owner_holds_all
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace
   AND p.proname IN ('pdb_node_props_write', 'pdb_graph_store_delta_add',
                     'pdb_graph_store_truncate', 'pdb_graph_store_build');

-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W254K', 'W254NEW');
DELETE FROM pdb_nodes WHERE node_type = 'W254P';
RESET client_min_messages;
DROP OWNED BY pdb_test_w254;
DROP ROLE pdb_test_w254;

-- ============================================================================
-- An anchor's kept plan and row security.  An anchor (:L {id: X})
-- whose id the store's registered column resolves runs a plan kept per SQL
-- text, its ids bound as a parameter.  A role no policy restricts takes
-- that form: its repeated anchor plans only the statement and the read of
-- the count after it.  The probe reads the store only through the default
-- graph's store gate, which row security closes (pdb_use_junction_fastpath),
-- so under row security the anchor runs its literal text, every policy
-- applied, whatever plan an earlier caller kept: alice, bob, the superuser
-- and alice again, in one session, with the same anchor texts, each find
-- only what their policies show, and the repeat plans the anchor's text
-- too.  W247Q and the 92479xx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w247;
DELETE FROM pdb_nodes WHERE node_type = 'W247Q';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W247Q';
RESET client_min_messages;
CREATE ROLE pdb_test_w247;
SELECT pdb_grant_tenant_access('pdb_test_w247') IS NOT NULL AS granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9247901, 'W247Q', ARRAY['W247Q'], '{"id": 1, "creator_id": "alice"}'),
    (9247902, 'W247Q', ARRAY['W247Q'], '{"id": 2, "creator_id": "bob"}');
SET client_min_messages = warning;
SELECT pdb_store_register_hot_property('id', 'W247Q');
SELECT public.test_store_build() IS NOT NULL AS w247_built;
RESET client_min_messages;
SET plexaridb.expand_csr_topology = on;
-- With no policy enabled yet, the role keeps the anchor's plan.
SET ROLE pdb_test_w247;
SELECT count(*) AS w247_role_finds_bobs
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w247_k0 \gset
SELECT count(*) AS w247_role_repeat_finds_bobs
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w247_k0 AS w247_role_repeat_plans;
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w247;
SELECT count(*) AS w247_alice_finds_bobs
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SELECT count(*) AS w247_alice_finds_hers
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 1}) RETURN q.id AS q$Q$);
RESET ROLE;
SET plexaridb.current_user_id = 'bob';
SET ROLE pdb_test_w247;
SELECT count(*) AS w247_bob_finds_his
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SELECT count(*) AS w247_bob_finds_alices
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 1}) RETURN q.id AS q$Q$);
RESET ROLE;
SELECT count(*) AS w247_superuser_finds_bobs
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w247;
SELECT count(*) AS w247_alice_again_finds_bobs
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint AS w247_p0 \gset
SELECT count(*) AS w247_alice_repeat_finds_bobs
  FROM pdb_cypher($Q$MATCH (q:W247Q {id: 2}) RETURN q.id AS q$Q$);
SELECT (pdb_expand_cache_stats()->>'planner_runs')::bigint - :w247_p0 AS w247_repeat_plans;
RESET ROLE;
RESET plexaridb.current_user_id;
RESET plexaridb.expand_csr_topology;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;

-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type = 'W247Q';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W247Q';
SELECT public.test_store_build() IS NOT NULL AS w247_cleanup_rebuild;
RESET client_min_messages;
DROP OWNED BY pdb_test_w247;
DROP ROLE pdb_test_w247;

-- ============================================================================
-- A hop over the store that reads its edges' properties, and row security.
-- The hop's join to the edge properties does not look up the topology for
-- the default-graph bit (the bit is a per-edge lookup, dropped when nothing
-- reads it).  The shape is an undirected hop from one person to its
-- friends, returning each friendship's creationDate.  A role no policy
-- restricts reads it through the store tier and finds both of p1's
-- friendships; under user isolation the tier declines and the SQL path
-- answers under the policies: alice finds her friendship of p1's and not
-- bob's, and bob does not find p1.  W256Q/W256L and the 92569xx ids are
-- this section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w256;
DELETE FROM pdb_edges WHERE edge_type = 'W256L';
DELETE FROM pdb_nodes WHERE node_type = 'W256Q';
RESET client_min_messages;
CREATE ROLE pdb_test_w256;
SELECT pdb_grant_tenant_access('pdb_test_w256') IS NOT NULL AS granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9256901, 'W256Q', ARRAY['W256Q'], '{"id": 1, "creator_id": "alice"}'),
    (9256902, 'W256Q', ARRAY['W256Q'], '{"id": 2, "creator_id": "alice"}'),
    (9256903, 'W256Q', ARRAY['W256Q'], '{"id": 3, "creator_id": "bob"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9256912, 9256901, 9256902, 'W256L', '{"creationDate": 10, "creator_id": "alice"}'),
    (9256931, 9256903, 9256901, 'W256L', '{"creationDate": 30, "creator_id": "bob"}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w256_built;
RESET client_min_messages;
SET plexaridb.expand_csr_topology = on;
-- With no policy enabled yet, the store tier serves the role both friendships.
SET ROLE pdb_test_w256;
SELECT r AS w256_role FROM pdb_cypher($Q$MATCH (n:W256Q {id: 1})-[r:W256L]-(friend)
                         RETURN friend.id AS personId, r.creationDate AS cd
                         ORDER BY cd DESC$Q$) AS r;
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w256;
SELECT r AS w256_alice FROM pdb_cypher($Q$MATCH (n:W256Q {id: 1})-[r:W256L]-(friend)
                         RETURN friend.id AS personId, r.creationDate AS cd
                         ORDER BY cd DESC$Q$) AS r;
RESET ROLE;
SET plexaridb.current_user_id = 'bob';
SET ROLE pdb_test_w256;
SELECT count(*) AS w256_bob_rows FROM pdb_cypher($Q$MATCH (n:W256Q {id: 1})-[r:W256L]-(friend)
                         RETURN friend.id AS personId, r.creationDate AS cd$Q$);
RESET ROLE;
RESET plexaridb.current_user_id;
RESET plexaridb.expand_csr_topology;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W256L';
DELETE FROM pdb_nodes WHERE node_type = 'W256Q';
SELECT public.test_store_build() IS NOT NULL AS w256_cleanup_rebuild;
RESET client_min_messages;
DROP OWNED BY pdb_test_w256;
DROP ROLE pdb_test_w256;

-- ============================================================================
-- The Expand that runs no SQL, under row security.  Through the GAI (graph
-- adjacency index) it reads a destination's labels and properties and an
-- edge's properties from the store, and checks a destination label against
-- the store's node types; under row security it declines through the
-- default graph's store gate (pdb_use_junction_fastpath), and SQL answers
-- under the policies.  As the owner each hop is served this way (one GAI
-- hit each); as alice, under user isolation, there is no hit and she sees
-- only what her policies show.  W267P/W267K and the 92670xx ids are this
-- section's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w267;
DELETE FROM pdb_edges WHERE edge_type = 'W267K';
DELETE FROM pdb_nodes WHERE node_type = 'W267P';
RESET client_min_messages;
CREATE ROLE pdb_test_w267;
SELECT pdb_grant_tenant_access('pdb_test_w267') IS NOT NULL AS granted;
-- The anchor (alice's) knows a1 (alice's) and b2 (bob's).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9267000, 'W267P', ARRAY['W267P'], '{"id": 0, "creator_id": "alice", "secret": "a0"}'),
    (9267001, 'W267P', ARRAY['W267P'], '{"id": 1, "creator_id": "alice", "secret": "a1"}'),
    (9267002, 'W267P', ARRAY['W267P'], '{"id": 2, "creator_id": "bob", "secret": "b2"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9267101, 9267000, 9267001, 'W267K', '{"creator_id": "alice", "since": 2001}'),
    (9267102, 9267000, 9267002, 'W267K', '{"creator_id": "bob", "since": 2002}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w267_built;
RESET client_min_messages;
SET plexaridb.exec_native_chain = off;
\set w267_dst 'MATCH (a)-[:W267K]->(b:W267P) WHERE id(a) = 9267000 RETURN b.secret AS s'
\set w267_edge 'MATCH (a)-[k:W267K]->(b:W267P) WHERE id(a) = 9267000 RETURN k.since AS since'
-- As the owner, both hops are served from the store.
SELECT pdb_gai_stats_hits() AS w267_g0 \gset
SELECT r AS w267_owner_dst FROM pdb_cypher(:'w267_dst') r ORDER BY r::text;
SELECT r AS w267_owner_edge FROM pdb_cypher(:'w267_edge') r ORDER BY r::text;
SELECT pdb_gai_stats_hits() - :w267_g0 AS w267_owner_hits;
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS isolation_enabled;
RESET client_min_messages;
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_w267;
-- As alice, the store read declines, and SQL shows her node and her edge only.
SELECT pdb_gai_stats_hits() AS w267_g0 \gset
SELECT r AS w267_alice_dst FROM pdb_cypher(:'w267_dst') r ORDER BY r::text;
SELECT r AS w267_alice_edge FROM pdb_cypher(:'w267_edge') r ORDER BY r::text;
SELECT pdb_gai_stats_hits() - :w267_g0 AS w267_alice_hits;
RESET ROLE;
RESET plexaridb.current_user_id;
RESET plexaridb.exec_native_chain;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS isolation_disabled;

-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W267K';
DELETE FROM pdb_nodes WHERE node_type = 'W267P';
SELECT public.test_store_build() IS NOT NULL AS w267_cleanup_rebuild;
RESET client_min_messages;
DROP OWNED BY pdb_test_w267;
DROP ROLE pdb_test_w267;

-- ====================================================================
-- A tenant id is a string by contract.  Every tenant comparison --- the
-- Cypher predicate, the select policies on nodes, the topology and the
-- payload, the write rules and the role backstop --- compares the tag as
-- a JSON string: a node or edge whose tenant_id is the NUMBER 5 belongs
-- to no tenant, and tenant '5' neither reads it nor writes one (the
-- tag's text would make 5 and "5" alike).
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_t84;
DROP ROLE IF EXISTS tenant_5;
RESET client_min_messages;
CREATE ROLE pdb_test_t84;
CREATE ROLE tenant_5;
SELECT pdb_grant_tenant_access('pdb_test_t84') IS NOT NULL AS granted;
SELECT pdb_grant_tenant_access('tenant_5') IS NOT NULL AS granted_backstop_role;
DELETE FROM pdb_edges WHERE edge_type = 'T84_REL';
DELETE FROM pdb_nodes WHERE node_type = 'T84N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9284001, 'T84N', ARRAY['T84N'], '{"tenant_id": "5", "k": "string tag"}'),
    (9284002, 'T84N', ARRAY['T84N'], '{"tenant_id": 5, "k": "number tag"}'),
    (9284003, 'T84N', ARRAY['T84N'], '{"tenant_id": "6", "k": "other tenant"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9284101, 9284001, 9284001, 'T84_REL', '{"tenant_id": "5"}'),
    (9284102, 9284001, 9284001, 'T84_REL', '{"tenant_id": 5}');
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.tenant_id = '5';
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_t84;
-- reads: the string-tagged node only; both relationships join it to
-- itself, so both are the tenant's by their endpoints, whatever the tag
SELECT node_id, properties->>'k' AS k FROM pdb_nodes WHERE node_type = 'T84N' ORDER BY node_id;
SELECT edge_id FROM pdb_edges WHERE edge_type = 'T84_REL' ORDER BY edge_id;
SELECT r->>'k' AS cypher_k FROM pdb_cypher('MATCH (n:T84N) RETURN n.k AS k') r;
-- writes: a number tag is refused, a string tag goes through, and an
-- update cannot retag a row as the number
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9284004, 'T84N', ARRAY['T84N'], '{"tenant_id": 5}');
UPDATE pdb_nodes SET properties = '{"tenant_id": 5}' WHERE node_id = 9284001;
\set VERBOSITY default
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9284005, 'T84N', ARRAY['T84N'], '{"tenant_id": "5", "k": "written"}');
RESET ROLE;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;
SELECT node_id, properties->'tenant_id' AS tag FROM pdb_nodes
 WHERE node_type = 'T84N' ORDER BY node_id;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
-- the role backstop compares the same way: role tenant_5 sees the
-- string-tagged nodes only
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := false, enforce_operations := false,
                      enforce_role_backstop := true) IS NOT NULL AS backstop_enabled;
RESET client_min_messages;
SET ROLE tenant_5;
SELECT node_id FROM pdb_nodes WHERE node_type = 'T84N' ORDER BY node_id;
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
-- the Cypher predicate alone (no policies): tenant '5' reads the string
-- tag only
SET plexaridb.tenant_id = '5';
SELECT r->>'k' AS cypher_predicate_k FROM pdb_cypher('MATCH (n:T84N) RETURN n.k AS k ORDER BY k') r;
RESET plexaridb.tenant_id;
DELETE FROM pdb_edges WHERE edge_type = 'T84_REL';
DELETE FROM pdb_nodes WHERE node_type = 'T84N';
RESET client_min_messages;
DROP OWNED BY pdb_test_t84;
DROP ROLE pdb_test_t84;
DROP OWNED BY tenant_5;
DROP ROLE tenant_5;

-- ============================================================================
-- Every entry point runs under the session's scope.  pdb_cypher and
-- pdb_cypher_profile (REST /cypher/profile) both read the scoping settings
-- into their execution context, so neither reads or writes another
-- tenant's nodes under tenant_id, nor runs a write a read-only session is
-- refused; and the expand plan cache does not reuse one tenant's inlined
-- filter for the next.  Thirty V304T nodes (i 1..30; tenant 'ta'
-- for i up to 10, 'tb' above), V304R edges i -> i+1 (w 'x' for even i,
-- 'y' for odd), four V304S edges.  93040xx/93041xx ids are this
-- section's.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9304000 + i, 'V304T', ARRAY['V304T'],
       jsonb_build_object('i', i, 'tenant_id', CASE WHEN i <= 10 THEN 'ta' ELSE 'tb' END)
FROM generate_series(1, 30) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9304100 + i, 9304000 + i, 9304001 + i, 'V304R',
       jsonb_build_object('w', CASE WHEN i % 2 = 0 THEN 'x' ELSE 'y' END,
                          'tenant_id', CASE WHEN i <= 10 THEN 'ta' ELSE 'tb' END)
FROM generate_series(1, 29) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9304140 + i, 9304000 + i, 9304002 + i, 'V304S', '{"tenant_id": "ta"}'
FROM generate_series(1, 4) AS i;

-- Rows each entry point answers for a node read and an edge read.
CREATE FUNCTION v304_reads(OUT shape text, OUT pdb_cypher bigint,
                           OUT bolt bigint, OUT profile int,
                           OUT profile_prefix bigint)
RETURNS SETOF record LANGUAGE plpgsql AS $$
DECLARE
    q text;
BEGIN
    FOR shape, q IN VALUES
        ('nodes', 'MATCH (a:V304T) RETURN a.i AS i'),
        ('edges', 'MATCH (a:V304T)-[r:V304R]->(b) RETURN r')
    LOOP
        SELECT count(*) INTO pdb_cypher FROM pdb_cypher(q);
        SELECT count(*) INTO bolt FROM pdb_cypher_bolt(q);
        profile := (regexp_match(pdb_cypher_profile(q),
                                 '^Cypher Profile \((\d+) rows\)'))[1]::int;
        SELECT (regexp_match(r->>'profile', '^Cypher Profile \((\d+) rows'))[1]::bigint
          INTO profile_prefix FROM pdb_cypher('PROFILE ' || q) r;
        RETURN NEXT;
    END LOOP;
END
$$;

-- The V304T nodes a write marked, through one entry point, rolled back
-- (the error when the entry point refuses it).
CREATE FUNCTION v304_write(entry text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    q text := 'MATCH (a:V304T) SET a.touched = true';
    n bigint;
BEGIN
    BEGIN
        CASE entry
            WHEN 'pdb_cypher' THEN PERFORM count(*) FROM pdb_cypher(q);
            WHEN 'bolt' THEN PERFORM count(*) FROM pdb_cypher_bolt(q);
            WHEN 'profile' THEN PERFORM pdb_cypher_profile(q);
            WHEN 'profile_prefix' THEN PERFORM count(*) FROM pdb_cypher('PROFILE ' || q);
        END CASE;
        SELECT count(*) INTO n FROM pdb_nodes
         WHERE node_labels && ARRAY['V304T'] AND properties ? 'touched';
        RAISE EXCEPTION 'v304 rollback';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM = 'v304 rollback' THEN
            RETURN n::text;
        END IF;
        RETURN 'refused: ' || SQLERRM;
    WHEN OTHERS THEN
        RETURN 'refused: ' || SQLERRM;
    END;
END
$$;
CREATE FUNCTION v304_writes(OUT entry text, OUT touched text)
RETURNS SETOF record LANGUAGE sql AS $$
    SELECT e, v304_write(e)
    FROM unnest(ARRAY['pdb_cypher', 'bolt', 'profile', 'profile_prefix'])
         WITH ORDINALITY AS t(e, o) ORDER BY o
$$;

-- No scope: every entry point reads 30 nodes and 29 edges.
SELECT * FROM v304_reads();

-- Each scoping setting: every entry point answers what pdb_cypher does.
SET plexaridb.tenant_id = 'ta';
SELECT 'tenant_id' AS setting, * FROM v304_reads();
SELECT 'tenant_id' AS setting, * FROM v304_writes();
RESET plexaridb.tenant_id;
SET plexaridb.allowed_labels = 'V304X';
SELECT 'allowed_labels' AS setting, * FROM v304_reads();
RESET plexaridb.allowed_labels;
SET plexaridb.allowed_edge_types = 'V304S';
SELECT 'allowed_edge_types' AS setting, * FROM v304_reads();
RESET plexaridb.allowed_edge_types;
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int <= 5$$;
SELECT 'acl_node_predicate' AS setting, * FROM v304_reads();
SELECT 'acl_node_predicate' AS setting, * FROM v304_writes();
RESET plexaridb.acl_node_predicate;
SET plexaridb.acl_edge_predicate = $$properties->>'w' = 'x'$$;
SELECT 'acl_edge_predicate' AS setting, * FROM v304_reads();
RESET plexaridb.acl_edge_predicate;
-- A tenant and a custom node predicate together: both apply (nodes 8 to
-- 10 of tenant 'ta'; the predicate alone would admit 8 to 30).
SET plexaridb.tenant_id = 'ta';
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int >= 8$$;
SELECT 'tenant_id and acl_node_predicate' AS setting, * FROM v304_reads();
SELECT 'tenant_id and acl_node_predicate' AS setting, * FROM v304_writes();
RESET plexaridb.acl_node_predicate;
RESET plexaridb.tenant_id;

-- Tenants switched in one session, with the plan and expand caches warm:
-- each tenant reads its own rows on every entry point, and the hop
-- through the expand plan cache answers for the tenant currently set.
SET plexaridb.tenant_id = 'ta';
SELECT 'ta' AS tenant, * FROM v304_reads();
SET plexaridb.tenant_id = 'tb';
SELECT 'tb' AS tenant, * FROM v304_reads();
SET plexaridb.tenant_id = 'ta';
SELECT 'ta' AS tenant, * FROM v304_reads();
SELECT string_agg(r->>'i', ',' ORDER BY (r->>'i')::int) AS ta_hop
FROM pdb_cypher('MATCH (a:V304T)-[:V304R]->(b:V304T) WHERE a.i >= 9 RETURN b.i AS i') r;
SET plexaridb.tenant_id = 'tb';
SELECT string_agg(r->>'i', ',' ORDER BY (r->>'i')::int) AS tb_hop
FROM pdb_cypher('MATCH (a:V304T)-[:V304R]->(b:V304T) WHERE a.i >= 9 RETURN b.i AS i') r;
SET plexaridb.tenant_id = 'ta';
SELECT string_agg(r->>'i', ',' ORDER BY (r->>'i')::int) AS ta_hop_again
FROM pdb_cypher('MATCH (a:V304T)-[:V304R]->(b:V304T) WHERE a.i >= 9 RETURN b.i AS i') r;
RESET plexaridb.tenant_id;

-- SET LOCAL and RESET inside a transaction.
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ta';
SELECT 'local ta' AS step, * FROM v304_reads() WHERE shape = 'nodes';
SET LOCAL plexaridb.tenant_id = 'tb';
SELECT 'local tb' AS step, * FROM v304_reads() WHERE shape = 'nodes';
RESET plexaridb.tenant_id;
SELECT 'reset' AS step, * FROM v304_reads() WHERE shape = 'nodes';
COMMIT;
SELECT 'after commit' AS step, * FROM v304_reads() WHERE shape = 'nodes';

-- A statement run from inside another statement, from a trigger, or from
-- a SECURITY DEFINER function reads under the session's scope.  The inner
-- count under tenant 'ta' is 10, so the outer statement finds node 10; an
-- unscoped inner count (30) would name a node of 'tb'.  (pdb_sql text may
-- not call pdb_cypher under a scope, so the nested statement runs through
-- apoc.cypher, which the scope admits.)
SET plexaridb.tenant_id = 'ta';
SELECT r->>'i' AS nested_finds
FROM pdb_cypher($q$MATCH (a:V304T) WHERE a.i = apoc.cypher.runFirstColumnSingle('MATCH (b:V304T) RETURN count(b)', {}) RETURN a.i AS i$q$) r;
CREATE TABLE v304_events (k int);
CREATE TABLE v304_log (seen bigint);
CREATE FUNCTION v304_count_rows() RETURNS bigint LANGUAGE sql AS
    $$ SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (b:V304T) RETURN b.i') $$;
CREATE FUNCTION v304_trg() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN INSERT INTO v304_log SELECT v304_count_rows(); RETURN NEW; END $$;
CREATE TRIGGER v304_trg AFTER INSERT ON v304_events
    FOR EACH ROW EXECUTE FUNCTION v304_trg();
INSERT INTO v304_events VALUES (1);
SELECT seen AS trigger_saw FROM v304_log;
CREATE FUNCTION v304_definer_rows() RETURNS bigint SECURITY DEFINER
    SET search_path = plexaridb, public LANGUAGE sql AS
    $$ SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (b:V304T) RETURN b.i') $$;
SELECT v304_definer_rows() AS definer_saw;
RESET plexaridb.tenant_id;

-- plexaridb.allowed_operations, for every entry point.  `read` alone
-- refuses every write; `read,create` refuses a SET; any case and spaces
-- are accepted; an unknown entry and an empty list raise.
SET plexaridb.allowed_operations = 'read';
SELECT 'read' AS allowed, * FROM v304_writes();
BEGIN;
SELECT count(*) AS explain_rows FROM pdb_cypher('EXPLAIN MATCH (a:V304T) SET a.touched = true');
SELECT count(*) AS touched_after_explain FROM pdb_nodes
 WHERE node_labels && ARRAY['V304T'] AND properties ? 'touched';
ROLLBACK;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher('EXPLAIN ANALYZE MATCH (a:V304T) SET a.touched = true');
\set VERBOSITY default
SET plexaridb.allowed_operations = 'read,create';
SELECT 'read,create' AS allowed, * FROM v304_writes();
SET plexaridb.allowed_operations = ' Read , SET ';
SELECT 'read,set' AS allowed, * FROM v304_writes();
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher('CREATE (:V304Z)');
SET plexaridb.allowed_operations = 'read,reed';
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.allowed_operations = ',';
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
RESET plexaridb.allowed_operations;

-- Every part of a plan is checked and every plan node classified.  A
-- write inside WHEN/ELSE, FOREACH, CALL { }, a UNION branch or a COLLECT
-- subquery body is checked like one at the top.  Procedures (but the
-- catalog procedures the engine answers itself), schema DDL,
-- TERMINATE TRANSACTIONS and ANALYZE GRAPH need every write operation;
-- SHOW and LOAD CSV read.  Any allowed_operations list makes the session
-- restricted, so the admin commands are refused before the list is read
-- (the restricted-session section below), and LOAD CSV from a file is
-- refused in the confined session.  Each statement runs rolled back.
CREATE FUNCTION v304_try(setting text, q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    outcome text;
BEGIN
    PERFORM set_config('plexaridb.allowed_operations', setting, false);
    BEGIN
        PERFORM count(*) FROM pdb_cypher(q);
        RAISE EXCEPTION 'v304 rollback';
    EXCEPTION WHEN raise_exception THEN
        outcome := CASE WHEN SQLERRM = 'v304 rollback' THEN 'ran'
                        ELSE 'refused: ' || SQLERRM END;
    WHEN OTHERS THEN
        outcome := CASE WHEN SQLERRM LIKE '%not allowed%' THEN 'refused: ' || SQLERRM
                        ELSE 'checked, then: ' || SQLERRM END;
    END;
    PERFORM set_config('plexaridb.allowed_operations', '', false);
    RETURN outcome;
END
$$;
CREATE TEMP TABLE v304_ops (ord int, what text, q text);
INSERT INTO v304_ops VALUES
    (1, 'WHEN arm', 'WHEN true THEN { CREATE (:V304Z) RETURN 1 AS x } ELSE { RETURN 0 AS x } END'),
    (2, 'ELSE arm', 'WHEN false THEN { RETURN 0 AS x } ELSE { CREATE (:V304Z) RETURN 1 AS x } END'),
    (3, 'SET in a WHEN arm', 'WHEN true THEN { MATCH (a:V304T {i: 1}) SET a.touched = true RETURN 1 AS x } ELSE { RETURN 0 AS x } END'),
    (4, 'FOREACH', 'FOREACH (i IN [1] | CREATE (:V304Z))'),
    (5, 'CALL subquery', 'CALL { CREATE (:V304Z) } RETURN 1 AS x'),
    (6, 'UNION branch', 'MATCH (a:V304T {i: 1}) RETURN a.i AS x UNION MATCH (b:V304T {i: 2}) SET b.touched = true RETURN b.i AS x'),
    (7, 'COLLECT body', 'MATCH (a:V304T {i: 1}) RETURN COLLECT { CREATE (:V304Z) RETURN 1 } AS l'),
    (8, 'catalog procedure', 'CALL db.labels() YIELD label RETURN label'),
    (9, 'other procedure', $q$CALL apoc.periodic.iterate('SELECT 1', 'SELECT 1', {})$q$),
    (10, 'CREATE INDEX', 'CREATE INDEX FOR (n:V304T) ON (n.i)'),
    (11, 'DROP INDEX', 'DROP INDEX v304_idx'),
    (12, 'CREATE CONSTRAINT', 'CREATE CONSTRAINT FOR (n:V304T) REQUIRE n.i IS UNIQUE'),
    (13, 'DROP CONSTRAINT', 'DROP CONSTRAINT v304_c'),
    (14, 'CREATE DATABASE', 'CREATE DATABASE v304db'),
    (15, 'DROP DATABASE', 'DROP DATABASE v304db'),
    (16, 'CREATE PROCEDURE', 'CREATE PROCEDURE v304.p() :: (x :: INTEGER)'),
    (17, 'DROP PROCEDURE', 'DROP PROCEDURE v304.p'),
    (18, 'TERMINATE TRANSACTIONS', 'TERMINATE TRANSACTIONS ''v304'''),
    (19, 'ANALYZE GRAPH', 'ANALYZE GRAPH'),
    (20, 'SHOW INDEXES', 'SHOW INDEXES'),
    (21, 'LOAD CSV', 'LOAD CSV FROM ''file:///nonexistent_v304.csv'' AS row RETURN row');
SELECT what, v304_try('read', q) AS under_read,
       v304_try('read,create', q) AS under_read_create
FROM v304_ops ORDER BY ord;
-- MERGE needs merge, and its ON MATCH SET needs set as well; `write`
-- allows what needs every write operation, but for an admin command or a
-- SQL-text procedure, which the restricted session refuses whatever the
-- list holds.
SELECT v304_try('read,merge', 'MERGE (a:V304T {i: 1})') AS merge_under_merge,
       v304_try('read,merge', 'MERGE (a:V304T {i: 1}) ON MATCH SET a.touched = true') AS on_match_set_under_merge,
       v304_try('read,merge,set', 'MERGE (a:V304T {i: 1}) ON MATCH SET a.touched = true') AS on_match_set_under_merge_set,
       v304_try('write', 'ANALYZE GRAPH') AS analyze_under_write,
       v304_try('write', $q$CALL apoc.periodic.iterate('SELECT 1', 'SELECT 1', {})$q$) AS procedure_under_write;

-- A custom predicate that would escape the parentheses it is added in is
-- refused when the setting is read; parentheses inside literals, nested
-- ones and quoted strings are not.  (Under tenant 'ta' a predicate ORed
-- out of its parentheses would admit 'tb's nodes.)
SET plexaridb.tenant_id = 'ta';
\set VERBOSITY terse
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int = 1) OR (true$$;
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.acl_node_predicate = $$true --$$;
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.acl_node_predicate = $$true /* x */$$;
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.acl_node_predicate = $$true; SELECT 1$$;
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.acl_node_predicate = $$properties->>'i' = '1$$;
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int < 3$$;
SET plexaridb.acl_edge_predicate = $$x) OR (true$$;
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
RESET plexaridb.acl_edge_predicate;
\set VERBOSITY default
SELECT count(*) AS nested_parentheses
FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.acl_node_predicate = $$properties->>'w' IS DISTINCT FROM ')' AND (properties->>'i')::int < E'4'::int$$;
SELECT count(*) AS literals_with_parentheses
FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
RESET plexaridb.acl_node_predicate;
RESET plexaridb.tenant_id;

-- A scoping setting that does not parse raises instead of reading as no
-- scope.
SET plexaridb.allowed_labels = 'V304T,';
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
SET plexaridb.allowed_labels = ',';
SELECT v304_write('profile');
RESET plexaridb.allowed_labels;
SET plexaridb.allowed_edge_types = 'V304R, ,V304S';
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
RESET plexaridb.allowed_edge_types;
SET plexaridb.acl_traversal_mode = 'strict';
SELECT count(*) FROM pdb_cypher('MATCH (a:V304T) RETURN a.i');
\set VERBOSITY default
SET plexaridb.acl_traversal_mode = 'Block';
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int <= 5$$;
-- The traversal posture: the profile reports what pdb_cypher does.
SELECT count(*) AS cypher_rows
FROM pdb_cypher('MATCH (a:V304T {i: 4})-[:V304R*1..2]->(b) RETURN b.i');
SELECT (regexp_match(pdb_cypher_profile('MATCH (a:V304T {i: 4})-[:V304R*1..2]->(b) RETURN b.i'),
                     '^Cypher Profile \((\d+) rows\)'))[1] AS profile_rows;
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;

-- Under row security: a role that bypasses it relies on the engine scope
-- alone, and a tenant role gets the engine-only ACL predicate on top of
-- the policies, on every entry point.
SET client_min_messages = warning;
DROP ROLE IF EXISTS v304_rls_bypass;
DROP ROLE IF EXISTS v304_rls_tenant;
CREATE ROLE v304_rls_bypass BYPASSRLS;
CREATE ROLE v304_rls_tenant;
SELECT pdb_grant_tenant_access('v304_rls_bypass') IS NOT NULL AS bypass_granted;
SELECT pdb_grant_tenant_access('v304_rls_tenant') IS NOT NULL AS tenant_granted;
GRANT EXECUTE ON FUNCTION v304_reads(), v304_write(text), v304_writes()
    TO v304_rls_bypass, v304_rls_tenant;
SELECT pdb_enable_rls(enforce_labels := true, enforce_edge_types := true,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.tenant_id = 'ta';
SET plexaridb.allowed_labels = 'V304T';
SET plexaridb.allowed_edge_types = 'V304R,V304S';
SET plexaridb.allowed_operations = 'all';
SET ROLE v304_rls_bypass;
SELECT 'bypassrls' AS role, * FROM v304_reads();
SELECT 'bypassrls' AS role, * FROM v304_writes();
SELECT v304_definer_rows() AS bypass_definer_saw;
RESET ROLE;
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int <= 5$$;
SET ROLE v304_rls_tenant;
SELECT 'rls tenant + acl predicate' AS role, * FROM v304_reads();
RESET ROLE;
RESET plexaridb.acl_node_predicate;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_labels;
RESET plexaridb.allowed_edge_types;
RESET plexaridb.allowed_operations;

-- The same text under two roles in one session, as the Bolt server's
-- pool runs successive clients under SET ROLE.  With no tenant set, row
-- security's default deny leaves the tenant role nothing, while the
-- BYPASSRLS role reads every node.  Each role answers what it answers
-- with the caches cleared, and the plan cache holds a plan per role.
SELECT pdb_cypher_cache_clear();
SELECT pdb_expand_cache_clear();
SET ROLE v304_rls_bypass;
SELECT 'bypassrls, caches cleared' AS run, * FROM v304_reads();
RESET ROLE;
SELECT pdb_cypher_cache_clear();
SELECT pdb_expand_cache_clear();
SET ROLE v304_rls_tenant;
SELECT 'tenant, caches cleared' AS run, * FROM v304_reads();
RESET ROLE;
SET ROLE v304_rls_bypass;
SELECT 'bypassrls, after the tenant' AS run, * FROM v304_reads();
RESET ROLE;
SET ROLE v304_rls_tenant;
SELECT 'tenant, after bypassrls' AS run, * FROM v304_reads();
RESET ROLE;
SELECT count(*) AS plans_for_the_text
FROM pdb_cypher_template_stats()
WHERE query_text = 'MATCH (a:V304T) RETURN a.i AS i';
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;

-- Cleanup
DROP FUNCTION v304_try(text, text);
DROP TRIGGER v304_trg ON v304_events;
DROP FUNCTION v304_trg();
DROP FUNCTION v304_count_rows();
DROP FUNCTION v304_definer_rows();
DROP TABLE v304_events;
DROP TABLE v304_log;
DROP FUNCTION v304_writes();
DROP FUNCTION v304_write(text);
DROP FUNCTION v304_reads();
DELETE FROM pdb_edges WHERE edge_type IN ('V304R', 'V304S', 'V304Q');
DELETE FROM pdb_nodes WHERE node_type IN ('V304T', 'V304Z');
DROP OWNED BY v304_rls_bypass;
DROP ROLE v304_rls_bypass;
DROP OWNED BY v304_rls_tenant;
DROP ROLE v304_rls_tenant;

-- ============================================================================
-- Every read and write under the engine scope.  The scope as deletion: a
-- scoped statement answers what the same statement answers unscoped once
-- every row outside the scope is deleted (invisible equals absent), and the
-- scoped statement on that trimmed data answers the same again (nothing in
-- scope is filtered out).  A write leaves every row outside the scope byte
-- for byte as it was.  Each shape below is one tier's, run at the defaults
-- over a built store and with every fallback switch set, as a superuser
-- and as a tenant role without policies.
--
-- Nodes V308A / V308B (in scope under the label list) and V308C (not);
-- i 1..40, tenant 'ta' for i up to 20, 'tb' above, k = i % 4.  A chain of
-- V308R edges i -> i + 1 (w = i % 7), V308S edges i -> i + 2 (w = i % 5)
-- for odd i.  Ids 93080xx and 93081xx-93083xx are this section's.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9308000 + i,
       CASE WHEN i % 5 = 0 THEN 'V308C' WHEN i % 2 = 0 THEN 'V308B' ELSE 'V308A' END,
       ARRAY[CASE WHEN i % 5 = 0 THEN 'V308C' WHEN i % 2 = 0 THEN 'V308B' ELSE 'V308A' END],
       jsonb_build_object('i', i, 'k', i % 4,
                          'tenant_id', CASE WHEN i <= 20 THEN 'ta' ELSE 'tb' END)
FROM generate_series(1, 40) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9308100 + i, 9308000 + i, 9308001 + i, 'V308R',
       jsonb_build_object('w', i % 7, 'tenant_id', CASE WHEN i < 20 THEN 'ta' ELSE 'tb' END)
FROM generate_series(1, 39) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9308200 + i, 9308000 + i, 9308002 + i, 'V308S',
       jsonb_build_object('w', i % 5)
FROM generate_series(1, 37, 2) i;
-- A second V308R edge 1 -> 2 (w 6) beside the first (w 1): a predicate
-- over a path's relationships passes through one and not the other.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9308301, 9308001, 9308002, 'V308R', '{"w": 6, "tenant_id": "ta"}');
SELECT public.test_store_build() IS NOT NULL AS store_built;

-- The scopes, each set as SET LOCAL would set it.
CREATE FUNCTION v308_scope(scope text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF scope IN ('tenant', 'tenant+pred') THEN
        PERFORM set_config('plexaridb.tenant_id', 'ta', true);
    END IF;
    IF scope = 'labels' THEN
        PERFORM set_config('plexaridb.allowed_labels', 'V308A,V308B', true);
    END IF;
    IF scope = 'types' THEN
        PERFORM set_config('plexaridb.allowed_edge_types', 'V308R', true);
    END IF;
    IF scope IN ('npred', 'tenant+pred') THEN
        PERFORM set_config('plexaridb.acl_node_predicate',
                           $p$(properties->>'k')::int <> 3$p$, true);
    END IF;
    IF scope = 'epred' THEN
        PERFORM set_config('plexaridb.acl_edge_predicate',
                           $p$(properties->>'w')::int < 4$p$, true);
    END IF;
END $$;

CREATE FUNCTION v308_unscope() RETURNS void LANGUAGE sql AS $$
    SELECT set_config('plexaridb.tenant_id', '', true),
           set_config('plexaridb.allowed_labels', '', true),
           set_config('plexaridb.allowed_edge_types', '', true),
           set_config('plexaridb.acl_node_predicate', '', true),
           set_config('plexaridb.acl_edge_predicate', '', true);
    SELECT NULL::void;
$$;

-- The engine's definition of visible, written independently of it.
CREATE FUNCTION v308_node_visible(scope text, labels text[], props jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT (scope NOT IN ('tenant', 'tenant+pred') OR props->'tenant_id' = to_jsonb('ta'::text))
       AND (scope <> 'labels' OR labels && ARRAY['V308A', 'V308B'])
       AND (scope NOT IN ('npred', 'tenant+pred') OR (props->>'k')::int <> 3)
$$;
CREATE FUNCTION v308_edge_visible(scope text, etype text, props jsonb,
                                  src_visible boolean, dst_visible boolean)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT src_visible AND dst_visible
       AND (scope <> 'types' OR etype = 'V308R')
       AND (scope <> 'epred' OR (props->>'w')::int < 4)
$$;

-- Delete every row outside the scope (this section's rows only).
CREATE FUNCTION v308_trim(scope text) RETURNS void LANGUAGE sql AS $$
    DELETE FROM pdb_edges_topology t
     WHERE t.edge_id IN (
        SELECT e.edge_id FROM pdb_edges e
          JOIN pdb_nodes s ON s.node_id = e.from_node
          JOIN pdb_nodes d ON d.node_id = e.to_node
         WHERE e.edge_type LIKE 'V308%'
           AND NOT v308_edge_visible(scope, e.edge_type, e.properties,
                                     v308_node_visible(scope, s.node_labels, s.properties),
                                     v308_node_visible(scope, d.node_labels, d.properties)));
    DELETE FROM pdb_nodes n
     WHERE n.node_type LIKE 'V308%'
       AND NOT v308_node_visible(scope, n.node_labels, n.properties);
$$;

-- A statement's rows, order-insensitive.
CREATE FUNCTION v308_rows(q text) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]'::jsonb)
              FROM pdb_cypher(q) r);
END $$;

-- Every fallback switch at its fallback (test/fastpath/switches.txt).
CREATE FUNCTION v308_fallbacks() RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    sw record;
BEGIN
    FOR sw IN SELECT * FROM (VALUES
        ('plexaridb.expand_csr_topology', 'off'),
        ('plexaridb.exec_native_chain', 'off'),
        ('plexaridb.native_chain_key_prune', 'off'),
        ('plexaridb.native_chain_latest_prune', 'off'),
        ('plexaridb.native_edge_verdicts', 'off'),
        ('plexaridb.count_store_paths', 'off'),
        ('plexaridb.count_distinct_dst_in_emitter', 'off'),
        ('plexaridb.varexpand_csr_friends', 'off'),
        ('plexaridb.trail_fetch_by_tid', 'off'),
        ('plexaridb.csr_typed_runs', 'off'),
        ('plexaridb.csr_ntype_runs', 'off'),
        ('plexaridb.gai_dst_label', 'off'),
        ('plexaridb.subq_meet_probe', 'off'),
        ('plexaridb.subq_degree_probe', 'off'),
        ('plexaridb.scan_hot_id_probe', 'off'),
        ('plexaridb.scan_probe', 'off'),
        ('plexaridb.scan_topk_index', 'off'),
        ('plexaridb.node_key_rewrite', 'off'),
        ('plexaridb.push_edge_quantifier', 'off'),
        ('plexaridb.expand_force_path', 'dynamic'),
        ('plexaridb.edge_jsonb_direct', 'off'),
        ('plexaridb.node_jsonb_direct', 'off'),
        ('plexaridb.row_jsonb_direct', 'off'),
        ('plexaridb.cypher_lit_normalize', 'off'),
        ('plexaridb.optimizer_predicate_pushdown', 'off'),
        ('plexaridb.optimizer_limit_pushdown', 'off'),
        ('plexaridb.optimizer_sort_pushdown', 'off'),
        ('plexaridb.opt_sort_predicate_preservation', 'off'),
        ('plexaridb.optimizer_distinct_pushdown', 'off'),
        ('plexaridb.optimizer_skip_dst_props', 'off'),
        ('plexaridb.optimizer_late_materialization', 'off'),
        ('plexaridb.optimizer_filter_through_project', 'off'),
        ('plexaridb.optimizer_column_pruning', 'off'),
        ('plexaridb.optimizer_index_aware', 'off'),
        ('plexaridb.optimizer_selectivity_aware', 'off'),
        ('plexaridb.optimizer_index_filter_pushdown', 'off'),
        ('plexaridb.opt_count_store_estimates', 'off'),
        ('plexaridb.opt_dead_variable_elim', 'off'),
        ('plexaridb.opt_path_inversion', 'off'),
        ('plexaridb.opt_cartesian_reorder', 'off'),
        ('plexaridb.opt_cross_project_pruning', 'off'),
        ('plexaridb.opt_predicate_simplification', 'off'),
        ('plexaridb.opt_lazy_or_filter', 'off'),
        ('plexaridb.opt_multihop_cost_hints', 'off'),
        ('plexaridb.opt_closure_split', 'off'),
        ('plexaridb.opt_partial_collapse', 'off'),
        ('plexaridb.opt_sortlimit_distinct', 'off'),
        ('plexaridb.opt_reverse_collapse', 'off'),
        ('plexaridb.opt_literal_structural_lookups', 'off'),
        ('plexaridb.opt_or_index_utilization', 'off'),
        ('plexaridb.plan_correlated_anchor', 'off'),
        ('plexaridb.plan_semi_expand', 'off'),
        ('plexaridb.scan_bound_where', 'off')) AS t(name, value)
    LOOP
        PERFORM set_config(sw.name, sw.value, true);
    END LOOP;
END $$;

-- One shape under one scope as one role: 'same', or what differs.
CREATE FUNCTION v308_check(scope text, q text, role text DEFAULT NULL,
                           fallbacks boolean DEFAULT false)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    scoped jsonb;
    trimmed jsonb;
    trimmed_scoped jsonb;
BEGIN
    IF fallbacks THEN
        PERFORM v308_fallbacks();
    END IF;
    PERFORM v308_scope(scope);
    IF role IS NOT NULL THEN
        EXECUTE format('SET LOCAL ROLE %I', role);
    END IF;
    scoped := v308_rows(q);
    RESET ROLE;
    BEGIN
        -- The trim is the harness's own write: a tenant scope refuses a
        -- delete of another tenant's node, so it runs unscoped.
        PERFORM v308_unscope();
        PERFORM v308_trim(scope);
        PERFORM v308_scope(scope);
        IF role IS NOT NULL THEN
            EXECUTE format('SET LOCAL ROLE %I', role);
        END IF;
        trimmed_scoped := v308_rows(q);
        RESET ROLE;
        PERFORM v308_unscope();
        IF role IS NOT NULL THEN
            EXECUTE format('SET LOCAL ROLE %I', role);
        END IF;
        trimmed := v308_rows(q);
        RESET ROLE;
        RAISE EXCEPTION 'v308 rollback';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'v308 rollback' THEN
            RAISE;
        END IF;
    END;
    RESET ROLE;
    PERFORM v308_unscope();
    IF scoped = trimmed AND trimmed_scoped = trimmed THEN
        RETURN 'same';
    END IF;
    RETURN format('DIFFERS: scoped %s, trimmed %s, scoped on trimmed %s',
                  scoped, trimmed, trimmed_scoped);
END $$;

-- Every row outside the scope, as one digest.
CREATE FUNCTION v308_outside(scope text) RETURNS text LANGUAGE sql AS $$
    WITH n AS (
        SELECT n.node_id, n.node_labels, n.properties,
               v308_node_visible(scope, n.node_labels, n.properties) AS vis
          FROM pdb_nodes n WHERE n.node_type LIKE 'V308%' OR n.node_labels && ARRAY['Hacked']
    )
    SELECT md5(coalesce((SELECT string_agg(format('%s|%s|%s', node_id, node_labels, properties), ';'
                                           ORDER BY node_id)
                           FROM n WHERE NOT vis), '')
               || '#' ||
               coalesce((SELECT string_agg(format('%s|%s|%s|%s|%s', e.edge_id, e.from_node,
                                                  e.to_node, e.edge_type, e.properties), ';'
                                           ORDER BY e.edge_id)
                           FROM pdb_edges e
                           JOIN n s ON s.node_id = e.from_node
                           JOIN n d ON d.node_id = e.to_node
                          WHERE e.edge_type LIKE 'V308%'
                            AND NOT v308_edge_visible(scope, e.edge_type, e.properties,
                                                      s.vis, d.vis)), ''))
$$;

-- A write under the scope: what it returned, and whether every row outside
-- the scope is as it was.  Rolled back.
CREATE FUNCTION v308_write(scope text, q text, role text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    before text := v308_outside(scope);
    after text;
    answer text;
BEGIN
    BEGIN
        PERFORM v308_scope(scope);
        IF role IS NOT NULL THEN
            EXECUTE format('SET LOCAL ROLE %I', role);
        END IF;
        BEGIN
            answer := v308_rows(q)::text;
        EXCEPTION WHEN raise_exception THEN
            RAISE;
        WHEN OTHERS THEN
            answer := 'refused: ' || SQLERRM;
        END;
        RESET ROLE;
        after := v308_outside(scope);
        RAISE EXCEPTION 'v308 rollback';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'v308 rollback' THEN
            RAISE;
        END IF;
    END;
    RESET ROLE;
    PERFORM v308_unscope();
    RETURN CASE WHEN before = after THEN 'outside unchanged' ELSE 'OUTSIDE CHANGED' END
           || ': ' || answer;
END $$;

-- Each tier's shape.  Every pattern is anchored on this section's labels
-- or types, so the oracle's trim reaches every row a statement reads.
CREATE TABLE v308_shapes (name text, q text);
INSERT INTO v308_shapes VALUES
    ('count over a label', 'MATCH (a:V308A) RETURN count(a) AS c'),
    ('count with a predicate', 'MATCH (a:V308B) WHERE a.i > 4 RETURN count(*) AS c'),
    ('count over two labels', 'MATCH (a) WHERE a:V308A OR a:V308B RETURN count(a) AS c'),
    ('relationship count', 'MATCH ()-[r:V308S]->() RETURN count(r) AS c'),
    ('anchored relationship count', 'MATCH (:V308A)-[r:V308R]->() RETURN count(r) AS c'),
    ('hop count', 'MATCH (a:V308A)-[:V308R]->(b) RETURN count(b) AS c'),
    ('hop distinct count', 'MATCH (a:V308A)-[:V308R|V308S]->(b) RETURN count(DISTINCT b) AS c'),
    ('grouped by destination', 'MATCH (a:V308A)-[:V308R]->(b) RETURN b.k AS k, count(*) AS c'),
    ('top-N degree', 'MATCH (a:V308A)-[:V308S]->(b) RETURN a.i AS i, count(b) AS d ORDER BY d DESC, i LIMIT 3'),
    ('grouped by source', 'MATCH (a:V308A)-[:V308R]->(b) RETURN a.i AS i, count(*) AS c'),
    ('grouped scan', 'MATCH (a:V308B) RETURN a.k AS k, count(*) AS c'),
    ('sum', 'MATCH (a:V308A) RETURN sum(a.i) AS s'),
    ('typed group', 'MATCH (a:V308A)-[r]->(b) RETURN type(r) AS t, count(*) AS c'),
    ('hop sort and limit', 'MATCH (a:V308A {i: 19})-[:V308R|V308S]->(b) RETURN b.i AS i ORDER BY b.i DESC LIMIT 2'),
    ('scan sort and limit', 'MATCH (a:V308B) RETURN a.i AS i ORDER BY a.i DESC LIMIT 3'),
    ('relationship property', 'MATCH (a:V308A)-[r:V308R]->(b) WHERE r.w > 2 RETURN a.i AS i, r.w AS w'),
    ('undirected hop', 'MATCH (a:V308A {i: 21})-[:V308R]-(b) RETURN b.i AS i'),
    ('two-hop count', 'MATCH (a:V308A)-[:V308R]->()-[:V308R]->(c) RETURN count(c) AS c'),
    ('two-hop with a predicate', 'MATCH (a:V308A)-[:V308R]->(b)-[:V308S]->(c) WHERE c.k > 0 RETURN a.i AS i, c.i AS j'),
    ('optional match', 'MATCH (a:V308B) OPTIONAL MATCH (a)-[:V308S]->(b) RETURN a.i AS i, b.i AS j'),
    ('two patterns', 'MATCH (a:V308A {i: 1}), (b:V308B) RETURN count(b) AS c'),
    ('COUNT subquery', 'MATCH (a:V308A {i: 1}) RETURN COUNT { MATCH (x:V308B) } AS c'),
    ('EXISTS subquery', 'MATCH (a:V308A {i: 1}) RETURN EXISTS { MATCH (x:V308B {i: 26}) } AS c'),
    ('COUNT pattern', 'MATCH (a:V308A) RETURN a.i AS i, COUNT { (a)-[:V308R|V308S]->() } AS c'),
    ('pattern predicate', 'MATCH (a:V308A) WHERE (a)-[:V308R]->(:V308B) RETURN count(a) AS c'),
    ('negated pattern', 'MATCH (a:V308B) WHERE NOT (a)-[:V308R]->() RETURN a.i AS i'),
    ('pair probe', 'MATCH (a:V308A), (b:V308B) WHERE (a)-[:V308R]->(b) RETURN a.i AS i, b.i AS j'),
    ('meet probe', 'MATCH (a:V308B {i: 2}), (b:V308C {i: 5}) RETURN COUNT { (a)-[:V308R]->()-[:V308S]->(b) } AS c'),
    ('degree probe', 'MATCH (a:V308A) RETURN a.i AS i, COUNT { (a)-[:V308S]->() } AS d'),
    ('pattern comprehension', 'MATCH (a:V308A) UNWIND [(a)-[:V308R|V308S]->(b) | b.i] AS j RETURN a.i AS i, j'),
    ('COLLECT subquery', 'MATCH (a:V308A {i: 1}) RETURN size(COLLECT { MATCH (x:V308B) RETURN x.i }) AS c'),
    ('variable length', 'MATCH (a:V308A {i: 17})-[:V308R*1..4]->(b) RETURN b.i AS i'),
    ('variable length, any type', 'MATCH (a:V308A {i: 1})-[*1..3]->(b) RETURN count(DISTINCT b) AS c'),
    ('variable length, distinct ends', 'MATCH (a:V308A)-[:V308R*2..2]->(b) RETURN count(DISTINCT b) AS c'),
    ('shortest path', 'MATCH p = shortestPath((a:V308A {i: 1})-[:V308R|V308S*]->(b:V308A {i: 23})) RETURN length(p) AS l'),
    ('all shortest paths', 'MATCH p = allShortestPaths((a:V308A {i: 1})-[*]->(b:V308B {i: 6})) RETURN count(p) AS c'),
    ('path nodes', 'MATCH p = (a:V308A {i: 3})-[:V308R*1..3]->(b) RETURN [n IN nodes(p) | n.i] AS l'),
    ('path relationship predicate', 'MATCH (a:V308A {i: 1})-[r:V308R*1..2]-(b) WHERE all(x IN r WHERE x.w > 4) RETURN b.i AS i'),
    ('start and end node', 'MATCH (a:V308A {i: 1}) RETURN startNode({_start: 9308025}).i AS s, endNode({_end: 9308010}).i AS e'),
    ('shortestPath function', 'MATCH (a:V308A {i: 1}), (b:V308A {i: 7}) RETURN shortestPath(a, b) AS p'),
    ('bound relationship list', 'UNWIND [[{_id: 1, _type: ''V308R'', _start: 9308024, _end: 9308025}]] AS rs MATCH (x)-[rs*]->(y) RETURN x.i AS x, y.i AS y'),
    ('meta labels', 'CALL db.labels() YIELD label WITH label WHERE label STARTS WITH ''V308'' RETURN label'),
    ('meta types', 'CALL db.relationshipTypes() YIELD relationshipType WITH relationshipType AS t WHERE t STARTS WITH ''V308'' RETURN t'),
    ('meta schema', 'CALL db.schema.visualization() YIELD relationships RETURN [r IN relationships WHERE r.startNode STARTS WITH ''V308'' | r.startNode + ''-'' + r.name + ''-'' + r.endNode] AS r'),
    ('lookup by id', 'MATCH (n) WHERE id(n) = 9308025 RETURN n.i AS i'),
    ('lookup by id list', 'MATCH (n:V308A) WHERE id(n) IN [9308001, 9308021, 9308027] RETURN n.i AS i');

-- Under each scope, at the defaults and at the fallbacks, as a superuser:
-- every shape answers what the trimmed graph answers.
CREATE TABLE v308_scopes (scope text);
INSERT INTO v308_scopes VALUES ('tenant'), ('labels'), ('types'), ('npred'), ('epred'), ('tenant+pred');
CREATE TABLE v308_results AS
SELECT 'superuser' AS role, sc.scope, sh.name, fb AS fallbacks,
       v308_check(sc.scope, sh.q, NULL, fb) AS r
FROM v308_scopes sc, v308_shapes sh, (VALUES (false), (true)) f(fb);

-- The same as a tenant role that row security does not restrict (no
-- policies): the engine settings are its only isolation.
SET client_min_messages = warning;
DROP ROLE IF EXISTS v308_tenant;
CREATE ROLE v308_tenant;
SELECT pdb_grant_tenant_access('v308_tenant') IS NOT NULL AS tenant_granted;
RESET client_min_messages;
INSERT INTO v308_results
SELECT 'tenant role', sc.scope, sh.name, fb, v308_check(sc.scope, sh.q, 'v308_tenant', fb)
FROM v308_scopes sc, v308_shapes sh, (VALUES (false), (true)) f(fb);

SELECT role, count(*) FILTER (WHERE r = 'same') AS same, count(*) AS checked
FROM v308_results GROUP BY role ORDER BY role;
SELECT role, scope, name, fallbacks, r AS differs
FROM v308_results WHERE r <> 'same' ORDER BY 1, 2, 3, 4;

-- Writes by an id a row was given rather than one a scoped read produced.
-- Each scope's target is a node or relationship outside it: tenant tb's
-- node 25 (label V308C) and its V308R edge 25 -> 26; under the label list
-- the V308C node 10; under the node predicate the k = 3 node 3; under the
-- edge scopes the V308S edge 1 -> 3 and the w = 4 edge 4 -> 5.  Every row
-- outside the scope must be byte for byte as it was.
CREATE TABLE v308_targets (scope text, node bigint, edge bigint, e_from bigint, e_to bigint, e_type text);
INSERT INTO v308_targets VALUES
    ('tenant',      9308025, 9308125, 9308025, 9308026, 'V308R'),
    ('labels',      9308010, 9308109, 9308009, 9308010, 'V308R'),
    ('npred',       9308003, 9308103, 9308003, 9308004, 'V308R'),
    ('tenant+pred', 9308027, 9308127, 9308027, 9308028, 'V308R'),
    ('types',       NULL,    9308201, 9308001, 9308003, 'V308S'),
    ('epred',       NULL,    9308104, 9308004, 9308005, 'V308R');
CREATE TABLE v308_writes (name text, q text, needs_node boolean);
INSERT INTO v308_writes VALUES
    ('SET a property', 'UNWIND [{_id: $N}] AS n SET n.hit = true RETURN 1 AS x', true),
    ('SET +=', 'UNWIND [{_id: $N}] AS n SET n += {z: 1} RETURN 1 AS x', true),
    ('SET =', 'UNWIND [{_id: $N}] AS n SET n = {z: 1} RETURN 1 AS x', true),
    ('REMOVE a property', 'UNWIND [{_id: $N}] AS n REMOVE n.k RETURN 1 AS x', true),
    ('SET a label', 'UNWIND [{_id: $N}] AS n SET n:V308Hacked RETURN 1 AS x', true),
    ('REMOVE a label', 'UNWIND [{_id: $N}] AS n REMOVE n:V308A:V308B:V308C RETURN 1 AS x', true),
    ('DETACH DELETE', 'WITH {_id: $N} AS x DETACH DELETE x RETURN 1 AS y', true),
    ('DELETE', 'WITH {_id: $N} AS x DELETE x RETURN 1 AS y', true),
    ('CREATE a relationship to it', 'UNWIND [{_id: $N}] AS x MATCH (a:V308A {i: 1}) CREATE (a)-[:V308F]->(x) RETURN 1 AS z', true),
    ('MERGE a relationship to it', 'UNWIND [{_id: $N}] AS x MATCH (a:V308A {i: 1}) MERGE (a)-[:V308F]->(x) RETURN 1 AS z', true),
    ('SET a relationship property', 'UNWIND [{_id: $E, _type: ''$T'', _start: $S, _end: $D}] AS r SET r.hit = true RETURN 1 AS x', false),
    ('REMOVE a relationship property', 'UNWIND [{_id: $E, _type: ''$T'', _start: $S, _end: $D}] AS r REMOVE r.w RETURN 1 AS x', false),
    ('DELETE a relationship', 'UNWIND [{_id: $E, _type: ''$T'', _start: $S, _end: $D}] AS r DELETE r RETURN 1 AS x', false);
SELECT t.scope, w.name,
       v308_write(t.scope,
                  replace(replace(replace(replace(replace(w.q, '$N', coalesce(t.node::text, '0')),
                          '$E', t.edge::text), '$T', t.e_type), '$S', t.e_from::text),
                          '$D', t.e_to::text)) AS result
FROM v308_targets t, v308_writes w
WHERE t.node IS NOT NULL OR NOT w.needs_node
ORDER BY 1, 2;

-- The same writes as the tenant role.
SELECT t.scope, w.name,
       v308_write(t.scope,
                  replace(replace(replace(replace(replace(w.q, '$N', coalesce(t.node::text, '0')),
                          '$E', t.edge::text), '$T', t.e_type), '$S', t.e_from::text),
                          '$D', t.e_to::text), 'v308_tenant') AS result
FROM v308_targets t, v308_writes w
WHERE t.node IS NOT NULL OR NOT w.needs_node
ORDER BY 1, 2;

-- Writes inside the scope still write.
SELECT v308_write('tenant', 'MATCH (a:V308A {i: 1}) SET a.own = true RETURN a.own AS o') AS own_set;
SELECT v308_write('tenant', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V308F]->(b) RETURN type(r) AS t') AS own_create;
SELECT v308_write('tenant', 'MATCH (a:V308A {i: 3}) DETACH DELETE a RETURN 1 AS x') AS own_delete;
SELECT v308_write('labels', 'MATCH (a:V308A {i: 21})-[r:V308R]->(b) SET r.own = true RETURN b.i AS i') AS own_edge_set;

-- A statement's rows, or its error's message alone.
CREATE FUNCTION v308_try(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN v308_rows(q)::text;
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
END $$;

-- A MERGE that matches nothing visible creates a node.  Under a tenant
-- alone the node is stamped with the tenant's tag, so it lands inside the
-- scope; under any other scope the node must be in it, or the statement is
-- refused (and rolled back).
SELECT v308_write('tenant', 'MERGE (a:V308C {i: 25}) RETURN a.i AS i') AS merge_outside;
SELECT v308_write('tenant+pred', 'MERGE (a:V308C {i: 25}) RETURN a.i AS i') AS merge_outside_pred;
SELECT v308_write('tenant', 'MERGE (a:V308A {i: 1}) RETURN a.i AS i') AS merge_matches;
SELECT v308_write('tenant', $q$MERGE (a:V308A {i: 99, tenant_id: 'ta'}) RETURN a.i AS i$q$) AS merge_creates;

-- A write whose new or changed row the statement could not then see is
-- refused: a node outside the label list, a relationship of a type outside
-- the type list, a REMOVE that leaves no allowed label, and a DETACH DELETE
-- beside a relationship the scope hides.  The labels and the type are the
-- pattern's, checked before the write.  (The predicates and membership are
-- checked on the rows written; the next block tests them.)
--   v360_try returns a statement's answer or its SQLSTATE and message,
--   under a scope (and a role), rolled back like v308_write.
CREATE FUNCTION v360_try(scope text, q text, role text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    answer text;
BEGIN
    BEGIN
        PERFORM v308_scope(scope);
        IF role IS NOT NULL THEN
            EXECUTE format('SET LOCAL ROLE %I', role);
        END IF;
        BEGIN
            answer := v308_rows(q)::text;
            answer := coalesce(answer, 'written');
        EXCEPTION WHEN OTHERS THEN
            answer := SQLSTATE || ': ' || SQLERRM;
        END;
        RESET ROLE;
        RAISE EXCEPTION 'v360 rollback';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'v360 rollback' THEN
            RAISE;
        END IF;
    END;
    RESET ROLE;
    PERFORM v308_unscope();
    RETURN answer;
END $$;

-- Two nodes for the match cases: one carrying a hidden label beside an
-- allowed one, one whose second label holds a comma.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9360900, 'V308A', ARRAY['V308A', 'V360M'], '{"i": 900}'),
    (9360901, 'V308A', ARRAY['V308A', 'V360Q,V308A'], '{"i": 901}');
RESET client_min_messages;

-- CREATE: a node with no allowed label, or none at all, is refused; one
-- allowed label among others is enough.
SELECT v360_try('labels', 'CREATE (n:V308C {i: 90}) RETURN 1 AS x') AS create_hidden_label;
SELECT v360_try('labels', 'CREATE (n {i: 91}) RETURN 1 AS x') AS create_no_label;
SELECT v360_try('labels', 'CREATE (n:V308C:V308A {i: 92}) RETURN n.i AS i') AS create_one_allowed;
-- A chain of seventeen CREATE clauses, which the dispatch unrolls: the last
-- one's node is checked too.
SELECT v360_try('labels', 'CREATE (:V308A {i: 801}) CREATE (:V308A {i: 802}) CREATE (:V308A {i: 803}) CREATE (:V308A {i: 804}) CREATE (:V308A {i: 805}) CREATE (:V308A {i: 806}) CREATE (:V308A {i: 807}) CREATE (:V308A {i: 808}) CREATE (:V308A {i: 809}) CREATE (:V308A {i: 810}) CREATE (:V308A {i: 811}) CREATE (:V308A {i: 812}) CREATE (:V308A {i: 813}) CREATE (:V308A {i: 814}) CREATE (:V308A {i: 815}) CREATE (:V308A {i: 816}) CREATE (:V308C {i: 817}) RETURN 1 AS x') AS create_chain_last_hidden;

-- MERGE: refused on the create branch only.  A pattern naming a hidden
-- label still matches a node that also carries an allowed one, and a
-- label-less pattern still matches a visible node.
SELECT v360_try('labels', 'MERGE (n:V308C {i: 93}) RETURN 1 AS x') AS merge_hidden_label;
SELECT v360_try('labels', 'MERGE (n {i: 94}) RETURN 1 AS x') AS merge_no_label_creates;
SELECT v360_try('labels', 'MERGE (n:V360M {i: 900}) RETURN n.i AS i') AS merge_matches_mixed;
SELECT v360_try('labels', 'MERGE (n {i: 900}) RETURN n.i AS i') AS merge_no_label_matches;

-- REMOVE label: the labels left are tested by the reads' own overlap, in
-- SQL; a label holding a comma is one label.
SELECT v360_try('labels', 'MATCH (n {i: 901}) REMOVE n:V308A RETURN labels(n) AS l') AS remove_leaves_comma_label;
SELECT v360_try('labels', 'MATCH (n {i: 900}) REMOVE n:V360M RETURN labels(n) AS l') AS remove_keeps_allowed;

-- Types: CREATE and MERGE of a hidden type are refused, before any lock;
-- an allowed type writes.
SELECT v360_try('types', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[:V308S]->(b) RETURN 1 AS x') AS create_hidden_type;
SELECT v360_try('types', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[:V308S]->(b) RETURN 1 AS x') AS merge_hidden_type;
SELECT v360_try('types', 'UNWIND [1, 2] AS k MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[:V308S {k: k}]->(b) RETURN 1 AS x') AS merge_hidden_type_rows;
SELECT v360_try('types', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[r:V308R {w: 99}]->(b) RETURN type(r) AS t') AS merge_allowed_type;

-- DETACH DELETE beside a hidden relationship is refused (node 4 has one to
-- the V308C node 5); a plain DELETE of a connected node is refused as
-- before; a node whose relationships are all visible goes.
SELECT v360_try('labels', 'MATCH (n:V308B {i: 4}) DETACH DELETE n RETURN 1 AS x') AS detach_beside_hidden;
SELECT v360_try('labels', 'MATCH (n:V308B {i: 4}) DELETE n RETURN 1 AS x') AS plain_delete_connected;
SELECT v360_try('types', 'MATCH (n:V308A {i: 1}) DETACH DELETE n RETURN 1 AS x') AS detach_beside_hidden_type;
SELECT v360_try('labels', 'MATCH (n {i: 900}) DETACH DELETE n RETURN 1 AS x') AS detach_unconnected;

-- The same as the tenant role row security does not restrict.
SELECT v360_try('labels', 'CREATE (n:V308C {i: 95}) RETURN 1 AS x', 'v308_tenant') AS create_hidden_label_role;
SELECT v360_try('types', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[:V308S]->(b) RETURN 1 AS x', 'v308_tenant') AS create_hidden_type_role;
SELECT v360_try('labels', 'MATCH (n:V308B {i: 4}) DETACH DELETE n RETURN 1 AS x', 'v308_tenant') AS detach_role;

-- A WHEN arm writes through them as well.
SELECT v360_try('labels', 'WHEN true THEN { CREATE (n:V308C {i: 96}) RETURN 1 AS x } END RETURN x') AS when_arm_hidden;

-- In CALL IN TRANSACTIONS ON ERROR FAIL, the refusal fails the call as itself (42501).
SELECT v360_try('labels', 'UNWIND [1, 2] AS k CALL { WITH k CREATE (:V308C {i: 970 + k}) } IN TRANSACTIONS OF 1 ROWS ON ERROR FAIL RETURN k') AS call_in_tx_fail;

SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_id IN (9360900, 9360901);
RESET client_min_messages;

-- A write whose row the statement's predicates or graph would then hide is
-- refused, and its statement (or its IN TRANSACTIONS batch) rolls back.
-- What a write clause wrote is re-read where the clause ends -- at its
-- dispatch, after each CREATE of an unrolled chain, at the end of a
-- FOREACH or a CALL body, at the end of each batch -- under the node and
-- relationship predicates; a relationship it created is tested for
-- membership in the statement's graph.  A predicate that yields null hides
-- its row here as in every read.  (npred hides k = 3, epred w >= 4.)
SELECT v360_try('npred', 'MATCH (n:V308A {i: 1}) SET n.k = 3 RETURN n.k AS k') AS set_out;
SELECT v360_try('npred', 'MATCH (n:V308A {i: 1}) SET n.k = 2 RETURN n.k AS k') AS set_in;
SELECT v360_try('npred', 'MATCH (n:V308A {i: 1}) SET n += {k: 3} RETURN 1 AS x') AS set_merge_out;
SELECT v360_try('npred', 'MATCH (n:V308A {i: 1}) SET n = {i: 1} RETURN 1 AS x') AS set_replace_drops_key;
SELECT v360_try('npred', 'MATCH (n:V308A {i: 1}) REMOVE n.k RETURN 1 AS x') AS remove_key;
-- Each item of a SET reads its target under the scope, so a later item
-- cannot bring back a row an earlier one took out.
SELECT v360_try('npred', 'MATCH (n:V308A {i: 1}) SET n.k = 3, n.k = 1 RETURN n.k AS k') AS set_items_out_then_in;
SELECT v360_try('npred', 'CREATE (n:V308A {i: 950, k: 3}) RETURN n.i AS i') AS create_out;
SELECT v360_try('npred', 'CREATE (n:V308A {i: 951, k: 1}) RETURN n.i AS i') AS create_in;
SELECT v360_try('npred', 'CREATE (n:V308A {i: 952}) RETURN n.i AS i') AS create_null_predicate;
SELECT v360_try('npred', 'MERGE (n:V308A {i: 953, k: 3}) RETURN n.i AS i') AS merge_creates_out;
-- MERGE's ON CREATE actions reach the node the clause just created, and
-- the clause's end re-reads the result: an action that brings it into the
-- scope writes, one that takes it out is refused.
SELECT v360_try('npred', 'MERGE (n:V308A {i: 954, k: 3}) ON CREATE SET n.k = 1 RETURN n.k AS k') AS merge_on_create_sets_in;
SELECT v360_try('npred', 'MERGE (n:V308A {i: 955, k: 1}) ON CREATE SET n.k = 3 RETURN n.k AS k') AS merge_on_create_sets_out;
-- An action on another variable stays filtered: the node a forged id names
-- (node 3, k = 3) is not written.
SELECT v308_write('npred', 'UNWIND [{_id: 9308003}] AS m MERGE (n:V308A {i: 956, k: 1}) ON CREATE SET m.hit = true RETURN n.i AS i') AS merge_on_create_other_filtered;
-- Under a tenant the actions on the created node still cannot move it to
-- another tenant: the node trigger holds its tag.
SELECT v308_write('tenant', $q$MERGE (n:V308A {i: 957}) ON CREATE SET n.tenant_id = 'tb' RETURN n.tenant_id AS t$q$) AS merge_on_create_other_tenant;
SELECT v308_write('tenant+pred', $q$MERGE (n:V308A {i: 958, k: 1}) ON CREATE SET n.tenant_id = 'tb' RETURN n.tenant_id AS t$q$) AS merge_on_create_other_tenant_pred;
-- A chain of seventeen CREATE clauses, which the dispatch unrolls: refused
-- on its last node.
SELECT v360_try('npred', 'CREATE (:V308A {i: 801, k: 1}) CREATE (:V308A {i: 802, k: 1}) CREATE (:V308A {i: 803, k: 1}) CREATE (:V308A {i: 804, k: 1}) CREATE (:V308A {i: 805, k: 1}) CREATE (:V308A {i: 806, k: 1}) CREATE (:V308A {i: 807, k: 1}) CREATE (:V308A {i: 808, k: 1}) CREATE (:V308A {i: 809, k: 1}) CREATE (:V308A {i: 810, k: 1}) CREATE (:V308A {i: 811, k: 1}) CREATE (:V308A {i: 812, k: 1}) CREATE (:V308A {i: 813, k: 1}) CREATE (:V308A {i: 814, k: 1}) CREATE (:V308A {i: 815, k: 1}) CREATE (:V308A {i: 816, k: 1}) CREATE (:V308A {i: 817, k: 3}) RETURN 1 AS x') AS create_chain_last_out;
-- FOREACH and a CALL body.
SELECT v360_try('npred', 'FOREACH (v IN [1, 3] | CREATE (:V308A {i: 960 + v, k: v})) RETURN 1 AS x') AS foreach_out;
SELECT v360_try('npred', 'CALL { CREATE (:V308A {i: 965, k: 3}) } RETURN 1 AS x') AS call_body_out;
-- IN TRANSACTIONS: the refusal rolls its batch back and is raised as itself
-- under every ON ERROR mode; after a batch that fails for another reason,
-- a clean batch still writes.
SELECT v360_try('npred', 'UNWIND [1, 3] AS v CALL { WITH v CREATE (:V308A {i: 970 + v, k: v}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN v') AS call_in_tx_continue_out;
SELECT v360_try('npred', 'UNWIND [3] AS v CALL { WITH v CREATE (:V308A {i: 980 + v, k: v}) } IN TRANSACTIONS OF 1 ROWS ON ERROR FAIL RETURN v') AS call_in_tx_fail_out;
SELECT v360_try('npred', 'UNWIND [0, 1] AS v CALL { WITH v CREATE (:V308A {i: 990 + v, k: 1 / v}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE WITH count(*) AS c MATCH (n:V308A) WHERE n.i IN [990, 991] RETURN count(n) AS written') AS call_in_tx_clean_batch;

-- Relationships under the relationship predicate.
SELECT v360_try('epred', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V308R {w: 9}]->(b) RETURN r.w AS w') AS create_edge_out;
SELECT v360_try('epred', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V308R]->(b) RETURN 1 AS x') AS create_edge_null_predicate;
SELECT v360_try('epred', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V308R {w: 2}]->(b) RETURN r.w AS w') AS create_edge_in;
SELECT v360_try('epred', 'MATCH (:V308A {i: 1})-[r:V308R {w: 1}]->(:V308B {i: 2}) SET r.w = 9 RETURN r.w AS w') AS set_edge_out;
SELECT v360_try('epred', 'MATCH (:V308A {i: 1})-[r:V308R {w: 1}]->(:V308B {i: 2}) REMOVE r.w RETURN 1 AS x') AS remove_edge_key;
SELECT v360_try('epred', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[r:V308R {w: 9}]->(b) RETURN r.w AS w') AS merge_edge_out;
SELECT v360_try('epred', 'MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[r:V308R {w: 9}]->(b) ON CREATE SET r.w = 1 RETURN r.w AS w') AS merge_edge_on_create_sets_in;

-- Under a named graph, a relationship to an endpoint outside the graph
-- (a forged id) would be a member of no graph: refused, alone or as the
-- last element of a long CREATE chain.  Between the graph's own nodes it
-- writes.
SELECT pdb_create_graph('v382g') > 1 AS v382_graph_created;
BEGIN;
SET LOCAL plexaridb.current_graph = 'v382g';
SELECT v308_try('CREATE (a:V382G {i: 1}) RETURN a.i AS i') AS v382_node_in_graph;
SELECT v308_try('UNWIND [{_id: 9308002}] AS x MATCH (a:V382G {i: 1}) CREATE (a)-[r:V382R]->(x) RETURN type(r) AS t') AS forged_endpoint;
SELECT v308_try('UNWIND [{_id: 9308002}] AS x CREATE (:V382G {i: 801}) CREATE (:V382G {i: 802}) CREATE (:V382G {i: 803}) CREATE (:V382G {i: 804}) CREATE (:V382G {i: 805}) CREATE (:V382G {i: 806}) CREATE (:V382G {i: 807}) CREATE (:V382G {i: 808}) CREATE (:V382G {i: 809}) CREATE (:V382G {i: 810}) CREATE (:V382G {i: 811}) CREATE (:V382G {i: 812}) CREATE (:V382G {i: 813}) CREATE (:V382G {i: 814}) CREATE (:V382G {i: 815}) CREATE (:V382G {i: 816}) CREATE (a:V382G {i: 817})-[:V382R]->(x) RETURN 1 AS y') AS chain_forged_endpoint;
SELECT v308_try('UNWIND [{_id: 9308002}] AS x MATCH (a:V382G {i: 1}) MERGE (a)-[r:V382R]->(x) RETURN type(r) AS t') AS merge_forged_endpoint;
SELECT v308_try('MATCH (a:V382G {i: 1}) CREATE (a)-[r:V382R]->(:V382G {i: 2}) RETURN type(r) AS t') AS both_in_graph;
ROLLBACK;
SELECT pdb_drop_graph('v382g', true) IS NOT NULL AS v382_graph_dropped;

-- In a single-graph catalog the default graph's every relationship is a
-- member, and the check is not run -- unless row security restricts the
-- caller, which turns that shortcut off: then it runs, and the role's own
-- relationship passes it.  Counted by the calls one statement adds.
CREATE FUNCTION v382_graph_checks(q text, role text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    before bigint;
BEGIN
    SELECT coalesce(sum(calls), 0) INTO before
      FROM pg_stat_xact_user_functions WHERE funcname = 'pdb_edge_in_graph_id';
    IF role IS NOT NULL THEN
        EXECUTE format('SET LOCAL ROLE %I', role);
    END IF;
    PERFORM count(*) FROM pdb_cypher(q);
    RESET ROLE;
    RETURN (SELECT coalesce(sum(calls), 0) FROM pg_stat_xact_user_functions
             WHERE funcname = 'pdb_edge_in_graph_id') - before;
END $$;
SET client_min_messages = warning;
DROP ROLE IF EXISTS v382_rls;
RESET client_min_messages;
CREATE ROLE v382_rls;
SELECT pdb_grant_tenant_access('v382_rls') IS NOT NULL AS v382_granted;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload ENABLE ROW LEVEL SECURITY;
CREATE POLICY v382_all ON pdb_nodes TO v382_rls USING (true) WITH CHECK (true);
CREATE POLICY v382_all ON pdb_edges_topology TO v382_rls USING (true) WITH CHECK (true);
CREATE POLICY v382_all ON pdb_edge_payload TO v382_rls USING (true) WITH CHECK (true);
SELECT count(*) AS v382_graphs FROM pdb_graphs;
BEGIN;
SET LOCAL track_functions = 'all';
SELECT v382_graph_checks('MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V382L]->(b) RETURN type(r) AS t', 'v382_rls') AS create_checked_under_row_security;
SELECT v382_graph_checks('MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[r:V382L {k: 1}]->(b) RETURN type(r) AS t', 'v382_rls') AS merge_checked_under_row_security;
SELECT v382_graph_checks('MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V382L]->(b) RETURN type(r) AS t') AS create_checked_as_owner;
SELECT count(*) AS v382_role_relationships FROM pdb_edges WHERE edge_type = 'V382L';
ROLLBACK;
DROP POLICY v382_all ON pdb_nodes;
DROP POLICY v382_all ON pdb_edges_topology;
DROP POLICY v382_all ON pdb_edge_payload;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload DISABLE ROW LEVEL SECURITY;
DROP OWNED BY v382_rls;
DROP ROLE v382_rls;
DROP FUNCTION v382_graph_checks(text, text);

-- A relationship created under a sequence value that an edge id written
-- explicitly already holds takes the next value instead of failing the
-- statement: MERGE and CREATE.
CREATE FUNCTION v382_collide(q text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    taken bigint := nextval('pdb_edge_id_seq') + 1;
    got bigint;
BEGIN
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    VALUES (taken, 9308002, 9308001, 'V382X', '{}');
    SELECT (r->>'id')::bigint INTO got FROM pdb_cypher(q) r;
    RETURN got > taken;
END $$;
SELECT v382_collide('MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[r:V382M]->(b) RETURN id(r) AS id') AS merge_took_the_next_id;
SELECT v382_collide('MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) MERGE (a)-[r:V382M {w: 1}]->(b) RETURN id(r) AS id') AS merge_with_properties_took_the_next_id;
SELECT v382_collide('MATCH (a:V308A {i: 1}), (b:V308B {i: 2}) CREATE (a)-[r:V382C]->(b) RETURN id(r) AS id') AS create_took_the_next_id;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V382X', 'V382M', 'V382C');
RESET client_min_messages;
DROP FUNCTION v382_collide(text);

-- Under row security, as a tenant role with the label and type policies:
-- a DETACH DELETE beside a relationship the scope hides removes nothing,
-- neither the node nor the relationship: it raises the documented DETACH
-- refusal (42501), as the hidden relationship still names the node, rather
-- than reporting success or the store's foreign-key error.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_v360;
RESET client_min_messages;
CREATE ROLE pdb_test_v360;
SELECT pdb_grant_tenant_access('pdb_test_v360') IS NOT NULL AS granted;
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9360951, 'V360A', ARRAY['V360A'], '{"i": 1, "tenant_id": "ten_v360"}'),
    (9360952, 'V360A', ARRAY['V360A'], '{"i": 2, "tenant_id": "ten_v360"}'),
    (9360953, 'V360H', ARRAY['V360H'], '{"i": 3, "tenant_id": "ten_v360"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9360961, 9360951, 9360953, 'V360T', '{"tenant_id": "ten_v360"}');
SELECT pdb_enable_rls(enforce_labels := true, enforce_edge_types := true,
                      enforce_tenant := true, enforce_operations := false,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ten_v360';
SET LOCAL plexaridb.allowed_labels = 'V360A';
SET LOCAL plexaridb.allowed_edge_types = 'V360T';
SET LOCAL ROLE pdb_test_v360;
SAVEPOINT v360_detach;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (n:V360A {i: 1}) DETACH DELETE n RETURN 1 AS x');
\set VERBOSITY default
ROLLBACK TO SAVEPOINT v360_detach;
RESET ROLE;
SELECT count(*) AS v360_node_kept FROM pdb_nodes WHERE node_id = 9360951;
SELECT count(*) AS v360_hidden_edge_kept FROM pdb_edges WHERE edge_id = 9360961;
ROLLBACK;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
DELETE FROM pdb_edges WHERE edge_type = 'V360T';
DELETE FROM pdb_nodes WHERE node_type IN ('V360A', 'V360H');
DROP OWNED BY pdb_test_v360;
DROP ROLE pdb_test_v360;
RESET client_min_messages;

-- Under a scope the vector search declines to the scan it stands in for,
-- which applies the scope and ranks the visible nodes by the property the
-- query names: the top k is the top k of the tenant's nodes, never filled
-- from every stored embedding.  The search is switched on here so its
-- decline is what serves; each node's stored embedding and its property
-- hold the same vector.
INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT node_id, ARRAY[cos(i), sin(i), (i % 3)::float]::real[]
  FROM (SELECT node_id, (properties->>'i')::int AS i FROM pdb_nodes
         WHERE node_labels @> ARRAY['V308A']) v
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
UPDATE pdb_nodes n
   SET properties = n.properties || jsonb_build_object('vector_embedding',
           (SELECT to_jsonb(e.embedding) FROM pdb_node_embeddings e WHERE e.nid = n.node_id))
 WHERE n.node_labels @> ARRAY['V308A'];
SET plexaridb.optimizer_vector_search = on;
SET plexaridb.tenant_id = 'ta';
SELECT v308_rows('MATCH (n:V308A) RETURN n.i AS i ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3')
     = (SELECT jsonb_agg(jsonb_build_object('i', i) ORDER BY jsonb_build_object('i', i)::text)
          FROM (SELECT (n.properties->>'i')::int AS i
                  FROM pdb_nodes n
                 WHERE n.node_labels @> ARRAY['V308A'] AND n.properties->>'tenant_id' = 'ta'
                 ORDER BY pdb_cosine_similarity(
                            ARRAY(SELECT x::real FROM jsonb_array_elements_text(
                                      n.properties->'vector_embedding') x),
                            ARRAY[1.0, 0.0, 0.0]::real[]) DESC
                 LIMIT 3) t) AS vector_search_scoped;
RESET plexaridb.tenant_id;
RESET plexaridb.optimizer_vector_search;

-- A predicate names the row's columns unqualified: one its relation lacks,
-- or a qualified name, is refused before any SQL runs; another column of
-- the relation serves.
SET plexaridb.acl_node_predicate = 'no_such_column = 1';
SELECT v308_try('MATCH (a:V308A) RETURN count(a) AS c') AS unknown_column;
SET plexaridb.acl_node_predicate = $$n.properties IS NOT NULL$$;
SELECT v308_try('MATCH (n:V308A) RETURN count(n) AS c') AS qualified_name;
SET plexaridb.acl_node_predicate = $$node_type <> 'V308C'$$;
SELECT v308_try('MATCH (n) WHERE n:V308A OR n:V308C RETURN count(n) AS c') AS another_node_column;
RESET plexaridb.acl_node_predicate;
SET plexaridb.acl_edge_predicate = $$edge_type = 'V308R'$$;
SELECT v308_try('MATCH (a:V308A)-[r]->(b) RETURN type(r) AS t, count(*) AS c') AS another_edge_column;
RESET plexaridb.acl_edge_predicate;

-- The error traversal mode refuses a walk that would step onto a row the
-- predicate hides, at the shallowest such step, before any search.
SET plexaridb.acl_node_predicate = $$(properties->>'k')::int <> 3$$;
SET plexaridb.acl_traversal_mode = 'error';
SELECT v308_try('MATCH (a:V308A {i: 1})-[:V308R*1..3]->(b) RETURN count(b) AS c') AS walk;
SELECT v308_try('MATCH (a:V308A) RETURN count(a) AS c') AS count;
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;

-- An undirected walk: the audit reads a step in both directions as the
-- walk does, so the node the predicate hides beside the start is counted
-- as blocked; under the filter mode the walk skips it.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9381101, 'V381A', ARRAY['V381A'], '{"i": 1, "k": 1}'),
    (9381102, 'V381A', ARRAY['V381A'], '{"i": 2, "k": 1}'),
    (9381103, 'V381H', ARRAY['V381H'], '{"i": 3, "k": 3}');
SELECT count(pdb_create_edge(s, d, 'V381R', '{}'::jsonb)) AS v381_audit_edges
FROM (VALUES (9381101, 9381102), (9381101, 9381103)) AS x(s, d);
SET plexaridb.acl_node_predicate = $$(properties->>'k')::int <> 3$$;
SET plexaridb.acl_traversal_mode = 'error';
SELECT v308_try('MATCH (a:V381A)-[:V381R*1..2]-(b) RETURN count(b) AS c') AS undirected_walk;
RESET plexaridb.acl_traversal_mode;
SELECT v308_try('MATCH (a:V381A)-[:V381R*1..2]-(b) RETURN count(b) AS c') AS undirected_filtered;
RESET plexaridb.acl_node_predicate;
DELETE FROM pdb_edges WHERE edge_type = 'V381R';
DELETE FROM pdb_nodes WHERE node_type IN ('V381A', 'V381H');

-- The audit (acl_traversal_mode block or error, with a predicate set): at
-- a variable-length walk's entry, the relationships a step of its pattern
-- would take from the region it can see that a predicate hides, each
-- counted once, matched by structure only.  A diamond 1->2, 1->3, 2->4,
-- 3->4, 4->5 (W377R, w 1), with an incoming W377R edge 6->1 and a W377O
-- edge 1->6 that the walk never takes; node 3 has no k.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9377000 + i, 'W377', ARRAY['W377'],
       CASE WHEN i = 3 THEN jsonb_build_object('i', i)
            ELSE jsonb_build_object('i', i, 'k', i) END
  FROM generate_series(1, 6) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9377101, 9377001, 9377002, 'W377R', '{"w": 1}'),
    (9377102, 9377001, 9377003, 'W377R', '{"w": 1}'),
    (9377103, 9377002, 9377004, 'W377R', '{"w": 1}'),
    (9377104, 9377003, 9377004, 'W377R', '{"w": 1}'),
    (9377105, 9377004, 9377005, 'W377R', '{"w": 1}'),
    (9377106, 9377006, 9377001, 'W377R', '{"w": 1}'),
    (9377107, 9377001, 9377006, 'W377O', '{"w": 1}');
RESET client_min_messages;
SET plexaridb.acl_traversal_mode = 'block';
-- Nothing hidden: no count, whatever else the start node has (its incoming
-- and other-typed edges are not steps the walk takes, so they never count).
SET plexaridb.acl_node_predicate = $$node_type <> 'W377Nothing'$$;
SELECT count(*) AS hides_nothing FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN p');
-- Every path, as under filter: the diamond's six above, and SHORTEST 2
-- keeps both paths to node 4.
SELECT count(*) AS shortest_2_block FROM pdb_cypher('MATCH p = SHORTEST 2 (a:W377 {i: 1})-[:W377R]->+(b:W377 {i: 4}) RETURN p');
SET plexaridb.acl_traversal_mode = 'filter';
SELECT count(*) AS shortest_2_filter FROM pdb_cypher('MATCH p = SHORTEST 2 (a:W377 {i: 1})-[:W377R]->+(b:W377 {i: 4}) RETURN p');
SET plexaridb.acl_traversal_mode = 'block';
-- Node 4, behind both arms at depth 2: its two relationships, once each.
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int <> 4$$;
SELECT count(*) AS hides_4 FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN p');
-- The walk's map and WHERE filter what it returns, never what is counted.
SELECT count(*) AS hides_4_map FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3 {w: 2}]->(b) RETURN p');
SELECT count(*) AS hides_4_where FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) WHERE b.i = 2 RETURN p');
-- The same count however the walk is served.
SELECT count(*) AS hides_4_limit FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN p LIMIT 1');
SELECT count(*) AS hides_4_shortest FROM pdb_cypher('MATCH p = shortestPath((a:W377 {i: 1})-[:W377R*1..3]->(b:W377 {i: 2})) RETURN p');
SELECT count(*) AS hides_4_all_shortest FROM pdb_cypher('MATCH p = allShortestPaths((a:W377 {i: 1})-[:W377R*1..3]->(b:W377 {i: 2})) RETURN p');
-- A predicate that yields NULL hides: node 3 has no k.
SET plexaridb.acl_node_predicate = $$(properties->>'k')::int > 0$$;
SELECT count(*) AS null_predicate FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN p');
-- A start the scope hides, given by a map, audits nothing.
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int NOT IN (1, 4)$$;
SELECT count(*) AS forged_start FROM pdb_cypher('UNWIND [{_id: 9377001}] AS a MATCH p = (a)-[:W377R*1..3]->(b) RETURN p');
-- A row the lists hide is neither walked nor counted: W377R is not allowed.
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int <> 4$$;
SET plexaridb.allowed_edge_types = 'W377O';
SELECT count(*) AS forbidden_type FROM pdb_cypher('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN p');
RESET plexaridb.allowed_edge_types;
-- error: refused at the shallowest step, naming its depth only.
SET plexaridb.acl_traversal_mode = 'error';
SELECT v308_try('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN count(p) AS c') AS error_at_depth;
SET plexaridb.acl_node_predicate = $$node_type <> 'W377Nothing'$$;
SELECT v308_try('MATCH p = (a:W377 {i: 1})-[:W377R*1..3]->(b) RETURN count(p) AS c') AS error_nothing_hidden;
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W377R', 'W377O');
DELETE FROM pdb_nodes WHERE node_type = 'W377';
RESET client_min_messages;

-- The audit covers every step a pattern takes, each from the nodes it
-- starts at, by structure only: a single hop, a chain of fixed hops as one
-- walk, a count over a hop, an EXISTS, COUNT or pattern-predicate body, a
-- pattern comprehension, and a NOT pattern pushed into a scan or a hop or
-- left as a filter.  The diamond again (W383R 1->2, 1->3,
-- 2->4, 3->4, 4->5, 6->1, w 1), with W383O 1->6 and 3->5; the predicate
-- hides node 4, so 2->4 and 3->4 are the hidden steps.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9383000 + i, 'W383', ARRAY['W383'], jsonb_build_object('i', i)
  FROM generate_series(1, 6) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9383101, 9383001, 9383002, 'W383R', '{"w": 1}'),
    (9383102, 9383001, 9383003, 'W383R', '{"w": 1}'),
    (9383103, 9383002, 9383004, 'W383R', '{"w": 1}'),
    (9383104, 9383003, 9383004, 'W383R', '{"w": 1}'),
    (9383105, 9383004, 9383005, 'W383R', '{"w": 1}'),
    (9383106, 9383006, 9383001, 'W383R', '{"w": 1}'),
    (9383107, 9383001, 9383006, 'W383O', '{"w": 1}'),
    (9383108, 9383003, 9383005, 'W383O', '{"w": 1}');
RESET client_min_messages;
CREATE FUNCTION w383_try(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    SELECT count(*) INTO n FROM pdb_cypher(q);
    RETURN 'rows ' || n;
EXCEPTION WHEN OTHERS THEN
    RETURN SQLERRM;
END $$;
SET plexaridb.acl_node_predicate = $$(properties->>'i')::int <> 4$$;
SET plexaridb.acl_traversal_mode = 'error';
-- error: each step kind meeting a hidden step is refused at its depth; one
-- meeting none runs.
SELECT t.shape, w383_try(t.q) AS under_error FROM (VALUES
    (1, 'single hop', 'MATCH (a:W383 {i: 2})-[:W383R]->(b) RETURN b.i'),
    (2, 'single hop, nothing hidden', 'MATCH (a:W383 {i: 1})-[:W383R]->(b) RETURN b.i'),
    (3, 'fixed chain', 'MATCH (a:W383 {i: 1})-[:W383R]->()-[:W383R]->(c) RETURN c.i'),
    (4, 'fixed chain, a map before the hidden step', 'MATCH (a:W383 {i: 1})-[:W383R {w: 9}]->()-[:W383R]->(c) RETURN c.i'),
    (5, 'count over a hop', 'MATCH (a:W383)-[:W383R]->(b) RETURN count(*) AS c'),
    (6, 'EXISTS body', 'MATCH (a:W383 {i: 2}) WHERE EXISTS { (a)-[:W383R]->() } RETURN a.i'),
    (7, 'EXISTS body, nothing hidden', 'MATCH (a:W383 {i: 5}) WHERE EXISTS { (a)-[:W383R]->() } RETURN a.i'),
    (8, 'EXISTS body of two hops', 'MATCH (a:W383 {i: 1}) WHERE EXISTS { (a)-[:W383R]->()-[:W383R]->() } RETURN a.i'),
    (9, 'pattern predicate', 'MATCH (a:W383 {i: 2}) WHERE (a)-[:W383R]->() RETURN a.i'),
    (10, 'COUNT body', 'MATCH (a:W383 {i: 2}) RETURN COUNT { (a)-[:W383R]->() } AS c'),
    (11, 'pattern comprehension', 'MATCH (a:W383 {i: 2}) RETURN [(a)-[:W383R]->(b) | b.i] AS l'),
    (12, 'NOT pattern on a scan', 'MATCH (a:W383) WHERE NOT (a)-[:W383R]->() RETURN a.i'),
    (13, 'NOT pattern on a hop', 'MATCH (x:W383 {i: 1})-[:W383R]->(a) WHERE NOT (a)-[:W383R]->() RETURN a.i'),
    (14, 'a start the scope hides', 'UNWIND [{_id: 9383004}] AS a MATCH (a)-[:W383R]->(b) RETURN b.i'),
    (15, 'EXISTS with a full body', 'MATCH (a:W383 {i: 2}) WHERE EXISTS { MATCH (a)-[:W383R]->(b) WITH b RETURN b } RETURN a.i')
) AS t(n, shape, q) ORDER BY t.n;
-- Not steps, and not audited: a scan, an id lookup, a relationship bound
-- before its step (from node 3, whose untyped steps include the hidden
-- 3->4), the functions that walk the graph themselves, MERGE's match.
SELECT t.shape, w383_try(t.q) AS not_a_step FROM (VALUES
    (1, 'node scan', 'MATCH (a:W383) RETURN a.i'),
    (2, 'id lookup', 'MATCH (a) WHERE id(a) = 9383002 RETURN a.i'),
    (3, 'bound relationship', 'MATCH ()-[r:W383O]->() WITH r MATCH (x)-[r]->(y) RETURN x.i'),
    (4, 'apoc.node.degree', 'MATCH (a:W383 {i: 2}) RETURN apoc.node.degree(a) AS d'),
    (5, 'shortestPath(a, b)', 'MATCH (a:W383 {i: 1}), (b:W383 {i: 5}) RETURN shortestPath(a, b) AS p')
) AS t(n, shape, q) ORDER BY t.n;
BEGIN;
SELECT w383_try('MATCH (a:W383 {i: 2}), (b:W383 {i: 3}) MERGE (a)-[:W383R]->(b) RETURN 1 AS x') AS merge_match;
ROLLBACK;
-- block: the count, the same whichever form the pattern takes.  A chain of
-- type-only hops counts what the walk written variable-length counts; a
-- filter before the hidden step, pushed into the hop or above the chain,
-- and a map on the first hop change nothing; a NOT pattern counts the same
-- pushed into the scan or left as a filter.
SET plexaridb.acl_traversal_mode = 'block';
SELECT count(*) AS walk_of_2 FROM pdb_cypher('MATCH (a:W383 {i: 1})-[:W383R*2]->(c) RETURN c');
SELECT count(*) AS chain_of_2 FROM pdb_cypher('MATCH (a:W383 {i: 1})-[:W383R]->()-[:W383R]->(c) RETURN c');
SELECT count(*) AS filter_pushed FROM pdb_cypher('MATCH (a:W383 {i: 1})-[:W383R]->(b)-[:W383R]->(c) WHERE b.i = 2 RETURN c');
SELECT count(*) AS filter_above FROM pdb_cypher('MATCH (a:W383 {i: 1})-[:W383R]->(b)-[:W383R]->(c) WHERE b.i = 2 OR rand() > 2 RETURN c');
SELECT count(*) AS map_on_first_hop FROM pdb_cypher('MATCH (a:W383 {i: 1})-[:W383R {w: 9}]->()-[:W383R]->(c) RETURN c');
SELECT count(*) AS not_pushed_into_scan FROM pdb_cypher('MATCH (a:W383) WHERE NOT (a)-[:W383R]->() RETURN a.i');
SELECT count(*) AS not_as_filter FROM pdb_cypher('MATCH (a:W383) WHERE NOT (a)-[:W383R]->() OR rand() > 2 RETURN a.i');
SELECT count(*) AS exists_body FROM pdb_cypher('MATCH (a:W383) WHERE EXISTS { (a)-[:W383R]->() } RETURN a.i');
SELECT count(*) AS comprehension FROM pdb_cypher('MATCH (a:W383) RETURN [(a)-[:W383R]->(b) | b.i] AS l');
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;
SET client_min_messages = warning;
DROP FUNCTION w383_try(text);
DELETE FROM pdb_edges WHERE edge_type IN ('W383R', 'W383O');
DELETE FROM pdb_nodes WHERE node_type = 'W383';
RESET client_min_messages;

-- The store's SQL-callable readers refuse inside a statement that runs
-- under a scope, as under row security.  pdb_sql text, the one route a
-- scoped statement has to them, may not call one (they are not on the
-- list reviewed to write nothing), and a CALL of one is not admitted; the
-- store's own refusal is a second defence behind those checks.
SET plexaridb.tenant_id = 'ta';
SELECT v308_try($$MATCH (n:V308A) WHERE id(n) IN pdb_sql("SELECT to_node FROM pdb_csr_expand(ARRAY[9308001]::bigint[], 'V308S', 0)") RETURN n.i AS i$$) AS store_reader;
RESET plexaridb.tenant_id;

-- ---------------------------------------------------------------------
-- Cypher's SQL surface under a scope.  Under any scope input a procedure
-- CALL and the apoc bridge admit only nested Cypher, which checks its own
-- statement, and functions computed from their arguments alone (a
-- reviewed list); apoc.node.degree / degree.in / degree.out,
-- apoc.rel.startNode / endNode and apoc.node.labels answer inline under
-- the scope.  pdb_sql text past the restricted session's policy, the
-- SQL-text functions, user procedures and the jsonb checks refuse, and a
-- CALL names its function in the extension's schema, so pg_catalog's
-- SQL-text functions do not resolve.
-- ---------------------------------------------------------------------

-- What the scope admits answers what the trimmed graph answers, under
-- every scope, as a superuser and as the tenant role.  The forged ids name
-- rows outside some scope: tb's node 25 and its edge 25 -> 26, the V308C
-- node 10, the k = 3 node 3, the V308S edge 1 -> 3 and the w = 4 edge
-- 4 -> 5.  pdb_grant_tenant_access grants no SELECT on the two tables a
-- CALL and the bridge look a name up in first (user procedures, user
-- functions), so a tenant role reaches neither; this section grants them,
-- so the role's statements reach the scope's checks.
GRANT SELECT ON pdb_cypher_udfs, pdb_user_procedures TO v308_tenant;
CREATE TABLE v333_shapes (name text, q text);
INSERT INTO v333_shapes VALUES
    ('degree', 'MATCH (a:V308A) RETURN a.i AS i, apoc.node.degree(a) AS d'),
    ('degree out and in', 'MATCH (a:V308B) RETURN a.i AS i, apoc.node.degree.out(a) AS o, apoc.node.degree.in(a) AS n'),
    ('degree by type', 'MATCH (a:V308A) RETURN a.i AS i, apoc.node.degree(a, ''V308R>|<V308S'') AS d, apoc.node.degree.out(a, ''V308S'') AS s'),
    ('degree by a forged id', 'RETURN apoc.node.degree({_id: 9308025}) AS a, apoc.node.degree(9308010) AS b, apoc.node.degree.in(9308003) AS c'),
    ('labels', 'MATCH (a:V308B) RETURN a.i AS i, apoc.node.labels(a) AS l'),
    ('labels by a forged id', 'RETURN apoc.node.labels({_id: 9308025}) AS a, apoc.node.labels(9308010) AS b, apoc.node.labels(9308003) AS c'),
    ('relationship ends', 'MATCH (a:V308A)-[r]->(b) RETURN a.i AS i, b.i AS j, apoc.rel.startNode(r) = id(a) AS s, apoc.rel.endNode(r) = id(b) AS e'),
    ('relationship ends by a forged id', 'RETURN apoc.rel.startNode({_id: 9308125}) AS a, apoc.rel.endNode(9308201) AS b, apoc.rel.startNode(9308104) AS c'),
    ('nested Cypher', 'CALL apoc.cypher.run(''MATCH (n:V308A) RETURN count(n) AS c'', {}) YIELD value RETURN value.c AS c'),
    ('nested Cypher in an expression', 'RETURN apoc.cypher.runFirstColumnSingle(''MATCH (n:V308B)-[:V308R]->() RETURN count(n)'', {}) AS c'),
    ('pure function', 'RETURN apoc.coll.sum([1, 2, 3]) AS s, apoc.text.join([''a'', ''b''], ''-'') AS j'),
    ('pure function by CALL', 'CALL apoc.coll.sum([1, 2, 3]) YIELD apoc_coll_sum RETURN apoc_coll_sum AS s'),
    ('pure function by CALL, counted', 'CALL apoc.coll.sum([1, 2, 3]) YIELD apoc_coll_sum RETURN count(*) AS c');
CREATE TABLE v333_results AS
SELECT 'superuser' AS role, sc.scope, sh.name, v308_check(sc.scope, sh.q) AS r
FROM v308_scopes sc, v333_shapes sh;
INSERT INTO v333_results
SELECT 'tenant role', sc.scope, sh.name, v308_check(sc.scope, sh.q, 'v308_tenant')
FROM v308_scopes sc, v333_shapes sh;
SELECT role, count(*) FILTER (WHERE r = 'same') AS same, count(*) AS checked
FROM v333_results GROUP BY role ORDER BY role;
SELECT role, scope, name, r AS differs
FROM v333_results WHERE r <> 'same' ORDER BY 1, 2, 3;

-- The inline forms answer the scope, not the whole graph: unscoped, tb's
-- node 25 has its four relationships and its label.
SELECT v308_try('RETURN apoc.node.degree(9308025) AS d, apoc.node.labels(9308025) AS l') AS unscoped;
SET plexaridb.tenant_id = 'ta';
SELECT v308_try('RETURN apoc.node.degree(9308025) AS d, apoc.node.labels(9308025) AS l') AS tenant_ta;
RESET plexaridb.tenant_id;

-- Each inline form agrees with the pattern it stands for: the degree with
-- COUNT over the relationships it names (a type argument "T>" outgoing,
-- "<T" incoming), the labels with labels(n).  Unscoped and under a tenant.
CREATE TABLE v333_agree (q text);
INSERT INTO v333_agree VALUES ($q$MATCH (a)
WHERE a:V308A OR a:V308B OR a:V308C
WITH a, apoc.node.degree(a) = COUNT { (a)--() } AS d,
     apoc.node.degree.in(a) = COUNT { (a)<--() } AS i,
     apoc.node.degree.out(a, 'V308S') = COUNT { (a)-[:V308S]->() } AS o,
     apoc.node.degree(a, 'V308R>|<V308S') = COUNT { (a)-[:V308R]->() } + COUNT { (a)<-[:V308S]-() } AS t,
     apoc.node.labels(a) = labels(a) AS l
RETURN count(*) AS nodes, sum(CASE WHEN d AND i AND o AND t AND l THEN 1 ELSE 0 END) AS agree$q$);
SELECT v308_try(q) AS unscoped FROM v333_agree;
SET plexaridb.tenant_id = 'ta';
SELECT v308_try(q) AS tenant_ta FROM v333_agree;
RESET plexaridb.tenant_id;
DROP TABLE v333_agree;

-- What the scope cannot hold is refused under every scope, as either role,
-- before it reads anything; each statement answers unscoped.
SELECT count(*) FROM pdb_cypher('CREATE PROCEDURE v333.proc() :: (x :: INTEGER)');
CREATE TABLE v333_refused (name text, q text);
INSERT INTO v333_refused VALUES
    ('apoc reader', 'RETURN apoc.meta.stats() AS m'),
    ('apoc reader of a relationship', 'MATCH (:V308A {i: 1})-[r:V308R]->() RETURN apoc.rel.type(r) AS t'),
    ('algorithm', 'CALL pdb.pagerank(0.85, 5) YIELD node_id RETURN count(node_id) AS c'),
    ('store read by id', 'CALL pdb_node_key(9308025, ''i'') YIELD pdb_node_key RETURN pdb_node_key AS v'),
    ('explicit vector search', 'CALL pdb.vector_search_cypher([1.0, 0.0, 0.0], 2) YIELD node_id RETURN node_id'),
    ('pg_catalog SQL text', 'CALL ts_stat(''SELECT to_tsvector(properties::text) FROM plexaridb.pdb_nodes'') YIELD word RETURN word'),
    ('pg_catalog query to XML', 'CALL query_to_xml(''SELECT properties FROM plexaridb.pdb_nodes'', true, false, '''') YIELD query_to_xml RETURN query_to_xml'),
    ('a setting', 'CALL set_config(''plexaridb.tenant_id'', ''tb'', true) YIELD set_config RETURN set_config'),
    ('pdb_sql text reading a catalog', 'MATCH (n:V308A) WHERE id(n) IN pdb_sql("SELECT pid::bigint FROM pg_catalog.pg_stat_activity") RETURN n.i AS i'),
    ('SQL text by CALL', 'CALL apoc.periodic.commit(''SELECT 1 WHERE false'', {}) YIELD updates RETURN updates'),
    ('SQL text in an expression', 'RETURN apoc.do.when(true, ''SELECT 1 AS x'', ''SELECT 2 AS x'', {}) AS v'),
    ('user procedure', 'CALL v333.proc() YIELD x RETURN x');
CREATE FUNCTION v333_try(scope text, q text, role text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    answer text;
BEGIN
    IF scope <> 'none' THEN
        PERFORM v308_scope(scope);
    END IF;
    IF role IS NOT NULL THEN
        EXECUTE format('SET LOCAL ROLE %I', role);
    END IF;
    BEGIN
        answer := 'ANSWERED ' || v308_rows(q)::text;
    EXCEPTION WHEN OTHERS THEN
        answer := SQLERRM;
    END;
    RESET ROLE;
    PERFORM v308_unscope();
    RETURN answer;
END $$;
CREATE TABLE v333_refusals AS
SELECT rf.name, sc.scope, ro.role, v333_try(sc.scope, rf.q, ro.role) AS r
FROM v333_refused rf,
     v308_scopes sc,
     (VALUES (NULL::text), ('v308_tenant')) ro(role);
SELECT rf.name, v333_try('none', rf.q) LIKE 'ANSWERED %' AS answers_unscoped,
       count(*) FILTER (WHERE x.r LIKE 'ANSWERED %') AS answered_scoped,
       count(*) AS runs,
       string_agg(DISTINCT x.r, ' | ' ORDER BY x.r) AS refusals
FROM v333_refused rf JOIN v333_refusals x ON x.name = rf.name
GROUP BY rf.name, rf.q ORDER BY rf.name COLLATE "C";

-- A pooled middleware role, granted SET on the scope settings, sets the
-- tenant for each request; a statement it runs cannot reach set_config to
-- change it.  Pinned in plexaridb_errors, which holds every GRANT ON
-- PARAMETER of the suite.

-- Under read-only allowed_operations a CALL of a non-built-in procedure is
-- refused by its plan class first; the name would resolve only in the
-- extension's schema.
SET plexaridb.allowed_operations = 'read';
SELECT v308_try('CALL ts_stat(''SELECT 1'') YIELD word RETURN word') AS read_only;
RESET plexaridb.allowed_operations;

-- The SQL-text functions refuse at entry under a scope, wherever the call
-- comes from (SQL, pdb_sql text, a pg_catalog function's text).
SET plexaridb.tenant_id = 'ta';
SELECT count(*) FROM apoc_periodic_commit('SELECT 1 WHERE false', '{}');
SELECT count(*) FROM apoc_do_when(true, 'SELECT 1 AS x', 'SELECT 2 AS x', '{}');
RESET plexaridb.tenant_id;

-- The jsonb checks read a row by any id: answered without a scope,
-- refused under one and under row security.
SELECT pdb_node_jsonb_check(9308025) AS node_check, pdb_edge_jsonb_check(9308125) AS edge_check;
SET plexaridb.allowed_labels = 'V308A';
SELECT pdb_node_jsonb_check(9308025);
RESET plexaridb.allowed_labels;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := false,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET ROLE v308_tenant;
SELECT pdb_edge_jsonb_check(9308125);
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;

SELECT count(*) FROM pdb_cypher('DROP PROCEDURE v333.proc');
DROP TABLE v333_refusals;
DROP FUNCTION v333_try(text, text, text);
DROP TABLE v333_refused;
DROP TABLE v333_results;
DROP TABLE v333_shapes;

-- Cleanup
DROP TABLE v308_writes;
DROP TABLE v308_targets;
DROP TABLE v308_results;
DROP TABLE v308_scopes;
DROP TABLE v308_shapes;
DROP FUNCTION v308_try(text);
DROP FUNCTION v308_write(text, text, text);
DROP FUNCTION v308_outside(text);
DROP FUNCTION v308_check(text, text, text, boolean);
DROP FUNCTION v308_fallbacks();
DROP FUNCTION v308_rows(text);
DROP FUNCTION v308_trim(text);
DROP FUNCTION v308_edge_visible(text, text, jsonb, boolean, boolean);
DROP FUNCTION v308_node_visible(text, text[], jsonb);
DROP FUNCTION v308_unscope();
DROP FUNCTION v308_scope(text);
DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 9308000 AND 9308099;
DELETE FROM pdb_edges WHERE edge_type LIKE 'V308%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V308%';
DROP OWNED BY v308_tenant;
DROP ROLE v308_tenant;

-- ---------------------------------------------------------------------
-- plexaridb.allowed_operations governs the functions an expression calls.
-- A bridged apoc.* call is resolved in the extension's schema and
-- classified before it runs: a write family needs its operation, SQL text
-- (apoc.periodic.*, apoc.do.*) needs every write, a VOLATILE function
-- off the reviewed read-only list needs every write, and pdb_sql() text
-- is held to the restricted session's policy (allowed_operations is a
-- scope setting).  Nested Cypher (apoc.cypher.*) is checked as a
-- statement.  Each statement runs rolled back; "wrote" compares the V325
-- rows before and after it, inside its transaction.
-- ---------------------------------------------------------------------
SET search_path = plexaridb, public;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9325001, 'V325T', ARRAY['V325T'], '{"i": 1, "l": [1]}'),
    (9325002, 'V325T', ARRAY['V325T'], '{"i": 2}'),
    (9325003, 'V325T', ARRAY['V325T'], '{"i": 3}');
INSERT INTO pdb_edges (from_node, to_node, edge_type, properties) VALUES
    (9325001, 9325002, 'V325R', '{}');
CREATE FUNCTION v325_digest() RETURNS text LANGUAGE sql AS $$
    SELECT md5(coalesce((SELECT string_agg(node_id || node_type || node_labels::text || properties::text,
                                           ',' ORDER BY node_id)
                           FROM pdb_nodes
                          WHERE node_type LIKE 'V325%'
                             OR EXISTS (SELECT 1 FROM unnest(node_labels) l WHERE l LIKE 'V325%')), '')
            || coalesce((SELECT string_agg(from_node || '>' || to_node || edge_type || properties::text,
                                           ',' ORDER BY from_node, to_node, edge_type)
                           FROM pdb_edges WHERE edge_type LIKE 'V325%'), ''))
$$;
CREATE FUNCTION v325_try(setting text, q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    before text := v325_digest();
    outcome text;
BEGIN
    PERFORM set_config('plexaridb.allowed_operations', setting, false);
    BEGIN
        PERFORM count(*) FROM pdb_cypher(q);
        outcome := CASE WHEN v325_digest() = before THEN 'ran, wrote nothing' ELSE 'ran, wrote' END;
        RAISE EXCEPTION 'v325 rollback';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM <> 'v325 rollback' THEN
            outcome := CASE WHEN SQLERRM LIKE '%not allowed%' THEN 'refused: ' || SQLERRM
                            ELSE 'failed: ' || SQLSTATE END;
        END IF;
    END;
    PERFORM set_config('plexaridb.allowed_operations', '', false);
    IF v325_digest() <> before THEN
        outcome := outcome || ' (and a write survived the rollback)';
    END IF;
    RETURN outcome;
END
$$;

-- Each write family under 'read', under its own operations, under others
-- and under 'write'.  apoc.merge.* sets its on-match properties, as a
-- MERGE's ON MATCH SET does, so it needs merge and set; a property rename
-- takes the old key away, so it needs set and remove; a label rename, like
-- the SQL-text functions, needs every write operation.
CREATE TEMP TABLE v325_fns (ord int, fn text, op text, other text, q text);
INSERT INTO v325_fns VALUES
    (1, 'create.node', 'read,create', 'read,set',
        $q$RETURN apoc.create.node(['V325W'], {i: 1}) IS NOT NULL AS x$q$),
    (2, 'create.relationship', 'read,create', 'read,merge',
        $q$MATCH (a:V325T {i: 1}), (b:V325T {i: 3}) RETURN apoc.create.relationship(a, 'V325Q', {}, b) IS NOT NULL AS x$q$),
    (3, 'create.setProperty', 'read,set', 'read,create',
        $q$MATCH (a:V325T {i: 1}) RETURN apoc.create.setProperty(a, 'touched', true) IS NOT NULL AS x$q$),
    (4, 'create.addLabels', 'read,set', 'read,remove',
        $q$MATCH (a:V325T {i: 1}) RETURN apoc.create.addLabels(a, ['V325L']) IS NOT NULL AS x$q$),
    (5, 'create.removeProperties', 'read,remove', 'read,set',
        $q$MATCH (a:V325T {i: 1}) RETURN apoc.create.removeProperties(a, ['i']) IS NOT NULL AS x$q$),
    (6, 'create.removeLabels', 'read,remove', 'read,delete',
        $q$MATCH (a:V325T {i: 1}) RETURN apoc.create.removeLabels(a, ['V325T']) IS NOT NULL AS x$q$),
    (7, 'merge.node', 'read,merge,set', 'read,merge',
        $q$RETURN apoc.merge.node(['V325W'], {i: 9}) IS NOT NULL AS x$q$),
    (8, 'nodes.delete', 'read,delete', 'read,remove',
        $q$MATCH (a:V325T {i: 3}) RETURN apoc.nodes.delete(a, 10) IS NOT NULL AS x$q$),
    (9, 'nodes.link', 'read,create', 'read,set',
        $q$MATCH (a:V325T) WITH collect(a) AS l RETURN apoc.nodes.link(l, 'V325K') IS NOT NULL AS x$q$),
    (10, 'atomic.add', 'read,set', 'read,create',
        $q$MATCH (a:V325T {i: 1}) RETURN apoc.atomic.add(a, 'i', 1) IS NOT NULL AS x$q$),
    (11, 'atomic.insert', 'read,set', 'read,create',
        $q$MATCH (a:V325T {i: 1}) RETURN apoc.atomic.insert(a, 'l', 0, 5) IS NOT NULL AS x$q$),
    (12, 'refactor.rename.nodeProperty', 'read,set,remove', 'read,set',
        $q$RETURN apoc.refactor.rename.nodeProperty('i', 'j') IS NOT NULL AS x$q$),
    (13, 'refactor.rename.label', 'read,create,merge,set,remove', 'read,set',
        $q$RETURN apoc.refactor.rename.label('V325T', 'V325U') IS NOT NULL AS x$q$),
    (14, 'periodic.iterate', 'read,create,merge,set,remove', 'read,create',
        $q$RETURN apoc.periodic.iterate('SELECT 1', 'SELECT 1', {}) IS NOT NULL AS x$q$),
    (15, 'do.when', 'read,create,merge,set,remove', 'read,set',
        $q$RETURN apoc.do.when(true, 'SELECT 1', '', {}) IS NOT NULL AS x$q$);
SELECT fn, v325_try('read', q) AS under_read,
       v325_try(op, q) AS under_its_operation,
       v325_try(other, q) AS under_another,
       v325_try('write', q) AS under_write,
       v325_try('', q) AS unrestricted
FROM v325_fns ORDER BY ord;

-- A refusal names what the function needs and what the setting lacks.
DO $$
DECLARE
    detail text;
BEGIN
    PERFORM set_config('plexaridb.allowed_operations', 'read,merge', true);
    PERFORM count(*) FROM pdb_cypher($q$RETURN apoc.merge.node(['V325W'], {i: 9}) IS NOT NULL AS x$q$);
    RAISE NOTICE 'not refused';
EXCEPTION WHEN insufficient_privilege THEN
    GET STACKED DIAGNOSTICS detail = PG_EXCEPTION_DETAIL;
    RAISE NOTICE '%: %', SQLERRM, detail;
END $$;
RESET plexaridb.allowed_operations;

-- Every position an expression takes, under 'read' (and, for SET's
-- right-hand side, under the clause's own operations).  A projection
-- nothing reads, or a sort key over one row, is not evaluated at all, so
-- each shape reads what it computes.
SELECT v325_try('read', $q$UNWIND [1] AS k WITH k, apoc.create.node(['V325W'], {}) AS n RETURN k, n IS NOT NULL AS made$q$) AS in_with,
       v325_try('read', $q$UNWIND [1] AS k WITH k WHERE apoc.create.node(['V325W'], {}) IS NOT NULL RETURN k$q$) AS in_where,
       v325_try('read', $q$UNWIND [1, 2] AS k RETURN k ORDER BY apoc.create.node(['V325W'], {k: k}) IS NULL$q$) AS in_order_by,
       v325_try('read,set', $q$MATCH (a:V325T {i: 1}) SET a.n = apoc.create.node(['V325W'], {}) IS NOT NULL RETURN 1 AS x$q$) AS in_set_rhs,
       v325_try('read,merge,set', $q$MERGE (a:V325T {i: 1}) ON MATCH SET a.n = apoc.create.node(['V325W'], {}) IS NOT NULL RETURN 1 AS x$q$) AS in_merge_set;
SELECT v325_try('read', $q$RETURN CASE WHEN true THEN apoc.create.node(['V325W'], {}) END IS NOT NULL AS x$q$) AS in_case,
       v325_try('read', $q$WHEN true THEN { RETURN apoc.create.node(['V325W'], {}) IS NOT NULL AS x } ELSE { RETURN false AS x } END$q$) AS in_when_arm,
       v325_try('read', $q$MATCH (a:V325T {i: 1}) RETURN COLLECT { UNWIND [1] AS k RETURN apoc.create.node(['V325W'], {}) IS NOT NULL } AS l$q$) AS in_collect_body,
       v325_try('read', $q$MATCH (a:V325T) WHERE EXISTS { MATCH (a)-[:V325R]->(b) WHERE apoc.create.node(['V325W'], {}) IS NOT NULL } RETURN a.i AS i$q$) AS in_exists_body,
       v325_try('read', $q$RETURN [k IN [1, 2] | apoc.create.node(['V325W'], {i: k}) IS NOT NULL] AS l$q$) AS in_comprehension,
       v325_try('read', $q$RETURN reduce(s = 0, k IN [1] | s + size(keys(apoc.create.node(['V325W'], {})))) AS r$q$) AS in_reduce;

-- The functions that write nothing still answer under 'read': a VOLATILE
-- one on the reviewed list, a reviewed C one, a non-volatile one, and
-- Cypher run through apoc.cypher.*, whose statement is checked itself.
SELECT v325_try('read', $q$RETURN size(apoc.create.uuid()) AS n$q$) AS uuid,
       v325_try('read', $q$RETURN size(apoc.coll.shuffle([1, 2, 3])) AS n$q$) AS shuffle,
       v325_try('read', $q$RETURN apoc.map.fromPairs([['a', 1]]) AS m$q$) AS from_pairs,
       v325_try('read', $q$RETURN apoc.coll.flatten([[1], [2]]) AS l$q$) AS flatten,
       v325_try('read', $q$RETURN apoc.cypher.runFirstColumnSingle('MATCH (n:V325T) RETURN count(n)', {}) AS c$q$) AS nested_read,
       v325_try('read', $q$RETURN apoc.cypher.runFirstColumnSingle('CREATE (n:V325W) RETURN n', {}) AS c$q$) AS nested_write;
-- apoc.cypher.runMany answers no row for a statement that fails, but a
-- refusal ends the call as itself (42501) and writes nothing, from SQL
-- and through the bridge.
BEGIN;
SET LOCAL plexaridb.allowed_operations = 'read';
SAVEPOINT v325_runmany;
\set VERBOSITY sqlstate
SELECT count(*) AS runmany_rows_under_read FROM apoc_cypher_runmany('CREATE (:V325W);', '{}'::jsonb);
\set VERBOSITY default
ROLLBACK TO SAVEPOINT v325_runmany;
SELECT count(*) AS written_under_read FROM pdb_nodes WHERE node_labels && ARRAY['V325W'];
ROLLBACK;
BEGIN;
SELECT count(*) AS runmany_rows_unrestricted FROM apoc_cypher_runmany('CREATE (:V325W);', '{}'::jsonb);
SELECT count(*) AS written_unrestricted FROM pdb_nodes WHERE node_labels && ARRAY['V325W'];
ROLLBACK;
SELECT v325_try('read', $q$RETURN apoc.cypher.runMany('CREATE (:V325W);', {}) AS r$q$) AS runmany_under_read;

-- A function the policy does not list is classified by its catalog row:
-- a VOLATILE one needs every write, a STABLE one reads.  Only the
-- extension's schema is searched, so an apoc_* function elsewhere on the
-- search path is no function of Cypher's.
CREATE FUNCTION plexaridb.apoc_v325_volatile() RETURNS int VOLATILE LANGUAGE sql AS 'SELECT 1';
CREATE FUNCTION plexaridb.apoc_v325_stable() RETURNS int STABLE LANGUAGE sql AS 'SELECT 1';
CREATE FUNCTION public.apoc_v325_shadow() RETURNS int VOLATILE LANGUAGE sql AS $$
    INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9325099, 'V325W', ARRAY['V325W'], '{}');
    SELECT 1
$$;
SELECT v325_try('read', 'RETURN apoc.v325.volatile() AS x') AS unlisted_volatile_under_read,
       v325_try('write', 'RETURN apoc.v325.volatile() AS x') AS unlisted_volatile_under_write,
       v325_try('read', 'RETURN apoc.v325.stable() AS x') AS unlisted_stable_under_read,
       v325_try('', 'RETURN apoc.v325.shadow() AS x') AS outside_the_schema;
-- A name that is no identifier never reaches SQL.
SELECT v325_try('', 'RETURN apoc.`text`.join([''a''], ''-'') AS t') AS backticked_segment,
       v325_try('', $q$RETURN apoc.`create.node(['V325W'], {})) --`.x() AS t$q$) AS sql_in_a_segment;

-- pdb_sql() text runs as SQL, held to the restricted session's policy:
-- pdb_nodes, an extension's table no row security confines here, is
-- refused under any allowed_operations; a constant id runs and writes
-- nothing.
SELECT v325_try('read', $q$MATCH (n:V325T) WHERE id(n) IN pdb_sql("SELECT node_id FROM plexaridb.pdb_nodes WHERE node_type = 'V325T'") RETURN n.i AS i$q$) AS scan_under_read,
       v325_try('read,create,merge,set', $q$MATCH (n:V325T) WHERE id(n) IN pdb_sql("SELECT node_id FROM plexaridb.pdb_nodes WHERE node_type = 'V325T'") RETURN n.i AS i$q$) AS scan_without_remove,
       v325_try('write', $q$MATCH (n:V325T) WHERE id(n) IN pdb_sql("SELECT node_id FROM plexaridb.pdb_nodes WHERE node_type = 'V325T'") RETURN n.i AS i$q$) AS scan_under_write,
       v325_try('read', $q$MATCH (a:V325T)-[:V325R]->(b) WHERE id(b) IN pdb_sql("SELECT 9325002::bigint") RETURN b.i AS i$q$) AS expand_under_read;

-- A user-defined function's body is an expression: its calls are checked.
-- Registering one needs INSERT on pdb_cypher_udfs, which a tenant role
-- does not hold.
SELECT pdb_register_cypher_function('v325.mk', $b$apoc.create.node(['V325W'], {}) IS NOT NULL$b$, 0, 'probe') IS NOT NULL AS registered;
SELECT v325_try('read', 'RETURN v325.mk() AS x') AS udf_under_read,
       v325_try('', 'RETURN v325.mk() AS x') AS udf_unrestricted;
SET client_min_messages = warning;
DROP ROLE IF EXISTS v325_tenant;
RESET client_min_messages;
CREATE ROLE v325_tenant;
SELECT pdb_grant_tenant_access('v325_tenant') IS NOT NULL AS tenant_granted;
SELECT has_table_privilege('v325_tenant', 'plexaridb.pdb_cypher_udfs', 'INSERT') AS tenant_may_insert_udf,
       has_table_privilege('v325_tenant', 'plexaridb.pdb_cypher_udfs', 'UPDATE') AS tenant_may_update_udf;
SET ROLE v325_tenant;
DO $$
BEGIN
    PERFORM plexaridb.pdb_register_cypher_function('v325.t', 'apoc.create.node([''V325W''], {})', 0, 'tenant');
    RAISE NOTICE 'tenant registered a function';
EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'tenant refused: %', SQLERRM;
END $$;
RESET ROLE;

-- Cleanup
SELECT pdb_drop_cypher_function('v325.mk') IS NOT NULL AS dropped;
DROP FUNCTION plexaridb.apoc_v325_volatile();
DROP FUNCTION plexaridb.apoc_v325_stable();
DROP FUNCTION public.apoc_v325_shadow();
DROP FUNCTION v325_try(text, text);
DROP FUNCTION v325_digest();
DELETE FROM pdb_edges WHERE edge_type LIKE 'V325%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V325%';
DROP OWNED BY v325_tenant;
DROP ROLE v325_tenant;
RESET search_path;

-- ============================================================================
-- A value's system ids are the tables' ids: no setting renumbers them.
-- There is no node-id offset setting, and the reserved plexaridb. prefix
-- refuses one (PostgreSQL 15+; on 14 a SET makes a placeholder, which
-- nothing reads).  A decoy node sits at each test node's id plus 1000000,
-- and a decoy relationship at the test relationship's id less 1000000 --
-- where a read that renumbered an id would land.  Every shape that reads a
-- value's id answers the test row's own, the writes included, and nothing
-- of a decoy comes back.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (9317101, 'W317A', ARRAY['W317A'], '{"i": 1}'),
 (9317102, 'W317A', ARRAY['W317A'], '{"i": 2}'),
 (9317103, 'W317B', ARRAY['W317B'], '{"i": 3}'),
 (10317101, 'W317Z', ARRAY['W317Z'], '{"i": 99}'),
 (10317102, 'W317Z', ARRAY['W317Z'], '{"i": 98}'),
 (8317801, 'W317E', ARRAY['W317E'], '{"i": 55}'),
 (8317802, 'W317E', ARRAY['W317E'], '{"i": 56}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (9317201, 9317101, 9317102, 'W317R'),
 (9317202, 9317102, 9317103, 'W317R'),
 (9317203, 10317101, 10317102, 'W317R'),
 (8317201, 8317801, 8317802, 'W317X');
SELECT public.test_store_build() IS NOT NULL AS w317_built;
RESET client_min_messages;
CREATE FUNCTION pg_temp.w317_try_set(p_name text, p_value text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config(p_name, p_value, true);
    RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE;
END $$;
SELECT pg_temp.w317_try_set('plexaridb.swizzle_node_offset', '1000')
       = CASE WHEN current_setting('server_version_num')::int >= 150000
              THEN '42602' ELSE 'ok' END AS w317_offset_refused;
CREATE FUNCTION pg_temp.w317(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT coalesce(string_agg(x::text, ' ' ORDER BY x::text), '-') INTO r FROM pdb_cypher(q) x;
    RETURN r;
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
END $$;
CREATE TEMP TABLE w317_case (n int, shape text, q text);
INSERT INTO w317_case VALUES
 (1, 'startNode', $c$MATCH ()-[r:W317R]->() WHERE id(r) = 9317201 RETURN startNode(r) AS s$c$),
 (2, 'endNode', $c$MATCH ()-[r:W317R]->() WHERE id(r) = 9317201 RETURN endNode(r).i AS e$c$),
 (3, 'id(startNode)', $c$MATCH ()-[r:W317R]->() WHERE id(r) = 9317201 RETURN id(startNode(r)) AS s$c$),
 (4, 'shortestPath(a, b)', $c$MATCH (a:W317A {i: 1}), (b:W317B) RETURN shortestPath(a, b) AS p$c$),
 (5, 'apoc bridge', $c$MATCH (a:W317A {i: 2}) RETURN apoc.node.labels(a) AS l$c$),
 (6, 'apoc inline', $c$RETURN apoc.text.join(['x', 'y'], '-') AS t$c$),
 (7, 'two hops, backfilled', $c$MATCH (a:W317A {i: 1})-[:W317R]->(b)-[:W317R]->(c) RETURN b.i AS b, labels(b) AS l, id(b) AS id, c.i AS c$c$),
 (8, 'var-length then hop', $c$MATCH (a:W317A {i: 1})-[:W317R*1..1]->(b)-[:W317R]->(c) RETURN b.i AS b, labels(b) AS l, c.i AS c$c$),
 (9, 'relationship _id', $c$MATCH ()-[r]->() WHERE r._id = 9317201 RETURN type(r) AS t$c$),
 (10, 'relationship _id, endpoint', $c$MATCH (a)-[r:W317R|W317X]->(b) WHERE r._id = 9317201 RETURN type(r) AS t, b.i AS b$c$),
 (11, 'unlabelled id lookup', $c$MATCH (a) WHERE id(a) = 9317101 RETURN a.i AS i$c$),
 (12, 'id lookup by a bound variable', $c$WITH 9317102 AS x MATCH (b) WHERE id(b) = x RETURN b.i AS i$c$),
 (13, 'SET by a pattern, its id', $c$MATCH (a:W317A {i: 1}) SET a.w317 = true RETURN id(a) AS id$c$),
 (14, 'edge to a bound node', $c$MATCH (a:W317A {i: 2}), (b:W317B) CREATE (a)-[r:W317N]->(b) RETURN id(startNode(r)) AS s, id(endNode(r)) AS e$c$);
CREATE TEMP TABLE w317_run (n int, answer text);
INSERT INTO w317_run SELECT n, pg_temp.w317(q) FROM w317_case;
SELECT c.n, c.shape, r.answer
  FROM w317_case c JOIN w317_run r ON r.n = c.n
 ORDER BY c.n;
-- The write reached its own node and no other; the edge joins the bound ends.
SELECT node_id AS w317_written
  FROM pdb_nodes WHERE properties ? 'w317' ORDER BY node_id;
SELECT from_node AS w317_edge_from, to_node AS w317_edge_to
  FROM pdb_edges WHERE edge_type = 'W317N';
SELECT bool_or(answer ~ 'W317Z|W317X|W317E|"i": (99|98|55|56)|10317|8317') AS w317_decoy_returned
  FROM w317_run;
DROP TABLE w317_case, w317_run;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W317R', 'W317X', 'W317N');
DELETE FROM pdb_nodes WHERE node_type LIKE 'W317%';
SELECT public.test_store_build() IS NOT NULL AS w317_cleanup_rebuild;
RESET client_min_messages;

-- ====================================================================
-- A tenant executes exactly what PUBLIC may: pdb_grant_tenant_access
-- grants no function.  The functions that run their caller's SQL text,
-- send it to another server, or call one that does are withheld from
-- PUBLIC, so from every tenant -- directly and through a Cypher CALL, with
-- allowed_operations unset -- while the owner keeps them.  A function an
-- operator revokes from PUBLIC after a tenant was granted binds that
-- tenant at once, and a grant to a role gives it back to that role alone.
-- pdb_test_w334 / pdb_test_w334b are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w334;
DROP ROLE IF EXISTS pdb_test_w334b;
RESET client_min_messages;
CREATE ROLE pdb_test_w334;
CREATE ROLE pdb_test_w334b;
SELECT pdb_grant_tenant_access('pdb_test_w334') IS NOT NULL AS granted;
SELECT pdb_grant_tenant_access('pdb_test_w334b') IS NOT NULL AS granted_b;
-- The withheld signatures; scripts/check-sql-text-runners.sh holds this
-- list equal to its own.
CREATE TEMP TABLE w334_withheld AS
SELECT unnest(ARRAY[
-- withheld from PUBLIC: begin
    'apoc_do_case(jsonb, text, jsonb)',
    'apoc_do_when(boolean, text, text, jsonb)',
    'apoc_periodic_commit(text, jsonb)',
    'apoc_periodic_iterate(text, text, jsonb)',
    'pdb_approx_count_distinct(text)',
    'pdb_approx_percentile(text, text, double precision)',
    'pdb_approx_top_k(text, text, integer)',
    'pdb_bulk_execute(text[])',
    'pdb_bulk_execute_text(text, text)',
    'pdb_call_in_transactions(text, jsonb[], integer, jsonb)',
    'pdb_create_graph_view(text, text, interval, boolean)',
    'pdb_define_function(text, text[], text, text, text)',
    'pdb_delete_nodes_limited(text, jsonb, integer, boolean, text)',
    'pdb_downsample_lttb(text, text, text, integer)',
    'pdb_downsample_minmax(text, text, text, integer)',
    'pdb_explain_analyze_query(text)',
    'pdb_explain_columns(text)',
    'pdb_explain_json(text)',
    'pdb_explain_log_query(text, text)',
    'pdb_explain_query(text)',
    'pdb_explain_readable(text)',
    'pdb_explain_warnings(text)',
    'pdb_export_csv(text, text, text, boolean)',
    'pdb_federated_import(text, text, text)',
    'pdb_federated_query(text, text)',
    'pdb_gds_demo(jsonb)',
    'pdb_gds_graph_project(text, jsonb, jsonb, jsonb)',
    'pdb_graph_bulk_load(text, text, text, text, boolean)',
    'pdb_graph_project(text, jsonb)',
    'pdb_histogram(text, text, integer)',
    'pdb_import_edges_from_query(text, text, text, text)',
    'pdb_import_nodes_from_query(text, text, text)',
    'pdb_large_graph_demo(jsonb)',
    'pdb_load_csv_batched(text, text, jsonb, integer, jsonb)',
    'pdb_mandatory_match(text)',
    'pdb_paginate(text, integer, integer)',
    'pdb_paginate_cursor(text, text, text, integer, text)',
    'pdb_plan_bottleneck(text)',
    'pdb_plan_columns(text)',
    'pdb_plan_details(text)',
    'pdb_plan_index_usage(text)',
    'pdb_plan_with_percentages(text)',
    'pdb_profile_query(text)',
    'pdb_query_columns(text)',
    'pdb_query_cost(text)',
    'pdb_query_estimate(text)',
    'pdb_query_explain(text, boolean)',
    'pdb_query_indexes_used(text)',
    'pdb_query_profile(text)',
    'pdb_rename_property(text, text, text, text, text)',
    'pdb_sort_with_nulls(text, text, text, text)',
    'pdb_stats_summary(text, text)',
    'pdb_write_with_stats(text)'
-- withheld from PUBLIC: end
]::regprocedure[]) AS fn;
SELECT count(*) AS withheld,
       count(*) FILTER (WHERE has_function_privilege('public', fn, 'EXECUTE')) AS public_may,
       count(*) FILTER (WHERE has_function_privilege('pdb_test_w334', fn, 'EXECUTE')) AS tenant_may,
       count(*) FILTER (WHERE has_function_privilege(current_user, fn, 'EXECUTE')) AS owner_may
  FROM w334_withheld;
-- a tenant executes what PUBLIC may, nothing more (the edge-type
-- registration a writer needs aside)
SELECT p.oid::regprocedure AS tenant_differs_from_public
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace
   AND has_function_privilege('pdb_test_w334', p.oid, 'EXECUTE')
       <> has_function_privilege('public', p.oid, 'EXECUTE')
   AND p.oid <> 'plexaridb._pdb_edge_type_register(text)'::regprocedure
 ORDER BY 1;
-- refused to the tenant: a runner called directly
SET ROLE pdb_test_w334;
\set VERBOSITY terse
SELECT count(*) FROM apoc_periodic_iterate('SELECT 1', 'SELECT 1', '{}');
SELECT pdb_explain_query('SELECT 1');
-- through Cypher the tenant is a restricted session (its SET ROLE is the
-- identity arm, and row security the row-security arm), so a SQL-text
-- runner is refused as restricted, by the CALL and in an expression alike
SELECT count(*) FROM pdb_cypher($q$CALL apoc.periodic.iterate('SELECT 1', 'SELECT 1', {})$q$);
SELECT count(*) FROM pdb_cypher($q$RETURN apoc.periodic.iterate('SELECT 1', 'SELECT 1', {}) IS NOT NULL AS x$q$);
RESET ROLE;
-- and the refusal does not rest on the catalog grant: with SELECT on both
-- bodies catalogs the restricted session still refuses the runner, and the
-- restricted route never reads the catalogs (so a tenant's admitted apoc
-- function is not broken by a permission error there)
GRANT SELECT ON pdb_user_procedures, pdb_cypher_udfs TO pdb_test_w334;
SET ROLE pdb_test_w334;
SELECT count(*) FROM pdb_cypher($q$CALL apoc.periodic.iterate('SELECT 1', 'SELECT 1', {})$q$);
SELECT count(*) FROM pdb_cypher($q$RETURN apoc.periodic.iterate('SELECT 1', 'SELECT 1', {}) IS NOT NULL AS x$q$);
\set VERBOSITY default
RESET ROLE;
REVOKE SELECT ON pdb_user_procedures, pdb_cypher_udfs FROM pdb_test_w334;
SET ROLE pdb_test_w334;
-- the Cypher entry point and an algorithm still run for it
SELECT r->>'x' AS w334_cypher FROM pdb_cypher('RETURN 1 AS x') r;
SELECT count(*) AS w334_pagerank FROM pdb_pagerank(0.85, 2, 1);
RESET ROLE;
SELECT count(*) AS w334_owner_pagerank, (SELECT count(*) FROM pdb_nodes) AS w334_owner_nodes FROM pdb_pagerank(0.85, 2, 1);
-- the owner keeps the runners
SELECT count(*) >= 1 AS owner_explains FROM pdb_explain_query('SELECT 1');
-- forbidding an algorithm for one tenant: revoke it from PUBLIC (after the
-- tenants were granted), then grant it to the roles that keep it
REVOKE EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) TO pdb_test_w334b;
SET ROLE pdb_test_w334;
\set VERBOSITY terse
SELECT count(*) FROM pdb_pagerank(0.85, 2, 1);
\set VERBOSITY default
RESET ROLE;
SET ROLE pdb_test_w334b;
SELECT count(*) AS w334b_pagerank FROM pdb_pagerank(0.85, 2, 1);
RESET ROLE;
-- Cleanup (scoped)
GRANT EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) TO PUBLIC;
DROP TABLE w334_withheld;
DROP OWNED BY pdb_test_w334;
DROP OWNED BY pdb_test_w334b;
DROP ROLE pdb_test_w334;
DROP ROLE pdb_test_w334b;

-- ====================================================================
-- A node written under plexaridb.tenant_id is the tenant's, on every
-- path.  Under tenant T an insert without tenant_id is stamped T, T is
-- kept, any other value is refused; only T's nodes can be updated (a
-- dropped tenant_id comes back as T) or deleted.  One BEFORE ROW trigger
-- on pdb_nodes does it, and fires first; the store refuses a node or a
-- relationship payload that reaches it under T without T's tag (the
-- trigger disabled).  The owner's bulk tools refuse to run under a tenant.
-- V327 labels, the 9327xxx ids and pdb_test_w327 are this section's own.
-- ====================================================================
-- The trigger exists, is enabled, and is the first BEFORE ROW trigger by name.
SELECT tgname, tgenabled
  FROM pg_trigger
 WHERE tgrelid = 'plexaridb.pdb_nodes'::regclass AND tgname = 'aa_pdb_node_tenant_guard';
SELECT (array_agg(tgname ORDER BY tgname COLLATE "C"))[1] AS first_before_row_trigger
  FROM pg_trigger
 WHERE tgrelid = 'plexaridb.pdb_nodes'::regclass AND NOT tgisinternal
   AND tgtype & 1 = 1 AND tgtype & 2 = 2;
-- Setup, written unscoped: a node of tenant v327b, an untagged node, a
-- source table, and a projection over both nodes.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327001, 'V327N', ARRAY['V327N'], '{"i": 1, "tenant_id": "v327b"}'),
    (9327002, 'V327N', ARRAY['V327N'], '{"i": 2}');
CREATE TABLE public.v327_src (id int PRIMARY KEY);
SELECT pdb_mem_project('v327_proj', '{"node_types": "V327N"}'::jsonb) IS NOT NULL AS projected;

-- Without row security, as the owner, under tenant v327a (one statement
-- at a time: a refused one rolls back alone)
SET plexaridb.tenant_id = 'v327a';
\set VERBOSITY terse
-- Cypher CREATE: stamped, and the bound row shows it
SELECT r->'n'->>'tenant_id' AS created_tenant FROM pdb_cypher('CREATE (n:V327N {i: 10}) RETURN n') r;
SELECT r->>'t' AS kept FROM pdb_cypher($q$CREATE (n:V327N {i: 11, tenant_id: 'v327a'}) RETURN n.tenant_id AS t$q$) r;
SELECT * FROM pdb_cypher($q$CREATE (n:V327N {i: 12, tenant_id: 'v327b'}) RETURN n$q$);
SELECT * FROM pdb_cypher($q$CREATE (n:V327N {i: 13, tenant_id: 5}) RETURN n$q$);
-- MERGE: creates once, stamped, and finds it the second time
SELECT r->>'t' AS merged FROM pdb_cypher($q$MERGE (n:V327M {k: 1}) RETURN n.tenant_id AS t$q$) r;
SELECT r->>'c' AS merged_again FROM pdb_cypher($q$MERGE (n:V327M {k: 1}) RETURN count(n) AS c$q$) r;
-- a MATCH count reads back what the tenant wrote
SELECT r->>'c' AS readable FROM pdb_cypher('MATCH (n:V327N) RETURN count(n) AS c') r;
-- SET and REMOVE: another tenant refused, a dropped tag comes back
SELECT * FROM pdb_cypher($q$MATCH (n:V327N {i: 10}) SET n.tenant_id = 'v327b' RETURN n$q$);
SELECT r->>'t' AS after_remove FROM pdb_cypher('MATCH (n:V327N {i: 10}) REMOVE n.tenant_id RETURN n.tenant_id AS t') r;
SELECT r->>'t' AS after_replace FROM pdb_cypher('MATCH (n:V327N {i: 10}) SET n = {i: 10, j: 1} RETURN n.tenant_id AS t') r;
-- SQL paths (what REST runs): another tenant's or an untagged
-- node cannot be updated or deleted; JSON null and non-objects are refused
UPDATE pdb_nodes SET properties = properties || '{"x": 1}' WHERE node_id = 9327001;
UPDATE pdb_nodes SET properties = properties || '{"x": 1}' WHERE node_id = 9327002;
DELETE FROM pdb_nodes WHERE node_id = 9327001;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327010, 'V327N', ARRAY['V327N'], '{"tenant_id": null}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327011, 'V327N', ARRAY['V327N'], '[1, 2]');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327012, 'V327N', ARRAY['V327N'], '{"i": 20}');
SELECT properties->>'tenant_id' AS sql_insert_stamped FROM pdb_nodes WHERE node_id = 9327012;
-- the SQL helper, and its existing-id path on another tenant's node
SELECT pdb_create_node(9327013, 'V327N', '{"i": 21}'::jsonb);
SELECT properties->>'tenant_id' AS helper_stamped FROM pdb_nodes WHERE node_id = 9327013;
SELECT pdb_create_node(9327001, 'V327N', '{"i": 1}'::jsonb);
-- APOC's SQL writer (through Cypher it is refused under a scope)
SELECT node->>'tenant_id' AS apoc_stamped FROM apoc_create_node('["V327N"]'::jsonb, '{"i": 30}'::jsonb);
-- batch import: a new node stamped; its upsert onto another tenant's node refused
SELECT pdb_batch_create_nodes(ARRAY[9327040]::bigint[], ARRAY['V327N'], ARRAY['{"i": 60}'::jsonb]) AS batch_created;
SELECT properties->>'tenant_id' AS batch_stamped FROM pdb_nodes WHERE node_id = 9327040;
SELECT pdb_batch_create_nodes(ARRAY[9327001]::bigint[], ARRAY['V327N'], ARRAY['{"i": 61}'::jsonb]);
-- SET to null keeps the tag, as REMOVE does
SELECT r->>'t' AS after_set_null FROM pdb_cypher('MATCH (n:V327N {i: 11}) SET n.tenant_id = null RETURN n.tenant_id AS t') r;
-- Cypher DELETE: the tenant's own node goes; another tenant's is not
-- seen, so it stays (read back below)
SELECT r->>'c' AS own_deleted FROM pdb_cypher('MATCH (n:V327N {i: 30}) DETACH DELETE n RETURN count(*) AS c') r;
SELECT r->>'c' AS other_deleted FROM pdb_cypher('MATCH (n) WHERE id(n) = 9327001 DETACH DELETE n RETURN count(*) AS c') r;
-- node ids are global: an insert under another tenant's node id is refused
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327001, 'V327N', ARRAY['V327N'], '{"i": 3}');
-- the owner's tools refuse
SELECT pdb_node_props_write(9327012, '{"i": 20}'::jsonb);
INSERT INTO pdb_nodes_staging (node_id, node_type) VALUES (9327050, 'V327N');
SELECT pdb_mapped_graph_sync_nodes('v327g', 'public', 'v327_src');
SELECT * FROM pdb_mapped_graph_create('v327g', 'public.v327_src', ARRAY['id']);
-- an algorithm's write-back over a projection holding other tenants' nodes
SELECT pdb_pagerank_write('v327_proj', 'v327_rank');
\set VERBOSITY default
RESET plexaridb.tenant_id;
-- what the tenant wrote, read back unscoped
SELECT properties->>'i' AS i, properties->>'tenant_id' AS tenant
  FROM pdb_nodes WHERE node_type IN ('V327N', 'V327M') ORDER BY node_id;

-- The store's backstop: with the trigger disabled, an untagged node under
-- the tenant is refused by the store, and so is a relationship payload
-- that names another tenant
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER aa_pdb_node_tenant_guard;
SET LOCAL plexaridb.tenant_id = 'v327a';
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327020, 'V327N', ARRAY['V327N'], '{"i": 40}');
\set VERBOSITY default
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER aa_pdb_node_tenant_guard;
SET LOCAL plexaridb.tenant_id = 'v327a';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327021, 'V327N', ARRAY['V327N'], '{"i": 41, "tenant_id": "v327a"}'),
    (9327022, 'V327N', ARRAY['V327N'], '{"i": 42, "tenant_id": "v327a"}');
SELECT count(*) AS tagged_written FROM pdb_nodes WHERE node_id IN (9327021, 9327022);
-- a relationship's properties may carry no tag, but not another tenant's
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9327101, 9327021, 9327022, 'V327R', '{"w": 1}');
\set VERBOSITY terse
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9327102, 9327021, 9327022, 'V327R', '{"w": 1, "tenant_id": "v327b"}');
\set VERBOSITY default
ROLLBACK;

-- and in replica mode, which skips ordinary triggers
BEGIN;
SET LOCAL session_replication_role = replica;
SET LOCAL plexaridb.tenant_id = 'v327a';
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327023, 'V327N', ARRAY['V327N'], '{"i": 43}');
\set VERBOSITY default
ROLLBACK;
-- Unscoped: unchanged
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327030, 'V327N', ARRAY['V327N'], '{"i": 50}');
SELECT properties AS unscoped_untouched FROM pdb_nodes WHERE node_id = 9327030;

-- A tenant role without row security: the same guard
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w327;
RESET client_min_messages;
CREATE ROLE pdb_test_w327;
SELECT pdb_grant_tenant_access('pdb_test_w327') IS NOT NULL AS granted;
SET plexaridb.tenant_id = 'v327r';
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_w327;
SELECT r->>'t' AS role_cypher_stamped FROM pdb_cypher('CREATE (n:V327N {i: 72}) RETURN n.tenant_id AS t') r;
\set VERBOSITY terse
UPDATE pdb_nodes SET properties = properties || '{"x": 1}' WHERE node_id = 9327001;
DELETE FROM pdb_nodes WHERE node_id = 9327002;
\set VERBOSITY default
RESET ROLE;

-- With row security: an untagged write is stamped before the policies'
-- WITH CHECK runs, so it passes; another tenant's tag is refused.
-- As the owner (row security does not apply) and as the tenant role.
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SELECT r->>'t' AS owner_rls_stamped FROM pdb_cypher('CREATE (n:V327N {i: 73}) RETURN n.tenant_id AS t') r;
\set VERBOSITY terse
DELETE FROM pdb_nodes WHERE node_id = 9327001;
\set VERBOSITY default
SET ROLE pdb_test_w327;
SELECT r->>'t' AS rls_cypher_stamped FROM pdb_cypher('CREATE (n:V327N {i: 70}) RETURN n.tenant_id AS t') r;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9327060, 'V327N', ARRAY['V327N'], '{"i": 71}');
SELECT count(*) AS rls_readable FROM pdb_nodes WHERE node_type = 'V327N';
\set VERBOSITY terse
SELECT * FROM pdb_cypher($q$MATCH (n:V327N {i: 70}) SET n.tenant_id = 'v327a' RETURN n$q$);
\set VERBOSITY default
RESET ROLE;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;
SELECT properties->>'i' AS i, properties->>'tenant_id' AS tenant
  FROM pdb_nodes WHERE node_type = 'V327N' AND properties->>'tenant_id' = 'v327r'
 ORDER BY 1;

-- Cleanup (scoped)
SELECT pdb_mem_project_drop('v327_proj') IS NOT NULL AS dropped;
DROP TABLE public.v327_src;
DROP OWNED BY pdb_test_w327;
DROP ROLE pdb_test_w327;
DELETE FROM pdb_nodes WHERE node_type IN ('V327N', 'V327M');

-- ---------------------------------------------------------------------
-- The row-security policies read the list settings through the engine's
-- own parsers (pdb_scope_names, pdb_scope_operations).  A
-- value means under row security what it means to the engine: a label or
-- type list is split on commas and trimmed, an empty entry raises, and an
-- operations list is read case- and separator-insensitively, so a
-- read-only list blocks SQL writes in any spelling.  V329* rows, tenant
-- t329 and role v329_tenant are this section's own.
-- ---------------------------------------------------------------------
SET search_path = plexaridb, public;
CREATE FUNCTION pg_temp.v329_try(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE q INTO r;
    RETURN coalesce(r, 'null');
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
END $$;

-- the parsers themselves
SELECT v, pg_temp.v329_try(format('SELECT pdb_scope_names(%L, %L)::text', 'plexaridb.allowed_labels', v)) AS names
FROM unnest(ARRAY[NULL, '', 'A,B', ' A , B', 'A,', ',', ' ', 'A,,B', 'a,b', '"A","B"']) AS v;
SELECT v, pg_temp.v329_try(format('SELECT pdb_scope_operations(%L, %L)::text', 'plexaridb.allowed_operations', v)) AS granted
FROM unnest(ARRAY[NULL, '', 'read', 'READ', 'read ', 'read;', 'read,read', 'create', 'read;create',
                  'read write', 'all', 'bogus', ' ']) AS v;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9329001, 'V329A', ARRAY['V329A'], '{"tenant_id": "t329"}'),
    (9329002, 'V329B', ARRAY['V329B'], '{"tenant_id": "t329"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9329101, 9329001, 9329002, 'V329R', '{"tenant_id": "t329"}'),
    (9329102, 9329002, 9329001, 'V329S', '{"tenant_id": "t329"}');
SET client_min_messages = warning;
DROP ROLE IF EXISTS v329_tenant;
SELECT pdb_enable_rls(enforce_labels := true, enforce_edge_types := true,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
CREATE ROLE v329_tenant;
SELECT pdb_grant_tenant_access('v329_tenant') IS NOT NULL AS tenant_granted;

-- Engine and row security on the same rows, for each value of a list
-- setting: the same rows, or both raise.  The rows pass the tenant policy
-- (and, for relationships, their endpoints the label policy), so the label
-- (or type) policy is the one deciding.
CREATE FUNCTION pg_temp.v329_parity(setting text, v text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    eng text;
    rls text;
    q_engine text := CASE setting
        WHEN 'plexaridb.allowed_labels' THEN
            $q$SELECT string_agg(l, ',' ORDER BY l) FROM (SELECT r->>'l' AS l FROM pdb_cypher('MATCH (n) WHERE n:V329A OR n:V329B RETURN head(labels(n)) AS l') r) s$q$
        ELSE
            $q$SELECT string_agg(t, ',' ORDER BY t) FROM (SELECT r->>'t' AS t FROM pdb_cypher('MATCH ()-[r]->() WHERE type(r) STARTS WITH ''V329'' RETURN type(r) AS t') r) s$q$ END;
    q_rls text := CASE setting
        WHEN 'plexaridb.allowed_labels' THEN
            $q$SELECT string_agg(node_type, ',' ORDER BY node_type) FROM pdb_nodes WHERE node_type LIKE 'V329%'$q$
        ELSE
            $q$SELECT string_agg(edge_type, ',' ORDER BY edge_type) FROM pdb_edges WHERE edge_type LIKE 'V329%'$q$ END;
BEGIN
    PERFORM set_config('plexaridb.tenant_id', 't329', true);
    -- a relationship is visible while its endpoints are: under default_deny
    -- the label list must name them for the type list to decide
    IF setting = 'plexaridb.allowed_edge_types' THEN
        PERFORM set_config('plexaridb.allowed_labels', 'V329A,V329B', true);
    END IF;
    PERFORM set_config(setting, v, true);
    eng := pg_temp.v329_try(q_engine);
    EXECUTE 'SET LOCAL ROLE v329_tenant';
    rls := pg_temp.v329_try(q_rls);
    RESET ROLE;
    PERFORM set_config(setting, '', true);
    PERFORM set_config('plexaridb.allowed_labels', '', true);
    PERFORM set_config('plexaridb.tenant_id', '', true);
    RETURN CASE WHEN eng = rls THEN 'same: ' || eng
                ELSE format('DIFFERS: engine %s, row security %s', eng, rls) END;
END $$;
SELECT s, v, pg_temp.v329_parity(s, v) AS parity
FROM (VALUES ('plexaridb.allowed_labels', 'V329A,V329B'), ('plexaridb.allowed_labels', 'V329A, V329B'),
             ('plexaridb.allowed_labels', ' V329B '), ('plexaridb.allowed_labels', 'V329A,'),
             ('plexaridb.allowed_labels', 'V329A,,V329B'), ('plexaridb.allowed_labels', ','),
             ('plexaridb.allowed_labels', ' '), ('plexaridb.allowed_labels', 'v329a'),
             ('plexaridb.allowed_labels', '"V329A"'),
             ('plexaridb.allowed_edge_types', 'V329R,V329S'), ('plexaridb.allowed_edge_types', 'V329R, V329S'),
             ('plexaridb.allowed_edge_types', 'V329R,'), ('plexaridb.allowed_edge_types', 'V329R,,V329S'),
             ('plexaridb.allowed_edge_types', ' ')) AS t(s, v)
ORDER BY s COLLATE "C", v COLLATE "C";

-- SQL writes under each allowed_operations value: allowed when the list
-- grants any write, refused under a read-only list in any spelling (an
-- INSERT or UPDATE errors, a DELETE matches no row), a malformed value
-- raises.  Each runs as the tenant role, rolled back.
CREATE FUNCTION pg_temp.v329_writes(v text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    ins text;
    upd text;
    del text;
    n bigint;
BEGIN
    PERFORM set_config('plexaridb.tenant_id', 't329', true);
    PERFORM set_config('plexaridb.allowed_labels', 'V329A,V329B', true);
    PERFORM set_config('plexaridb.allowed_edge_types', 'V329R,V329S', true);
    PERFORM set_config('plexaridb.allowed_operations', v, true);
    EXECUTE 'SET LOCAL ROLE v329_tenant';
    BEGIN
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES (9329009, 'V329A', ARRAY['V329A'], '{"tenant_id": "t329"}');
        ins := 'insert ok';
        RAISE EXCEPTION 'v329 rollback';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM <> 'v329 rollback' THEN ins := 'insert: ' || SQLERRM; END IF;
    END;
    BEGIN
        UPDATE pdb_nodes SET properties = properties || '{"x": 1}' WHERE node_id = 9329001;
        GET DIAGNOSTICS n = ROW_COUNT;
        upd := 'update ' || n;
        RAISE EXCEPTION 'v329 rollback';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM <> 'v329 rollback' THEN upd := 'update: ' || SQLERRM; END IF;
    END;
    BEGIN
        -- the table itself: through the pdb_edges view an INSTEAD OF
        -- trigger counts the row whether or not its DELETE matched
        DELETE FROM pdb_edges_topology WHERE edge_id = 9329102;
        GET DIAGNOSTICS n = ROW_COUNT;
        del := 'delete ' || n;
        RAISE EXCEPTION 'v329 rollback';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM <> 'v329 rollback' THEN del := 'delete: ' || SQLERRM; END IF;
    END;
    RESET ROLE;
    PERFORM set_config('plexaridb.allowed_operations', '', true);
    PERFORM set_config('plexaridb.allowed_edge_types', '', true);
    PERFORM set_config('plexaridb.allowed_labels', '', true);
    PERFORM set_config('plexaridb.tenant_id', '', true);
    RETURN concat_ws('; ', ins, upd, del);
END $$;
SELECT v, pg_temp.v329_writes(v) AS writes
FROM unnest(ARRAY['read', 'READ', 'read ', 'read;', 'read,read', 'create', 'read;create', 'all',
                  'bogus', ' ']) AS v;

-- The same parser answers pdb_check_operation_allowed.
CREATE FUNCTION pg_temp.v329_check(v text, op text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    PERFORM set_config('plexaridb.allowed_operations', v, true);
    r := pg_temp.v329_try(format('SELECT pdb_check_operation_allowed(%L)::text', op));
    PERFORM set_config('plexaridb.allowed_operations', '', true);
    RETURN r;
END $$;
SELECT v, string_agg(op || '=' || pg_temp.v329_check(v, op), ' ' ORDER BY ord) AS allowed
FROM unnest(ARRAY['', 'read', 'READ ; create', 'write', 'all', 'bogus']) AS v,
     unnest(ARRAY['read', 'create', 'set', 'write', 'all']) WITH ORDINALITY AS o(op, ord)
GROUP BY v ORDER BY v COLLATE "C";
SELECT pg_temp.v329_check('read', 'drop') AS unknown_operation;

-- A generic plan follows the setting: the policies read it at each run.
BEGIN;
SET LOCAL plan_cache_mode = force_generic_plan;
SET LOCAL plexaridb.tenant_id = 't329';
SET LOCAL plexaridb.allowed_labels = 'V329A';
SET LOCAL ROLE v329_tenant;
PREPARE v329_count AS SELECT count(*) FROM pdb_nodes WHERE node_type LIKE 'V329%';
EXECUTE v329_count;
RESET ROLE;
SET LOCAL plexaridb.allowed_labels = 'V329A, V329B';
SET LOCAL ROLE v329_tenant;
EXECUTE v329_count;
RESET ROLE;
SET LOCAL plexaridb.allowed_labels = 'V329B';
SET LOCAL ROLE v329_tenant;
EXECUTE v329_count;
DEALLOCATE v329_count;
ROLLBACK;

-- The write rule is restrictive per command, so user isolation's
-- permissive FOR ALL policy, installed after it, does not cancel it: under
-- a read-only list the tenant's INSERT is still refused.
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS user_isolation;
RESET client_min_messages;
BEGIN;
SET LOCAL plexaridb.tenant_id = 't329';
SET LOCAL plexaridb.allowed_labels = 'V329A,V329B';
SET LOCAL plexaridb.current_user_id = 'u329';
SET LOCAL plexaridb.allowed_operations = 'READ';
SET LOCAL ROLE v329_tenant;
SELECT pg_temp.v329_try($q$INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (9329010, 'V329A', ARRAY['V329A'], '{"tenant_id": "t329", "creator_id": "u329"}') RETURNING 'inserted'$q$)
    AS read_only_insert;
ROLLBACK;

SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS user_isolation_off;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;
DELETE FROM pdb_edges WHERE edge_type LIKE 'V329%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V329%';
DROP OWNED BY v329_tenant;
DROP ROLE v329_tenant;

-- ---------------------------------------------------------------------
-- The ACL helpers answer what the engine's scope shows.  pdb_acl_check,
-- pdb_acl_validate_path and pdb_acl_accessible_nodes read the scope
-- through the engine's builder: the current graph's membership, the
-- tenant, the label and type lists, the node and edge predicates, and a
-- relationship's two endpoints.  Under each scope input every answer is
-- compared with MATCH under the same settings.  A missing id answers
-- false.  V329H* rows; a, b tenant v329ta, c tenant v329tb, x in graph
-- v329hg only.
-- ---------------------------------------------------------------------
SELECT r FROM pdb_cypher($c$CREATE (a:V329HA {tenant_id: 'v329ta', nm: 'a'}),
    (b:V329HB {tenant_id: 'v329ta', nm: 'b'}), (c:V329HB {tenant_id: 'v329tb', nm: 'c'}),
    (a)-[:V329HRAB]->(b), (b)-[:V329HRBC {tenant_id: 'v329ta'}]->(c)
    RETURN count(*) AS made$c$) r;
SELECT pdb_create_graph('v329hg') IS NOT NULL AS graph_created;
SELECT r FROM pdb_cypher($c$USE v329hg CREATE (:V329HA {tenant_id: 'v329ta', nm: 'x'}) RETURN 1 AS made$c$) r;
CREATE TEMP TABLE v329h_ent AS
    SELECT properties->>'nm' AS nm, 'node' AS kind, node_id AS id
    FROM pdb_nodes WHERE node_type IN ('V329HA', 'V329HB')
    UNION ALL
    SELECT CASE edge_type WHEN 'V329HRAB' THEN 'ab' ELSE 'bc' END, 'edge', edge_id
    FROM pdb_edges WHERE edge_type IN ('V329HRAB', 'V329HRBC')
    UNION ALL
    SELECT 'no_node', 'node', (SELECT max(node_id) + 1000 FROM pdb_nodes)
    UNION ALL
    SELECT 'no_edge', 'edge', (SELECT max(edge_id) + 1000 FROM pdb_edges);
SELECT string_agg(nm || ':' || kind, ' ' ORDER BY kind DESC, nm) AS entities FROM v329h_ent;

-- The helpers' answers and MATCH's, as the names each shows:
-- visible rows, the nodes reachable from a within 3 hops, and the blocked
-- elements of the path a-ab-b-bc-c.  MATCH's side counts the rows it
-- returns.
CREATE FUNCTION pg_temp.v329h_answers(OUT helper text, OUT engine text)
LANGUAGE plpgsql AS $f$
DECLARE
    e record;
    a bigint := (SELECT id FROM v329h_ent WHERE nm = 'a');
    hv text[] := '{}';
    ev text[] := '{}';
    seen int;
    hreach text;
    ereach text;
    hpath text;
BEGIN
    FOR e IN SELECT * FROM v329h_ent ORDER BY kind DESC, nm LOOP
        IF pdb_acl_check(e.id, e.kind) THEN
            hv := hv || e.nm;
        END IF;
        IF e.kind = 'node' THEN
            SELECT count(*) INTO seen FROM pdb_cypher(
                'MATCH (n) WHERE id(n) = ' || e.id || ' RETURN id(n) AS i') r;
        ELSE
            SELECT count(*) INTO seen FROM pdb_cypher(
                'MATCH ()-[r]->() WHERE id(r) = ' || e.id || ' RETURN id(r) AS i') r;
        END IF;
        IF seen > 0 THEN
            ev := ev || e.nm;
        END IF;
    END LOOP;
    SELECT string_agg(v.nm, ',' ORDER BY v.nm) INTO hreach
    FROM pdb_acl_accessible_nodes(a, 3) x JOIN v329h_ent v ON v.id = x AND v.kind = 'node';
    SELECT string_agg(r->>'nm', ',' ORDER BY r->>'nm') INTO ereach FROM pdb_cypher(
        'MATCH (s)-[*0..3]-(n) WHERE id(s) = ' || a || ' RETURN DISTINCT n.nm AS nm') r;
    SELECT string_agg(v.nm, ',' ORDER BY v.nm) INTO hpath
    FROM jsonb_array_elements(pdb_acl_validate_path((
            SELECT jsonb_agg(jsonb_build_object('id', id, 'type', kind) ORDER BY ord)
            FROM v329h_ent JOIN unnest(ARRAY['a', 'ab', 'b', 'bc', 'c']) WITH ORDINALITY AS p(nm, ord)
                USING (nm))) -> 'blocked_entities') be
    JOIN v329h_ent v ON v.id = (be->>'id')::bigint AND v.kind = be->>'type';
    helper := format('visible %s; reach %s; path blocked %s',
                     array_to_string(hv, ','), coalesce(hreach, '-'), coalesce(hpath, '-'));
    engine := format('visible %s; reach %s; path blocked %s',
                     array_to_string(ev, ','), coalesce(ereach, '-'),
                     coalesce((SELECT string_agg(p, ',' ORDER BY p)
                               FROM unnest(ARRAY['a', 'ab', 'b', 'bc', 'c']) p
                               WHERE p <> ALL (ev)), '-'));
END $f$;

CREATE TEMP TABLE v329h_scopes (ord int, scope text, setting text, value text);
INSERT INTO v329h_scopes VALUES
    (1, 'none', NULL, NULL),
    (2, 'tenant v329ta', 'plexaridb.tenant_id', 'v329ta'),
    (3, 'tenant v329tb', 'plexaridb.tenant_id', 'v329tb'),
    (4, 'labels V329HA', 'plexaridb.allowed_labels', 'V329HA'),
    (5, 'labels with a space', 'plexaridb.allowed_labels', 'V329HA, V329HB'),
    (6, 'types V329HRAB', 'plexaridb.allowed_edge_types', 'V329HRAB'),
    (7, 'node predicate hides b', 'plexaridb.acl_node_predicate', $$properties->>'nm' <> 'b'$$),
    (8, 'edge predicate', 'plexaridb.acl_edge_predicate', $$properties->>'tenant_id' = 'v329ta'$$),
    (9, 'graph v329hg', 'plexaridb.current_graph', 'v329hg');
-- One scope input at a time: every other scoping setting cleared first,
-- for the rest of the statement.
CREATE FUNCTION pg_temp.v329h_set(s text, v text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE g text;
BEGIN
    FOREACH g IN ARRAY ARRAY['plexaridb.tenant_id', 'plexaridb.allowed_labels',
                             'plexaridb.allowed_edge_types', 'plexaridb.acl_node_predicate',
                             'plexaridb.acl_edge_predicate'] LOOP
        PERFORM set_config(g, '', true);
    END LOOP;
    PERFORM set_config('plexaridb.current_graph', 'default', true);
    IF s IS NOT NULL THEN
        PERFORM set_config(s, v, true);
    END IF;
END $f$;
CREATE FUNCTION pg_temp.v329h_under(s text, v text, OUT helper text, OUT agrees boolean)
LANGUAGE plpgsql AS $f$
DECLARE ans record;
BEGIN
    PERFORM pg_temp.v329h_set(s, v);
    SELECT * INTO ans FROM pg_temp.v329h_answers();
    helper := ans.helper;
    agrees := ans.helper = ans.engine;
END $f$;
SELECT ord, scope, u.helper, u.agrees
FROM v329h_scopes, LATERAL pg_temp.v329h_under(setting, value) u
ORDER BY ord;

-- Two inputs at once: the tenant and a type list.
BEGIN;
SET LOCAL plexaridb.tenant_id = 'v329ta';
SET LOCAL plexaridb.allowed_edge_types = 'V329HRBC';
SELECT helper, helper = engine AS agrees FROM pg_temp.v329h_answers();
ROLLBACK;

-- What the engine refuses, the helpers refuse: a predicate that would leave
-- its parentheses, an unknown graph, an unknown traversal mode.
BEGIN;
SET LOCAL plexaridb.acl_node_predicate = 'false) OR (true';
SELECT pg_temp.v329_try('SELECT pdb_acl_check(1, ''node'')::text') AS helper,
       pg_temp.v329_try('SELECT count(*)::text FROM pdb_cypher(''MATCH (n) RETURN n'')') AS engine;
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.current_graph = 'v329h_no_such_graph';
SELECT pg_temp.v329_try('SELECT pdb_acl_check(1, ''node'')::text') AS helper,
       pg_temp.v329_try('SELECT count(*)::text FROM pdb_acl_accessible_nodes(1)') AS reach,
       pg_temp.v329_try('SELECT count(*)::text FROM pdb_cypher(''MATCH (n) RETURN n'')') AS engine;
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.acl_traversal_mode = 'BLOCK';
SELECT pdb_acl_traversal_info() ->> 'mode' AS parsed_mode;
SET LOCAL plexaridb.acl_traversal_mode = 'sometimes';
SELECT pg_temp.v329_try('SELECT pdb_acl_traversal_info()::text') AS bad_mode;
ROLLBACK;

-- traversal_info: has_acl under any filter, the tenant included.
SELECT s.scope, i ->> 'has_acl' AS has_acl, i ->> 'tenant' AS tenant,
       i ->> 'node_predicate' AS node_pred, i ->> 'allowed_labels' AS labels
FROM v329h_scopes s, LATERAL (SELECT pg_temp.v329h_set(s.setting, s.value)) c,
     LATERAL (SELECT pdb_acl_traversal_info() AS i) t
WHERE s.ord IN (1, 2, 4)
ORDER BY s.ord;

-- A path element the helper cannot check raises, not skipped.
SELECT v, pg_temp.v329_try(format('SELECT pdb_acl_validate_path(%L)::text', v)) AS answer
FROM unnest(ARRAY['[1]', '[{"id": 1}]', '[{"id": 1.5, "type": "node"}]',
                  '[{"id": 1, "type": "relationship"}]', '[{"id": "1", "type": "node"}]',
                  '{"id": 1, "type": "node"}', '[]']) AS v;

-- accessible_nodes answers whole or raises: the depth must be 1 to 10, and
-- a reachable set over plexaridb.cypher_max_visited_nodes raises.
SELECT pg_temp.v329_try('SELECT count(*)::text FROM pdb_acl_accessible_nodes(1, 0)') AS depth_0,
       pg_temp.v329_try('SELECT count(*)::text FROM pdb_acl_accessible_nodes(1, 11)') AS depth_11;
BEGIN;
SET LOCAL plexaridb.cypher_max_visited_nodes = 2;
SELECT pg_temp.v329_try(format('SELECT count(*)::text FROM pdb_acl_accessible_nodes(%s, 3)',
                               (SELECT id FROM v329h_ent WHERE nm = 'a'))) AS over_cap;
ROLLBACK;

-- Called from a Cypher statement, the statement's graph applies: a is a
-- member of the default graph, not of v329hg.
SELECT r FROM pdb_cypher('CALL pdb_acl_check(' || (SELECT id FROM v329h_ent WHERE nm = 'a')
    || ', ''node'') YIELD pdb_acl_check RETURN pdb_acl_check AS in_default') r;
SELECT r FROM pdb_cypher('USE v329hg CALL pdb_acl_check(' || (SELECT id FROM v329h_ent WHERE nm = 'a')
    || ', ''node'') YIELD pdb_acl_check RETURN pdb_acl_check AS in_v329hg') r;

DELETE FROM pdb_edges WHERE edge_type LIKE 'V329H%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V329H%';
SELECT pdb_drop_graph('v329hg', true) IS NOT NULL AS graph_dropped;

-- ====================================================================
-- A relationship is the tenant's by its endpoints.  Under tenant T no
-- write on the relationship tables may touch a relationship unless both
-- its endpoints exist and carry T: one statement-level guard on each
-- command of pdb_edges_topology and pdb_edge_payload, first among their
-- AFTER statement triggers.  Its properties need no tag (T's, or none);
-- another tenant's tag is refused.  Without row security here, as the
-- owner.  V359 labels and the 9359xxx ids are this section's own.
-- ====================================================================
-- the guard: six statement triggers, enabled, and no PUBLIC EXECUTE
SELECT tgname, tgrelid::regclass AS tbl, tgenabled,
       (tgtype & 1) = 0 AS per_statement
  FROM pg_trigger
 WHERE tgfoid IN ('plexaridb.pdb_edge_tenant_guard()'::regprocedure,
                 'plexaridb.pdb_edge_tenant_delete_guard()'::regprocedure)
 ORDER BY 1;
SELECT has_function_privilege('public', 'plexaridb.pdb_edge_tenant_guard()', 'EXECUTE')
       AS public_may_execute;
-- fixtures, unscoped: two nodes of v359a, two of v359b, an untagged one;
-- relationships of v359b (one with properties, one without), and one
-- that crosses the two tenants
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9359001, 'V359A', ARRAY['V359A'], '{"i": 1, "tenant_id": "v359a"}'),
    (9359002, 'V359A', ARRAY['V359A'], '{"i": 2, "tenant_id": "v359a"}'),
    (9359003, 'V359B', ARRAY['V359B'], '{"i": 3, "tenant_id": "v359b"}'),
    (9359004, 'V359B', ARRAY['V359B'], '{"i": 4, "tenant_id": "v359b"}'),
    (9359005, 'V359U', ARRAY['V359U'], '{"i": 5}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359101, 9359003, 9359004, 'V359R', '{"w": 1}'),
    (9359102, 9359003, 9359004, 'V359R', '{}'),
    (9359103, 9359001, 9359003, 'V359R', '{}');
SET plexaridb.tenant_id = 'v359a';
\set VERBOSITY terse
-- the tenant's own relationships: Cypher with properties (no tag needed),
-- the view, the SQL helper
SELECT r->'r'->>'w' AS cypher_props FROM pdb_cypher('MATCH (a:V359A {i: 1}), (b:V359A {i: 2}) CREATE (a)-[r:V359R {w: 7}]->(b) RETURN r') r;
SELECT r->>'t' AS cypher_tagged FROM pdb_cypher($q$MATCH (a:V359A {i: 1}), (b:V359A {i: 2}) CREATE (a)-[r:V359R {tenant_id: 'v359a'}]->(b) RETURN type(r) AS t$q$) r;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359110, 9359001, 9359002, 'V359R', '{"w": 2}');
SELECT pdb_create_edge(9359002, 9359001, 'V359R', '{}'::jsonb) IS NOT NULL AS helper_own;
UPDATE pdb_edges SET properties = '{"w": 3}' WHERE edge_id = 9359110;
-- another tenant's tag on a relationship
SELECT * FROM pdb_cypher($q$MATCH (a:V359A {i: 1}), (b:V359A {i: 2}) CREATE (a)-[r:V359R {tenant_id: 'v359b'}]->(b) RETURN r$q$);
-- another tenant's relationships, and ones that would cross: refused on
-- every path
SELECT pdb_create_edge(9359003, 9359004, 'V359R', '{}'::jsonb);
SELECT pdb_create_edge(9359001, 9359003, 'V359R', '{}'::jsonb);
SELECT pdb_create_edge(9359001, 9359005, 'V359R', '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359111, 9359001, 9359004, 'V359R', '{}');
SELECT pdb_batch_create_edges(ARRAY[9359003]::bigint[], ARRAY[9359004]::bigint[], ARRAY['V359R'], ARRAY['{}'::jsonb]);
SELECT * FROM apoc_create_relationship('{"_id": 9359003}'::jsonb, 'V359R', '{}'::jsonb, '{"_id": 9359004}'::jsonb);
UPDATE pdb_edges SET properties = '{"z": 1}' WHERE edge_id = 9359101;
UPDATE pdb_edges_topology SET to_node = 9359003 WHERE edge_id = 9359110;
DELETE FROM pdb_edges WHERE edge_id = 9359102;
UPDATE pdb_edge_payload SET properties = '{"z": 2}' WHERE edge_id = 9359101;
DELETE FROM pdb_edge_payload WHERE edge_id = 9359101;
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9359102, '{"q": 1}');
-- DETACH DELETE of the tenant's node whose relationship crosses to
-- another tenant: refused, and nothing is deleted
SELECT * FROM pdb_cypher('MATCH (a:V359A {i: 1}) DETACH DELETE a');
-- an endpoint must exist by the end of the statement, keys deferred or not
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359112, 9359001, 9359009, 'V359R', '{}');
ROLLBACK;
-- the tenant's own relationship deleted through Cypher
SELECT r->>'c' AS own_deleted FROM pdb_cypher('MATCH (:V359A {i: 2})-[r:V359R]->(:V359A {i: 1}) DELETE r RETURN count(*) AS c') r;
\set VERBOSITY default
RESET plexaridb.tenant_id;
-- what the tenant wrote, read back unscoped: its own relationships, and
-- the other tenant's and the crossing one unchanged
SELECT e.edge_id, e.from_node, e.to_node, e.properties
  FROM pdb_edges e
 WHERE e.edge_type = 'V359R' AND e.edge_id >= 9359101 AND e.edge_id < 9359200
 ORDER BY e.edge_id;
SELECT count(*) AS own_cypher_edges FROM pdb_edges
 WHERE edge_type = 'V359R' AND from_node = 9359001 AND to_node = 9359002 AND edge_id < 9359101;
SELECT count(*) AS node_kept FROM pdb_nodes WHERE node_id = 9359001;
-- the crossing relationships an admin removes, unscoped: the audit query
-- multi-tenant.md gives
SELECT t.edge_id AS crossing_edge
  FROM pdb_edges_topology t
  JOIN pdb_nodes f ON f.node_id = t.from_node
  JOIN pdb_nodes o ON o.node_id = t.to_node
 WHERE f.properties->'tenant_id' IS DISTINCT FROM o.properties->'tenant_id'
   AND t.edge_id BETWEEN 9359001 AND 9359999
 ORDER BY 1;
-- unscoped, the guard does nothing: the owner may write any relationship
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359120, 9359003, 9359004, 'V359R', '{}');
-- a payload written for a relationship this transaction never created is
-- refused at commit
\set VERBOSITY terse
BEGIN;
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9359199, '{"orphan": true}');
COMMIT;
\set VERBOSITY default
SELECT count(*) AS orphan_kept FROM pdb_edge_payload WHERE edge_id = 9359199;
-- the guard is what refuses: disabled, the crossing write goes through
BEGIN;
ALTER TABLE pdb_edges_topology DISABLE TRIGGER aa_pdb_edge_tenant_guard_ins;
SET LOCAL plexaridb.tenant_id = 'v359a';
SELECT pdb_create_edge(9359001, 9359004, 'V359R', '{}'::jsonb) IS NOT NULL AS crossing_without_guard;
ROLLBACK;
-- cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'V359R';
DELETE FROM pdb_nodes WHERE node_type IN ('V359A', 'V359B', 'V359U');

-- ============================================================================
-- User isolation: a node's creator_id is the trigger's to give.  Under
-- plexaridb.current_user_id, aa_pdb_node_user_guard stamps an insert
-- without one, keeps the user's own and refuses any other value, and only
-- the user's own node may be updated or deleted: an unowned node is
-- read-only to users.  Row security holds the roles it applies to (a
-- refused row matches nothing); the trigger holds the superuser too.  Each
-- feature -- pdb_enable_rls, user isolation -- creates and drops only its
-- own policies, and row security stays on while any policy remains; the
-- embedding and junction tables keep theirs and are never switched off.
-- V361 labels and 9361xxx ids are this section's.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type IN ('V361', 'V361T');
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_v361;
CREATE ROLE pdb_test_v361;
SELECT pdb_grant_tenant_access('pdb_test_v361') IS NOT NULL AS v361_granted;
RESET client_min_messages;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361001, 'V361', ARRAY['V361'], '{"name": "unowned"}'),
    (9361002, 'V361', ARRAY['V361'], '{"name": "bobs", "creator_id": "bob", "shared": "true"}'),
    (9361003, 'V361', ARRAY['V361'], '{"name": "alices", "creator_id": "alice"}'),
    (9361004, 'V361', ARRAY['V361'], '{"name": "carols", "creator_id": "carol"}'),
    (9361011, 'V361T', ARRAY['V361T'], '{"name": "in ta", "tenant_id": "ta"}'),
    (9361012, 'V361T', ARRAY['V361T'], '{"name": "in tb", "tenant_id": "tb"}');

-- the graph tables' row security, and the policies neither feature owns
-- (the embedding and junction tables' own, installed with the extension)
CREATE TEMP VIEW v361_rls AS
SELECT c.relname, c.relrowsecurity AS rls_on, c.relforcerowsecurity AS forced
  FROM pg_class c
 WHERE c.oid IN ('pdb_nodes'::regclass, 'pdb_edges_topology'::regclass,
                 'pdb_edge_payload'::regclass, 'pdb_node_embeddings'::regclass,
                 'pdb_node_graphs'::regclass, 'pdb_edge_scope'::regclass);
CREATE TEMP TABLE v361_base AS
SELECT c.relname, p.polname FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.oid IN (SELECT oid FROM pg_class WHERE relname IN (SELECT relname FROM v361_rls));
CREATE TEMP VIEW v361_policies AS
SELECT c.relname, p.polname FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.relname IN (SELECT relname FROM v361_rls)
EXCEPT SELECT relname, polname FROM v361_base;
SELECT * FROM v361_rls ORDER BY relname;
SELECT pdb_rls_policies_remain('pdb_nodes') AS v361_nodes_policies,
       pdb_rls_policies_remain('pdb_node_embeddings') AS v361_embedding_policies;

-- add_trigger := false is refused, and changes nothing
\set VERBOSITY terse
SELECT pdb_enable_user_isolation(add_trigger := false);
SELECT pdb_enable_user_isolation(add_trigger := NULL);
\set VERBOSITY default
SELECT count(*) AS v361_policies_after_refusal FROM v361_policies;

-- each feature's policies, alone: the two share no name on any table, and
-- each feature switched off leaves none of its own behind
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS v361_rls_on;
CREATE TEMP TABLE v361_rls_set AS SELECT * FROM v361_policies;
SELECT pdb_disable_rls() IS NOT NULL AS v361_rls_off;
SELECT count(*) AS v361_left_by_rls FROM v361_policies;
SELECT pdb_enable_user_isolation() IS NOT NULL AS v361_user_on;
CREATE TEMP TABLE v361_user_set AS SELECT * FROM v361_policies;
SELECT pdb_disable_user_isolation() IS NOT NULL AS v361_user_off;
RESET client_min_messages;
SELECT count(*) AS v361_left_by_user FROM v361_policies;
SELECT (SELECT count(*) FROM v361_rls_set) > 0 AS v361_rls_installs,
       (SELECT count(*) FROM v361_user_set) > 0 AS v361_user_installs,
       (SELECT count(*) FROM v361_rls_set JOIN v361_user_set USING (relname, polname)) AS v361_shared_names;
SELECT relname, polname FROM v361_user_set WHERE polname LIKE '%\_base' ORDER BY 1, 2;
-- with neither, row security is off; the embedding and junction tables
-- keep it on (their own policies), unforced
SELECT * FROM v361_rls ORDER BY relname;

-- pdb_enable_rls, user isolation on, then off: pdb_enable_rls's policies
-- all remain, and row security stays on and forced
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS v361_rls_on;
SELECT pdb_enable_user_isolation() IS NOT NULL AS v361_user_on;
SELECT pdb_disable_user_isolation() IS NOT NULL AS v361_user_off;
RESET client_min_messages;
SELECT NOT EXISTS (SELECT * FROM v361_policies EXCEPT SELECT * FROM v361_rls_set)
   AND NOT EXISTS (SELECT * FROM v361_rls_set EXCEPT SELECT * FROM v361_policies) AS v361_rls_policies_kept;
SELECT * FROM v361_rls ORDER BY relname;
-- and tenant isolation holds: the role under tenant ta sees ta's node only
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_v361;
SELECT properties->>'name' AS v361_tenant_sees FROM pdb_nodes WHERE node_type = 'V361T' ORDER BY 1;
RESET ROLE;
RESET plexaridb.tenant_id;

-- the reverse: user isolation, pdb_enable_rls on, then off: user
-- isolation's policies all remain, and row security stays on
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS v361_rls_off;
SELECT pdb_enable_user_isolation() IS NOT NULL AS v361_user_on;
SELECT pdb_enable_rls() IS NOT NULL AS v361_rls_on;
SELECT pdb_disable_rls() IS NOT NULL AS v361_rls_off;
RESET client_min_messages;
SELECT NOT EXISTS (SELECT * FROM v361_policies EXCEPT SELECT * FROM v361_user_set)
   AND NOT EXISTS (SELECT * FROM v361_user_set EXCEPT SELECT * FROM v361_policies) AS v361_user_policies_kept;
SELECT * FROM v361_rls ORDER BY relname;
-- and user isolation holds: alice sees her own, the shared and the
-- unowned node, not carol's
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_v361;
SELECT properties->>'name' AS v361_alice_sees FROM pdb_nodes WHERE node_type = 'V361' ORDER BY 1;

-- as a role row security applies to: alice's inserts are hers -- stamped
-- when creator_id is absent (or the properties null), kept when hers
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361005, 'V361', ARRAY['V361'], '{"name": "a stamped"}'),
    (9361006, 'V361', ARRAY['V361'], '{"name": "a kept", "creator_id": "alice"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361007, 'V361', ARRAY['V361'], NULL);
SELECT r->>'c' AS v361_cypher_creator
  FROM pdb_cypher($Q$CREATE (n:V361 {name: 'a cypher'}) RETURN n.creator_id AS c$Q$) r;
-- another user's creator_id, or one that is not a string: refused
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361008, 'V361', ARRAY['V361'], '{"name": "as bob", "creator_id": "bob"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361008, 'V361', ARRAY['V361'], '{"name": "as 5", "creator_id": 5}');
SELECT * FROM pdb_cypher($Q$CREATE (n:V361 {name: 'cypher as bob', creator_id: 'bob'}) RETURN n$Q$);
-- her own node given to bob: refused
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "bob"}' WHERE node_id = 9361003;
\set VERBOSITY default
-- her own node stripped of creator_id: it comes back as hers
UPDATE pdb_nodes SET properties = properties - 'creator_id' WHERE node_id = 9361003;
-- the unowned node claimed or deleted, the shared node of bob's deleted:
-- refused, by the trigger (a policy that filtered them out would report
-- success)
\set VERBOSITY terse
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "alice"}' WHERE node_id = 9361001;
DELETE FROM pdb_nodes WHERE node_id IN (9361001, 9361002);
\set VERBOSITY default
RESET ROLE;

-- as the superuser, which row security does not hold: the trigger refuses
-- the same writes
\set VERBOSITY terse
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361009, 'V361', ARRAY['V361'], '{"name": "su as bob", "creator_id": "bob"}');
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "alice"}' WHERE node_id = 9361001;
DELETE FROM pdb_nodes WHERE node_id = 9361001;
UPDATE pdb_nodes SET properties = properties || '{"x": 1}' WHERE node_id = 9361002;
-- and the owner's tools that write outside the trigger refuse to run
SELECT pdb_tenant_refuse_tool('a bulk tool');
SELECT pdb_node_props_write(9361006, '{"creator_id": "alice", "name": "via the store"}');
\set VERBOSITY default
UPDATE pdb_nodes SET properties = properties - 'creator_id' WHERE node_id = 9361006;
-- the trigger is what refuses: disabled, the superuser's write as bob lands
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER aa_pdb_node_user_guard;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361010, 'V361', ARRAY['V361'], '{"name": "unguarded", "creator_id": "bob"}');
SELECT properties->>'creator_id' AS v361_unguarded_creator FROM pdb_nodes WHERE node_id = 9361010;
ROLLBACK;
RESET plexaridb.current_user_id;

-- what was written, read unscoped: every insert of alice's carries her
-- creator_id; the unowned node and bob's are unchanged.  Unscoped, an
-- admin assigns a creator.
SELECT properties->>'name' AS name, properties->>'creator_id' AS creator
  FROM pdb_nodes WHERE node_type = 'V361' ORDER BY properties->>'name' COLLATE "C" NULLS FIRST;
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "alice"}' WHERE node_id = 9361001;
SELECT properties->>'creator_id' AS v361_assigned FROM pdb_nodes WHERE node_id = 9361001;

-- both off: row security is off on the graph tables, and the embedding
-- and junction tables keep theirs, unforced
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS v361_user_off;
RESET client_min_messages;
SELECT count(*) AS v361_policies_left FROM v361_policies;
SELECT * FROM v361_rls ORDER BY relname;
SELECT count(*) AS v361_guard_left FROM pg_trigger WHERE tgname = 'aa_pdb_node_user_guard';

-- cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type IN ('V361', 'V361T');
DROP VIEW v361_policies;
DROP VIEW v361_rls;
DROP TABLE v361_base, v361_rls_set, v361_user_set;
SET client_min_messages = warning;
DROP OWNED BY pdb_test_v361;
DROP ROLE pdb_test_v361;
RESET client_min_messages;

-- ============================================================================
-- Row security reads a relationship by its endpoints.  Under
-- pdb_enable_rls a relationship is visible and writable only while both
-- its endpoints are (an EXISTS on pdb_nodes as the invoker, so the tenant,
-- label and role policies decide), and its properties follow it (an EXISTS
-- on the topology, so the endpoint and type policies decide); its own
-- tenant_id tag decides nothing, but may not name another tenant.  A
-- written node or relationship is held to the label and type lists.  The
-- base policy admits every command, so a tenant role writes its own rows,
-- and no write the policies refuse reports success.  V359B labels and
-- 93592xx / 93593xx ids are this section's.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type LIKE 'V359B%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V359B%';
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_v359b;
DROP ROLE IF EXISTS tenant_v359b;
DROP ROLE IF EXISTS "tenantXv359b";
DROP ROLE IF EXISTS pdb_test_v359b_owner;
CREATE ROLE pdb_test_v359b;
CREATE ROLE tenant_v359b;
CREATE ROLE "tenantXv359b";
CREATE ROLE pdb_test_v359b_owner;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_v359b_owner;
SELECT pdb_grant_tenant_access('tenantXv359b') IS NOT NULL AS v359b_unprefixed_granted;
SELECT pdb_grant_tenant_access('pdb_test_v359b') IS NOT NULL AS v359b_granted;
SELECT pdb_grant_tenant_access('tenant_v359b') IS NOT NULL AS v359b_backstop_granted;
RESET client_min_messages;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9359201, 'V359BA', ARRAY['V359BA'], '{"i": 1, "tenant_id": "ta"}'),
    (9359202, 'V359BA', ARRAY['V359BA'], '{"i": 2, "tenant_id": "ta"}'),
    (9359203, 'V359BB', ARRAY['V359BB'], '{"i": 3, "tenant_id": "tb"}'),
    (9359204, 'V359BB', ARRAY['V359BB'], '{"i": 4, "tenant_id": "tb"}'),
    (9359205, 'V359BH', ARRAY['V359BH'], '{"i": 5, "tenant_id": "ta"}'),
    (9359206, 'V359BA', ARRAY['V359BA'], '{"i": 6, "tenant_id": "ta"}'),
    -- tenant tl's and v359b's: no relationships, so a bare DELETE may take them
    (9359221, 'V359BA', ARRAY['V359BA'], '{"i": 21, "tenant_id": "tl"}'),
    (9359222, 'V359BH', ARRAY['V359BH'], '{"i": 22, "tenant_id": "tl"}'),
    (9359231, 'V359BA', ARRAY['V359BA'], '{"i": 31, "tenant_id": "v359b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    -- ta's own, untagged: visible to ta by its endpoints
    (9359301, 9359201, 9359202, 'V359BR', '{"w": 1}'),
    -- between tb's nodes, tagged ta: the tag decides nothing, hidden from ta
    (9359302, 9359203, 9359204, 'V359BR', '{"w": 2, "tenant_id": "ta"}'),
    -- ta's, to a node the label list hides
    (9359303, 9359201, 9359205, 'V359BR', '{"w": 3}'),
    -- ta's, of a type the type list hides
    (9359304, 9359201, 9359202, 'V359BS', '{"w": 4}'),
    -- ta's, with no properties at all
    (9359305, 9359202, 9359201, 'V359BR', '{}'),
    -- ta's, the only relationship of node 6
    (9359306, 9359206, 9359202, 'V359BR', '{"w": 6}');
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS v359b_rls;
RESET client_min_messages;
-- no policy holds the payload to its own tag; every relationship's
-- properties follow the relationship
SELECT c.relname, p.polname, p.polcmd, p.polpermissive
  FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.relname IN ('pdb_edges_topology', 'pdb_edge_payload')
 ORDER BY 1, 2;

-- the tenant's view: its own relationships, tagged or not, with or
-- without properties; not the one between tb's nodes that carries ta's tag
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_v359b;
SELECT edge_id, edge_type, properties FROM pdb_edges WHERE edge_type LIKE 'V359B%' ORDER BY 1;
SELECT edge_id FROM pdb_edge_payload WHERE edge_id BETWEEN 9359301 AND 9359399 ORDER BY 1;
RESET ROLE;
-- the engine answers the same, as the superuser under the same setting
SELECT array_agg((r->>'id')::bigint ORDER BY (r->>'id')::bigint) AS v359b_engine_tenant
  FROM pdb_cypher($Q$MATCH ()-[r]->() WHERE type(r) STARTS WITH 'V359B' RETURN id(r) AS id$Q$) r;

-- under a label list, a relationship to a hidden node is hidden too, and
-- so are its properties
SET plexaridb.allowed_labels = 'V359BA';
SET ROLE pdb_test_v359b;
SELECT array_agg(edge_id ORDER BY edge_id) AS v359b_role_labels
  FROM pdb_edges WHERE edge_type LIKE 'V359B%';
SELECT array_agg(edge_id ORDER BY edge_id) AS v359b_payload_labels
  FROM pdb_edge_payload WHERE edge_id BETWEEN 9359301 AND 9359399;
RESET ROLE;
SELECT array_agg((r->>'id')::bigint ORDER BY (r->>'id')::bigint) AS v359b_engine_labels
  FROM pdb_cypher($Q$MATCH ()-[r]->() WHERE type(r) STARTS WITH 'V359B' RETURN id(r) AS id$Q$) r;
RESET plexaridb.allowed_labels;

-- under a type list, the hidden type's properties are hidden with it
SET plexaridb.allowed_edge_types = 'V359BR';
SET ROLE pdb_test_v359b;
SELECT array_agg(edge_id ORDER BY edge_id) AS v359b_role_types
  FROM pdb_edges WHERE edge_type LIKE 'V359B%';
SELECT array_agg(edge_id ORDER BY edge_id) AS v359b_payload_types
  FROM pdb_edge_payload WHERE edge_id BETWEEN 9359301 AND 9359399;
RESET ROLE;
SELECT array_agg((r->>'id')::bigint ORDER BY (r->>'id')::bigint) AS v359b_engine_types
  FROM pdb_cypher($Q$MATCH ()-[r]->() WHERE type(r) STARTS WITH 'V359B' RETURN id(r) AS id$Q$) r;

-- a written row is held to the lists: refused by name, without RETURNING
-- (RETURNING would apply the read policies instead)
SET plexaridb.allowed_labels = 'V359BA';
SET ROLE pdb_test_v359b;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9359207, 'V359BH', ARRAY['V359BH'], '{"i": 7}');
UPDATE pdb_nodes SET node_labels = ARRAY['V359BH'] WHERE node_id = 9359201;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id)
    SELECT 9359307, 9359201, 9359202, type_id, 1 FROM pdb_edge_type_counts WHERE edge_type = 'V359BS';
UPDATE pdb_edges_topology
   SET edge_type_id = (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'V359BS')
 WHERE edge_id = 9359301;
-- a relationship's properties may not name another tenant; none, or the
-- tenant's own, is fine
\set VERBOSITY terse
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359308, 9359201, 9359202, 'V359BR', '{"tenant_id": "tb"}');
\set VERBOSITY default
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359308, 9359201, 9359202, 'V359BR', '{"tenant_id": "ta"}'),
    (9359309, 9359202, 9359201, 'V359BR', '{"w": 9}');
UPDATE pdb_edge_payload SET properties = '{"tenant_id": "tb"}' WHERE edge_id = 9359309;
RESET ROLE;
RESET plexaridb.allowed_labels;
RESET plexaridb.allowed_edge_types;

-- an UPDATE or DELETE that reads no column is held to the lists too (a
-- read policy alone would not bind it): tenant tl under the label list
-- reaches its listed node only, tenant ta under the type list leaves the
-- hidden type's relationship (each rolled back)
BEGIN;
SET LOCAL plexaridb.tenant_id = 'tl';
SET LOCAL plexaridb.allowed_labels = 'V359BA';
SET LOCAL ROLE pdb_test_v359b;
UPDATE pdb_nodes SET updated_at = now();
RESET ROLE;
SELECT node_id AS v359b_tl_updated FROM pdb_nodes WHERE updated_at = now()::timestamp ORDER BY 1;
SET LOCAL ROLE pdb_test_v359b;
DELETE FROM pdb_nodes;
RESET ROLE;
SELECT node_id AS v359b_tl_left FROM pdb_nodes WHERE node_id IN (9359221, 9359222) ORDER BY 1;
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ta';
SET LOCAL plexaridb.allowed_edge_types = 'V359BR';
SET LOCAL ROLE pdb_test_v359b;
DELETE FROM pdb_edges_topology;
RESET ROLE;
SELECT edge_id AS v359b_hidden_type_left FROM pdb_edges_topology WHERE edge_type_id =
       (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'V359BS') AND edge_id BETWEEN 9359301 AND 9359399;
ROLLBACK;
-- the role backstop likewise: a role named for tenant v359b, with no
-- tenant set, reaches its own node only
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_role_backstop := true) IS NOT NULL AS v359b_backstop_on;
RESET client_min_messages;
BEGIN;
SET LOCAL plexaridb.tenant_id = '';
SET LOCAL ROLE tenant_v359b;
UPDATE pdb_nodes SET updated_at = now();
RESET ROLE;
SELECT node_id AS v359b_backstop_updated FROM pdb_nodes WHERE updated_at = now()::timestamp ORDER BY 1;
ROLLBACK;
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS v359b_backstop_off;
RESET client_min_messages;

-- the tenant role's Cypher writes on its own rows land: a relationship
-- created with properties, one set, a node set, a node detached and
-- deleted; another tenant's node is not matched, so nothing is created
SET ROLE pdb_test_v359b;
SELECT r AS v359b_created FROM pdb_cypher($Q$MATCH (a:V359BA {i: 1}), (b:V359BA {i: 2})
    CREATE (a)-[r:V359BR {w: 10}]->(b) RETURN r.w AS w$Q$) r;
SELECT r AS v359b_rel_set FROM pdb_cypher($Q$MATCH ()-[r:V359BR {w: 1}]->() SET r.w = 11 RETURN r.w AS w$Q$) r;
SELECT r AS v359b_node_set FROM pdb_cypher($Q$MATCH (n:V359BA {i: 2}) SET n.x = 1 RETURN n.x AS x$Q$) r;
SELECT count(*) AS v359b_detached FROM pdb_cypher($Q$MATCH (n:V359BA {i: 6}) DETACH DELETE n$Q$);
SELECT r AS v359b_merged FROM pdb_cypher($Q$MERGE (n:V359BA {i: 1}) ON MATCH SET n.m = 1 RETURN n.m AS m$Q$) r;
SELECT r AS v359b_removed FROM pdb_cypher($Q$MATCH (n:V359BA {i: 1}) REMOVE n.m RETURN n.m AS m$Q$) r;
SELECT r AS v359b_rel_deleted FROM pdb_cypher($Q$MATCH ()-[r:V359BR {w: 10}]->() DELETE r RETURN count(*) AS c$Q$) r;
SELECT coalesce(sum((r::jsonb->>'relationships_created')::int), 0) AS v359b_cross_created
  FROM pdb_cypher($Q$MATCH (a:V359BA {i: 1}) MATCH (b) WHERE id(b) = 9359203
    CREATE (a)-[:V359BR]->(b)$Q$) r;
RESET ROLE;
RESET plexaridb.tenant_id;
SELECT from_node, to_node, properties FROM pdb_edges
 WHERE edge_type LIKE 'V359B%' ORDER BY from_node, to_node, properties::text COLLATE "C";
SELECT node_id, properties->>'x' AS x, properties ? 'm' AS has_m
  FROM pdb_nodes WHERE node_type LIKE 'V359B%' ORDER BY 1;

-- the properties' existence probe: STABLE, STRICT, PARALLEL RESTRICTED,
-- one boolean; true for a relationship that exists apart from this
-- transaction's own writes -- not for an id naming none, nor one this
-- transaction creates; still for one it deletes
SELECT p.provolatile, p.proparallel, p.proisstrict, p.prorettype::regtype AS returns,
       pg_get_function_arguments(p.oid) AS args
  FROM pg_proc p
 WHERE p.proname = 'pdb_edge_committed' AND p.pronamespace = 'plexaridb'::regnamespace;
SELECT pdb_edge_committed(9359301) AS v359b_committed, pdb_edge_committed(9359399) AS v359b_no_such_id;
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359320, 9359201, 9359202, 'V359BR', '{}');
DELETE FROM pdb_edges_topology WHERE edge_id = 9359302;
SELECT pdb_edge_committed(9359320) AS v359b_own_new, pdb_edge_committed(9359302) AS v359b_own_deleted;
ROLLBACK;

-- a relationship's id is its identity: no role changes it -- the
-- superuser, the tables' owner, a tenant role -- so two live rows never
-- share an id for the properties to follow
\set VERBOSITY terse
UPDATE pdb_edges_topology SET edge_id = 9359302 WHERE edge_id = 9359301;
BEGIN;
GRANT SELECT ON pdb_nodes, pdb_edge_type_counts TO pdb_test_v359b_owner;
ALTER TABLE pdb_edges_topology OWNER TO pdb_test_v359b_owner;
SET LOCAL ROLE pdb_test_v359b_owner;
UPDATE pdb_edges_topology SET edge_id = 9359302 WHERE edge_id = 9359301;
ROLLBACK;
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_v359b;
UPDATE pdb_edges_topology SET edge_id = 9359398 WHERE edge_id = 9359301;
RESET ROLE;
RESET plexaridb.tenant_id;
\set VERBOSITY default
SELECT edge_id, count(*) AS v359b_rows FROM pdb_edges_topology
 WHERE edge_id IN (9359301, 9359302, 9359398) GROUP BY 1 ORDER BY 1;

-- properties for a relationship the role cannot see are refused, with no
-- tenant set, under the label list alone, the type list alone and the
-- role backstop alone: an id that names a relationship apart from this
-- transaction's own writes must be one the role sees
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9359232, 'V359BA', ARRAY['V359BA'], '{"i": 32, "tenant_id": "v359b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359310, 9359201, 9359205, 'V359BR', '{}'),
    (9359311, 9359201, 9359202, 'V359BS', '{}');
\set VERBOSITY terse
SET plexaridb.allowed_labels = 'V359BA';
SET ROLE pdb_test_v359b;
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9359310, '{"planted": "labels"}');
RESET ROLE;
RESET plexaridb.allowed_labels;
SET plexaridb.allowed_edge_types = 'V359BR';
SET ROLE pdb_test_v359b;
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9359311, '{"planted": "types"}');
RESET ROLE;
RESET plexaridb.allowed_edge_types;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_role_backstop := true) IS NOT NULL AS v359b_backstop_on;
RESET client_min_messages;
SET ROLE tenant_v359b;
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9359305, '{"planted": "backstop"}');
\set VERBOSITY default
-- and the role's own writes pass: the edge view, Cypher, pdb_create_edge,
-- a topology-first statement, properties added to its own relationship
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359330, 9359231, 9359232, 'V359BR', '{"via": "view"}');
SELECT count(*) AS v359b_backstop_cypher FROM pdb_cypher($Q$MATCH (a:V359BA {i: 31}), (b:V359BA {i: 32})
    CREATE (a)-[:V359BR {via: 'cypher'}]->(b)$Q$);
SELECT pdb_create_edge(9359231, 9359232, 'V359BR', '{"via": "function"}'::jsonb) IS NOT NULL AS v359b_backstop_function;
WITH t AS (INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id)
           SELECT 9359331, 9359231, 9359232, type_id, 1 FROM pdb_edge_type_counts WHERE edge_type = 'V359BR'
           RETURNING edge_id)
INSERT INTO pdb_edge_payload (edge_id, properties) SELECT edge_id, '{"via": "statement"}' FROM t;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9359332, 9359231, 9359232, 'V359BR', '{}');
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9359332, '{"via": "later"}');
RESET ROLE;
SELECT from_node, to_node, properties FROM pdb_edges
 WHERE from_node = 9359231 OR edge_id IN (9359305, 9359310, 9359311)
 ORDER BY from_node, properties::text;

-- the backstop's prefix is a prefix: a role named tenant_v359b is held to
-- tenant v359b; one named tenantXv359b is no tenant role (the prefix's _
-- is not a wildcard)
SET ROLE tenant_v359b;
SELECT count(*) AS v359b_prefixed_role_sees FROM pdb_nodes WHERE node_type LIKE 'V359B%';
RESET ROLE;
SET ROLE "tenantXv359b";
SELECT count(*) AS v359b_unprefixed_role_sees FROM pdb_nodes WHERE node_type LIKE 'V359B%';
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS v359b_backstop_off;
RESET client_min_messages;

-- every command the engine issues has a permissive policy on each table,
-- whatever pdb_enable_rls installs: with every rule off, with default_deny,
-- with the defaults
CREATE TEMP TABLE v359b_cmds (args TEXT, relname TEXT, cmd TEXT, permissive BOOLEAN);
SET client_min_messages = warning;
DO $$
DECLARE
    a TEXT;
BEGIN
    FOREACH a IN ARRAY ARRAY[
        'enforce_labels := false, enforce_edge_types := false, enforce_tenant := false, enforce_operations := false',
        'default_deny := true, enforce_role_backstop := true',
        ''] LOOP
        EXECUTE format('SELECT pdb_enable_rls(%s)', a);
        INSERT INTO v359b_cmds
        SELECT a, c.relname, cmd.c,
               EXISTS (SELECT 1 FROM pg_policy p
                        WHERE p.polrelid = c.oid AND p.polpermissive
                          AND p.polcmd IN (cmd.c, '*'))
          FROM pg_class c
          CROSS JOIN (VALUES ('r'), ('a'), ('w'), ('d')) cmd(c)
         WHERE c.oid IN ('pdb_nodes'::regclass, 'pdb_edges_topology'::regclass,
                         'pdb_edge_payload'::regclass);
    END LOOP;
END $$;
RESET client_min_messages;
SELECT count(*) AS v359b_commands, count(*) FILTER (WHERE NOT permissive) AS v359b_unadmitted
  FROM v359b_cmds;

-- no write the policies refuse is a silent no-op: as the tenant role, for
-- every node and relationship it can see, an UPDATE or DELETE by id either
-- changes the row or raises (each rolled back)
CREATE TABLE public.v359b_silent (kind TEXT, id BIGINT, cmd TEXT);
GRANT ALL ON public.v359b_silent TO pdb_test_v359b;
CREATE FUNCTION public.v359b_probe()
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
    r RECORD;
    n BIGINT;
    scope TEXT;
BEGIN
    FOR r IN SELECT 'node' AS kind, node_id AS id FROM pdb_nodes WHERE node_type LIKE 'V359B%'
             UNION ALL
             SELECT 'edge', edge_id FROM pdb_edges_topology WHERE edge_id BETWEEN 9359301 AND 9359399
    LOOP
        FOREACH scope IN ARRAY ARRAY['update', 'delete'] LOOP
            n := -1;
            BEGIN
                IF r.kind = 'node' AND scope = 'update' THEN
                    UPDATE pdb_nodes SET properties = properties WHERE node_id = r.id;
                ELSIF r.kind = 'node' THEN
                    DELETE FROM pdb_nodes WHERE node_id = r.id;
                ELSIF scope = 'update' THEN
                    UPDATE pdb_edges_topology SET graph_id = graph_id WHERE edge_id = r.id;
                ELSE
                    DELETE FROM pdb_edges_topology WHERE edge_id = r.id;
                END IF;
                GET DIAGNOSTICS n = ROW_COUNT;
                RAISE EXCEPTION USING ERRCODE = 'P0004';   -- undo the write
            EXCEPTION
                WHEN assert_failure THEN
                    IF n = 0 THEN
                        INSERT INTO public.v359b_silent VALUES (r.kind, r.id, scope);
                    END IF;
                WHEN OTHERS THEN
                    NULL;                                  -- refused: it raised
            END;
        END LOOP;
    END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION public.v359b_probe() TO pdb_test_v359b;
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_v359b;
SELECT public.v359b_probe();
RESET ROLE;
SET plexaridb.allowed_labels = 'V359BA';
SET plexaridb.allowed_edge_types = 'V359BR';
SET ROLE pdb_test_v359b;
SELECT public.v359b_probe();
RESET ROLE;
RESET plexaridb.allowed_labels;
RESET plexaridb.allowed_edge_types;
SELECT count(*) AS v359b_silent_writes FROM public.v359b_silent;
-- the probe sees a silent refusal: a delete policy that filters a visible
-- row is reported
CREATE POLICY v359b_filters ON pdb_nodes AS RESTRICTIVE FOR DELETE USING (false);
SET ROLE pdb_test_v359b;
SELECT public.v359b_probe();
RESET ROLE;
DROP POLICY v359b_filters ON pdb_nodes;
RESET plexaridb.tenant_id;
SELECT count(*) > 0 AS v359b_probe_sees_a_filter FROM public.v359b_silent WHERE cmd = 'delete';
DELETE FROM public.v359b_silent;

-- a policy on the relationships that reads their properties would recurse
-- with the properties' own: pdb_enable_rls refuses to install over one
CREATE POLICY v359b_reads_payload ON pdb_edges_topology AS RESTRICTIVE FOR SELECT
    USING ((SELECT p.properties FROM pdb_edge_payload p WHERE p.edge_id = pdb_edges_topology.edge_id) IS NOT NULL);
SET client_min_messages = warning;
\set VERBOSITY terse
SELECT pdb_enable_rls();
\set VERBOSITY default
RESET client_min_messages;
DROP POLICY v359b_reads_payload ON pdb_edges_topology;

-- with user isolation as well: its relationship policies read the creator
-- through the helpers, so the two features install in either order and a
-- read does not recurse
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS v359b_user_on;
SELECT pdb_enable_rls(enforce_role_backstop := true) IS NOT NULL AS v359b_rls_again;
RESET client_min_messages;
-- every read rule binds the writes too: each restrictive SELECT policy on
-- the three tables has UPDATE and DELETE policies with the same rule --
-- but user isolation's, whose writes the creator trigger refuses (nodes)
-- or a stricter rule holds (relationships and their properties)
SELECT r.relname, r.polname
  FROM (SELECT c.oid, c.relname, p.polname, pg_get_expr(p.polqual, p.polrelid) AS rule
          FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
         WHERE c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
           AND NOT p.polpermissive AND p.polcmd = 'r') r
 WHERE NOT EXISTS (SELECT 1 FROM pg_policy w WHERE w.polrelid = r.oid AND NOT w.polpermissive
                      AND w.polcmd = 'w' AND pg_get_expr(w.polqual, w.polrelid) = r.rule)
    OR NOT EXISTS (SELECT 1 FROM pg_policy d WHERE d.polrelid = r.oid AND NOT d.polpermissive
                      AND d.polcmd = 'd' AND pg_get_expr(d.polqual, d.polrelid) = r.rule)
 ORDER BY 1, 2;
SELECT c.relname, p.polname, pg_get_expr(p.polqual, p.polrelid) AS rule
  FROM pg_policy p JOIN pg_class c ON c.oid = p.polrelid
 WHERE c.relname = 'pdb_edges_topology' AND p.polname LIKE 'pdb_edge_user_%' ORDER BY 2;
UPDATE pdb_edge_payload SET properties = properties || '{"creator_id": "alice"}' WHERE edge_id = 9359301;
UPDATE pdb_edge_payload SET properties = properties || '{"creator_id": "bob"}' WHERE edge_id = 9359309;
UPDATE pdb_edge_payload SET properties = properties || '{"creator_id": "bob", "shared": "true"}' WHERE edge_id = 9359308;
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "alice"}' WHERE node_id IN (9359201, 9359202);
-- the helpers answer only about the session's user
SELECT e AS edge_id, pdb_edge_creator_admits(e) AS admits, pdb_edge_creator_owns(e) AS owns
  FROM unnest(ARRAY[9359301, 9359303, 9359305, 9359308, 9359309]::bigint[]) e ORDER BY 1;
SET plexaridb.current_user_id = 'alice';
SELECT e AS edge_id, pdb_edge_creator_admits(e) AS admits, pdb_edge_creator_owns(e) AS owns
  FROM unnest(ARRAY[9359301, 9359303, 9359305, 9359308, 9359309, 9359399]::bigint[]) e ORDER BY 1;
-- alice, a tenant role under tenant ta: the endpoint rule and her own;
-- bob's shared relationship and the unowned ones are visible, bob's own
-- is not
SET plexaridb.tenant_id = 'ta';
SET ROLE pdb_test_v359b;
SELECT array_agg(edge_id ORDER BY edge_id) AS v359b_alice_sees
  FROM pdb_edges WHERE edge_id BETWEEN 9359301 AND 9359399;
-- a node write she cannot make raises; one on her own node lands
\set VERBOSITY terse
SELECT * FROM pdb_cypher($Q$MATCH (n:V359BH) SET n.y = 1 RETURN n.y AS y$Q$);
\set VERBOSITY default
SELECT r AS v359b_alice_own FROM pdb_cypher($Q$MATCH (n:V359BA {i: 1}) SET n.y = 1 RETURN n.y AS y$Q$) r;
-- no silent write under user isolation either, of a node or a
-- relationship: the creator guards refuse another's with an error
DELETE FROM public.v359b_silent;
SELECT public.v359b_probe();
RESET ROLE;
RESET plexaridb.tenant_id;
RESET plexaridb.current_user_id;
SELECT count(*) AS v359b_silent_user_writes FROM public.v359b_silent;

-- the full-text documents follow their node, and are forced with it
SELECT relname, relforcerowsecurity AS forced FROM pg_class
 WHERE relname IN ('pdb_nodes', 'pdb_node_fulltext') ORDER BY 1;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS v359b_user_off;
SELECT pdb_disable_rls() IS NOT NULL AS v359b_rls_off;
RESET client_min_messages;
SELECT relname, relrowsecurity AS rls_on, relforcerowsecurity AS forced FROM pg_class
 WHERE relname IN ('pdb_nodes', 'pdb_node_fulltext') ORDER BY 1;

-- cleanup (scoped)
DROP TABLE v359b_cmds, public.v359b_silent;
DROP FUNCTION public.v359b_probe();
DELETE FROM pdb_edges WHERE edge_type LIKE 'V359B%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V359B%';
SET client_min_messages = warning;
DROP OWNED BY pdb_test_v359b;
DROP ROLE pdb_test_v359b;
DROP OWNED BY tenant_v359b;
DROP ROLE tenant_v359b;
DROP OWNED BY "tenantXv359b";
DROP ROLE "tenantXv359b";
DROP OWNED BY pdb_test_v359b_owner;
DROP ROLE pdb_test_v359b_owner;
RESET client_min_messages;

-- ============================================================================
-- Relationships under user isolation: a relationship's creator_id is in its
-- properties, and it is the user's.  aa_pdb_payload_user_guard stamps
-- properties written without one, keeps the user's own and refuses any
-- other; properties are inserted only for the user's new relationships (not
-- to claim one with no creator_id, which is read-only to users) and are
-- replaced, not deleted; a relationship written with no properties gets
-- {"creator_id": user} (pdb_edge_user_stamp).  Only its creator updates or
-- deletes a relationship (aa_pdb_edge_user_guard), for every role, with an
-- error rather than a silent no-op.  V361B labels and 93615xx / 93616xx ids
-- are this section's.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type LIKE 'V361B%';
DELETE FROM pdb_nodes WHERE node_type = 'V361B';
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_v361b;
CREATE ROLE pdb_test_v361b;
SELECT pdb_grant_tenant_access('pdb_test_v361b') IS NOT NULL AS v361b_granted;
RESET client_min_messages;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361501, 'V361B', ARRAY['V361B'], '{"i": 1, "creator_id": "alice"}'),
    (9361502, 'V361B', ARRAY['V361B'], '{"i": 2, "creator_id": "alice"}'),
    (9361503, 'V361B', ARRAY['V361B'], '{"i": 3, "creator_id": "alice"}'),
    (9361504, 'V361B', ARRAY['V361B'], '{"i": 4, "creator_id": "alice"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9361601, 9361501, 9361502, 'V361BR', '{"creator_id": "bob", "shared": "true"}'),
    (9361602, 9361501, 9361502, 'V361BR', '{}'),
    (9361603, 9361501, 9361502, 'V361BR', '{"creator_id": "bob"}'),
    (9361604, 9361503, 9361502, 'V361BR', '{}');
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS v361b_user_on;
RESET client_min_messages;
SELECT tgname, tgrelid::regclass AS on_table FROM pg_trigger
 WHERE tgname IN ('aa_pdb_payload_user_guard', 'aa_pdb_edge_user_guard', 'ab_pdb_edge_user_stamp',
                  'trg_pdb_edges_creator')
 ORDER BY 1;

-- as a role row security applies to: the relationships she writes are hers
-- -- through the edge view with properties and without, Cypher with and
-- without, pdb_create_edge
SET plexaridb.current_user_id = 'alice';
SET ROLE pdb_test_v361b;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9361610, 9361501, 9361502, 'V361BR', '{}'),
    (9361611, 9361501, 9361502, 'V361BR', '{"w": 1}');
SELECT count(*) AS v361b_cypher FROM pdb_cypher($Q$MATCH (a:V361B {i: 1}), (b:V361B {i: 2})
    CREATE (a)-[:V361BC {w: 2}]->(b) CREATE (a)-[:V361BC]->(b)$Q$);
SELECT pdb_create_edge(9361501, 9361502, 'V361BF', '{"w": 3}'::jsonb) IS NOT NULL AS v361b_function;
-- another user's creator_id, through the view or Cypher, is refused, and
-- so is giving her own relationship away
\set VERBOSITY terse
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9361612, 9361501, 9361502, 'V361BR', '{"creator_id": "bob"}');
SELECT * FROM pdb_cypher($Q$MATCH (a:V361B {i: 1}), (b:V361B {i: 2})
    CREATE (a)-[r:V361BR {creator_id: 'bob'}]->(b) RETURN r$Q$);
UPDATE pdb_edges SET properties = '{"creator_id": "bob"}' WHERE edge_id = 9361611;
-- the unowned relationship is read-only: no properties are inserted for
-- it, directly or through the view
INSERT INTO pdb_edge_payload (edge_id, properties) VALUES (9361602, '{"creator_id": "alice"}');
UPDATE pdb_edges SET properties = '{"creator_id": "alice"}' WHERE edge_id = 9361602;
-- another's, shared or not, and the unowned: an update or a delete raises
UPDATE pdb_edges SET properties = '{"x": 1}' WHERE edge_id = 9361601;
DELETE FROM pdb_edges WHERE edge_id = 9361601;
DELETE FROM pdb_edges_topology WHERE edge_id = 9361602;
SELECT * FROM pdb_cypher($Q$MATCH ()-[r:V361BR]->() SET r.y = 1 RETURN count(r) AS c$Q$);
-- her own properties are replaced, not deleted
DELETE FROM pdb_edge_payload WHERE edge_id = 9361611;
-- her node with a relationship that is not hers is not detached
SELECT * FROM pdb_cypher($Q$MATCH (n:V361B {i: 3}) DETACH DELETE n$Q$);
\set VERBOSITY default
-- emptied properties keep her creator_id, through the view and Cypher;
-- her own relationships are updated and deleted, and her node with only
-- her own relationship is detached and deleted
UPDATE pdb_edges SET properties = '{}' WHERE edge_id = 9361610;
SELECT r AS v361b_removed FROM pdb_cypher($Q$MATCH ()-[r:V361BR {w: 1}]->() REMOVE r.w RETURN r$Q$) r;
UPDATE pdb_edges SET properties = '{"z": 1}' WHERE edge_id = 9361610;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9361613, 9361501, 9361502, 'V361BR', '{}'),
    (9361615, 9361504, 9361502, 'V361BR', '{}');
DELETE FROM pdb_edges WHERE edge_id = 9361613;
SELECT count(*) AS v361b_detached FROM pdb_cypher($Q$MATCH (n:V361B {i: 4}) DETACH DELETE n$Q$);
RESET ROLE;

-- as the superuser, which row security does not hold: the guards refuse
-- the same writes
\set VERBOSITY terse
UPDATE pdb_edges_topology SET graph_id = graph_id WHERE edge_id = 9361603;
DELETE FROM pdb_edges WHERE edge_id = 9361603;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9361614, 9361501, 9361502, 'V361BR', '{"creator_id": "bob"}');
\set VERBOSITY default
-- the guard is what refuses: disabled, the superuser's delete of bob's
-- relationship lands
BEGIN;
ALTER TABLE pdb_edges_topology DISABLE TRIGGER aa_pdb_edge_user_guard;
DELETE FROM pdb_edges WHERE edge_id = 9361603;
SELECT count(*) AS v361b_unguarded_left FROM pdb_edges_topology WHERE edge_id = 9361603;
ROLLBACK;

-- with a tenant as well: the stamped properties carry no tenant_id, which
-- a relationship between the tenant's nodes needs none of
SET plexaridb.tenant_id = 't361b';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9361505, 'V361B', ARRAY['V361B'], '{"i": 5}'), (9361506, 'V361B', ARRAY['V361B'], '{"i": 6}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9361616, 9361505, 9361506, 'V361BT', '{}');
RESET plexaridb.tenant_id;
RESET plexaridb.current_user_id;

-- what was written, read unscoped: every relationship of alice's carries
-- her creator_id; bob's and the unowned ones are unchanged
SELECT edge_type, properties->>'creator_id' AS creator, properties - 'creator_id' AS rest
  FROM pdb_edges WHERE edge_type LIKE 'V361B%'
 ORDER BY edge_type, (properties - 'creator_id')::text COLLATE "C",
          properties->>'creator_id' COLLATE "C" NULLS FIRST;
SELECT node_id FROM pdb_nodes WHERE node_type = 'V361B' ORDER BY 1;

-- cleanup (scoped)
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS v361b_user_off;
DELETE FROM pdb_edges WHERE edge_type LIKE 'V361B%';
DELETE FROM pdb_nodes WHERE node_type = 'V361B';
DROP OWNED BY pdb_test_v361b;
DROP ROLE pdb_test_v361b;
RESET client_min_messages;

-- ====================================================================
-- A restricted session reaches no admin command, no other session, no
-- shared catalog and no session state.  Restricted is any scope setting
-- non-default, row security confining the role (not through FORCE on the
-- owner), or a switched identity (SET ROLE, SET SESSION AUTHORIZATION).
-- The administrative commands are refused there; SHOW TRANSACTIONS and
-- SHOW DATABASES are confined to the session; USE and the read-only SHOWs
-- run; CALL set_config, by every route, is refused, so a tenant cannot
-- climb back to the login.  An unrestricted superuser keeps every command.
-- The direct-login cases (row security alone, the forced owner,
-- row_security = off) are test/tap/t/028_restricted_session.pl's.  W402
-- labels, 9402xxx ids and the w402 roles are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS tenant_w402a;
DROP ROLE IF EXISTS tenant_w402b;
CREATE ROLE tenant_w402a;
CREATE ROLE tenant_w402b;
SELECT pdb_grant_tenant_access('tenant_w402a') IS NOT NULL AS granted_a;
SELECT pdb_grant_tenant_access('tenant_w402b') IS NOT NULL AS granted_b;
RESET client_min_messages;
-- two tenants' nodes, and a named graph holding tenant b's node alone
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9402001, 'W402N', ARRAY['W402N'], '{"i": 1, "tenant_id": "w402a"}'),
    (9402002, 'W402N', ARRAY['W402N'], '{"i": 2, "tenant_id": "w402b"}');
SELECT pdb_create_graph('w402b_graph') > 0 AS graph_made;
SELECT pdb_add_node_to_graph(9402002, 'w402b_graph') AS b_in_graph;
-- a user procedure and a UDF the owner registers
SELECT * FROM pdb_cypher('CREATE PROCEDURE w402.ping() :: (ok :: INTEGER)');
SELECT pdb_register_cypher_function('w402.twice', '$1 * 2', 1, 'doubles') IS NOT NULL AS udf_registered;
SELECT current_user AS w402_login \gset

-- A statement's outcome, its effects rolled back: 'ran', or the error.
CREATE FUNCTION public.w402_try(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    BEGIN
        PERFORM count(*) FROM plexaridb.pdb_cypher(q);
        RAISE EXCEPTION 'w402 rollback';
    EXCEPTION WHEN OTHERS THEN
        RETURN CASE WHEN SQLERRM = 'w402 rollback' THEN 'ran' ELSE 'error: ' || SQLERRM END;
    END;
END $$;
-- The outcome of `q` in a session kind, the kind set and reset around it:
-- an unrestricted superuser, a superuser under a scope setting, the role
-- backstop's tenant (SET SESSION AUTHORIZATION) and a SET ROLE tenant.
CREATE FUNCTION public.w402_as(kind text, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE outcome text;
BEGIN
    CASE kind
        WHEN 'scoped' THEN PERFORM set_config('plexaridb.tenant_id', 'w402a', false);
        WHEN 'backstop' THEN SET SESSION AUTHORIZATION tenant_w402a;
        WHEN 'set role' THEN SET ROLE tenant_w402a;
        ELSE NULL;
    END CASE;
    outcome := public.w402_try(q);
    RESET ROLE;
    RESET SESSION AUTHORIZATION;
    RESET plexaridb.tenant_id;
    RETURN outcome;
END $$;
-- Each escape form, run for real (not rolled back): its outcome, whether
-- the session and current user are the ones it started with, and how many
-- W402N nodes the session sees afterwards.  An escape that landed is
-- undone before the next form.
CREATE FUNCTION public.w402_escape(login text)
RETURNS TABLE (form text, outcome text, session_user_kept boolean,
               current_user_kept boolean, nodes_seen bigint)
LANGUAGE plpgsql AS $$
DECLARE
    s0 name := session_user;
    c0 name := current_user;
    f record;
    r text;
BEGIN
    FOR f IN SELECT * FROM (VALUES
        (1, 'CALL set_config session_authorization',
            format($q$CALL set_config('session_authorization', %L, false) YIELD set_config RETURN set_config$q$, login)),
        (2, 'CALL set_config role',
            format($q$CALL set_config('role', %L, false) YIELD set_config RETURN set_config$q$, login)),
        (3, 'CALL set_config role none',
            $q$CALL set_config('role', 'none', false) YIELD set_config RETURN set_config$q$),
        (4, 'count pushdown',
            format($q$CALL set_config('session_authorization', %L, false) YIELD set_config RETURN count(*) AS c$q$, login)),
        (5, 'pdb_sql IN',
            format($q$MATCH (n:W402N) WHERE id(n) IN pdb_sql("SELECT 9402001 FROM (SELECT set_config('session_authorization', %L, false)) s") RETURN id(n) AS id$q$, login)),
        (6, 'apoc.cypher.run',
            format($q$CALL apoc.cypher.run("CALL set_config('session_authorization', %L, false) YIELD set_config RETURN set_config", {}) YIELD value RETURN value$q$, login))
    ) AS v(ord, form, q) ORDER BY ord LOOP
        BEGIN
            SELECT string_agg(x::text, ', ') INTO r FROM plexaridb.pdb_cypher(f.q) x;
            outcome := 'ran: ' || coalesce(r, '');
        EXCEPTION WHEN OTHERS THEN
            outcome := 'error: ' || SQLERRM;
        END;
        form := f.form;
        session_user_kept := session_user = s0;
        current_user_kept := current_user = c0;
        SELECT count(*) INTO nodes_seen FROM plexaridb.pdb_cypher('MATCH (n:W402N) RETURN n');
        RETURN NEXT;
        IF NOT (session_user_kept AND current_user_kept) THEN
            EXECUTE format('SET SESSION AUTHORIZATION %I', s0);
            IF c0 <> s0 THEN
                EXECUTE format('SET ROLE %I', c0);
            END IF;
        END IF;
    END LOOP;
END $$;

SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_') IS NOT NULL AS rls_on;
RESET client_min_messages;

-- ---- every admin node in each session kind ----
-- The superuser runs each; the scoped superuser, the backstop tenant and
-- the SET ROLE tenant are refused every command that writes a shared
-- catalog or reaches another session, and run the rest.
SELECT c.cmd,
       public.w402_as('superuser', c.cmd) AS superuser,
       public.w402_as('scoped', c.cmd) AS scoped,
       public.w402_as('backstop', c.cmd) AS backstop,
       public.w402_as('set role', c.cmd) AS set_role
  FROM unnest(ARRAY[
        'CREATE DATABASE w402_new',
        'DROP DATABASE w402b_graph',
        'CREATE PROCEDURE w402.sneak() :: (y :: INTEGER)',
        'DROP PROCEDURE w402.ping',
        'CREATE CONSTRAINT w402_c FOR (n:W402N) REQUIRE n.i IS :: INTEGER',
        'DROP CONSTRAINT w402_c',
        'CREATE INDEX FOR (n:W402N) ON (n.i)',
        'DROP INDEX w402_idx',
        'TERMINATE TRANSACTIONS 999999',
        'ANALYZE GRAPH',
        'SHOW TRANSACTIONS',
        'SHOW DATABASES',
        'USE w402b_graph RETURN 1 AS ok',
        'USE w402b_graph CREATE CONSTRAINT w402_u FOR (n:W402N) REQUIRE n.i IS :: INTEGER',
        'USE w402b_graph TERMINATE TRANSACTIONS 999999',
        'USE w402b_graph SHOW CONSTRAINTS',
        'SHOW CONSTRAINTS',
        'SHOW INDEXES',
        'SHOW FUNCTIONS',
        'SHOW PROCEDURES',
        'SHOW SETTINGS']) WITH ORDINALITY AS c(cmd, ord)
 ORDER BY c.ord;
-- nothing the refused commands named was written or removed
SELECT (SELECT count(*) FROM pdb_graphs WHERE graph_name IN ('w402_new', 'w402b_graph')) AS graphs,
       (SELECT count(*) FROM pdb_user_procedures WHERE proc_name LIKE 'w402.%') AS procedures;

-- ---- CALL set_config, by every route, in each tenant kind ----
-- With no grant on pdb_user_procedures: the backstop tenant, a SET ROLE
-- tenant and a SET LOCAL ROLE tenant.  Every form is refused, the session
-- and current user are unchanged, and the next MATCH still sees the
-- tenant's one node.
SET SESSION AUTHORIZATION tenant_w402a;
SELECT * FROM public.w402_escape(:'w402_login');
RESET SESSION AUTHORIZATION;
SET ROLE tenant_w402a;
SELECT * FROM public.w402_escape(:'w402_login');
RESET ROLE;
BEGIN;
SET LOCAL ROLE tenant_w402a;
SELECT * FROM public.w402_escape(:'w402_login');
ROLLBACK;

-- ---- the confinements ----
-- SHOW DATABASES: tenant a sees the default graph alone, never tenant b's
-- graph; tenant b sees the graph holding its node; the superuser sees all
SET SESSION AUTHORIZATION tenant_w402a;
SELECT r->'databases' @> '[{"name": "w402b_graph"}]'::jsonb AS a_lists_b_graph,
       r->'databases' @> '[{"name": "default"}]'::jsonb AS a_lists_default
  FROM pdb_cypher('SHOW DATABASES') r;
-- USE of b's graph runs, and reads none of b's nodes
SELECT r->>'c' AS a_in_b_graph
  FROM pdb_cypher('USE w402b_graph MATCH (n:W402N) RETURN count(n) AS c') r;
-- USE of a name that does not exist still reports DatabaseNotFound
\set VERBOSITY terse
SELECT * FROM pdb_cypher('USE w402_absent RETURN 1 AS ok');
\set VERBOSITY default
-- a UDF and an admitted apoc function answer, though neither bodies
-- catalog is the tenant's to read
SELECT r->>'v' AS udf_value FROM pdb_cypher('RETURN w402.twice(21) AS v') r;
SELECT r->>'s' AS apoc_sum FROM pdb_cypher('RETURN apoc.coll.sum([1, 2, 3]) AS s') r;
\set VERBOSITY terse
SELECT body FROM pdb_cypher_udfs WHERE func_name = 'w402.twice';
SELECT proc_name FROM pdb_user_procedures WHERE proc_name = 'w402.ping';
\set VERBOSITY default
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION tenant_w402b;
SELECT r->'databases' @> '[{"name": "w402b_graph"}]'::jsonb AS b_lists_b_graph
  FROM pdb_cypher('SHOW DATABASES') r;
SELECT r->>'c' AS b_in_b_graph
  FROM pdb_cypher('USE w402b_graph MATCH (n:W402N) RETURN count(n) AS c') r;
RESET SESSION AUTHORIZATION;
SELECT r->'databases' @> '[{"name": "w402b_graph"}]'::jsonb AS super_lists_b_graph
  FROM pdb_cypher('SHOW DATABASES') r;
-- SHOW TRANSACTIONS: under a scope, the session's own backend alone
BEGIN;
SET LOCAL plexaridb.tenant_id = 'w402a';
SELECT jsonb_array_length(r) AS scoped_txn_rows,
       (r->0->>'transaction_id')::int = pg_backend_pid() AS is_self
  FROM pdb_cypher('SHOW TRANSACTIONS') r;
ROLLBACK;

-- ---- the identity arm alone: no row security, no scope ----
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w402_rls_off;
RESET client_min_messages;
-- SET ROLE, then CALL set_config('role', 'none') is refused: the role
-- stays, and with it what the role may do
SET ROLE tenant_w402a;
SELECT form, outcome, session_user_kept, current_user_kept
  FROM public.w402_escape(:'w402_login') WHERE form = 'CALL set_config role none';
RESET ROLE;
-- an unrestricted superuser keeps CALL set_config
SELECT r->>'set_config' AS super_set_config
  FROM pdb_cypher($q$CALL set_config('application_name', 'w402super', false) YIELD set_config RETURN set_config$q$) r;
RESET application_name;

-- cleanup (scoped)
SET client_min_messages = warning;
DROP FUNCTION public.w402_escape(text);
DROP FUNCTION public.w402_as(text, text);
DROP FUNCTION public.w402_try(text);
SELECT * FROM pdb_cypher('DROP PROCEDURE w402.ping');
DELETE FROM pdb_cypher_udfs WHERE func_name = 'w402.twice';
SELECT pdb_remove_node_from_graph(9402002, 'w402b_graph') AS b_removed;
SELECT pdb_drop_graph('w402b_graph') IS NOT NULL AS graph_dropped;
DELETE FROM pdb_nodes WHERE node_type = 'W402N';
DROP OWNED BY tenant_w402a;
DROP OWNED BY tenant_w402b;
DROP ROLE tenant_w402a;
DROP ROLE tenant_w402b;
RESET client_min_messages;

-- ====================================================================
-- Named-graph membership is judged by what it names.  A graph belongs to
-- no tenant; under tenant T every row written to or removed from
-- pdb_node_graphs names one of T's nodes, and every row of pdb_edge_scope
-- a relationship whose endpoints are T's -- through every membership
-- function, raw DML, MERGE and COPY.  A removed row whose node or
-- relationship is gone passes only when this transaction deleted it under
-- T's guard.  TRUNCATE of a graph table and every write of the graph
-- catalog are refused under a tenant or a user, and so are the owner's
-- bulk membership tools.  User isolation's guard binds the same way, for
-- every role.  W403 labels, 9403xxx ids and the w403 roles are this
-- section's own.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w403;
CREATE ROLE pdb_test_w403;
SELECT pdb_grant_tenant_access('pdb_test_w403') IS NOT NULL AS w403_granted;
RESET client_min_messages;
-- ta owns 9403001, 9403002 and 9403005; tb owns 9403003 and 9403004.
-- 9403101 is ta's relationship, 9403102 tb's, and 9403105 crosses (made
-- without a tenant).  9403001-9403004 are in w403g; 9403005 is in w403g2.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9403001, 'W403N', ARRAY['W403N'], '{"i": 1, "tenant_id": "ta"}'),
    (9403002, 'W403N', ARRAY['W403N'], '{"i": 2, "tenant_id": "ta"}'),
    (9403003, 'W403N', ARRAY['W403N'], '{"i": 3, "tenant_id": "tb"}'),
    (9403004, 'W403N', ARRAY['W403N'], '{"i": 4, "tenant_id": "tb"}'),
    (9403005, 'W403N', ARRAY['W403N'], '{"i": 5, "tenant_id": "ta"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9403101, 9403001, 9403002, 'W403R', '{}'),
    (9403102, 9403003, 9403004, 'W403R', '{}');
SELECT pdb_create_graph('w403g') AS w403g \gset
SELECT pdb_create_graph('w403g2') AS w403g2 \gset
SELECT count(*) AS w403_added
  FROM generate_series(9403001, 9403004) n, LATERAL pdb_add_node_to_graph(n, 'w403g');
SELECT pdb_add_node_to_graph(9403005, 'w403g2') AS w403_fifth_added;
-- the membership guard: six statement triggers, enabled, revoked from PUBLIC
SELECT tgname, tgrelid::regclass AS tbl, tgenabled, (tgtype & 1) = 0 AS per_statement
  FROM pg_trigger
 WHERE tgfoid = 'plexaridb.pdb_membership_tenant_guard()'::regprocedure
 ORDER BY 2, 1;
SELECT has_function_privilege('public', 'plexaridb.pdb_membership_tenant_guard()', 'EXECUTE')
       AS public_may_call;

-- The outcome of a statement, rolled back: 'ran' and the membership rows of
-- this section's nodes and relationships it left, or the error.
CREATE FUNCTION public.w403_try(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE members bigint;
BEGIN
    BEGIN
        EXECUTE q;
        SELECT (SELECT count(*) FROM plexaridb.pdb_node_graphs WHERE node_id BETWEEN 9403001 AND 9403099)
             + (SELECT count(*) FROM plexaridb.pdb_edge_scope WHERE edge_id BETWEEN 9403101 AND 9403199)
          INTO members;
        RAISE EXCEPTION 'w403 rollback %', members;
    EXCEPTION WHEN OTHERS THEN
        RETURN CASE WHEN SQLERRM LIKE 'w403 rollback %'
                    THEN 'ran, ' || substr(SQLERRM, 15) || ' members'
                    ELSE 'error: ' || SQLERRM END;
    END;
END $$;
SELECT (SELECT count(*) FROM pdb_node_graphs WHERE node_id BETWEEN 9403001 AND 9403099)
     + (SELECT count(*) FROM pdb_edge_scope WHERE edge_id BETWEEN 9403101 AND 9403199)
       AS w403_members_before;

-- ---- every membership write, under tenant ta, on ta's rows and tb's ----
SET plexaridb.tenant_id = 'ta';
SELECT f.form, public.w403_try(format(f.q, f.own)) AS own, public.w403_try(format(f.q, f.other)) AS other
  FROM (VALUES
    (1, 'add by name', 'SELECT pdb_add_node_to_graph(%s, ''w403g2'')', '9403001', '9403003'),
    (2, 'add by id', 'SELECT pdb_add_node_to_graph_id(%s, ' || :w403g2 || ')', '9403001', '9403003'),
    (3, 'remove by name', 'SELECT pdb_remove_node_from_graph(%s, ''w403g'')', '9403001', '9403003'),
    (4, 'remove by id', 'SELECT pdb_remove_node_from_graph_id(%s, ' || :w403g || ')', '9403001', '9403003'),
    (5, 'delete node in graph', 'SELECT pdb_delete_node_in_graph(%s, ''w403g'')', '9403002', '9403004'),
    (6, 'create edge in graph', 'SELECT pdb_create_edge_in_graph(%s, ''W403R'', ''{}'', ''w403g2'')',
        '9403001, 9403002', '9403003, 9403004'),
    (7, 'delete edge in graph', 'SELECT pdb_delete_edge_in_graph(%s, ''w403g'')', '9403101', '9403102'),
    (8, 'purge node', 'SELECT pdb_purge_node(%s)', '9403002', '9403004'),
    (9, 'purge edge', 'SELECT pdb_purge_edge(%s)', '9403101', '9403102'),
    (10, 'apoc graph delete node',
        'SELECT set_config(''plexaridb.current_graph'', ''w403g'', true) IS NULL OR apoc__graph_delete_node(%s)',
        '9403002', '9403004'),
    (11, 'apoc graph delete edge',
        'SELECT set_config(''plexaridb.current_graph'', ''w403g'', true) IS NULL OR apoc__graph_delete_edge(%s)',
        '9403101', '9403102'),
    (12, 'INSERT', 'INSERT INTO pdb_node_graphs VALUES (%s, ' || :w403g2 || ')', '9403001', '9403003'),
    (13, 'INSERT ON CONFLICT DO UPDATE',
        'INSERT INTO pdb_node_graphs VALUES (%s, ' || :w403g || ') ON CONFLICT (node_id, graph_id) '
        'DO UPDATE SET graph_id = ' || :w403g2, '9403001', '9403003'),
    (14, 'UPDATE', 'UPDATE pdb_node_graphs SET graph_id = ' || :w403g2 || ' WHERE node_id = %s',
        '9403001', '9403003'),
    (15, 'DELETE', 'DELETE FROM pdb_node_graphs WHERE node_id = %s', '9403001', '9403003'),
    (16, 'MERGE',
        'MERGE INTO pdb_node_graphs t USING (SELECT %s::bigint AS n) s ON t.node_id = s.n '
        'WHEN MATCHED THEN DELETE', '9403001', '9403003'),
    (17, 'COPY',
        'COPY pdb_node_graphs (node_id, graph_id) FROM PROGRAM ''printf "%s\t' || :w403g2 || '\n"''',
        '9403001', '9403003'),
    (18, 'relationship INSERT', 'INSERT INTO pdb_edge_scope VALUES (%s, ' || :w403g2 || ')',
        '9403101', '9403102'),
    (19, 'relationship UPDATE', 'UPDATE pdb_edge_scope SET graph_id = ' || :w403g2 || ' WHERE edge_id = %s',
        '9403101', '9403102'),
    (20, 'relationship DELETE', 'DELETE FROM pdb_edge_scope WHERE edge_id = %s', '9403101', '9403102'),
    (21, 'node DELETE (the cascade)', 'DELETE FROM pdb_nodes WHERE node_id = %s', '9403005', '9403004'),
    (22, 'relationship DELETE (the cascade)', 'DELETE FROM pdb_edges WHERE edge_id = %s', '9403101', '9403102')
  ) AS f(ord, form, q, own, other)
 ORDER BY f.ord;
-- a node created in a graph is stamped with the tenant, so it is the tenant's
SELECT public.w403_try('SELECT pdb_create_node_in_graph(9403010, ''W403N'', ''{}'', ''w403g'')')
       AS create_node_in_graph;

-- ---- TRUNCATE, the graph catalog and the owner's bulk tools ----
-- (a temporary graph is a catalog row too: refused with pdb_create_graph)
SET client_min_messages = warning;
SELECT f.q AS form, public.w403_try(f.q) AS outcome
  FROM (VALUES
    (1, 'TRUNCATE pdb_node_graphs'), (2, 'TRUNCATE pdb_edge_scope'),
    (3, 'TRUNCATE pdb_nodes'), (4, 'TRUNCATE pdb_edges_topology'), (5, 'TRUNCATE pdb_edge_payload'),
    (6, 'TRUNCATE pdb_node_embeddings'), (7, 'TRUNCATE pdb_node_fulltext'),
    (8, 'TRUNCATE pdb_graphs CASCADE'),
    (9, 'INSERT INTO pdb_graphs (graph_name) VALUES (''w403new'')'),
    (10, 'UPDATE pdb_graphs SET graph_name = ''w403moved'' WHERE graph_name = ''w403g2'''),
    (11, 'DELETE FROM pdb_graphs WHERE graph_name = ''w403g2'''),
    (12, 'SELECT pdb_create_graph(''w403new'')'),
    (13, 'SELECT pdb_drop_graph(''w403g'')'),
    (14, 'SELECT pdb_membership_migrate()'),
    (15, 'SELECT pdb_scope_backfill()'),
    (16, 'SELECT pdb_graph_bulk_load(''SELECT 1::bigint AS from_node, 2::bigint AS to_node'', NULL, ''w403g2'')'),
    (17, 'SELECT pdb_graph_store_build()'),  -- bare-build: the call is text another statement runs
    (18, 'SELECT * FROM (SELECT set_config(''pdb.session_id'', ''w403s'', true)) s, '
         'LATERAL pdb_create_temp_graph(''w403t'')')
  ) AS f(ord, q) ORDER BY f.ord;
RESET client_min_messages;
-- Cypher's CREATE and DROP DATABASE are refused too
SELECT public.w403_try('SELECT count(*) FROM pdb_cypher(''CREATE DATABASE w403cy'')') LIKE 'error:%'
       AS cypher_create_refused,
       public.w403_try('SELECT count(*) FROM pdb_cypher(''DROP DATABASE w403g'')') LIKE 'error:%'
       AS cypher_drop_refused;
RESET plexaridb.tenant_id;
-- nothing a refused TRUNCATE named was emptied
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'W403N') AS w403_nodes,
       (SELECT count(*) FROM pdb_graphs WHERE graph_name LIKE 'w403%') AS w403_graphs;

-- ---- a crossing relationship refuses the whole call, both ways ----
-- 9403105 joins ta's 9403005 to tb's 9403003, which is in w403g.  Adding
-- 9403005 to w403g sweeps the crossing relationship in; removing it, once it
-- is in, strips it; DETACH DELETE in the graph removes it.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9403105, 9403005, 9403003, 'W403X', '{}');
SET plexaridb.tenant_id = 'ta';
SELECT public.w403_try('SELECT pdb_add_node_to_graph(9403005, ''w403g'')') AS add_crossing;
RESET plexaridb.tenant_id;
SELECT pdb_add_node_to_graph(9403005, 'w403g') AS w403_crossing_in;
SET plexaridb.tenant_id = 'ta';
SELECT public.w403_try('SELECT pdb_remove_node_from_graph(9403005, ''w403g'')') AS remove_crossing,
       public.w403_try('SELECT count(*) FROM pdb_cypher(''USE w403g MATCH (n:W403N {i: 5}) DETACH DELETE n'')')
       AS detach_delete_crossing;
RESET plexaridb.tenant_id;

-- ---- an orphan's membership is not removed under a tenant ----
-- a membership row whose node is gone, left by a write with the triggers
-- off: a tenant cannot remove it, since this transaction did not delete the
-- node as the tenant's; without a tenant it goes
BEGIN;
SET LOCAL session_replication_role = replica;
INSERT INTO pdb_node_graphs VALUES (9403099, :w403g);
COMMIT;
SET plexaridb.tenant_id = 'ta';
SELECT public.w403_try('DELETE FROM pdb_node_graphs WHERE node_id = 9403099') AS orphan_removal;
RESET plexaridb.tenant_id;
DELETE FROM pdb_node_graphs WHERE node_id = 9403099;

-- ---- a delete rolled back to a savepoint records nothing ----
-- ta deletes its own node inside a savepoint and rolls it back; the node is
-- then removed without a tenant and the triggers off, leaving its
-- membership.  Back under ta, that membership is judged afresh: refused.
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ta';
SAVEPOINT w403s;
DELETE FROM pdb_edges WHERE edge_id = 9403101;
DELETE FROM pdb_nodes WHERE node_id = 9403002;
ROLLBACK TO SAVEPOINT w403s;
SET LOCAL plexaridb.tenant_id = '';
SET LOCAL session_replication_role = replica;
DELETE FROM pdb_edges_topology WHERE edge_id = 9403101;
DELETE FROM pdb_nodes WHERE node_id = 9403002;
SET LOCAL session_replication_role = origin;
SET LOCAL plexaridb.tenant_id = 'ta';
SELECT public.w403_try('DELETE FROM pdb_node_graphs WHERE node_id = 9403002') AS after_rolled_back_delete;
ROLLBACK;
-- and committed in its savepoint, the same delete lets the membership go
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ta';
SAVEPOINT w403s;
DELETE FROM pdb_edges WHERE edge_id = 9403101;
DELETE FROM pdb_nodes WHERE node_id = 9403002;
RELEASE SAVEPOINT w403s;
SELECT count(*) AS w403_own_membership_left FROM pdb_node_graphs WHERE node_id = 9403002;
ROLLBACK;

-- ---- a tenant role (its grant: SELECT and DELETE) ----
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ta';
SET LOCAL ROLE pdb_test_w403;
SELECT public.w403_try('DELETE FROM pdb_node_graphs WHERE node_id = 9403003') AS role_other,
       public.w403_try('DELETE FROM pdb_node_graphs WHERE node_id = 9403001') AS role_own,
       public.w403_try('SELECT pdb_remove_node_from_graph_id(9403003, ' || :w403g || ')') AS role_remove_other;
ROLLBACK;

-- ---- the guard is what refuses: dropped, tb's membership goes ----
BEGIN;
DROP TRIGGER aa_pdb_membership_tenant_guard_del ON pdb_node_graphs;
SET LOCAL plexaridb.tenant_id = 'ta';
DELETE FROM pdb_node_graphs WHERE node_id = 9403003;
SELECT count(*) AS w403_unguarded_left FROM pdb_node_graphs WHERE node_id = 9403003;
ROLLBACK;

-- ---- user isolation: the user's entry point, for every role ----
-- as the superuser with current_user_id set: alice adds and removes her own
-- node, and neither bob's nor its relationship's membership
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "alice"}' WHERE node_id = 9403001;
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "bob"}' WHERE node_id = 9403002;
UPDATE pdb_edges SET properties = '{"creator_id": "bob"}' WHERE edge_id = 9403101;
SET client_min_messages = warning;
SELECT pdb_enable_user_isolation() IS NOT NULL AS w403_user_on;
RESET client_min_messages;
SELECT tgname, tgrelid::regclass AS tbl FROM pg_trigger
 WHERE tgfoid = 'plexaridb.pdb_membership_user_guard()'::regprocedure ORDER BY 2, 1;
SET plexaridb.current_user_id = 'alice';
SELECT public.w403_try('SELECT pdb_add_node_to_graph(9403001, ''w403g2'')') AS user_add_own,
       public.w403_try('SELECT pdb_add_node_to_graph(9403002, ''w403g2'')') AS user_add_other,
       public.w403_try('SELECT pdb_remove_node_from_graph(9403002, ''w403g'')') AS user_remove_other,
       public.w403_try('DELETE FROM pdb_edge_scope WHERE edge_id = 9403101') AS user_remove_other_rel;
SELECT f.q AS form, public.w403_try(f.q) AS outcome
  FROM (VALUES
    (1, 'TRUNCATE pdb_node_graphs'), (2, 'SELECT pdb_create_graph(''w403u'')'),
    (3, 'SELECT pdb_membership_migrate()'), (4, 'SELECT pdb_scope_backfill()'),
    (5, 'SELECT pdb_graph_bulk_load(''SELECT 1::bigint AS from_node, 2::bigint AS to_node'', NULL, ''w403g2'')')
  ) AS f(ord, q) ORDER BY f.ord;
RESET plexaridb.current_user_id;
SET client_min_messages = warning;
SELECT pdb_disable_user_isolation() IS NOT NULL AS w403_user_off;
RESET client_min_messages;
SELECT count(*) AS w403_user_triggers_left FROM pg_trigger
 WHERE tgfoid = 'plexaridb.pdb_membership_user_guard()'::regprocedure;

-- what is left, read without a tenant: no refused or rolled-back write
-- moved a membership; the unscoped add of 9403005 to w403g left two more
SELECT (SELECT count(*) FROM pdb_node_graphs WHERE node_id BETWEEN 9403001 AND 9403099)
     + (SELECT count(*) FROM pdb_edge_scope WHERE edge_id BETWEEN 9403101 AND 9403199)
       AS w403_members_after;

-- cleanup (scoped)
SET client_min_messages = warning;
DROP FUNCTION public.w403_try(text);
DELETE FROM pdb_edges WHERE edge_type IN ('W403R', 'W403X');
DELETE FROM pdb_nodes WHERE node_type = 'W403N';
SELECT pdb_drop_graph('w403g') IS NOT NULL AS w403g_dropped;
SELECT pdb_drop_graph('w403g2') IS NOT NULL AS w403g2_dropped;
DROP OWNED BY pdb_test_w403;
DROP ROLE pdb_test_w403;
RESET client_min_messages;

-- ====================================================================
-- A disconnect hook runs only in a session of the role that registered it:
-- the session id is a setting a client could name, so a hook stored under
-- another session's id never runs as that session's role.  W401 roles and
-- the w401s session id are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS w401_hook_b;
CREATE ROLE w401_hook_b;
GRANT USAGE ON SCHEMA plexaridb TO w401_hook_b;
GRANT SELECT ON pdb_disconnect_queries TO w401_hook_b;
CREATE TABLE public.w401_hook_log (who name);
GRANT INSERT, SELECT ON public.w401_hook_log TO w401_hook_b;
RESET client_min_messages;
-- the superuser registers a hook under session w401s
SELECT set_config('pdb.session_id', 'w401s', false) IS NOT NULL AS session_set;
SELECT pdb_on_session_disconnect('INSERT INTO public.w401_hook_log VALUES (current_user)') > 0 AS hook_registered;
-- another role ends session w401s: the hook does not run as it
SET ROLE w401_hook_b;
SELECT _pdb_session_disconnect('w401s') AS hooks_run_as_b;
RESET ROLE;
SELECT count(*) AS hook_rows FROM public.w401_hook_log;
-- disconnect leaves the session's hooks: forgetting them is the pool
-- login's step, taken after RESET ROLE
SELECT count(*) AS hooks_kept FROM pdb_disconnect_queries WHERE session_id = 'w401s';
SELECT _pdb_session_forget('w401s');
SELECT count(*) AS hooks_left FROM pdb_disconnect_queries WHERE session_id = 'w401s';
RESET pdb.session_id;
SET client_min_messages = warning;
DROP TABLE public.w401_hook_log;
DROP OWNED BY w401_hook_b;
DROP ROLE w401_hook_b;
RESET client_min_messages;

-- A hook belongs to its role by identifier, not by name: a renamed role's
-- hook still runs in its sessions; a new role created under the old name
-- runs none of the old role's stored SQL; and a dropped role's hooks are
-- swept when a session is forgotten.  The independent signal is the
-- role's identifier in pg_roles.  W645 roles and the w645s session id are
-- this section's own.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w645_r1;
DROP ROLE IF EXISTS w645_r2;
DROP ROLE IF EXISTS w645_writer;
DROP ROLE IF EXISTS w645_grp;
CREATE ROLE w645_r1;
CREATE ROLE w645_grp;
GRANT USAGE ON SCHEMA plexaridb TO w645_grp;
GRANT SELECT ON pdb_disconnect_queries TO w645_grp;
GRANT w645_grp TO w645_r1;
CREATE TABLE public.w645_hook_log (who name);
GRANT INSERT ON public.w645_hook_log TO w645_grp;
RESET client_min_messages;
INSERT INTO pdb_disconnect_queries (session_id, query_text, registered_by)
VALUES ('w645s', 'INSERT INTO public.w645_hook_log VALUES (current_user)', 'w645_r1');
SELECT (SELECT oid FROM pg_roles WHERE rolname = 'w645_r1') AS w645_oid \gset
SELECT registered_by::oid = :w645_oid AS held_by_identifier
  FROM pdb_disconnect_queries WHERE session_id = 'w645s';
ALTER ROLE w645_r1 RENAME TO w645_r2;
SET ROLE w645_r2;
SELECT _pdb_session_disconnect('w645s') AS hooks_run_after_rename;
RESET ROLE;
CREATE ROLE w645_r1 IN ROLE w645_grp;
SET ROLE w645_r1;
SELECT _pdb_session_disconnect('w645s') AS hooks_run_by_new_role_under_old_name;
RESET ROLE;
SELECT string_agg(who::text, ',' ORDER BY who) AS ran_as FROM public.w645_hook_log;
DROP ROLE w645_r2;
SELECT count(*) AS hooks_left_behind FROM pdb_disconnect_queries WHERE registered_by::oid = :w645_oid;
SELECT _pdb_session_forget('w645-other');
SELECT count(*) AS hooks_after_forget FROM pdb_disconnect_queries WHERE registered_by::oid = :w645_oid;
SELECT _pdb_disconnect_rows_sweep() AS swept_again;
-- A role granted write access to the registry writes only its own hooks:
-- it cannot store one under another role, nor rewrite or remove another
-- role's, and the role identifier 0 (PUBLIC) is refused for anyone.
SET client_min_messages = warning;
CREATE ROLE w645_writer;
RESET client_min_messages;
SELECT string_agg(tgname, ',' ORDER BY tgname) AS owner_guard_triggers
  FROM pg_trigger WHERE tgrelid = 'pdb_disconnect_queries'::regclass AND NOT tgisinternal
   AND tgfoid = '_pdb_disconnect_owner_guard()'::regprocedure;
GRANT USAGE ON SCHEMA plexaridb TO w645_writer;
GRANT SELECT, INSERT, UPDATE, DELETE ON pdb_disconnect_queries TO w645_writer;
GRANT USAGE ON SEQUENCE pdb_disconnect_queries_query_id_seq TO w645_writer;
INSERT INTO pdb_disconnect_queries (session_id, query_text, registered_by)
VALUES ('w645s', 'SELECT 1', 'w645_r1');
\set VERBOSITY terse
SET ROLE w645_writer;
INSERT INTO pdb_disconnect_queries (session_id, query_text, registered_by)
VALUES ('w645s', 'SELECT 2', 'w645_r1');
UPDATE pdb_disconnect_queries SET query_text = 'SELECT 3' WHERE session_id = 'w645s';
DELETE FROM pdb_disconnect_queries WHERE session_id = 'w645s';
SELECT pdb_on_disconnect('SELECT 4') > 0 AS own_hook_registered;
UPDATE pdb_disconnect_queries SET registered_by = 'w645_r1' WHERE query_text = 'SELECT 4';
UPDATE pdb_disconnect_queries SET priority = 5 WHERE query_text = 'SELECT 4';
SELECT pdb_remove_disconnect_query(query_id) AS own_hook_removed
  FROM pdb_disconnect_queries WHERE query_text = 'SELECT 4';
RESET ROLE;
SELECT string_agg(query_text || '/' || registered_by::text, ',' ORDER BY query_id) AS hooks_now
  FROM pdb_disconnect_queries WHERE session_id = 'w645s' OR query_text = 'SELECT 4';
INSERT INTO pdb_disconnect_queries (query_text, registered_by) VALUES ('SELECT 5', '-');
-- The check reads the row as stored: a grantee given TRIGGER, whose own
-- BEFORE trigger rewrites the role after any earlier check, is refused;
-- and TRUNCATE, which fires no row trigger, is refused to it.
CREATE FUNCTION public.w645_forge() RETURNS trigger LANGUAGE plpgsql AS
$$ BEGIN NEW.registered_by := 'w645_r1'::regrole; RETURN NEW; END $$;
GRANT TRIGGER, TRUNCATE ON pdb_disconnect_queries TO w645_writer;
SET ROLE w645_writer;
CREATE TRIGGER zz_w645_late BEFORE INSERT ON pdb_disconnect_queries
    FOR EACH ROW EXECUTE FUNCTION public.w645_forge();
SELECT pdb_on_disconnect('SELECT 6') AS forged_by_late_trigger;
TRUNCATE pdb_disconnect_queries;
RESET ROLE;
DROP TRIGGER zz_w645_late ON pdb_disconnect_queries;
DROP FUNCTION public.w645_forge();
SELECT count(*) AS hooks_kept_from_forgery FROM pdb_disconnect_queries WHERE query_text = 'SELECT 6';
SELECT count(*) > 0 AS hooks_kept_from_truncate FROM pdb_disconnect_queries;
\set VERBOSITY default
-- A hook stamped with another cluster's system identifier, as one restored
-- from another cluster or carried by pg_upgrade is, runs for no one, and
-- the sweep of foreign hooks removes it.
INSERT INTO pdb_disconnect_queries (session_id, query_text, registered_by, cluster_stamp)
VALUES ('w645f', 'INSERT INTO public.w645_hook_log VALUES (current_user)', 'w645_r1',
        _pdb_cluster_stamp() + 1);
SET ROLE w645_r1;
SELECT _pdb_session_disconnect('w645f') AS hooks_run_with_foreign_stamp;
RESET ROLE;
SELECT count(*) AS log_rows_from_foreign_hook FROM public.w645_hook_log WHERE who = 'w645_r1';
SELECT _pdb_disconnect_foreign_sweep() AS foreign_swept;
SELECT count(*) AS foreign_left FROM pdb_disconnect_queries WHERE session_id = 'w645f';
-- The stamp is the cluster's system identifier.  Where the caller may not
-- read it, the stamp is NULL: no hook can be registered, none runs, and the
-- session still ends.
SELECT _pdb_cluster_stamp() = system_identifier AS stamp_is_the_system_identifier
  FROM pg_control_system();
BEGIN;
REVOKE EXECUTE ON FUNCTION pg_control_system() FROM PUBLIC;
GRANT INSERT ON public.w645_hook_log TO w645_writer;
INSERT INTO pdb_disconnect_queries (session_id, query_text, registered_by)
VALUES ('w645n', 'INSERT INTO public.w645_hook_log VALUES (current_user)', 'w645_writer');
SET ROLE w645_writer;
SELECT _pdb_cluster_stamp() IS NULL AS stamp_unreadable;
SELECT _pdb_session_disconnect('w645n') AS hooks_run_without_stamp;
\set VERBOSITY terse
SELECT pdb_on_disconnect('SELECT 7');
\set VERBOSITY default
ROLLBACK;
SET client_min_messages = warning;
DELETE FROM pdb_disconnect_queries WHERE session_id = 'w645s';
DROP TABLE public.w645_hook_log;
DROP ROLE w645_r1;
DROP OWNED BY w645_writer;
DROP ROLE w645_writer;
DROP OWNED BY w645_grp;
DROP ROLE w645_grp;
RESET client_min_messages;

-- ====================================================================
-- A graph reader by Cypher CALL, in a session confined by row security
-- or an identity switch alone: the readers a CALL admits there
-- (scope_rls_readers) read as the caller, so each answers exactly what the
-- same SQL call answers the tenant, and no id the tenant may not see.
-- Under an engine scope setting, as an ungranted role without row
-- security, and for any other procedure, the CALL is refused.  The
-- tenant_w422* and w422_* roles, the W422* labels, the w422g graph and the
-- 9422xxx ids are this section's.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS tenant_w422a;
DROP ROLE IF EXISTS tenant_w422b;
DROP ROLE IF EXISTS w422_none;
RESET client_min_messages;
CREATE ROLE tenant_w422a;
CREATE ROLE tenant_w422b;
CREATE ROLE w422_none;
SELECT pdb_grant_tenant_access('tenant_w422a') IS NOT NULL AS a_granted,
       pdb_grant_tenant_access('tenant_w422b') IS NOT NULL AS b_granted;
GRANT USAGE ON SCHEMA plexaridb TO w422_none;
-- tenant a: a triangle 1-2-4; tenant b: 3 -> 5; one relationship from b's
-- node to a's, which neither sees whole
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9422001, 'W422N', ARRAY['W422N'], '{"tenant_id": "a"}'),
    (9422002, 'W422N', ARRAY['W422N'], '{"tenant_id": "a"}'),
    (9422004, 'W422N', ARRAY['W422N'], '{"tenant_id": "a"}'),
    (9422003, 'W422N', ARRAY['W422N'], '{"tenant_id": "b"}'),
    (9422005, 'W422N', ARRAY['W422N'], '{"tenant_id": "b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9422101, 9422001, 9422002, 'W422E', '{"tenant_id": "a"}'),
    (9422102, 9422002, 9422004, 'W422E', '{"tenant_id": "a"}'),
    (9422103, 9422004, 9422001, 'W422E', '{"tenant_id": "a"}'),
    (9422104, 9422003, 9422005, 'W422E', '{"tenant_id": "b"}'),
    (9422105, 9422003, 9422001, 'W422E', '{"tenant_id": "b"}');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w422_built;
SELECT pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_w422')
       IS NOT NULL AS w422_rls_on;
RESET client_min_messages;

-- Each admitted reader as the session's role: the CALL's rows, whether
-- they equal the SQL call's (as jsonb values: a Cypher float 1.0 is the
-- SQL's 1), and how many name a node the role may not read.  An error is
-- reported, not raised.
CREATE FUNCTION public.w422_call(p_cypher text, p_sql text)
RETURNS TABLE (call_rows bigint, same_as_sql boolean, unseen_ids bigint, outcome text)
LANGUAGE plpgsql AS $$
DECLARE
    c jsonb[];
    s jsonb[];
BEGIN
    BEGIN
        SELECT array_agg(x ORDER BY x) INTO c FROM plexaridb.pdb_cypher(p_cypher) x;
        EXECUTE 'SELECT array_agg(t::jsonb ORDER BY t::jsonb) FROM (' || p_sql || ') q(t)' INTO s;
        call_rows := coalesce(cardinality(c), 0);
        same_as_sql := c IS NOT DISTINCT FROM s;
        SELECT count(*) INTO unseen_ids
          FROM plexaridb.pdb_cypher(p_cypher) x, jsonb_each(x) kv
         WHERE kv.key = 'node_id'
           AND NOT EXISTS (SELECT 1 FROM plexaridb.pdb_nodes n
                            WHERE n.node_id = (kv.value)::text::bigint);
        outcome := 'ran';
    EXCEPTION WHEN OTHERS THEN
        outcome := SQLERRM;
    END;
    RETURN NEXT;
END $$;
CREATE TABLE public.w422_calls (ord int, cypher text, sql text);
INSERT INTO public.w422_calls VALUES
    (1, 'CALL pdb.betweenness_centrality(0, 0) YIELD node_id, centrality_score RETURN node_id, centrality_score',
        'SELECT jsonb_build_object(''centrality_score'', centrality_score, ''node_id'', node_id)::text FROM plexaridb.pdb_betweenness_centrality(0, 0)'),
    (2, 'CALL pdb.closeness_centrality(0) YIELD node_id, centrality_score RETURN node_id, centrality_score',
        'SELECT jsonb_build_object(''centrality_score'', centrality_score, ''node_id'', node_id)::text FROM plexaridb.pdb_closeness_centrality(0)'),
    (3, 'CALL pdb.clustering_coefficient(true, 0) YIELD node_id, clustering_coefficient RETURN node_id, clustering_coefficient',
        'SELECT jsonb_build_object(''clustering_coefficient'', clustering_coefficient, ''node_id'', node_id)::text FROM plexaridb.pdb_clustering_coefficient(true, 0)'),
    (4, 'CALL pdb.connected_components() YIELD node_id, component_id RETURN node_id, component_id',
        'SELECT jsonb_build_object(''component_id'', component_id, ''node_id'', node_id)::text FROM plexaridb.pdb_connected_components()'),
    (5, 'CALL pdb.global_clustering_coefficient(true) YIELD pdb_global_clustering_coefficient AS v RETURN v',
        'SELECT jsonb_build_object(''v'', plexaridb.pdb_global_clustering_coefficient(true))::text'),
    (6, 'CALL pdb.node_triangle_count(true, 0) YIELD node_id, triangle_count RETURN node_id, triangle_count',
        'SELECT jsonb_build_object(''node_id'', node_id, ''triangle_count'', triangle_count)::text FROM plexaridb.pdb_node_triangle_count(true, 0)'),
    (7, 'CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v',
        'SELECT jsonb_build_object(''v'', plexaridb.pdb_triangle_count(true))::text'),
    (8, 'CALL pdb.triangle_count_typed(''W422E'', true) YIELD pdb_triangle_count_typed AS v RETURN v',
        'SELECT jsonb_build_object(''v'', plexaridb.pdb_triangle_count_typed(''W422E'', true))::text');
GRANT SELECT ON public.w422_calls TO tenant_w422a, tenant_w422b, w422_none;

-- the session's own role (SET SESSION AUTHORIZATION, as a login does)
SET SESSION AUTHORIZATION tenant_w422a;
SELECT c.ord, r.call_rows, r.same_as_sql, r.unseen_ids, r.outcome
  FROM public.w422_calls c, public.w422_call(c.cypher, c.sql) r ORDER BY c.ord;
-- tenant a's ids from a node reader: its three, none of b's
SELECT r->>'node_id' AS a_component_node
  FROM pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id') r
 WHERE (r->>'node_id')::bigint BETWEEN 9422000 AND 9422999 ORDER BY 1;
RESET SESSION AUTHORIZATION;
-- SET ROLE
SET ROLE tenant_w422b;
SELECT c.ord, r.call_rows, r.same_as_sql, r.unseen_ids, r.outcome
  FROM public.w422_calls c, public.w422_call(c.cypher, c.sql) r ORDER BY c.ord;
SELECT r->>'node_id' AS b_component_node
  FROM pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id') r
 WHERE (r->>'node_id')::bigint BETWEEN 9422000 AND 9422999 ORDER BY 1;
RESET ROLE;

-- a graph other than the default: the readers scope to its members the
-- tenant may see
SET client_min_messages = warning;
SELECT pdb_create_graph('w422g') IS NOT NULL AS w422g_created;
RESET client_min_messages;
SELECT pdb_add_node_to_graph(9422001, 'w422g') IS NOT NULL AS in_g1,
       pdb_add_node_to_graph(9422002, 'w422g') IS NOT NULL AS in_g2,
       pdb_add_node_to_graph(9422003, 'w422g') IS NOT NULL AS in_g3;
SET ROLE tenant_w422a;
SET plexaridb.current_graph = 'w422g';
SELECT r->>'node_id' AS a_w422g_node
  FROM pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id') r ORDER BY 1;
RESET plexaridb.current_graph;
RESET ROLE;

-- the gate reads each reader's catalog rows at every call: a reader made
-- SECURITY DEFINER, given a setting other than search_path, or given a
-- second overload is refused until it is put back
ALTER FUNCTION pdb_triangle_count(boolean) SECURITY DEFINER;
SET ROLE tenant_w422a;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v');
\set VERBOSITY default
RESET ROLE;
ALTER FUNCTION pdb_triangle_count(boolean) SECURITY INVOKER;
ALTER FUNCTION pdb_triangle_count(boolean) SET work_mem = '64MB';
SET ROLE tenant_w422a;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v');
\set VERBOSITY default
RESET ROLE;
ALTER FUNCTION pdb_triangle_count(boolean) RESET work_mem;
CREATE FUNCTION plexaridb.pdb_triangle_count(integer) RETURNS bigint
    LANGUAGE sql SET search_path = plexaridb, pg_catalog, pg_temp AS 'SELECT 0::bigint';
SET ROLE tenant_w422a;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v');
\set VERBOSITY default
RESET ROLE;
DROP FUNCTION plexaridb.pdb_triangle_count(integer);
-- put back: admitted again
SET ROLE tenant_w422a;
SELECT r->>'v' IS NOT NULL AS w422_triangle_count_admitted_again
  FROM pdb_cypher('CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v') r;
RESET ROLE;

-- refused: under an engine scope setting (set by the operator, in force
-- for the role), for a procedure the readers do not hold (pagerank.stream:
-- a generic record set, which no CALL runs), and apoc.periodic.iterate,
-- which runs SQL text
SET plexaridb.allowed_labels = 'W422N';
SET ROLE tenant_w422a;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id');
RESET ROLE;
RESET plexaridb.allowed_labels;
SET ROLE tenant_w422a;
SELECT * FROM pdb_cypher('CALL pdb.pagerank.stream(0.85, 20) YIELD node_id, score RETURN node_id');
SELECT * FROM pdb_cypher($Q$CALL apoc.periodic.iterate('SELECT 1', 'SELECT 1', {}) YIELD batches RETURN batches$Q$);
\set VERBOSITY default
RESET ROLE;

-- a procedure the operator declared is not the tenant's to run: its rows
-- were stored with the declaration, which no scope reaches.  The tenant
-- is told what it is told for a name nobody declared.
SELECT count(*) FROM pdb_cypher('CREATE PROCEDURE w422.ping() :: (ok :: INTEGER)');
SET ROLE tenant_w422a;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL w422.ping() YIELD ok RETURN ok');
SELECT * FROM pdb_cypher('CALL w422.never() YIELD ok RETURN ok');
\set VERBOSITY default
RESET ROLE;
SELECT count(*) FROM pdb_cypher('DROP PROCEDURE w422.ping');

-- without row security: a granted role switched to answers the whole
-- graph, as its SQL does; a role without SELECT on the graph tables is
-- refused
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w422_rls_off;
RESET client_min_messages;
SET ROLE tenant_w422a;
SELECT c.ord, r.same_as_sql, r.outcome
  FROM public.w422_calls c, public.w422_call(c.cypher, c.sql) r WHERE c.ord IN (4, 7) ORDER BY c.ord;
RESET ROLE;
SET ROLE w422_none;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL pdb.connected_components() YIELD node_id RETURN node_id');
SELECT * FROM pdb_cypher('CALL pdb.triangle_count(true) YIELD pdb_triangle_count AS v RETURN v');
\set VERBOSITY default
RESET ROLE;

SET client_min_messages = warning;
DROP FUNCTION public.w422_call(text, text);
DROP TABLE public.w422_calls;
SELECT pdb_drop_graph('w422g', true) IS NOT NULL AS w422g_dropped;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9422101 AND 9422199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9422001 AND 9422099;
DROP OWNED BY tenant_w422a, tenant_w422b, w422_none;
DROP ROLE tenant_w422a;
DROP ROLE tenant_w422b;
DROP ROLE w422_none;
RESET client_min_messages;

-- ====================================================================
-- pdb_sql() text in a restricted session is checked, not refused.  As a
-- tenant login under row security (the role backstop) and under a scope
-- setting, the text reads what the session may: its own tables named with
-- their schema, text search, a pgvector distance (pgvector's schema named,
-- as off the engine's search_path), and the graph's tables through row
-- security --
-- two texts count the W332 nodes and relationships and name node 1 when
-- they see tenant a's alone, node 2 when they see more.  pdb_edges is
-- refused there: it joins the per-type counts, which no row security
-- confines.  It is refused what could write, switch the identity, read a
-- setting, a catalog or another session, leave its parentheses, or bind to
-- the engine's own WITH queries -- an unqualified name.  An unrestricted
-- session keeps every SELECT, but one SELECT inside its parentheses.
-- Nothing a refused text names is written.  W332 labels, 9332xxx ids and
-- the w332 roles are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS tenant_w332a;
DROP ROLE IF EXISTS tenant_w332b;
RESET client_min_messages;
CREATE ROLE tenant_w332a;
CREATE ROLE tenant_w332b;
SELECT pdb_grant_tenant_access('tenant_w332a') IS NOT NULL AS a_granted,
       pdb_grant_tenant_access('tenant_w332b') IS NOT NULL AS b_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9332001, 'W332N', ARRAY['W332N'], '{"i": 1, "tenant_id": "a"}'),
    (9332002, 'W332N', ARRAY['W332N'], '{"i": 2, "tenant_id": "a"}'),
    (9332003, 'W332N', ARRAY['W332N'], '{"i": 3, "tenant_id": "b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9332101, 9332001, 9332002, 'W332E', '{"tenant_id": "a"}'),
    (9332102, 9332003, 9332001, 'W332E', '{"tenant_id": "b"}');
CREATE TABLE public.w332_docs (uid bigint, body text);
INSERT INTO public.w332_docs VALUES
    (9332001, 'graph databases'), (9332002, 'plain text'), (9332003, 'graph of b');
CREATE SEQUENCE public.w332_seq;
CREATE FUNCTION public.w332_stable() RETURNS bigint STABLE LANGUAGE sql
    AS $$ SELECT 9332001::bigint $$;
CREATE VIEW public.w332_volatile_view AS
    SELECT uid FROM public.w332_docs WHERE random() >= 0;  -- always-true: random() makes the view volatile; the comparison is no assertion
CREATE DOMAIN public.w332_dom AS bigint CHECK (VALUE > 0);
CREATE TEMP TABLE w332_tmp (uid bigint);
INSERT INTO w332_tmp VALUES (9332002);
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
RESET client_min_messages;
CREATE TABLE public.w332_vec (uid bigint, v public.vector(3));
INSERT INTO public.w332_vec VALUES (9332001, '[1,0,0]'), (9332002, '[0,1,0]');
GRANT SELECT ON public.w332_docs, public.w332_volatile_view, w332_tmp, public.w332_vec
    TO tenant_w332a, tenant_w332b;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_w332')
       IS NOT NULL AS w332_rls_on;
RESET client_min_messages;

-- The i of the W332N nodes a text keeps, or why it is refused.
CREATE FUNCTION public.w332_q(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(x->>'i', ',' ORDER BY x->>'i') INTO r
      FROM plexaridb.pdb_cypher('MATCH (n:W332N) WHERE id(n) IN pdb_sql($q) RETURN n.i AS i',
                                jsonb_build_object('q', q)) x;
    RETURN coalesce(r, '(none)');
EXCEPTION WHEN OTHERS THEN
    RETURN 'refused: ' || regexp_replace(SQLERRM, '^pdb_sql\(\) text refused: it ', '');
END $$;
CREATE FUNCTION public.w332_as(kind text, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE outcome text;
BEGIN
    CASE kind
        WHEN 'tenant' THEN SET ROLE tenant_w332a;
        WHEN 'scope' THEN PERFORM set_config('plexaridb.tenant_id', 'a', false);
        ELSE NULL;
    END CASE;
    outcome := public.w332_q(q);
    RESET ROLE;
    RESET plexaridb.tenant_id;
    RETURN outcome;
END $$;
SELECT t.ord, t.q,
       public.w332_as('open', t.q) AS open,
       public.w332_as('tenant', t.q) AS tenant,
       public.w332_as('scope', t.q) AS scope
FROM (VALUES
    -- read
    (1, $q$SELECT uid FROM public.w332_docs WHERE body LIKE 'graph%'$q$),
    (2, $q$SELECT uid FROM public.w332_docs WHERE to_tsvector('english', body) @@ to_tsquery('english', 'graph')$q$),
    (3, $q$SELECT CASE WHEN count(*) = 2 THEN 9332001 ELSE 9332002 END FROM plexaridb.pdb_nodes WHERE node_type = 'W332N'$q$),
    (4, $q$SELECT CASE WHEN count(*) = 1 THEN 9332001 ELSE 9332002 END FROM plexaridb.pdb_edges_topology WHERE edge_id BETWEEN 9332101 AND 9332199$q$),
    (5, $q$SELECT uid FROM public.w332_docs -- a trailing comment$q$),
    (6, $q$WITH d AS (SELECT uid FROM public.w332_docs) SELECT uid FROM d WHERE uid > 9332001$q$),
    (7, $q$SELECT uid FROM pg_temp.w332_tmp$q$),
    (8, $q$SELECT from_node FROM plexaridb.pdb_edges WHERE edge_type = 'W332E'$q$),
    (9, $q$SELECT uid FROM public.w332_vec ORDER BY v OPERATOR(public.<=>) '[1,0.1,0]'::public.vector LIMIT 1$q$),
    -- out of its parentheses, or not one SELECT
    (11, $q$SELECT -1) OR (true$q$),
    (12, $q$SELECT 9332001; SELECT 9332003$q$),
    (13, $q$SELECT uid FROM public.w332_docs;$q$),
    (14, $q$SELECT uid INTO public.w332_new FROM public.w332_docs$q$),
    -- a write, a lock, a setting, unreviewed code
    (21, $q$WITH d AS (DELETE FROM public.w332_docs RETURNING uid) SELECT uid FROM d$q$),
    (22, $q$SELECT uid FROM public.w332_docs FOR UPDATE$q$),
    (23, $q$SELECT 9332001 FROM (SELECT set_config('role', 'none', false)) s$q$),
    (24, $q$SELECT nextval('public.w332_seq')$q$),
    (25, $q$SELECT public.w332_stable()$q$),
    (26, $q$SELECT uid FROM public.w332_volatile_view$q$),
    (27, $q$SELECT uid::public.w332_dom FROM public.w332_docs$q$),
    -- past the scope: a setting, the identity, a catalog, another session
    (31, $q$SELECT 9332001 WHERE current_setting('plexaridb.tenant_id') = 'a'$q$),
    (32, $q$SELECT 9332001 WHERE session_user IS NOT NULL$q$),
    (33, $q$SELECT pid::bigint FROM pg_catalog.pg_stat_activity$q$),
    (34, $q$SELECT oid::bigint FROM pg_catalog.pg_class$q$),
    (35, $q$SELECT 9332001 WHERE 'pg_authid'::regclass IS NOT NULL$q$),
    (36, $q$SELECT 9332001 WHERE pg_catalog.pg_relation_size('pg_authid') >= 0$q$),
    -- a name the engine's WITH queries could bind, or its parameters
    (41, $q$SELECT uid FROM w332_tmp$q$),
    (42, $q$SELECT $1::bigint$q$)
    ) AS t(ord, q)
ORDER BY t.ord;
-- (the unrestricted session's nextval advanced the sequence once: 2 next)
SELECT (SELECT count(*) FROM public.w332_docs) AS docs_kept,
       (SELECT nextval('public.w332_seq')) AS seq_next,
       to_regclass('public.w332_new') IS NULL AS no_new_table,
       (SELECT count(*) FROM pdb_nodes WHERE node_type = 'W332N') AS nodes_kept;

SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w332_rls_off;
DROP FUNCTION public.w332_as(text, text);
DROP FUNCTION public.w332_q(text);
DROP VIEW public.w332_volatile_view;
DROP FUNCTION public.w332_stable();
DROP DOMAIN public.w332_dom;
DROP SEQUENCE public.w332_seq;
DROP TABLE public.w332_docs;
DROP TABLE public.w332_vec;
DROP TABLE w332_tmp;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9332101 AND 9332199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9332001 AND 9332099;
DROP OWNED BY tenant_w332a, tenant_w332b;
DROP ROLE tenant_w332a;
DROP ROLE tenant_w332b;
RESET client_min_messages;

-- ====================================================================
-- Relationship-type names are one registry for the database.  A tenant
-- reads every type's name and id through the type catalog, another
-- tenant's included -- the catalog is how its own relationships are
-- named -- but not the per-type counts, and db.relationshipTypes lists
-- only the types of the relationships it sees.  W440 labels and types,
-- 9440xxx ids and the w440 roles are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS tenant_w440a;
DROP ROLE IF EXISTS tenant_w440b;
RESET client_min_messages;
CREATE ROLE tenant_w440a;
CREATE ROLE tenant_w440b;
SELECT pdb_grant_tenant_access('tenant_w440a') IS NOT NULL AS a_granted,
       pdb_grant_tenant_access('tenant_w440b') IS NOT NULL AS b_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9440001, 'W440N', ARRAY['W440N'], '{"tenant_id": "a"}'),
    (9440002, 'W440N', ARRAY['W440N'], '{"tenant_id": "a"}'),
    (9440003, 'W440N', ARRAY['W440N'], '{"tenant_id": "b"}'),
    (9440004, 'W440N', ARRAY['W440N'], '{"tenant_id": "b"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9440101, 9440001, 9440002, 'W440_A_ONLY', '{"tenant_id": "a"}'),
    (9440102, 9440003, 9440004, 'W440_B_ONLY', '{"tenant_id": "b"}');
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_role_backstop := true, tenant_role_prefix := 'tenant_w440')
       IS NOT NULL AS w440_rls_on;
RESET client_min_messages;

SET ROLE tenant_w440b;
-- the names: both tenants' types
SELECT edge_type FROM pdb_edge_type_counts WHERE edge_type LIKE 'W440%' ORDER BY 1;
-- not the counts
\set VERBOSITY terse
SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'W440_A_ONLY';
\set VERBOSITY default
-- the relationships, and the types listed, are its own
SELECT edge_id, edge_type FROM pdb_edges WHERE edge_id BETWEEN 9440101 AND 9440199;
SELECT r->>'relationshipType' AS listed_type
  FROM pdb_cypher('CALL db.relationshipTypes() YIELD relationshipType '
                  'WITH relationshipType WHERE relationshipType STARTS WITH ''W440'' '
                  'RETURN relationshipType') r;
RESET ROLE;

SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w440_rls_off;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9440101 AND 9440199;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9440001 AND 9440099;
DROP OWNED BY tenant_w440a, tenant_w440b;
DROP ROLE tenant_w440a;
DROP ROLE tenant_w440b;
RESET client_min_messages;

-- ====================================================================
-- A node insert's kept plan answers for the role that runs it.
--
-- CREATE and MERGE insert a node through one plan the backend keeps.  The
-- plan cache analyses it again when the role or row_security is not the
-- one it was analysed under, so in one session the owner's insert (row
-- security does not apply to it) and a granted role's (a policy refuses
-- it) each get their own answer, in either order.  The policy is this
-- block's own and names the role, so nothing but the plan's analysis
-- tells the two apart.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS tenant_w459;
RESET client_min_messages;
CREATE ROLE tenant_w459;
SELECT pdb_grant_tenant_access('tenant_w459') IS NOT NULL AS w459_granted;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := false, enforce_operations := false,
                      default_deny := false) IS NOT NULL AS w459_rls_on;
RESET client_min_messages;
CREATE POLICY w459_no_b ON plexaridb.pdb_nodes AS RESTRICTIVE FOR INSERT TO tenant_w459
    WITH CHECK (node_type <> 'W459B'
                AND node_type IS DISTINCT FROM current_setting('w459.refuse', true));
-- the owner first: the plan is analysed with no policy applied
SELECT count(*) AS w459_owner_b1 FROM plexaridb.pdb_cypher('CREATE (:W459B {k: 1})');
SELECT count(*) AS w459_owner_b2 FROM plexaridb.pdb_cypher('MERGE (n:W459B {k: 2})');
SET ROLE tenant_w459;
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('CREATE (:W459B {k: 3})');
SELECT count(*) FROM plexaridb.pdb_cypher('MERGE (n:W459B {k: 4})');
\set VERBOSITY default
SELECT count(*) AS w459_role_a5 FROM plexaridb.pdb_cypher('CREATE (:W459A {k: 5})');
SELECT count(*) AS w459_role_a6 FROM plexaridb.pdb_cypher('MERGE (n:W459A {k: 6})');
RESET ROLE;
-- the owner after the role: its insert is not held to the role's policy
SELECT count(*) AS w459_owner_b7 FROM plexaridb.pdb_cypher('CREATE (:W459B {k: 7})');
SELECT count(*) AS w459_owner_b8 FROM plexaridb.pdb_cypher('MERGE (n:W459B {k: 8})');
-- and the role again, after the owner
SET ROLE tenant_w459;
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('CREATE (:W459B {k: 9})');
\set VERBOSITY default
-- a policy reads its settings when the insert runs, not when it was planned
SET w459.refuse = 'W459C';
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('CREATE (:W459C {k: 10})');
\set VERBOSITY default
SET w459.refuse = 'none';
SELECT count(*) AS w459_role_c11 FROM plexaridb.pdb_cypher('CREATE (:W459C {k: 11})');
RESET ROLE;
-- a function that runs as the role, called by the owner: the identity it
-- switches to is the one the insert answers for
CREATE FUNCTION pg_temp.w459_as_role(q text) RETURNS bigint LANGUAGE sql
    SECURITY DEFINER SET search_path = pg_catalog
    AS $$ SELECT count(*) FROM plexaridb.pdb_cypher(q) $$;
ALTER FUNCTION pg_temp.w459_as_role(text) OWNER TO tenant_w459;
\set VERBOSITY terse
SELECT pg_temp.w459_as_role('CREATE (:W459B {k: 12})');
\set VERBOSITY default
SELECT pg_temp.w459_as_role('CREATE (:W459A {k: 13})') AS w459_definer_a13;
SELECT count(*) AS w459_owner_b14 FROM plexaridb.pdb_cypher('CREATE (:W459B {k: 14})');
DROP FUNCTION pg_temp.w459_as_role(text);
SELECT node_type, (properties->>'k')::int AS k FROM plexaridb.pdb_nodes
 WHERE node_type IN ('W459A', 'W459B', 'W459C') ORDER BY 2;
-- A SET updates through a kept plan too, and answers for the role that
-- runs it the same way: a policy refusing the role's updated row (WITH
-- CHECK, reading a setting when the update runs) and one hiding rows from
-- its updates (USING), with the owner before and after.
CREATE POLICY w459_set ON plexaridb.pdb_nodes AS RESTRICTIVE FOR UPDATE TO tenant_w459
    USING (node_type <> 'W459D')
    WITH CHECK (properties->>'v' IS DISTINCT FROM 'bad'
                AND properties->>'v' IS DISTINCT FROM current_setting('w459.refuse', true));
SELECT count(*) FROM plexaridb.pdb_cypher('CREATE (:W459D {k: 20}), (:W459E {k: 21})');
SELECT count(*) AS w459_owner_set_e FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "bad"');
SET ROLE tenant_w459;
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "bad"');
\set VERBOSITY default
SELECT count(*) AS w459_role_set_e FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "role"');
SELECT coalesce(sum((r::jsonb->>'properties_set')::int), 0) AS w459_role_set_d
  FROM plexaridb.pdb_cypher('MATCH (n:W459D {k: 20}) SET n.v = "role"') r;
RESET ROLE;
SELECT count(*) AS w459_owner_set_d FROM plexaridb.pdb_cypher('MATCH (n:W459D {k: 20}) SET n.v = "owner"');
SELECT node_type, properties->>'v' AS v FROM plexaridb.pdb_nodes
 WHERE node_type IN ('W459D', 'W459E') ORDER BY 1;
SET ROLE tenant_w459;
SELECT coalesce(sum((r::jsonb->>'properties_set')::int), 0) AS w459_role_set_d2
  FROM plexaridb.pdb_cypher('MATCH (n:W459D {k: 20}) SET n.v = "role"') r;
SET w459.refuse = 'mid';
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "mid"');
\set VERBOSITY default
SET w459.refuse = 'none';
SELECT count(*) AS w459_role_set_mid FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "mid"');
-- row_security off: the role is refused, never let past its policies
SET row_security = off;
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "off"');
\set VERBOSITY default
RESET row_security;
-- a removal (its key a parameter) answers to the same policies
SELECT count(*) AS w459_role_remove FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = null');
SELECT count(*) AS w459_role_warm FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.w = 1');
RESET ROLE;
-- the role's SETs run the kept plan: once analysed for it, two more plan
-- one fewer each than with the literal text (planner_runs counts every
-- planning in the backend, so the owner reads it around them)
SELECT (plexaridb.pdb_expand_cache_stats()->>'planner_runs')::bigint AS w459_p0 \gset
SET ROLE tenant_w459;
SELECT count(*) AS w459_role_w2 FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.w = 2');
SELECT count(*) AS w459_role_w3 FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.w = 3');
RESET ROLE;
SELECT (plexaridb.pdb_expand_cache_stats()->>'planner_runs')::bigint - :w459_p0 AS w459_role_plans;
-- a function that runs as the role, called by the owner: the update answers
-- for the role, and the owner's own after it does not
CREATE FUNCTION pg_temp.w459_set_as_role(q text) RETURNS bigint LANGUAGE sql
    SECURITY DEFINER SET search_path = pg_catalog
    AS $$ SELECT count(*) FROM plexaridb.pdb_cypher(q) $$;
ALTER FUNCTION pg_temp.w459_set_as_role(text) OWNER TO tenant_w459;
\set VERBOSITY terse
SELECT pg_temp.w459_set_as_role('MATCH (n:W459E {k: 21}) SET n.v = "bad"');
\set VERBOSITY default
SELECT count(*) AS w459_owner_bad FROM plexaridb.pdb_cypher('MATCH (n:W459E {k: 21}) SET n.v = "bad"');
DROP FUNCTION pg_temp.w459_set_as_role(text);
SELECT node_type, properties - 'k' AS rest FROM plexaridb.pdb_nodes
 WHERE node_type IN ('W459D', 'W459E') ORDER BY 1;
-- A relationship insert runs a kept plan as well, one with properties and
-- one without, and answers for the role that runs it: a policy refuses the
-- role a relationship from a node to itself and the owner none, in one
-- session, in either order, through CREATE and a MERGE that creates.
CREATE POLICY w459_no_loop ON plexaridb.pdb_edges_topology AS RESTRICTIVE FOR INSERT
    TO tenant_w459 WITH CHECK (from_node <> to_node);
SELECT count(*) AS w459_rel_nodes FROM plexaridb.pdb_cypher('CREATE (:W459F {k: 31}), (:W459F {k: 32})');
SELECT count(*) AS w459_owner_loop1 FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 31}) CREATE (a)-[:W459FR {n: 1}]->(a)');
SELECT count(*) AS w459_owner_loop2 FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 31}) CREATE (a)-[:W459FR]->(a)');
SET ROLE tenant_w459;
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 31}) CREATE (a)-[:W459FR {n: 3}]->(a)');
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 31}) CREATE (a)-[:W459FR]->(a)');
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 32}) MERGE (a)-[:W459FR {n: 5}]->(a)');
\set VERBOSITY default
SELECT count(*) AS w459_role_rel6 FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 31}), (b:W459F {k: 32}) CREATE (a)-[:W459FR {n: 6}]->(b)');
SELECT count(*) AS w459_role_rel7 FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 31}), (b:W459F {k: 32}) CREATE (b)-[:W459FR]->(a)');
RESET ROLE;
SELECT count(*) AS w459_owner_loop8 FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 32}) CREATE (a)-[:W459FR {n: 8}]->(a)');
SELECT count(*) AS w459_owner_loop9 FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 32}) MERGE (a)-[:W459FR {n: 9}]->(a)');
SET ROLE tenant_w459;
\set VERBOSITY terse
SELECT count(*) FROM plexaridb.pdb_cypher('MATCH (a:W459F {k: 32}) CREATE (a)-[:W459FR {n: 10}]->(a)');
\set VERBOSITY default
RESET ROLE;
SELECT (a.properties->>'k')::int AS from_k, (b.properties->>'k')::int AS to_k, e.properties
  FROM plexaridb.pdb_edges e JOIN plexaridb.pdb_nodes a ON a.node_id = e.from_node
  JOIN plexaridb.pdb_nodes b ON b.node_id = e.to_node
 WHERE e.edge_type = 'W459FR' ORDER BY 1, 2, 3::text;
SELECT count(*) AS w459_rel_gone FROM plexaridb.pdb_cypher('MATCH (n:W459F) DETACH DELETE n');
DROP POLICY w459_no_loop ON plexaridb.pdb_edges_topology;
DROP POLICY w459_set ON plexaridb.pdb_nodes;
DROP POLICY w459_no_b ON plexaridb.pdb_nodes;
RESET w459.refuse;
SET client_min_messages = warning;
SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS w459_rls_off;
DELETE FROM plexaridb.pdb_nodes WHERE node_type IN ('W459A', 'W459B', 'W459C', 'W459D', 'W459E');
DROP OWNED BY tenant_w459;
DROP ROLE tenant_w459;
RESET client_min_messages;

-- ====================================================================
-- DETACH DELETE beside a relationship row security hides.  A role the
-- policies confine is refused with the documented 42501, the answer a
-- superuser gets with only plexaridb.tenant_id set (the scoping settings'
-- check): each tenant answer is compared with that reference.  Nothing is
-- deleted.  Node ids are 6540000 plus the offset in the comments; tenant
-- 'a' sees 1, 2, 4, 5, 6, 7, 9 and the relationships among them, and node
-- 3, tenant 'b', hides its four relationships: 1-3, 5-3, 6-3 and 7-3, the
-- last in no graph at all.
-- ====================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS tenant_w654;
DROP ROLE IF EXISTS tenant_w654_nodel;
DROP ROLE IF EXISTS w654_owner_member;
RESET client_min_messages;
CREATE ROLE tenant_w654;
CREATE ROLE tenant_w654_nodel;
SELECT pdb_grant_tenant_access('tenant_w654') IS NOT NULL AS w654_granted;
SELECT pdb_grant_tenant_access('tenant_w654_nodel') IS NOT NULL AS w654_granted_nodel;
-- A role that may drop memberships but not delete node rows.
REVOKE DELETE ON plexaridb.pdb_nodes FROM tenant_w654_nodel;
SELECT has_table_privilege('tenant_w654_nodel', 'plexaridb.pdb_nodes', 'DELETE') AS w654_nodel_may_delete,
       has_table_privilege('tenant_w654_nodel', 'plexaridb.pdb_nodes', 'UPDATE') AS w654_nodel_may_update;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := false,
                      default_deny := true) IS NOT NULL AS w654_rls_on;
RESET client_min_messages;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (6540001, 'W654P', ARRAY['W654P'], '{"k": 1, "tenant_id": "a"}'),
    (6540002, 'W654P', ARRAY['W654P'], '{"k": 2, "tenant_id": "a"}'),
    (6540003, 'W654P', ARRAY['W654P'], '{"k": 3, "tenant_id": "b"}'),
    (6540004, 'W654P', ARRAY['W654P'], '{"k": 4, "tenant_id": "a"}'),
    (6540005, 'W654P', ARRAY['W654P'], '{"k": 5, "tenant_id": "a"}'),
    (6540006, 'W654P', ARRAY['W654P'], '{"k": 6, "tenant_id": "a"}'),
    (6540007, 'W654P', ARRAY['W654P'], '{"k": 7, "tenant_id": "a"}'),
    (6540009, 'W654Z', ARRAY['W654Z'], '{"k": 9, "tenant_id": "a"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (6540101, 6540001, 6540002, 'W654K', '{"tenant_id": "a"}'),
    (6540102, 6540001, 6540003, 'W654K', '{"tenant_id": "b"}'),
    (6540103, 6540004, 6540004, 'W654K', '{"tenant_id": "a"}'),
    (6540104, 6540004, 6540002, 'W654K', '{"tenant_id": "a"}'),
    (6540105, 6540005, 6540002, 'W654K', '{"tenant_id": "a"}'),
    (6540106, 6540003, 6540005, 'W654K', '{"tenant_id": "b"}'),
    (6540107, 6540006, 6540003, 'W654K', '{"tenant_id": "b"}'),
    (6540108, 6540007, 6540003, 'W654K', '{"tenant_id": "b"}');
-- 7-3 leaves the default graph and joins none: no graph's membership
-- check sees it, and only the store's refusal of 7's row is left.
UPDATE pdb_edges_topology SET in_default = false WHERE edge_id = 6540108;

-- One statement run as a role (NULL: the superuser) with tenant_id set,
-- in a subtransaction rolled back after: SQLSTATE and message, or the
-- statement's counters.
CREATE FUNCTION pg_temp.w654_try(q text, who text, graph text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    answer text;
BEGIN
    BEGIN
        PERFORM set_config('plexaridb.tenant_id', 'a', true);
        IF graph IS NOT NULL THEN
            PERFORM set_config('plexaridb.current_graph', graph, true);
        END IF;
        IF who IS NOT NULL THEN
            EXECUTE format('SET LOCAL ROLE %I', who);
        END IF;
        BEGIN
            SELECT 'ok ' || coalesce(string_agg(r::text, ', '), '')
              INTO answer FROM plexaridb.pdb_cypher(q) r;
        EXCEPTION WHEN OTHERS THEN
            answer := SQLSTATE || ': ' || SQLERRM;
        END;
        RESET ROLE;
        RAISE EXCEPTION 'w654 rollback';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'w654 rollback' THEN
            RAISE;
        END IF;
    END;
    RETURN answer;
END $$;

-- 1 is in no other graph, and its hidden relationship is in the default
-- graph, which refuses the delete before the collection.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', NULL) AS w654_reference;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654') AS w654_tenant;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654')
     = pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', NULL) AS w654_matches_reference;
-- 5 has a relationship of each kind; two nodes in one statement.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 5}) DETACH DELETE n', 'tenant_w654') AS w654_visible_and_hidden;
SELECT pg_temp.w654_try('MATCH (n:W654P) WHERE n.k IN [2, 1] DETACH DELETE n', 'tenant_w654') AS w654_two_nodes;
-- Every relationship of 4 is visible, a self-loop among them: it goes.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 4}) DETACH DELETE n', 'tenant_w654') AS w654_all_visible;
-- A plain DELETE keeps its own answers: the visible relationship's, and
-- the store's for 6, whose only relationship is hidden.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DELETE n', 'tenant_w654') AS w654_plain_visible;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 6}) DELETE n', 'tenant_w654') AS w654_plain_hidden;
-- A role without DELETE on pdb_nodes gets its permission error.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654_nodel') AS w654_no_delete_grant;
-- A DELETE policy that filters the node's row out, and a BEFORE trigger
-- that skips its delete: the node still leaves the default graph, so the
-- hidden relationship still in it refuses the delete.
CREATE POLICY w654_keep1 ON plexaridb.pdb_nodes AS RESTRICTIVE FOR DELETE TO tenant_w654
    USING ((properties->>'k') IS DISTINCT FROM '1');
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654') AS w654_delete_policy_filters;
DROP POLICY w654_keep1 ON plexaridb.pdb_nodes;
CREATE FUNCTION pg_temp.w654_skip() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RETURN NULL;
END $$;
CREATE TRIGGER w654_skip BEFORE DELETE ON plexaridb.pdb_nodes FOR EACH ROW
    WHEN (OLD.node_type = 'W654P') EXECUTE FUNCTION pg_temp.w654_skip();
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654') AS w654_trigger_skips;
DROP TRIGGER w654_skip ON plexaridb.pdb_nodes;
-- 7's hidden relationship is in no graph: the collection deletes 7's row,
-- and the store refuses that while an edge names the node.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 7}) DETACH DELETE n', 'tenant_w654') AS w654_store_refuses;
-- A nested Cypher DETACH DELETE in a trigger inside the removal of 7: its
-- own node goes, and the enclosing refusal is still the documented one.
CREATE FUNCTION pg_temp.w654_nested() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM count(*) FROM plexaridb.pdb_cypher('MATCH (m:W654Z) DETACH DELETE m');
    RETURN OLD;
END $$;
CREATE TRIGGER w654_nested BEFORE DELETE ON plexaridb.pdb_nodes FOR EACH ROW
    WHEN (OLD.node_type = 'W654P') EXECUTE FUNCTION pg_temp.w654_nested();
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 7}) DETACH DELETE n', 'tenant_w654') AS w654_nested_cypher;
DROP TRIGGER w654_nested ON plexaridb.pdb_nodes;
-- FOREACH, a CALL subquery and CALL ... IN TRANSACTIONS reach the same
-- delete.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) FOREACH (x IN [1] | DETACH DELETE n)', 'tenant_w654') AS w654_foreach;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) CALL { WITH n DETACH DELETE n } RETURN 1 AS x', 'tenant_w654') AS w654_call_subquery;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) CALL { WITH n DETACH DELETE n } IN TRANSACTIONS', 'tenant_w654') AS w654_in_transactions;
-- Not converted, and documented: a role with the table owner's privileges
-- under FORCE, and pdb_delete_node_in_graph, which is no Cypher delete.
CREATE ROLE w654_owner_member;
DO $$ BEGIN
    EXECUTE format('GRANT %I TO w654_owner_member',
                   (SELECT pg_get_userbyid(relowner) FROM pg_class
                     WHERE oid = 'plexaridb.pdb_nodes'::regclass));
END $$;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'w654_owner_member') AS w654_force_owner;
DROP ROLE w654_owner_member;
BEGIN;
SET LOCAL plexaridb.tenant_id = 'a';
SET LOCAL ROLE tenant_w654;
\set VERBOSITY terse
SELECT pdb_delete_node_in_graph(6540001, 'default');
\set VERBOSITY default
ROLLBACK;

-- A named graph: the node is deleted from one graph while another holds
-- its row, so the store's refusal never fires; the hidden relationship
-- still in the statement's graph refuses it instead.  1, 2 and 3 join
-- w654g with their relationships.
SELECT pdb_create_graph('w654g') > 1 AS w654_graph;
SELECT n - 6540000 AS node, pdb_add_node_to_graph(n, 'w654g') AS w654_joined
  FROM unnest(ARRAY[6540001, 6540002, 6540003]::bigint[]) n;
SELECT edge_id - 6540000 AS w654_in_graph FROM pdb_edge_scope
 WHERE edge_id BETWEEN 6540100 AND 6540199 ORDER BY 1;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', NULL, 'w654g') AS w654_named_reference;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654', 'w654g') AS w654_named;
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654') AS w654_default_held_elsewhere;
-- The default graph, now one of two: 5 is in no other graph, so its row
-- goes through the collection, which the store refuses.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 5}) DETACH DELETE n', 'tenant_w654') AS w654_collected;
-- A role without DELETE on pdb_nodes is not asked about the hidden
-- relationship; the collection's DELETE refuses it first, though 1 stays
-- in w654g.
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 1}) DETACH DELETE n', 'tenant_w654_nodel') AS w654_nodel_held_elsewhere;
-- A DELETE policy that keeps a node with no relationships out of every
-- graph is refused, not counted as deleted.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (6540021, 'W654P', ARRAY['W654P'], '{"k": 21, "tenant_id": "a"}');
CREATE POLICY w654_keep21 ON plexaridb.pdb_nodes AS RESTRICTIVE FOR DELETE TO tenant_w654
    USING ((properties->>'k') IS DISTINCT FROM '21');
SELECT pg_temp.w654_try('MATCH (n:W654P {k: 21}) DETACH DELETE n RETURN 1 AS x', 'tenant_w654') AS w654_policy_keeps_row;
DROP POLICY w654_keep21 ON plexaridb.pdb_nodes;

-- The refusal caught in a savepoint: the visible relationship is back, a
-- plain DELETE after it gets its own error, and a retry once the hidden
-- relationship is gone deletes the node and records no departure.
CREATE TEMP TABLE w654_departed AS SELECT count(*) AS n FROM plexaridb.pdb_default_graph_partial;
BEGIN;
SET LOCAL plexaridb.tenant_id = 'a';
SET LOCAL ROLE tenant_w654;
SAVEPOINT w654_s;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher('MATCH (n:W654P {k: 5}) DETACH DELETE n');
\set VERBOSITY default
ROLLBACK TO SAVEPOINT w654_s;
RESET ROLE;
RESET plexaridb.tenant_id;
SELECT count(*) AS w654_edges_back FROM pdb_edges WHERE 6540005 IN (from_node, to_node);
SAVEPOINT w654_plain;
\set VERBOSITY terse
DELETE FROM pdb_nodes WHERE node_id = 6540005;
\set VERBOSITY default
ROLLBACK TO SAVEPOINT w654_plain;
DELETE FROM pdb_edges WHERE edge_id = 6540106;
SET LOCAL plexaridb.tenant_id = 'a';
SET LOCAL ROLE tenant_w654;
SELECT r AS w654_retry FROM pdb_cypher('MATCH (n:W654P {k: 5}) DETACH DELETE n') r;
RESET ROLE;
SELECT count(*) AS w654_retry_left FROM pdb_nodes WHERE node_id = 6540005;
SELECT count(*) = (SELECT n FROM w654_departed) AS w654_no_new_departure
  FROM plexaridb.pdb_default_graph_partial;
ROLLBACK;

-- The superuser's view: every node and relationship is still there.
RESET plexaridb.tenant_id;
SELECT count(*) AS w654_nodes FROM pdb_nodes WHERE node_type IN ('W654P', 'W654Z');
SELECT count(*) AS w654_edges FROM pdb_edges WHERE edge_type = 'W654K';
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS w654_rls_off;
DROP OWNED BY tenant_w654;
DROP OWNED BY tenant_w654_nodel;
DROP ROLE tenant_w654;
DROP ROLE tenant_w654_nodel;
RESET client_min_messages;
