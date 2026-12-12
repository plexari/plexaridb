-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- =============================================================================
-- Multi-tenant isolation adversarial audit
--
-- Sets up two tenants (A, B) per the recommended pattern, then runs a
-- series of attempted cross-tenant accesses to see which are blocked
-- and which leak.  Re-run after any change to pdb_enable_rls or the
-- scope settings' definitions.
--
-- Companion doc: docs/security/multi-tenant.md
-- Findings:      docs/security/open-issues.md § SEC-13a / SEC-13b / SEC-13c
--
-- Usage:
--   docker cp test/manual_audits/multi_tenant_isolation.sql plexaridb-dev:/tmp/
--   docker exec plexaridb-dev psql -U postgres -d plexaridb \
--       -f /tmp/multi_tenant_isolation.sql
--
-- Each scenario prints the expected vs observed behavior.  An unexpected
-- result (cross-tenant rows visible, write succeeding when it shouldn't)
-- is a regression.
-- =============================================================================
\set ON_ERROR_STOP off
\timing off

-- -----------------------------------------------------------------------------
-- Cleanup any leftovers
-- -----------------------------------------------------------------------------
\echo
\echo '=== Cleanup ==='
DO $$ BEGIN PERFORM pdb_disable_rls(); EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY mt_a CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY mt_b CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY "tenant_A" CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY "tenant_B" CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY mt_middleware CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'REVOKE SET ON PARAMETER plexaridb.tenant_id, plexaridb.allowed_operations FROM mt_middleware'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DROP ROLE IF EXISTS mt_a, mt_b, "tenant_A", "tenant_B", mt_middleware;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9000001 AND 9000099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9000001 AND 9000099;

-- -----------------------------------------------------------------------------
-- Seed
-- -----------------------------------------------------------------------------
\echo
\echo '=== Seed: 4 nodes (2 per tenant), 2 edges ==='
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9000001, 'Doc', ARRAY['Doc'], '{"tenant_id": "A", "title": "A-secret-1"}'::jsonb),
    (9000002, 'Doc', ARRAY['Doc'], '{"tenant_id": "A", "title": "A-secret-2"}'::jsonb),
    (9000003, 'Doc', ARRAY['Doc'], '{"tenant_id": "B", "title": "B-secret-1"}'::jsonb),
    (9000004, 'Doc', ARRAY['Doc'], '{"tenant_id": "B", "title": "B-secret-2"}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9000011, 9000001, 9000002, 'LINKS', '{"tenant_id": "A"}'::jsonb),
    (9000012, 9000003, 9000004, 'LINKS', '{"tenant_id": "B"}'::jsonb);

-- =============================================================================
-- PART 1: the default mode (default_deny=false), where a role's own
-- tenant_id setting does not reach a session that switches to the role
-- (SEC-13c)
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== PART 1: legacy mode — GUC-only filtering (pre-SEC-13c fixes) ==='
\echo '======================================================================'
SELECT pdb_enable_rls(true, true, true, true);

CREATE ROLE mt_a LOGIN PASSWORD 'a';
CREATE ROLE mt_b LOGIN PASSWORD 'b';
ALTER ROLE mt_a SET plexaridb.tenant_id = 'A';
ALTER ROLE mt_a SET plexaridb.allowed_operations = 'read';
ALTER ROLE mt_b SET plexaridb.tenant_id = 'B';
ALTER ROLE mt_b SET plexaridb.allowed_operations = 'read';
GRANT USAGE ON SCHEMA plexaridb TO mt_a, mt_b;
GRANT SELECT, INSERT, UPDATE, DELETE ON pdb_nodes, pdb_edges TO mt_a, mt_b;

\echo
\echo '--- P1.1: SET SESSION AUTHORIZATION to mt_a as superuser ---'
\echo '         Expected (legacy):       sees BOTH A and B rows (GUC empty after SET)'
\echo '         Expected (default_deny): sees NO rows'
SET SESSION AUTHORIZATION mt_a;
SELECT current_user, COALESCE(current_setting('plexaridb.tenant_id', true), '<unset>') AS tenant_id;
SELECT node_id, properties->>'tenant_id' AS tenant FROM pdb_nodes
    WHERE node_id BETWEEN 9000001 AND 9000099 ORDER BY node_id;
RESET SESSION AUTHORIZATION;

-- =============================================================================
-- PART 2: default_deny=true — unset GUC means no rows visible
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== PART 2: default_deny=true — GUC unset → no rows ==='
\echo '======================================================================'
SELECT pdb_enable_rls(true, true, true, true, default_deny := true);

\echo
\echo '--- P2.1: SET SESSION AUTHORIZATION to mt_a; tenant_id GUC empty ---'
\echo '         Expected: 0 rows visible (default-deny blocks unset GUC)'
SET SESSION AUTHORIZATION mt_a;
SELECT node_id, properties->>'tenant_id' AS tenant FROM pdb_nodes
    WHERE node_id BETWEEN 9000001 AND 9000099 ORDER BY node_id;
RESET SESSION AUTHORIZATION;

-- =============================================================================
-- PART 3: role-based backstop (independent of GUC)
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== PART 3: enforce_role_backstop=true — role name encodes tenant ==='
\echo '======================================================================'
SELECT pdb_enable_rls(true, true, true, true,
                      default_deny := false,
                      enforce_role_backstop := true,
                      tenant_role_prefix := 'tenant_');

CREATE ROLE "tenant_A" LOGIN PASSWORD 'a';
CREATE ROLE "tenant_B" LOGIN PASSWORD 'b';
GRANT USAGE ON SCHEMA plexaridb TO "tenant_A", "tenant_B";
GRANT SELECT, INSERT, UPDATE, DELETE ON pdb_nodes, pdb_edges TO "tenant_A", "tenant_B";

\echo
\echo '--- P3.1: SET SESSION AUTHORIZATION to tenant_A; GUC still empty ---'
\echo '         Expected: only A rows visible — role NAME encodes tenant'
SET SESSION AUTHORIZATION "tenant_A";
SELECT current_user, COALESCE(current_setting('plexaridb.tenant_id', true), '<unset>') AS tenant_id;
SELECT node_id, properties->>'tenant_id' AS tenant FROM pdb_nodes
    WHERE node_id BETWEEN 9000001 AND 9000099 ORDER BY node_id;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P3.2: SET SESSION AUTHORIZATION to tenant_B; only B visible ---'
SET SESSION AUTHORIZATION "tenant_B";
SELECT node_id, properties->>'tenant_id' AS tenant FROM pdb_nodes
    WHERE node_id BETWEEN 9000001 AND 9000099 ORDER BY node_id;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P3.3: superuser (current_user does not match prefix) bypasses backstop ---'
\echo '         Expected: all 4 rows visible (backstop inert for non-tenant_ roles)'
SELECT node_id, properties->>'tenant_id' AS tenant FROM pdb_nodes
    WHERE node_id BETWEEN 9000001 AND 9000099 ORDER BY node_id;

-- =============================================================================
-- PART 4: the middleware role, granted SET on the scope settings (SEC-13c fix)
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== PART 4: a middleware role granted SET can SET tenant_id ==='
\echo '======================================================================'
CREATE ROLE mt_middleware LOGIN PASSWORD 'm';
GRANT SET ON PARAMETER plexaridb.tenant_id, plexaridb.allowed_operations TO mt_middleware;
GRANT USAGE ON SCHEMA plexaridb TO mt_middleware;
GRANT SELECT, INSERT, UPDATE, DELETE ON pdb_nodes, pdb_edges TO mt_middleware;

\echo
\echo '--- P4.1: mt_middleware can SET plexaridb.tenant_id ---'
\echo '         Expected: SET succeeds (granted SET ON PARAMETER)'
\echo '                   only A rows visible after SET tenant_id=A'
SET SESSION AUTHORIZATION mt_middleware;
SET plexaridb.tenant_id = 'A';
SELECT current_user, current_setting('plexaridb.tenant_id', true) AS tenant_id;
SELECT node_id, properties->>'tenant_id' AS tenant FROM pdb_nodes
    WHERE node_id BETWEEN 9000001 AND 9000099 ORDER BY node_id;
RESET plexaridb.tenant_id;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P4.2: ungranted mt_a still CANNOT SET ---'
\echo '         Expected: ERROR permission denied to set parameter'
SET SESSION AUTHORIZATION mt_a;
SET plexaridb.tenant_id = 'B';
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P4.3: a scoped mt_a CANNOT clear its scope ---'
\echo '         Expected: ERROR permission denied on RESET and set_config(NULL);'
\echo '                   RESET ALL leaves tenant_id = A'
SET plexaridb.tenant_id = 'A';
SET SESSION AUTHORIZATION mt_a;
RESET plexaridb.tenant_id;
SELECT set_config('plexaridb.tenant_id', NULL, false);
RESET ALL;
SELECT current_user, current_setting('plexaridb.tenant_id', true) AS tenant_id;
RESET SESSION AUTHORIZATION;
RESET plexaridb.tenant_id;

-- =============================================================================
-- PART 5: write isolation under default_deny + role backstop
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== PART 5: write isolation (recommended config) ==='
\echo '======================================================================'
SELECT pdb_enable_rls(true, true, true, true,
                      default_deny := true,
                      enforce_role_backstop := true);

-- Grant access to auxiliary tables touched by write triggers (hooks,
-- label counts, junction tables, CDC log, etc.).  These don't carry
-- tenant data themselves — RLS on pdb_nodes/pdb_edges is what enforces
-- isolation.  Granting at schema level is OK for this test; production
-- deployments should grant only the auxiliary tables their workload
-- actually touches (see open-issues.md § SEC-13a for the structural
-- information disclosure that broad grants imply).
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA plexaridb
    TO "tenant_A", "tenant_B", mt_middleware;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA plexaridb
    TO "tenant_A", "tenant_B", mt_middleware;

\echo
\echo '--- P5.1: tenant_A tries to INSERT a B-tagged row ---'
\echo '         Expected: REJECTED — role backstop hides B, write WITH CHECK'
\echo '                   fails because allowed_operations is unset (default_deny)'
SET SESSION AUTHORIZATION "tenant_A";
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9000099, 'Doc', ARRAY['Doc'], '{"tenant_id": "B", "title": "A-injecting-into-B"}'::jsonb);
RESET SESSION AUTHORIZATION;
SELECT 'leak?' AS check, node_id, properties FROM pdb_nodes WHERE node_id = 9000099;

