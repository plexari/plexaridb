-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Every SECURITY DEFINER function, in the installed catalog, is reviewed:
-- listed with a class (scripts/check-definer-functions.sh writes the list),
-- run by PUBLIC exactly when its class says so, granted where its class
-- says, and pinned to a search_path ending in pg_catalog, pg_temp.  The
-- core's definers only: the extension's and its runtime modules'.  The
-- enterprise extension's, where it is installed, are reviewed by
-- plexaridb_enterprise_definers.  The functions PUBLIC
-- may run are called as a role with no privilege.  The w436_* roles are this
-- test's.
-- ============================================================================
SET client_min_messages = warning;
DROP ROLE IF EXISTS w436_dn;
DROP ROLE IF EXISTS w436_dt;
RESET client_min_messages;
CREATE ROLE w436_dn;
CREATE ROLE w436_dt;
GRANT USAGE ON SCHEMA plexaridb TO w436_dn;
SELECT pdb_grant_tenant_access('w436_dt') IS NOT NULL AS tenant_granted;

CREATE TABLE public.w436_definers (fn text PRIMARY KEY, class text NOT NULL);
\set ECHO none
-- BEGIN DEFINERS
INSERT INTO public.w436_definers (fn, class) VALUES
    ('_pdb_derived_truncate_reset()', 'trigger'),
    ('_pdb_edge_after_hook()', 'trigger'),
    ('_pdb_edge_before_hook()', 'trigger'),
    ('_pdb_edge_cascade_delete()', 'trigger'),
    ('_pdb_edge_scope_due()', 'trigger'),
    ('_pdb_edge_scope_rows()', 'trigger'),
    ('_pdb_edge_type_counts_maintain_del()', 'trigger'),
    ('_pdb_edge_type_counts_maintain_ins()', 'trigger'),
    ('_pdb_edge_type_counts_maintain_upd()', 'trigger'),
    ('_pdb_edge_type_counts_rows_ins()', 'trigger'),
    ('_pdb_edge_type_register(text)', 'granted'),
    ('_pdb_graph_constraints_build_keys(integer,text)', 'withheld'),
    ('_pdb_graph_constraints_changed()', 'trigger'),
    ('_pdb_graph_constraints_create_keys(integer,text)', 'withheld'),
    ('_pdb_graph_constraints_keys_unkept()', 'trigger'),
    ('_pdb_graph_constraints_nodes()', 'trigger'),
    ('_pdb_graph_constraints_payload()', 'trigger'),
    ('_pdb_graph_constraints_topology()', 'trigger'),
    ('_pdb_hooks_attach()', 'withheld'),
    ('_pdb_hooks_changed()', 'trigger'),
    ('_pdb_label_counts_maintain_del()', 'trigger'),
    ('_pdb_label_counts_maintain_ins()', 'trigger'),
    ('_pdb_label_counts_maintain_upd()', 'trigger'),
    ('_pdb_mapped_edge_payload_rows()', 'trigger'),
    ('_pdb_mapped_edge_write_guard()', 'trigger'),
    ('_pdb_mapped_follow_renames()', 'withheld'),
    ('_pdb_mapped_forget_dropped()', 'withheld'),
    ('_pdb_mapped_node_delete_guard()', 'trigger'),
    ('_pdb_mapped_node_write_guard()', 'trigger'),
    ('_pdb_node_after_hook()', 'trigger'),
    ('_pdb_node_before_hook()', 'trigger'),
    ('_pdb_node_fulltext_rows_ins()', 'trigger'),
    ('_pdb_node_fulltext_rows_upd()', 'trigger'),
    ('_pdb_node_graphs_maintain()', 'trigger'),
    ('_pdb_node_unique_keys_truncate()', 'trigger'),
    ('_pdb_session_connect(text,text,text)', 'withheld'),
    ('_pdb_session_forget(text)', 'withheld'),
    ('_pdb_store_eprop_epoch_rows()', 'trigger'),
    ('_pdb_store_node_epoch_bump()', 'trigger'),
    ('_pdb_store_node_epoch_bump_del()', 'trigger'),
    ('_pdb_store_node_epoch_bump_ins()', 'trigger'),
    ('_pdb_store_node_epoch_bump_upd()', 'trigger'),
    ('_pdb_store_prop_epoch_bump()', 'trigger'),
    ('_pdb_triple_counts_maintain_del()', 'trigger'),
    ('_pdb_triple_counts_maintain_ins()', 'trigger'),
    ('_pdb_triple_counts_maintain_upd()', 'trigger'),
    ('_pdb_triple_counts_rows_ins()', 'trigger'),
    ('_pdb_vchange_stmt_delete()', 'trigger'),
    ('_pdb_vchange_stmt_insert()', 'trigger'),
    ('_pdb_vchange_stmt_update()', 'trigger'),
    ('_pdb_view_tracking_sync()', 'trigger'),
    ('pdb_audit_trigger_func()', 'trigger'),
    ('pdb_cdc_edge_trigger()', 'trigger'),
    ('pdb_cdc_node_trigger()', 'trigger'),
    ('pdb_count_store_compact()', 'withheld'),
    ('pdb_graph_constraint_keys_home(text,boolean,integer)', 'withheld'),
    ('pdb_view_track_edges_changes()', 'trigger'),
    ('pdb_view_track_nodes_changes()', 'trigger');
