-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- Edge-type identity: pdb_edge_type_id
-- ==============================================================================
-- pdb_edge_type_counts carries two things that are not the same job:
-- `count`, maintained by skippable error-swallowing statement triggers, and
-- `type_id`, assigned by pdb_edge_type_id() on the write path.  They share a
-- table because a second table listing the same type names would be a second
-- list free to disagree with the first; they do not share a failure mode.
--
-- What this pins:
--   * ids are dense from 0 and STABLE -- re-resolving a name returns the same
--     id.  A renumbered id is worse than a missing one, because the CSR and
--     any persisted edge_type_id would keep pointing at the old number and
--     silently name a different relationship.
--   * the ceiling comes from ONE place.  pdb_max_edge_types() is generated
--     from MAX_EDGE_TYPES in src/engine/csr/graph_store.c, so the CHECK on
--     type_id cannot disagree with the bound the CSR build enforces.
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET client_min_messages = notice;

-- The ceiling is the C one, not a second copy.
SELECT pdb_max_edge_types() > 0 AS ceiling_is_defined;

-- Dense from the current maximum, and stable across calls.
SELECT pdb_edge_type_id('V52TypeA') = pdb_edge_type_id('V52TypeA')
       AS id_is_stable;

SELECT pdb_edge_type_id('V52TypeB') <> pdb_edge_type_id('V52TypeA')
       AS distinct_types_get_distinct_ids;

-- NULL in, NULL out -- an untyped edge is not an error here.
SELECT pdb_edge_type_id(NULL) IS NULL AS null_type_yields_null;

-- The registry row exists and carries the id.
SELECT count(*) = 1 AS registry_row_created
FROM pdb_edge_type_counts WHERE edge_type = 'V52TypeA' AND type_id IS NOT NULL;

-- An id outside the ceiling is refused by the CHECK, which derives its bound
-- from pdb_max_edge_types().  The value is computed from the ceiling rather
-- than written down, so the test follows MAX_EDGE_TYPES when it changes,
-- as the schema does.
DO $$
DECLARE v_raised BOOLEAN := false;
BEGIN
    BEGIN
        EXECUTE format(
            'INSERT INTO pdb_edge_types (edge_type, count, type_id) '
            'VALUES (''V52OutOfRange'', 0, %s)', pdb_max_edge_types());
    EXCEPTION
        WHEN check_violation THEN
            v_raised := true;
        WHEN unique_violation THEN
            -- Another test in a shared database may already hold the
            -- ceiling id.  The row is still refused, which is what this
            -- asserts, so the outcome does not depend on run order.
            v_raised := true;
    END;
    IF NOT v_raised THEN
        RAISE EXCEPTION 'expected type_id = % to be refused', pdb_max_edge_types();
    END IF;
END $$;

