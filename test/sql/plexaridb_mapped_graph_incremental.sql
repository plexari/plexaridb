-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- =============================================================================
-- Mapped Graph — Incremental Refresh Tests
-- Tests: change-log triggers, incremental refresh processing only changed rows,
--        insert/update/delete propagation, parity with full refresh, edge
--        re-sync on FK change, uninstall, error handling.
--
-- The incremental path (install_triggers + refresh_incremental) is asserted
-- through OBSERVABLE graph state — node/edge counts and Cypher results — not
-- through raw change-log internals, which are an implementation detail.
-- =============================================================================

SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Clean slate
DO $$ BEGIN PERFORM pdb_mapped_graph_drop('vgi_test'); EXCEPTION WHEN OTHERS THEN NULL; END $$;
DROP TABLE IF EXISTS vgi_employees CASCADE;
DROP TABLE IF EXISTS vgi_departments CASCADE;
DROP TABLE IF EXISTS vgi_seats CASCADE;
RESET client_min_messages;

CREATE TABLE vgi_departments (id INT PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE vgi_employees   (id INT PRIMARY KEY, name TEXT NOT NULL,
                              dept_id INT REFERENCES vgi_departments(id));

INSERT INTO vgi_departments VALUES (1, 'Engineering'), (2, 'Sales');
INSERT INTO vgi_employees   VALUES (10, 'Alice', 1), (11, 'Bob', 1);

-- =============================================================================
-- Test 1: Register graph + add relation (baseline state)
-- =============================================================================

SELECT 'Test 1: Register departments' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgi_test', 'vgi_departments', 'id');

SELECT 'Test 1: Register employees' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgi_test', 'vgi_employees', 'id');

SELECT 'Test 1: Add WORKS_IN relation' AS test;
SELECT pdb_mapped_graph_add_relation('vgi_test', 'vgi_employees', 'dept_id',
                                       'vgi_departments', 'WORKS_IN') AS works_in_edges;

-- =============================================================================
-- Test 2: Install change-log triggers (one mutable table each = 2 sources)
-- =============================================================================

SELECT 'Test 2: Install triggers' AS test;
-- install/uninstall drop-if-exists internally; mute the idempotent-DROP NOTICEs
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_install_triggers('vgi_test') AS sources_instrumented;
RESET client_min_messages;

-- =============================================================================
-- Test 3: Mutate source tables, then incremental refresh
--   INSERT Carol (dept 2), UPDATE Bob -> dept 2, DELETE Alice
-- =============================================================================

INSERT INTO vgi_employees VALUES (12, 'Carol', 2);
UPDATE vgi_employees SET dept_id = 2 WHERE id = 11;   -- Bob moves to Sales
DELETE FROM vgi_employees WHERE id = 10;              -- Alice leaves

SELECT 'Test 3: Incremental refresh processes the changes' AS test;
SELECT changes_processed > 0 AS made_progress,
       nodes_affected     > 0 AS touched_nodes
FROM pdb_mapped_graph_refresh_incremental('vgi_test');

-- =============================================================================
-- Test 4: Node state reflects the mutations (Bob, Carol; Alice gone)
-- =============================================================================

SELECT 'Test 4: Employee node count (expect 2: Bob, Carol)' AS test;
SELECT count(*) AS emp_nodes
FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vgi_test' AND n.node_type = 'Vgi_employees';

SELECT 'Test 4: Alice removed' AS test;
SELECT count(*) AS alice_nodes
FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vgi_test' AND n.node_type = 'Vgi_employees'
  AND n.properties->>'name' = 'Alice';

-- =============================================================================
-- Test 5: Edges re-synced — both Bob and Carol now WORKS_IN Sales
-- =============================================================================

SET plexaridb.current_graph = 'vgi_test';

SELECT 'Test 5: WORKS_IN Sales members after incremental refresh' AS test;
SELECT pdb_cypher('
    MATCH (e:Vgi_employees)-[:WORKS_IN]->(d:Vgi_departments {name: ''Sales''}) // -- label-absent: the mapped graph maps table vgi_departments to this label
    RETURN e.name AS employee
    ORDER BY e.name
');

RESET plexaridb.current_graph;

-- =============================================================================
-- Test 6: Incremental == full refresh (parity).  A full refresh after an
--   incremental one must be a no-op in observable state: same node/edge counts.
-- =============================================================================

SELECT 'Test 6: Counts before parity full-refresh' AS test;
SELECT
  (SELECT count(*) FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id=n.graph_id
     WHERE g.graph_name='vgi_test') AS node_count,
  (SELECT count(*) FROM pdb_edges e JOIN pdb_graphs g ON g.graph_id=e.graph_id
     WHERE g.graph_name='vgi_test') AS edge_count;

DO $$ BEGIN PERFORM pdb_mapped_graph_refresh('vgi_test'); END; $$;

SELECT 'Test 6: Counts after parity full-refresh (must be identical)' AS test;
SELECT
  (SELECT count(*) FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id=n.graph_id
     WHERE g.graph_name='vgi_test') AS node_count,
  (SELECT count(*) FROM pdb_edges e JOIN pdb_graphs g ON g.graph_id=e.graph_id
     WHERE g.graph_name='vgi_test') AS edge_count;

-- =============================================================================
-- Test 7: Second incremental refresh with no source changes is a no-op
-- =============================================================================

SELECT 'Test 7: Incremental refresh with nothing to do' AS test;
SELECT COALESCE(sum(changes_processed), 0) AS changes_when_idle
FROM pdb_mapped_graph_refresh_incremental('vgi_test');

-- =============================================================================
-- Test 7b: The UPDATE trigger tells a changed key from an unchanged one.
--   Its NOT EXISTS reads new_rows for every row of old_rows, and runs with
--   nested loops off so a large UPDATE does not compare N^2 keys.  The
--   refresh applies the logged keys row by row, so the log's entries decide
--   what it changes, and are read here:
--   a key change logs the old key as a delete and the new one as an update;
--   a change that keeps the key logs the update alone.
-- =============================================================================

SELECT 'Test 7b: Carol''s key changes 12 -> 22' AS test;
SELECT COALESCE(max(log_seq), 0) AS vgi_seq FROM pdb_mapped_change_log \gset
UPDATE vgi_employees SET id = 22 WHERE id = 12;
SELECT source_pk, op FROM pdb_mapped_change_log
WHERE log_seq > :vgi_seq AND source_table = 'vgi_employees'
ORDER BY op, source_pk;

SELECT 'Test 7b: Carol renamed, key kept' AS test;
SELECT COALESCE(max(log_seq), 0) AS vgi_seq FROM pdb_mapped_change_log \gset
UPDATE vgi_employees SET name = 'Caroline' WHERE id = 22;
SELECT source_pk, op FROM pdb_mapped_change_log
WHERE log_seq > :vgi_seq AND source_table = 'vgi_employees'
ORDER BY op, source_pk;

SELECT 'Test 7b: the refresh shows two employees, Carol renamed' AS test;
SELECT changes_processed > 0 AS made_progress
FROM pdb_mapped_graph_refresh_incremental('vgi_test');
SELECT n.properties->>'name' AS name
FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vgi_test' AND n.node_type = 'Vgi_employees'
ORDER BY 1;

SELECT 'Test 7b: the trigger function runs with nested loops off' AS test;
SELECT 'enable_nestloop=off' = ANY (proconfig) AS nestloop_off
FROM pg_proc WHERE proname = '_pdb_vchange_stmt_update_rows'
  AND pronamespace = 'plexaridb'::regnamespace;

-- =============================================================================
-- Test 8: Uninstall triggers — later mutations are NOT logged, so an
--   incremental refresh after uninstall sees no changes.
-- =============================================================================

SELECT 'Test 8: Uninstall triggers' AS test;
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_uninstall_triggers('vgi_test') AS sources_uninstrumented;
RESET client_min_messages;

INSERT INTO vgi_employees VALUES (13, 'Dave', 1);  -- not tracked now

SELECT 'Test 8: Incremental refresh after uninstall (no tracked changes)' AS test;
SELECT COALESCE(sum(changes_processed), 0) AS changes_after_uninstall
FROM pdb_mapped_graph_refresh_incremental('vgi_test');

-- Dave is absent from the graph until a FULL refresh picks him up.
SELECT 'Test 8: Dave absent until full refresh' AS test;
SELECT count(*) AS dave_before_full
FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vgi_test' AND n.properties->>'name' = 'Dave';

DO $$ BEGIN PERFORM pdb_mapped_graph_refresh('vgi_test'); END; $$;

SELECT 'Test 8: Dave present after full refresh' AS test;
SELECT count(*) AS dave_after_full
FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vgi_test' AND n.properties->>'name' = 'Dave';

-- =============================================================================
-- Test 9: Error handling
-- =============================================================================

SELECT 'Test 9: Error - install triggers on non-existent graph' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_install_triggers('no_such_graph');
    RAISE NOTICE 'OK: install on empty graph is a no-op (0 sources)';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT 'Test 9: Error - incremental refresh of non-existent graph' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_refresh_incremental('no_such_graph');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- =============================================================================
-- Row by row: a refresh touches the rows that changed and their relationships
-- =============================================================================
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_install_triggers('vgi_test') AS sources_instrumented;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('vgi_test');
RESET client_min_messages;
INSERT INTO vgi_departments VALUES (3, 'Ops'), (4, 'Legal');
INSERT INTO vgi_employees SELECT 100 + g, 'E' || g, 1 + g % 4 FROM generate_series(1, 40) g;
SELECT count(*) > 0 AS caught_up FROM pdb_mapped_graph_refresh_incremental('vgi_test');

CREATE TEMP TABLE w443_edges AS
SELECT edge_id FROM pdb_edges e WHERE edge_type = 'WORKS_IN';
UPDATE vgi_employees SET dept_id = 4 WHERE id = 101;
UPDATE vgi_employees SET name = 'Renamed' WHERE id = 102;
SELECT source_table, changes_processed, nodes_affected, edges_affected
FROM pdb_mapped_graph_refresh_incremental('vgi_test');
-- Every relationship of a row that did not change keeps its id.
SELECT count(*) AS edges_kept, (SELECT count(*) FROM w443_edges) - count(*) AS edges_rewritten
FROM pdb_edges e JOIN w443_edges USING (edge_id);

-- Nothing is applied twice.
SELECT count(*) AS second_refresh_rows FROM pdb_mapped_graph_refresh_incremental('vgi_test');

-- A refresh that rolls back applies nothing, and the next one takes the rows.
UPDATE vgi_employees SET name = 'Rolled' WHERE id = 103;
BEGIN;
SELECT count(*) AS in_txn FROM pdb_mapped_graph_refresh_incremental('vgi_test');
ROLLBACK;
SELECT count(*) AS after_rollback FROM pdb_mapped_graph_refresh_incremental('vgi_test');
SELECT (n.properties->>'name') AS name_applied
FROM pdb_nodes n JOIN pdb_mapped_node_map m USING (node_id)
WHERE m.source_table = 'vgi_employees' AND m.source_pk = ARRAY['103'] AND m.deleted_at IS NULL;

-- A target row whose key a source row already names: the relationship appears.
ALTER TABLE vgi_employees DROP CONSTRAINT vgi_employees_dept_id_fkey;
UPDATE vgi_employees SET dept_id = 9 WHERE id = 104;
SELECT count(*) > 0 AS applied FROM pdb_mapped_graph_refresh_incremental('vgi_test');
INSERT INTO vgi_departments VALUES (9, 'Late');
SELECT count(*) > 0 AS applied FROM pdb_mapped_graph_refresh_incremental('vgi_test');

-- A batch of every kind of write answers as a full refresh of the same tables.
INSERT INTO vgi_employees SELECT 200 + g, 'N' || g, 1 + g % 3 FROM generate_series(1, 25) g;
UPDATE vgi_employees SET dept_id = 2 WHERE id BETWEEN 110 AND 120;
UPDATE vgi_employees SET id = 300 WHERE id = 121;
DELETE FROM vgi_employees WHERE id BETWEEN 122 AND 130;
DELETE FROM vgi_departments WHERE id = 3 AND NOT EXISTS (SELECT 1 FROM vgi_employees WHERE dept_id = 3);
SELECT count(*) > 0 AS applied FROM pdb_mapped_graph_refresh_incremental('vgi_test');
CREATE TEMP VIEW w443_state AS
SELECT md5(string_agg(x, '|' ORDER BY x)) AS digest, count(*) AS rows_ FROM (
    SELECT 'n:' || m.source_table || ':' || m.source_pk::text || ':' || (n.properties - 'updated_at')::text AS x
    FROM pdb_mapped_node_map m JOIN pdb_nodes n USING (node_id)
    WHERE m.source_table LIKE 'vgi_%' AND m.deleted_at IS NULL
    UNION ALL
    SELECT 'e:' || sm.source_pk::text || '>' || tm.source_pk::text
    FROM pdb_edges e
    JOIN pdb_mapped_node_map sm ON sm.node_id = e.from_node
    JOIN pdb_mapped_node_map tm ON tm.node_id = e.to_node
    WHERE e.edge_type = 'WORKS_IN') q;
SELECT digest AS w443_d, rows_ AS w443_r FROM w443_state \gset
SET client_min_messages TO warning;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('vgi_test');
RESET client_min_messages;
SELECT digest = :'w443_d' AS same_as_full_refresh, rows_ = :w443_r AS same_rows FROM w443_state;

-- A composite key, split back into its columns.
CREATE TABLE vgi_seats (site INT, seat INT, label TEXT, PRIMARY KEY (site, seat));
INSERT INTO vgi_seats VALUES (1, 1, 'a'), (1, 2, 'b');
SET client_min_messages TO warning;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgi_test', 'vgi_seats', ARRAY['site','seat']);
SELECT pdb_mapped_graph_install_triggers('vgi_test') AS sources_instrumented;
RESET client_min_messages;
UPDATE vgi_seats SET label = 'c' WHERE site = 1 AND seat = 2;
INSERT INTO vgi_seats VALUES (2, 1, 'd');
DELETE FROM vgi_seats WHERE site = 1 AND seat = 1;
SELECT nodes_affected FROM pdb_mapped_graph_refresh_incremental('vgi_test');
SELECT m.source_pk, n.properties->>'label' AS label
FROM pdb_mapped_node_map m JOIN pdb_nodes n USING (node_id)
WHERE m.source_table = 'vgi_seats' AND m.deleted_at IS NULL ORDER BY 1;

-- =============================================================================
-- Test 10: pdb_mapped_change_log_prune deletes applied entries older than
-- the window, and keeps a newer applied entry and an unapplied one however
-- old.
-- =============================================================================
INSERT INTO vgi_seats VALUES (3, 1, 'e');
SELECT count(*) AS pending FROM pdb_mapped_change_log WHERE applied_at IS NULL;
SELECT count(*) AS applied_before FROM pdb_mapped_change_log WHERE applied_at IS NOT NULL \gset
-- Every entry is ten days old but the newest applied one.
UPDATE pdb_mapped_change_log SET changed_at = now() - interval '10 days'
WHERE log_seq <> (SELECT max(log_seq) FROM pdb_mapped_change_log WHERE applied_at IS NOT NULL);
SELECT pdb_mapped_change_log_prune(7) = :applied_before - 1 AS pruned_old_applied;
SELECT count(*) FILTER (WHERE applied_at IS NULL) AS unapplied_kept,
       count(*) FILTER (WHERE applied_at IS NOT NULL) AS newer_applied_kept
FROM pdb_mapped_change_log;
SELECT pdb_mapped_change_log_prune(7) AS nothing_left_to_prune;
-- A zero-day window takes the newer applied entry too; the unapplied one stays.
SELECT pdb_mapped_change_log_prune(0) AS pruned_at_zero_days;
SELECT count(*) AS left_after_zero_days, bool_and(applied_at IS NULL) AS only_unapplied
FROM pdb_mapped_change_log;
SELECT nodes_affected FROM pdb_mapped_graph_refresh_incremental('vgi_test');

-- =============================================================================
-- Test 11: pdb_mapped_graph_auto_register_incremental registers a schema's
-- tables and foreign keys and installs the change-log triggers, so a later
-- insert reaches the graph through an incremental refresh.
-- =============================================================================
CREATE SCHEMA vgi_ari;
CREATE TABLE vgi_ari.dept (id INT PRIMARY KEY, name TEXT);
CREATE TABLE vgi_ari.emp (id INT PRIMARY KEY, name TEXT, dept_id INT REFERENCES vgi_ari.dept(id));
INSERT INTO vgi_ari.dept VALUES (1, 'Ops');
INSERT INTO vgi_ari.emp VALUES (1, 'Ann', 1), (2, 'Ben', 1);
SET client_min_messages TO warning;
SELECT * FROM pdb_mapped_graph_auto_register_incremental('vgi_ari', ARRAY['vgi_ari']);
RESET client_min_messages;
INSERT INTO vgi_ari.emp VALUES (3, 'Cy', 1);
SELECT count(*) AS logged FROM pdb_mapped_change_log WHERE source_schema = 'vgi_ari';
SELECT nodes_affected FROM pdb_mapped_graph_refresh_incremental('vgi_ari');
SELECT m.source_table, m.source_pk, n.node_labels, n.properties->>'name' AS name
FROM pdb_mapped_node_map m JOIN pdb_nodes n USING (node_id)
WHERE m.source_schema = 'vgi_ari' AND m.deleted_at IS NULL ORDER BY 1, 2;
SELECT ms.source_pk AS from_pk, e.edge_type, md.source_pk AS to_pk
FROM pdb_edges e
JOIN pdb_mapped_node_map ms ON ms.node_id = e.from_node
JOIN pdb_mapped_node_map md ON md.node_id = e.to_node
WHERE ms.source_schema = 'vgi_ari' ORDER BY 1;
-- An unknown schema registers nothing and installs no trigger.
SET client_min_messages TO warning;
SELECT * FROM pdb_mapped_graph_auto_register_incremental('vgi_ari_none', ARRAY['vgi_no_such_schema']);
SELECT pdb_mapped_graph_uninstall_triggers('vgi_ari');
SELECT pdb_mapped_graph_drop('vgi_ari');
DROP SCHEMA vgi_ari CASCADE;
RESET client_min_messages;

-- =============================================================================
-- A drop takes the graph's change-log triggers with it
--
-- One on a table another role owns stays, since only the owner may drop it:
-- the drop says so, and writes to that table go through with a warning.
-- =============================================================================
SET client_min_messages TO warning;
DROP ROLE IF EXISTS vgi_keeper;
DROP ROLE IF EXISTS vgi_other;
CREATE ROLE vgi_keeper;
CREATE ROLE vgi_other;
CREATE SCHEMA vgi_drop;
GRANT USAGE ON SCHEMA vgi_drop TO vgi_keeper, vgi_other;
GRANT USAGE ON SCHEMA plexaridb TO vgi_keeper;
CREATE TABLE vgi_drop.mine (id int PRIMARY KEY);
CREATE TABLE vgi_drop.theirs (id int PRIMARY KEY);
ALTER TABLE vgi_drop.mine OWNER TO vgi_keeper;
ALTER TABLE vgi_drop.theirs OWNER TO vgi_other;
SELECT total_tables FROM pdb_mapped_graph_auto_register('vgi_drop', ARRAY['vgi_drop']);
SELECT pdb_mapped_graph_install_triggers('vgi_drop') AS sources_with_triggers;
-- The drop's last step, run as a role that owns one of the two tables.
SELECT graph_id AS vgi_drop_id FROM pdb_graphs WHERE graph_name = 'vgi_drop' \gset
SET ROLE vgi_keeper;
\set VERBOSITY terse
SELECT _pdb_vchange_drop_all(:vgi_drop_id);
\set VERBOSITY default
RESET ROLE;
SELECT tgrelid::regclass AS on_table, count(*) AS triggers FROM pg_trigger
 WHERE tgrelid IN ('vgi_drop.mine'::regclass, 'vgi_drop.theirs'::regclass) AND NOT tgisinternal
 GROUP BY 1 ORDER BY 1;
-- A superuser's drop takes the rest.
SELECT pg_get_triggerdef(oid) AS kept_trigger FROM pg_trigger
 WHERE tgrelid = 'vgi_drop.theirs'::regclass AND tgname LIKE '%_ins' \gset
SELECT pdb_mapped_graph_drop('vgi_drop');
SELECT count(*) AS triggers_left FROM pg_trigger
 WHERE tgrelid IN ('vgi_drop.mine'::regclass, 'vgi_drop.theirs'::regclass) AND NOT tgisinternal;
INSERT INTO vgi_drop.theirs VALUES (1);
-- A trigger that stayed, its graph now gone: put back as it was.  The write
-- goes through and logs nothing.
:kept_trigger;
SET client_min_messages TO error;   -- the warning names the graph by its id
INSERT INTO vgi_drop.theirs VALUES (2);
SET client_min_messages TO warning;
SELECT count(*) AS rows_written,
       (SELECT count(*) FROM pdb_mapped_change_log WHERE source_schema = 'vgi_drop') AS logged
  FROM vgi_drop.theirs;
DROP SCHEMA vgi_drop CASCADE;
REVOKE USAGE ON SCHEMA plexaridb FROM vgi_keeper;
DROP ROLE vgi_keeper;
DROP ROLE vgi_other;
RESET client_min_messages;

-- =============================================================================
-- Cleanup
-- =============================================================================
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_uninstall_triggers('vgi_test');
SELECT pdb_mapped_graph_drop('vgi_test');

DROP TABLE IF EXISTS vgi_seats CASCADE;
DROP TABLE IF EXISTS vgi_employees CASCADE;
DROP TABLE IF EXISTS vgi_departments CASCADE;
RESET client_min_messages;