\echo
\echo '--- P5.2: mt_middleware (sets tenant_id + allowed_operations) inserts A-tagged row ---'
\echo '         Expected: succeeds — the middleware role holds SET on both settings'
SET SESSION AUTHORIZATION mt_middleware;
SET plexaridb.tenant_id = 'A';
SET plexaridb.allowed_operations = 'write';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9000098, 'Doc', ARRAY['Doc'], '{"tenant_id": "A", "title": "middleware-insert"}'::jsonb);
RESET SESSION AUTHORIZATION;
SELECT 'inserted?' AS check, node_id, properties->>'title' FROM pdb_nodes WHERE node_id = 9000098;

-- =============================================================================
-- PART 6: auxiliary-table isolation (SEC-13a)
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== PART 6: auxiliary-table isolation via revoke_aux ==='
\echo '======================================================================'

-- Reset the broad grants from PART 5 so revoke_aux sees a clean slate.
-- (In a real deployment, operators never run GRANT ON ALL TABLES TO
-- tenant_X — they use pdb_grant_tenant_access; the broad-grant in this
-- test is a shortcut for setting up the role and triggers.)
REVOKE ALL ON ALL TABLES IN SCHEMA plexaridb FROM "tenant_A", "tenant_B", mt_middleware;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA plexaridb FROM "tenant_A", "tenant_B", mt_middleware;

