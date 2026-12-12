-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Concurrent View Refresh & Staleness Tracking
-- Tests concurrent refresh, status, auto refresh, change tracking

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Suppress non-deterministic NOTICEs
SET client_min_messages = WARNING;

-- Start without the view's table, should a rerun in this database find one
DROP TABLE IF EXISTS pdb_matview_regtest_view CASCADE;

-- ============================================================
-- The change log is written only while a view exists: nothing else reads
-- it, and if it were written always, every statement on the graph would
-- add a row that nothing removes.
-- ============================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (958001, 'V452View', ARRAY['V452View']);
SELECT count(*) AS logged_with_no_view FROM pdb_view_change_log;

-- ============================================================
-- Section 1: Create materialized view
-- ============================================================
SELECT pdb_create_materialized_view('regtest_view', 'MATCH (n) RETURN n.node_type AS type, count(*) AS cnt');
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (958002, 'V452View', ARRAY['V452View']);
SELECT count(*) > 0 AS logged_with_a_view FROM pdb_view_change_log;

-- ============================================================
-- Section 2: View status
-- ============================================================
SELECT pdb_view_status('regtest_view')->>'status' AS status_ok;
SELECT pdb_view_status('regtest_view')->>'view_name' AS view_name;

-- ============================================================
-- Section 3: Change tracking
-- ============================================================
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (nextval('pdb_node_id_seq'), 'RegTestType', '{"name": "reg"}'::jsonb, 1);

SELECT count(*) > 0 AS has_changes FROM pdb_view_change_log WHERE table_name = 'pdb_nodes';
SELECT (pdb_view_status('regtest_view')->>'is_stale')::boolean AS is_stale;

-- ============================================================
-- Section 4: Concurrent refresh
-- ============================================================
SELECT pdb_view_refresh_concurrent('regtest_view')->>'status' AS refresh_status;
SELECT pdb_view_refresh_concurrent('regtest_view')->>'method' AS refresh_method;
SELECT (pdb_view_status('regtest_view')->>'is_stale')::boolean AS stale_after_refresh;

-- ============================================================
-- Section 4b: staleness must not depend on the clock ticking
-- ============================================================
-- The Section 3/4 assertions above do not on their own show that
-- staleness depends on the order of events rather than on the clock.
-- Staleness is `changed_at > refreshed_at`, strict, where those are
-- pdb_view_change_log.changed_at and pdb_materialized_views.refreshed_at.
-- If either defaulted to now() -- TRANSACTION START time, frozen for the
-- whole transaction -- a write and a refresh in one transaction would
-- compare equal and the write would be reported as "not stale".
--
-- This case forces that collision: inside ONE transaction, refresh, write
-- and then read staleness.  With now() both rows would carry an identical
-- timestamp and this would return f (wrong).  With clock_timestamp() the
-- write is genuinely later and it returns t.
-- Asserted in its own scoped view so the section is independent of what
-- Sections 1-4 left behind.
SET client_min_messages = WARNING;
SELECT pdb_create_materialized_view('regtest_tick_view', 'MATCH (n) RETURN n.node_type AS type, count(*) AS cnt');
BEGIN;
SELECT pdb_view_refresh_concurrent('regtest_tick_view')->>'status' AS tick_refresh;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
VALUES (929101, 'V929TickType', ARRAY['V929TickType'], '{"name": "tick"}'::jsonb, 1);
SELECT (pdb_view_status('regtest_tick_view')->>'is_stale')::boolean AS stale_same_txn_as_refresh;
COMMIT;

-- The MIRROR case, and it is not redundant: the assertion above only
-- exercises changed_at, so it still passes if refreshed_at alone is set
-- from now() -- as an outdated CREATE OR REPLACE copy of the refresh
-- function in sql/modules/ would do if it overrode the extension's.  Here
-- the write comes FIRST and the refresh second, inside one transaction,
-- so refreshed_at must be strictly later than the change it followed.
-- Under now() both are frozen to the transaction start, they tie, and
-- this reports t (wrong -- the refresh did happen).
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
VALUES (929102, 'V929TickType', ARRAY['V929TickType'], '{"name": "tick2"}'::jsonb, 1);
SELECT pdb_view_refresh_concurrent('regtest_tick_view')->>'status' AS tick_refresh2;
SELECT (pdb_view_status('regtest_tick_view')->>'is_stale')::boolean AS fresh_after_refresh_same_txn;
COMMIT;
DELETE FROM pdb_nodes WHERE node_id = 929102;
-- scoped cleanup
DELETE FROM pdb_nodes WHERE node_id = 929101;
DROP TABLE IF EXISTS pdb_matview_regtest_tick_view CASCADE;
DELETE FROM pdb_materialized_views WHERE view_name = 'regtest_tick_view';
RESET client_min_messages;

-- ============================================================
-- Section 5: Auto refresh
-- ============================================================
SELECT pdb_view_auto_refresh('regtest_view')->>'action' AS auto_skip;

-- ============================================================
-- Section 6: Error handling
-- ============================================================
SELECT pdb_view_refresh_concurrent('nonexistent')->>'status' AS bad_view;
SELECT pdb_view_status('nonexistent')->>'status' AS bad_status;

-- ============================================================
-- Section 7: Prune change log
-- ============================================================
SELECT pdb_view_prune_change_log('0 seconds')->>'status' AS prune_ok;

-- The last view dropped turns the log off again.
SELECT array_agg(view_name ORDER BY view_name) AS views_left FROM pdb_materialized_views;
DELETE FROM pdb_materialized_views;
SELECT pdb_view_prune_change_log('0 seconds')->>'status' AS pruned;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (958003, 'V452View', ARRAY['V452View']);
SELECT count(*) AS logged_after_the_last_view FROM pdb_view_change_log;
SELECT tgname, tgenabled FROM pg_trigger WHERE tgname LIKE 'pdb_view_track%' ORDER BY 1;

-- Cleanup
DELETE FROM pdb_nodes WHERE node_type = 'V452View';
DROP TABLE IF EXISTS pdb_matview_regtest_view CASCADE;