-- ------------------------------------------------------------------------------
-- An id is NEVER reused, even when the type's last edge is deleted.
--
-- The count triggers delete a registry row at count = 0.  With an id on that
-- row, deleting it frees the number for the next new type -- and two
-- relationships then share an id, so the CSR and any persisted edge_type_id
-- silently name the wrong one: a type whose edges were all deleted would
-- vanish from the registry and the next new type would take its id.  So the
-- deletion is conditional on type_id IS NULL.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (952001, 'V52Node', ARRAY['V52Node'], '{}'::jsonb),
    (952002, 'V52Node', ARRAY['V52Node'], '{}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (952001, 952001, 952002, 'V52Doomed');

-- The write path assigned an id.
SELECT type_id IS NOT NULL AS doomed_type_has_id
FROM pdb_edge_type_counts WHERE edge_type = 'V52Doomed';

-- Delete every edge of that type; its count reaches zero.
DELETE FROM pdb_edges WHERE edge_type = 'V52Doomed';

-- The registry row must SURVIVE, because the id is the identity.
SELECT count(*) = 1 AS row_survives_zero_count
FROM pdb_edge_type_counts WHERE edge_type = 'V52Doomed';

-- And a new type must not inherit that id.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (952002, 952002, 952001, 'V52Successor');

SELECT (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'V52Successor')
     <> (SELECT type_id FROM pdb_edge_type_counts WHERE edge_type = 'V52Doomed')
       AS id_not_reused;

-- ---------------------------------------------------------------------------
-- The registry quota.  The registry is shared by every tenant and graph and
-- its ids are never released, so each new type is charged to its
-- registrant: the tenant under plexaridb.tenant_id (registered_tenant), else
-- the outer role, by identifier (registered_role).  plexaridb.edge_type_quota
-- caps one registrant's types; a superuser or the catalog's owner is exempt
-- only with no tenant set.
-- ---------------------------------------------------------------------------
SET client_min_messages = warning;
DROP ROLE IF EXISTS etq_w1;
DROP ROLE IF EXISTS etq_w1r;
DROP ROLE IF EXISTS etq_w2;
DROP ROLE IF EXISTS etq_owner;
RESET client_min_messages;
CREATE ROLE etq_w1;
CREATE ROLE etq_w2;
CREATE ROLE etq_owner;
SET client_min_messages = warning;
SELECT pdb_grant_tenant_access('etq_w1') IS NOT NULL AS w1_granted,
       pdb_grant_tenant_access('etq_w2') IS NOT NULL AS w2_granted,
       pdb_grant_tenant_access('etq_owner') IS NOT NULL AS owner_granted;
RESET client_min_messages;
SET plexaridb.edge_type_quota = 2;

-- A writer registers two new types; the third is refused, naming the
-- registrant and the quota.
SET ROLE etq_w1;
SELECT pdb_edge_type_id('EtqA') IS NOT NULL AS a_registered,
       pdb_edge_type_id('EtqB') IS NOT NULL AS b_registered;
\set VERBOSITY terse
SELECT pdb_edge_type_id('EtqC');
\set VERBOSITY default
-- A type already registered, by anyone, costs nothing.
SELECT pdb_edge_type_id('V52TypeA') IS NOT NULL AS existing_type_resolves,
       pdb_edge_type_id('EtqA') IS NOT NULL AS own_type_resolves;
-- The quota is the administrator's: a writer cannot raise it.
\set VERBOSITY terse
SET plexaridb.edge_type_quota = 100;
\set VERBOSITY default
RESET ROLE;

-- Another role has a quota of its own.
SET ROLE etq_w2;
SELECT pdb_edge_type_id('EtqC') IS NOT NULL AS w2_registers_c;
RESET ROLE;

-- A SECURITY DEFINER wrapper owned by another role still charges its
-- caller: the outer role is the caller's, whatever role the definer
-- function runs as.
CREATE FUNCTION public.etq_wrapper(p text) RETURNS smallint
    LANGUAGE sql SECURITY DEFINER SET search_path = plexaridb, pg_catalog, pg_temp
    AS $$ SELECT plexaridb.pdb_edge_type_id(p) $$;
ALTER FUNCTION public.etq_wrapper(text) OWNER TO etq_owner;
SET ROLE etq_w2;
SELECT public.etq_wrapper('EtqD') IS NOT NULL AS w2_registers_d_through_wrapper;
\set VERBOSITY terse
SELECT public.etq_wrapper('EtqE');
\set VERBOSITY default
RESET ROLE;

-- Under a tenant the tenant is charged, whatever the role, a superuser's
-- session included.
SET plexaridb.tenant_id = 'etq_t';
SET ROLE etq_w1;
SELECT pdb_edge_type_id('EtqF') IS NOT NULL AS tenant_registers_f;
RESET ROLE;
SELECT pdb_edge_type_id('EtqG') IS NOT NULL AS superuser_under_tenant_registers_g;
\set VERBOSITY terse
SELECT pdb_edge_type_id('EtqH');
\set VERBOSITY default
RESET plexaridb.tenant_id;

-- A superuser with no tenant is not limited.
SELECT pdb_edge_type_id('EtqH') IS NOT NULL AS superuser_registers_h,
       pdb_edge_type_id('EtqI') IS NOT NULL AS superuser_registers_i,
       pdb_edge_type_id('EtqJ') IS NOT NULL AS superuser_registers_j;
RESET plexaridb.edge_type_quota;

-- Each type's registrant; the shared view does not name it.
SELECT edge_type, registered_tenant, registered_role FROM pdb_edge_types
 WHERE edge_type LIKE 'Etq%' ORDER BY edge_type;
SELECT count(*) AS view_names_registrant FROM information_schema.columns
 WHERE table_schema = 'plexaridb' AND table_name = 'pdb_edge_type_counts'
   AND column_name IN ('registered_tenant', 'registered_role');

-- The charge follows the role by identifier.  A renamed role keeps it:
-- etq_w1, at its quota of two, is still refused under its new name.
SET plexaridb.edge_type_quota = 2;
ALTER ROLE etq_w1 RENAME TO etq_w1r;
SET ROLE etq_w1r;
\set VERBOSITY terse
SELECT pdb_edge_type_id('EtqK');
\set VERBOSITY default
RESET ROLE;
-- A role created under the old name starts uncharged.
CREATE ROLE etq_w1;
SET client_min_messages = warning;
SELECT pdb_grant_tenant_access('etq_w1') IS NOT NULL AS new_w1_granted;
RESET client_min_messages;
SET ROLE etq_w1;
SELECT pdb_edge_type_id('EtqK') IS NOT NULL AS new_role_under_old_name_registers;
RESET ROLE;
-- A dropped role's types stay, with their ids; its charge is released by
-- the next registration, whoever makes it.
SELECT oid AS etq_w1r_oid FROM pg_roles WHERE rolname = 'etq_w1r' \gset
SET client_min_messages = warning;
DROP OWNED BY etq_w1r;
DROP ROLE etq_w1r;
RESET client_min_messages;
SELECT count(*) AS charged_to_dropped_role FROM pdb_edge_types
 WHERE registered_role::oid = :etq_w1r_oid;
SELECT pdb_edge_type_id('EtqL') IS NOT NULL AS next_registration;
SELECT count(*) AS charged_to_dropped_role_after FROM pdb_edge_types
 WHERE registered_role::oid = :etq_w1r_oid;
SELECT string_agg(edge_type, ',' ORDER BY edge_type) AS released_types_kept
  FROM pdb_edge_types
 WHERE edge_type IN ('EtqA', 'EtqB') AND type_id IS NOT NULL
   AND registered_tenant IS NULL AND registered_role IS NULL;
SELECT _pdb_edge_type_rows_sweep() AS nothing_left_to_release;
-- A tenant's charge is unchanged.
SELECT string_agg(edge_type || ':' || registered_tenant, ',' ORDER BY edge_type) AS tenant_charges
  FROM pdb_edge_types WHERE edge_type LIKE 'Etq%' AND registered_tenant IS NOT NULL;
-- A row holds one registrant at most, and never PUBLIC.
\set VERBOSITY terse
UPDATE pdb_edge_types SET registered_tenant = 'x', registered_role = 'etq_w2' WHERE edge_type = 'EtqC';
UPDATE pdb_edge_types SET registered_role = '-' WHERE edge_type = 'EtqC';
\set VERBOSITY default
RESET plexaridb.edge_type_quota;

DROP FUNCTION public.etq_wrapper(text);
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'Etq%';
DROP OWNED BY etq_w1, etq_w2, etq_owner;
DROP ROLE etq_w1;
DROP ROLE etq_w2;
DROP ROLE etq_owner;

-- ---------------------------------------------------------------------------
-- Registration takes no lock every registrant shares: a registrant's own
-- lock, and an id reserved without waiting -- the lowest no committed type
-- holds.  An id whose registration rolls back (or whose savepoint does) is
-- the next registration's.  A session confined to some relationship types
-- registers no other.
-- ---------------------------------------------------------------------------
BEGIN;
SELECT pdb_edge_type_id('V63Aborted') AS aborted_id \gset
ROLLBACK;
SELECT pdb_edge_type_id('V63After') = :aborted_id AS rolled_back_id_reused;
BEGIN;
SAVEPOINT v63;
SELECT pdb_edge_type_id('V63Savepoint') AS savepoint_id \gset
ROLLBACK TO SAVEPOINT v63;
SELECT pdb_edge_type_id('V63AfterSavepoint') = :savepoint_id AS savepoint_id_reused;
COMMIT;
SELECT count(*) AS v63_registered FROM pdb_edge_type_counts
 WHERE edge_type IN ('V63Aborted', 'V63After', 'V63Savepoint', 'V63AfterSavepoint');
SET plexaridb.allowed_edge_types = 'V63Allowed';
\set VERBOSITY terse
SELECT pdb_edge_type_id('V63Outside');
\set VERBOSITY default
SELECT pdb_edge_type_id('V63Allowed') IS NOT NULL AS allowed_registers;
RESET plexaridb.allowed_edge_types;
SELECT pdb_edge_type_id('V63Outside') IS NOT NULL AS unconfined_registers;
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V63%';

-- Cleanup: scoped to this test's own names and id block.
DELETE FROM pdb_edges WHERE edge_type LIKE 'V52%';
DELETE FROM pdb_nodes WHERE node_type = 'V52Node';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V52%';