SELECT pdb_enable_rls(default_deny          := true,
                      enforce_role_backstop := true,
                      revoke_aux            := true);

-- Re-grant the minimum to tenant_A using the helper.  Demonstrates the
-- expected pattern: revoke_aux strips PUBLIC access, then
-- pdb_grant_tenant_access restores exactly the tenant's working set.
SELECT pdb_grant_tenant_access('tenant_A');

\echo
\echo '--- P6.1: tenant_A tries to read pdb_pagerank_state (NOT in grant set) ---'
\echo '         Expected: ERROR permission denied (revoked from PUBLIC, not re-granted)'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_pagerank_state;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.2: tenant_A tries to read pdb_audit_log (INSERT-only granted) ---'
\echo '         Expected: ERROR permission denied (only INSERT, not SELECT)'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_audit_log;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.3: tenant_A tries to read pdb_label_counts ---'
\echo '         Expected: ERROR permission denied (trigger is SECURITY DEFINER —'
\echo '                   no tenant grant needed)'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_label_counts;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.4: tenant_A tries to read pdb_graphs ---'
\echo '         Expected: ERROR permission denied (trigger is SECURITY DEFINER —'
\echo '                   no tenant grant needed)'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_graphs;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.4b: tenant_A tries to read pdb_pagerank_state (NOT in grant set) ---'
\echo '         Expected: ERROR permission denied'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_pagerank_state;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.4c: tenant_A tries to read pdb_leiden_state (NOT in grant set) ---'
\echo '         Expected: ERROR permission denied'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_leiden_state;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.5: tenant_A can still read pdb_nodes (in grant set) ---'
\echo '         Expected: succeeds, returns A''s 2 rows'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_nodes WHERE node_id BETWEEN 9000001 AND 9000099;
RESET SESSION AUTHORIZATION;

\echo
\echo '--- P6.6: pdb_error_codes is system-wide (exempted from revoke) ---'
\echo '         Expected: succeeds (no leak — error codes are public reference data)'
SET SESSION AUTHORIZATION "tenant_A";
SELECT COUNT(*) FROM pdb_error_codes;
RESET SESSION AUTHORIZATION;

-- =============================================================================
-- Cleanup
-- =============================================================================
\echo
\echo '======================================================================'
\echo '=== Cleanup ==='
\echo '======================================================================'
SELECT pdb_disable_rls();
DO $$ BEGIN EXECUTE 'DROP OWNED BY mt_a CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY mt_b CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY "tenant_A" CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY "tenant_B" CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'DROP OWNED BY mt_middleware CASCADE'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN EXECUTE 'REVOKE SET ON PARAMETER plexaridb.tenant_id, plexaridb.allowed_operations FROM mt_middleware'; EXCEPTION WHEN OTHERS THEN NULL; END $$;
DROP ROLE IF EXISTS mt_a, mt_b, "tenant_A", "tenant_B", mt_middleware;
DELETE FROM pdb_edges WHERE edge_id BETWEEN 9000001 AND 9000099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9000001 AND 9000099;