-- END DEFINERS
\set ECHO all
SELECT count(*) > 40 AS many_definers_listed FROM public.w436_definers;

CREATE VIEW public.w436_catalog AS
SELECT regexp_replace(p.oid::regprocedure::text, '^plexaridb\.', '') AS fn, p.oid, p.proconfig
  FROM pg_proc p
 WHERE p.prosecdef AND p.pronamespace = 'plexaridb'::regnamespace
   AND NOT EXISTS (SELECT 1 FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid
                      WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                        AND d.deptype = 'e' AND e.extname = 'plexaridb_enterprise');

-- a definer the list does not name
SELECT c.fn AS unlisted_definer FROM public.w436_catalog c
 WHERE NOT EXISTS (SELECT 1 FROM public.w436_definers d WHERE d.fn = c.fn) ORDER BY 1;
-- a listed definer the catalog lacks, or holds without SECURITY DEFINER
SELECT d.fn AS listed_not_a_definer FROM public.w436_definers d
 WHERE NOT EXISTS (SELECT 1 FROM public.w436_catalog c WHERE c.fn = d.fn) ORDER BY 1;
-- PUBLIC runs a definer exactly when its class is public
SELECT d.fn AS public_exec_mismatch, d.class
  FROM public.w436_definers d JOIN public.w436_catalog c USING (fn)
 WHERE (d.class = 'public') IS DISTINCT FROM has_function_privilege('public', c.oid, 'EXECUTE')
 ORDER BY 1;
-- the administrative functions are granted to pdb_grant_admin and the
-- database owner.  The enterprise extension creates that role, so a
-- server without the extension has none: the role is looked up, where
-- naming it would be an error for every row, and a function of this
-- class on such a server is listed as not granted.
SELECT d.fn AS admin_not_granted
  FROM public.w436_definers d JOIN public.w436_catalog c USING (fn)
 WHERE d.class = 'withheld+guarded'
   AND NOT (coalesce(has_function_privilege(to_regrole('pdb_grant_admin')::oid, c.oid, 'EXECUTE'), false)
            AND has_function_privilege('pg_database_owner', c.oid, 'EXECUTE'))
 ORDER BY 1;
-- a tenant runs a granted definer and none withheld from it
SELECT d.fn AS tenant_exec_mismatch, d.class
  FROM public.w436_definers d JOIN public.w436_catalog c USING (fn)
 WHERE d.class <> 'public'
   AND (d.class = 'granted') IS DISTINCT FROM has_function_privilege('w436_dt', c.oid, 'EXECUTE')
 ORDER BY 1;
-- every definer pins search_path to a list ending in pg_catalog, pg_temp
SELECT c.fn AS unpinned_definer FROM public.w436_catalog c
 WHERE NOT EXISTS (SELECT 1 FROM unnest(c.proconfig) s
                    WHERE s ~ '^search_path=.*pg_catalog, pg_temp$')
 ORDER BY 1;

-- PUBLIC DEFINERS: each called as a role with no privilege (the core has
-- none; the enterprise extension's are called in
-- plexaridb_enterprise_definers)

DROP VIEW public.w436_catalog;
DROP TABLE public.w436_definers;
SET client_min_messages = warning;
DROP OWNED BY w436_dn, w436_dt;
DROP ROLE w436_dn;
DROP ROLE w436_dt;
RESET client_min_messages;
