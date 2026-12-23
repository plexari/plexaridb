-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- The graph tables' write triggers, seen through statements of several
-- rows: the change log (cdc.sql) writes one row for each row written, in
-- the statement's order, from one call a statement; the hooks (hooks.sql)
-- are called once a row with that row, only for the events and types they
-- name, and their triggers exist only while a hook needs them; the
-- payload's epoch and mapped guard run once a statement.  Then the
-- inventory of the row triggers on the graph tables that call PL/pgSQL,
-- and the topology table's insert triggers for scope and counts, which
-- answer a one-row statement in C and must agree with the set-based
-- functions that answer every other.
-- The regress template database already holds the runtime modules.  This
-- file uses labels W459W* with ids 9459400-499, and labels W462E* and
-- W462T* with ids 9462400-499.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9459400, 'W459WA', ARRAY['W459WA'], '{"k": 0}');
SET client_min_messages = notice;

-- ----------------------------------------------------------------------------
-- 1. The change log.  A node statement of three rows, ids out of order: one
--    log row each, in the order the statement wrote them.
-- ----------------------------------------------------------------------------
SELECT COALESCE(max(seq_id), 0) AS s0 FROM pdb_cdc_log \gset
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9459403, 'W459WN', ARRAY['W459WN'], '{"k": 3}'),
    (9459401, 'W459WN', ARRAY['W459WN'], '{"k": 1}'),
    (9459402, 'W459WN', ARRAY['W459WN'], '{"k": 2}');
SELECT topic, op, entity_id, entity_type, properties, graph_id
  FROM pdb_cdc_log WHERE seq_id > :s0 ORDER BY seq_id;

-- An update of two rows logs each one's new image; a delete logs the old.
SELECT COALESCE(max(seq_id), 0) AS s0 FROM pdb_cdc_log \gset
UPDATE pdb_nodes SET properties = properties || '{"u": true}'
 WHERE node_id IN (9459401, 9459403);
DELETE FROM pdb_nodes WHERE node_id = 9459402;
SELECT op, entity_id, properties
  FROM pdb_cdc_log WHERE seq_id > :s0 ORDER BY op DESC, entity_id;

-- A statement that writes nothing logs nothing.
SELECT COALESCE(max(seq_id), 0) AS s0 FROM pdb_cdc_log \gset
UPDATE pdb_nodes SET properties = '{}' WHERE node_id = 9459499;
DELETE FROM pdb_nodes WHERE node_id = 9459499;
SELECT count(*) AS logged_for_nothing FROM pdb_cdc_log WHERE seq_id > :s0;

-- Relationships: a CREATE over three rows writes them in one statement.
-- The log holds each with its type, endpoints and properties (read from
-- the payload by id), in row order; the change log, the epoch and the
-- mapped guard are each called once for the statement, and the hook
-- functions not at all: no hook is registered.  Nor are the functions that
-- judge the payload's rows (_pdb_store_eprop_epoch_rows,
-- _pdb_mapped_edge_payload_rows): no relationship property is registered
-- hot and no relationship type is synced.
SELECT COALESCE(max(seq_id), 0) AS s0 FROM pdb_cdc_log \gset
BEGIN;
SET LOCAL track_functions = 'all';
SELECT count(*) AS cypher_rows FROM pdb_cypher($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459WN {k: 1}), (b:W459WN {k: 3})
    CREATE (a)-[:W459WB {i: i}]->(b)$q$);
SELECT funcname, calls FROM pg_stat_xact_user_functions
 WHERE funcname IN ('pdb_cdc_edge_trigger', '_pdb_store_eprop_epoch_bump',
                    '_pdb_mapped_edge_payload_guard', '_pdb_edge_after_hook',
                    '_pdb_edge_before_hook', '_pdb_store_eprop_epoch_rows',
                    '_pdb_mapped_edge_payload_rows')
 ORDER BY funcname;
COMMIT;
SELECT op, entity_type, properties, source_id, target_id, graph_id
  FROM pdb_cdc_log WHERE seq_id > :s0 ORDER BY seq_id;

-- With a relationship property registered hot, the epoch's rows are judged
-- once a statement, whichever type the statement wrote; with the
-- registration gone again (its page stays), not at all.
SELECT pdb_store_register_hot_edge_property('i', 'W459WHOT');
BEGIN;
SET LOCAL track_functions = 'all';
CREATE TEMP TABLE w459w_mark ON COMMIT DROP AS
SELECT funcname, calls FROM pg_stat_xact_user_functions
 WHERE funcname IN ('_pdb_store_eprop_epoch_bump', '_pdb_store_eprop_epoch_rows');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9459412, 9459403, 9459401, 'W459WHOT', '{"i": 1}'),
    (9459413, 9459401, 9459403, 'W459WHOT', '{"i": 2}');
SELECT f.funcname, f.calls - COALESCE(m.calls, 0) AS calls_with_a_hot_property
  FROM pg_stat_xact_user_functions f LEFT JOIN w459w_mark m USING (funcname)
 WHERE f.funcname IN ('_pdb_store_eprop_epoch_bump', '_pdb_store_eprop_epoch_rows')
 ORDER BY 1;
COMMIT;
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W459WHOT';
BEGIN;
SET LOCAL track_functions = 'all';
CREATE TEMP TABLE w459w_mark ON COMMIT DROP AS
SELECT funcname, calls FROM pg_stat_xact_user_functions
 WHERE funcname IN ('_pdb_store_eprop_epoch_bump', '_pdb_store_eprop_epoch_rows');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9459414, 9459403, 9459401, 'W459WHOT', '{"i": 3}');
SELECT f.funcname, f.calls - COALESCE(m.calls, 0) AS calls_with_none
  FROM pg_stat_xact_user_functions f LEFT JOIN w459w_mark m USING (funcname)
 WHERE f.funcname IN ('_pdb_store_eprop_epoch_bump', '_pdb_store_eprop_epoch_rows')
   AND f.calls > COALESCE(m.calls, 0)
 ORDER BY 1;
COMMIT;
SELECT pg_relation_size('plexaridb.pdb_store_hot_edge_properties') > 0 AS registry_page_stays;

-- A relationship written through pdb_edges, then deleted: the delete is
-- logged with the properties it had.
SELECT COALESCE(max(seq_id), 0) AS s0 FROM pdb_cdc_log \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9459411, 9459403, 9459401, 'W459WR', '{"p": 1}');
DELETE FROM pdb_edges WHERE edge_id = 9459411;
SELECT op, entity_id, entity_type, source_id, target_id, properties
  FROM pdb_cdc_log WHERE seq_id > :s0 ORDER BY seq_id;

-- ----------------------------------------------------------------------------
-- 2. Hooks.  The callback records each context it is given.  A hook is
--    called once a row, for its event and the type or label it names (or
--    every one); a disabled hook is not called.  The four hook triggers
--    exist only while an enabled hook needs them, each with the events its
--    hooks name: with none registered there is none, so a write calls no
--    hook function.  A change to the registry brings them in line; a sync
--    with nothing to change rewrites no trigger.  Under REPEATABLE READ a
--    registration attaches all four with every event (its snapshot may miss
--    another session's hook), and its rollback takes them away.
-- ----------------------------------------------------------------------------
CREATE TEMP VIEW w459w_hook_triggers AS
SELECT t.tgname::text AS trg, c.relname::text AS tbl,
       CASE WHEN t.tgtype & 2 = 2 THEN 'BEFORE' ELSE 'AFTER' END AS timing,
       concat_ws(' OR ', CASE WHEN t.tgtype & 4 = 4 THEN 'INSERT' END,
                         CASE WHEN t.tgtype & 8 = 8 THEN 'DELETE' END,
                         CASE WHEN t.tgtype & 16 = 16 THEN 'UPDATE' END) AS events,
       t.tgtype & 1 = 1 AS per_row, t.tgfoid::regproc::text AS fn
  FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
 WHERE t.tgname IN ('aaa_pdb_node_before_hook', 'aab_pdb_node_after_hook',
                    'aaa_pdb_edge_before_hook', 'aab_pdb_edge_after_hook');
SELECT count(*) AS hook_triggers_with_no_hook FROM w459w_hook_triggers;
CREATE TABLE public.w459w_seen (n serial PRIMARY KEY, ctx jsonb);
CREATE FUNCTION plexaridb.w459w_hook(ctx jsonb) RETURNS void LANGUAGE sql
AS $$ INSERT INTO public.w459w_seen (ctx) VALUES (ctx) $$;
SELECT pdb_register_hook('after_edge_create', 'W459WH', 'w459w_hook') AS h_edge \gset
SELECT pdb_register_hook('before_edge_delete', NULL, 'w459w_hook') AS h_edel \gset
SELECT pdb_register_hook('before_node_create', 'W459WK', 'w459w_hook') AS h_node \gset
SELECT pdb_register_hook('after_node_update', NULL, 'w459w_hook') AS h_nupd \gset
SELECT * FROM w459w_hook_triggers ORDER BY trg;
SELECT pdb_register_hook('after_node_create', NULL, 'w459w_hook') AS h_ncre \gset
SELECT trg, events FROM w459w_hook_triggers WHERE trg = 'aab_pdb_node_after_hook';
SELECT pdb_unregister_hook(:h_ncre) AS after_create_removed;
SELECT trg, events FROM w459w_hook_triggers WHERE trg = 'aab_pdb_node_after_hook';
CREATE TEMP TABLE w459w_trg_xmin AS
SELECT tgname, xmin::text AS x FROM pg_trigger
 WHERE tgname IN (SELECT trg FROM w459w_hook_triggers);
SELECT plexaridb._pdb_hooks_attach();
SELECT count(*) AS triggers_rewritten_by_a_noop_sync
  FROM pg_trigger t JOIN w459w_trg_xmin o ON o.tgname = t.tgname
 WHERE t.xmin::text <> o.x;
DROP TABLE w459w_trg_xmin;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9459421, 'W459WK', ARRAY['W459WK'], '{"k": 21}'),
    (9459422, 'W459WL', ARRAY['W459WL'], '{"k": 22}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9459431, 9459421, 9459422, 'W459WH', '{"q": 1}'),
    (9459432, 9459421, 9459422, 'W459WX', '{"q": 2}');
UPDATE pdb_nodes SET properties = '{"k": 23}' WHERE node_id = 9459422;
DELETE FROM pdb_edges WHERE edge_id = 9459432;
SELECT pdb_enable_hook(:h_edge, false) AS edge_hook_disabled;
SELECT count(*) AS edge_after_trigger_while_disabled
  FROM w459w_hook_triggers WHERE trg = 'aab_pdb_edge_after_hook';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9459433, 9459421, 9459422, 'W459WH', '{"q": 3}');
SELECT pdb_enable_hook(:h_edge, true) AS edge_hook_enabled;
SELECT trg, events FROM w459w_hook_triggers WHERE trg = 'aab_pdb_edge_after_hook';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9459434, 9459421, 9459422, 'W459WH', '{"q": 4}');
SELECT n, ctx FROM public.w459w_seen ORDER BY n;

SELECT pdb_unregister_hook(:h_edge) AND pdb_unregister_hook(:h_edel)
   AND pdb_unregister_hook(:h_node) AND pdb_unregister_hook(:h_nupd) AS hooks_removed;
SELECT count(*) AS hook_triggers_after_the_last FROM w459w_hook_triggers;

BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT pdb_register_hook('before_node_delete', 'W459WK', 'w459w_hook') > 0 AS registered_in_rr;
SELECT trg, timing, events FROM w459w_hook_triggers ORDER BY trg;
ROLLBACK;
SELECT count(*) AS hook_triggers_after_the_rollback FROM w459w_hook_triggers;
DROP VIEW w459w_hook_triggers;
DROP FUNCTION plexaridb.w459w_hook(jsonb);
DROP TABLE public.w459w_seen;

-- ----------------------------------------------------------------------------
-- 3. The row triggers on the graph tables that call PL/pgSQL, each with why
--    it runs a row at a time.  A row trigger calls its function for every
--    row of every write; a statement trigger over the transition table
--    calls it once.  Listed are any such trigger missing from the inventory
--    and any entry no longer installed: both lists are empty.  The hook
--    triggers are not listed: they exist only while a hook needs them
--    (section 2), and none does here.
-- ----------------------------------------------------------------------------
CREATE TEMP TABLE w459w_row_triggers (tbl text, trg text, why text NOT NULL,
                                      PRIMARY KEY (tbl, trg));
INSERT INTO w459w_row_triggers VALUES
    ('pdb_nodes', 'pdb_mapped_node_delete_guard', 'node write path, measured with the node writes'),
    ('pdb_nodes', 'pdb_mapped_node_update_guard', 'WHEN: either image in a named graph (graph_id > 1)'),
    ('pdb_nodes', 'pdb_mapped_node_write_guard', 'WHEN: a named graph (graph_id > 1)'),
    ('pdb_nodes', 'pdb_nodes_default_membership', 'WHEN: in_default disagrees with graph_id'),
    ('pdb_nodes', 'pdb_nodes_delete_guard', 'node write path, measured with the node writes'),
    ('pdb_nodes', 'zz_pdb_nodes_embedding_guard', 'WHEN: the row carries an embedding'),
    ('pdb_edges_topology', 'pdb_mapped_edge_insert_guard', 'WHEN: a named graph (graph_id > 1)'),
    ('pdb_edges_topology', 'pdb_mapped_edge_write_guard', 'relationship UPDATE and DELETE, measured with those shapes'),
    ('pdb_edges_topology', 'pdb_cdc_edge_delete_trigger', 'logs the payload, readable only BEFORE the row goes');
SELECT COALESCE(c.tbl, i.tbl) AS tbl, COALESCE(c.trg, i.trg) AS trg,
       CASE WHEN i.trg IS NULL THEN 'not in the inventory' ELSE 'not installed' END AS problem
  FROM (SELECT cl.relname::text AS tbl, t.tgname::text AS trg
          FROM pg_trigger t
          JOIN pg_class cl ON cl.oid = t.tgrelid
          JOIN pg_namespace ns ON ns.oid = cl.relnamespace
          JOIN pg_proc p ON p.oid = t.tgfoid
          JOIN pg_language l ON l.oid = p.prolang
         WHERE ns.nspname = 'plexaridb'
           AND cl.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
           AND NOT t.tgisinternal
           AND t.tgtype & 1 = 1            -- FOR EACH ROW
           -- pdb_definer_trigger is a C front that hands each call to a
           -- PL/pgSQL function, so a trigger on it costs a PL/pgSQL call a row
           AND (l.lanname NOT IN ('c', 'internal') OR p.prosrc = 'pdb_definer_trigger')) c
  FULL JOIN w459w_row_triggers i ON i.tbl = c.tbl AND i.trg = c.trg
 WHERE c.trg IS NULL OR i.trg IS NULL
 ORDER BY 1, 2;

-- ----------------------------------------------------------------------------
-- The consumer functions a change-feed reader calls: a consumer started now
-- is delivered the changes committed after it; a poll returns the next batch
-- and commits nothing, so a poll repeated before the commit returns the same
-- batch; a commit names the batch's last seq_id and nothing else; a batch
-- smaller than the pending changes leaves the rest for the next poll.  The
-- retention cleanup keeps what a consumer has not committed.
-- ----------------------------------------------------------------------------
SELECT pdb_cdc_consumer_start('w481c', 'nodes');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9459460, 'W459WC', ARRAY['W459WC'], '{"k": 1}'),
    (9459461, 'W459WC', ARRAY['W459WC'], '{"k": 2}'),
    (9459462, 'W459WC', ARRAY['W459WC'], '{"k": 3}');
SELECT seq_id AS c2 FROM pdb_cdc_log WHERE entity_id = 9459461 \gset
SELECT seq_id AS c3 FROM pdb_cdc_log WHERE entity_id = 9459462 \gset
SELECT op, entity_id, entity_type FROM pdb_cdc_poll('w481c', 'nodes', 2);
-- not committed: the same batch again
SELECT op, entity_id FROM pdb_cdc_poll('w481c', 'nodes', 2);
-- a consumer never started reads from the log's beginning
SELECT count(*) AS from_the_beginning FROM pdb_cdc_poll('w481c_new', 'nodes', 1000)
 WHERE entity_type = 'W459WC';
DELETE FROM pdb_cdc_offsets WHERE consumer_group = 'w481c_new';
-- a commit names the batch's last change, nothing else (22023 each refusal:
-- past the batch, short of it, the batch already committed, no batch polled)
\set VERBOSITY sqlstate
SELECT pdb_cdc_commit('w481c', 'nodes', :c3);
SELECT pdb_cdc_commit('w481c', 'nodes', :c2 - 1);
SELECT pdb_cdc_commit('w481c', 'nodes', :c2);
SELECT pdb_cdc_commit('w481c', 'nodes', :c2);
SELECT pdb_cdc_commit('w481c_none', 'nodes', 1);
\set VERBOSITY default
SELECT topic, last_seq_id = :c2 AS at_the_commit,
       latest_seq_id = (SELECT max(seq_id) FROM pdb_cdc_log WHERE topic = 'nodes') AS latest,
       lag AS one_change_to_commit
  FROM pdb_cdc_status('w481c');
-- the cleanup keeps a transaction's changes, whatever their age, until every
-- consumer has committed all of them
SELECT pdb_cdc_cleanup(0) AS cleaned;
SELECT entity_id FROM pdb_cdc_log WHERE entity_type = 'W459WC' ORDER BY entity_id;
SELECT op, entity_id FROM pdb_cdc_poll('w481c', 'nodes', 2);
SELECT pdb_cdc_commit('w481c', 'nodes', :c3);
SELECT count(*) AS nothing_left FROM pdb_cdc_poll('w481c', 'nodes', 2);
SELECT pdb_cdc_cleanup(0) AS cleaned;
SELECT count(*) AS delivered_rows_kept FROM pdb_cdc_log WHERE entity_type = 'W459WC';
-- a batch of no change is refused
SELECT pdb_cdc_poll('w481c', 'nodes', 0);
-- the reader under poll and feed: a topic's changes only, then the state row;
-- the sequence check passes the log's uncached sequence
SELECT count(*) FILTER (WHERE topic = 'nodes') AS node_changes,
       count(*) FILTER (WHERE seq_id IS NULL) AS state_rows
  FROM _pdb_cdc_read('1:1:;;0', 1000, 4194304, 'edges');
SELECT 'passes' AS sequence_uncached FROM (SELECT _pdb_cdc_check_sequence()) s;
DELETE FROM pdb_cdc_offsets WHERE consumer_group = 'w481c';

-- ----------------------------------------------------------------------------
-- 4. The insert triggers of the topology table that settle a new
--    relationship's scope and count it.  A statement that inserted one row
--    is answered in C; any other goes to the set-based functions
--    (_pdb_edge_scope_rows, _pdb_edge_type_counts_rows_ins,
--    _pdb_triple_counts_rows_ins).  Both must leave the same rows.  The
--    same five relationships are written one statement each as W462EONE and
--    in one statement as W462EMANY, over endpoints with one label, two,
--    the same label twice and none, and a loop.  Ids 9462400-499.
-- ----------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES
    (9462401, 'W462EA', ARRAY['W462EA']),
    (9462402, 'W462EB', ARRAY['W462EB', 'W462EC']),
    (9462403, 'W462EA', ARRAY['W462EA', 'W462EA']),
    (9462404, 'W462EN', '{}');
CREATE TABLE public.w462_pairs (i int PRIMARY KEY, f bigint, t bigint);
INSERT INTO public.w462_pairs VALUES
    (1, 9462401, 9462402), (2, 9462402, 9462403), (3, 9462403, 9462404),
    (4, 9462404, 9462401), (5, 9462401, 9462401);
CREATE FUNCTION pg_temp.w462_calls() RETURNS TABLE (funcname name, calls bigint)
LANGUAGE sql AS $$
    SELECT funcname, calls FROM pg_stat_xact_user_functions
     WHERE funcname IN ('_pdb_edge_scope_maintain', '_pdb_edge_scope_rows',
                        '_pdb_edge_type_counts_maintain_ins', '_pdb_edge_type_counts_rows_ins',
                        '_pdb_triple_counts_maintain_ins', '_pdb_triple_counts_rows_ins')
     ORDER BY funcname
$$;
-- The calls since the mark: the view holds what the session has not yet
-- reported, earlier transactions' calls among them, and nothing is
-- reported inside a transaction.
CREATE TEMP TABLE w462_mark (funcname name, calls bigint);
CREATE FUNCTION pg_temp.w462_since() RETURNS TABLE (funcname name, calls bigint)
LANGUAGE sql AS $$
    SELECT n.funcname, n.calls - COALESCE(o.calls, 0)
      FROM pg_temp.w462_calls() n LEFT JOIN w462_mark o USING (funcname)
     WHERE n.calls > COALESCE(o.calls, 0) ORDER BY 1
$$;

-- One row a statement: the three trigger functions run five times each,
-- the set-based ones never.
BEGIN;
SET LOCAL track_functions = 'all';
DELETE FROM w462_mark;
INSERT INTO w462_mark SELECT * FROM pg_temp.w462_calls();
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462411, 9462401, 9462402, 'W462EONE');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462412, 9462402, 9462403, 'W462EONE');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462413, 9462403, 9462404, 'W462EONE');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462414, 9462404, 9462401, 'W462EONE');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462415, 9462401, 9462401, 'W462EONE');
SELECT * FROM pg_temp.w462_since();
COMMIT;

-- Five rows in one statement: each trigger function hands the statement to
-- its set-based function.
SELECT pdb_edge_type_id('W462EMANY') AS many_id \gset
BEGIN;
SET LOCAL track_functions = 'all';
DELETE FROM w462_mark;
INSERT INTO w462_mark SELECT * FROM pg_temp.w462_calls();
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
SELECT 9462420 + i, f, t, :many_id FROM public.w462_pairs;
SELECT * FROM pg_temp.w462_since();
COMMIT;

-- The counts: five of each type, and the same triples under both.
SELECT edge_type, count FROM pdb_edge_type_counts WHERE edge_type LIKE 'W462E%' ORDER BY 1;
SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
 WHERE rel_type = 'W462EONE' ORDER BY 1, 3;
SELECT count(*) AS triples_that_differ FROM (
    (SELECT src_label, dst_label, count FROM pdb_triple_counts WHERE rel_type = 'W462EONE'
     EXCEPT SELECT src_label, dst_label, count FROM pdb_triple_counts WHERE rel_type = 'W462EMANY')
    UNION ALL
    (SELECT src_label, dst_label, count FROM pdb_triple_counts WHERE rel_type = 'W462EMANY'
     EXCEPT SELECT src_label, dst_label, count FROM pdb_triple_counts WHERE rel_type = 'W462EONE')) d;
-- A rebuild from the tables counts what the triggers counted (it counts a
-- node under its first label, so the second label of 9462402 is left out).
CREATE TABLE public.w462_counted AS
    SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts
     WHERE rel_type LIKE 'W462E%' AND 'W462EC' NOT IN (src_label, dst_label);
SELECT count(*) AS rebuilt FROM pdb_count_store_rebuild();
SELECT count(*) AS triples_the_rebuild_changed FROM (
    (SELECT * FROM public.w462_counted
     EXCEPT SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts WHERE rel_type LIKE 'W462E%')
    UNION ALL
    (SELECT src_label, rel_type, dst_label, count FROM pdb_triple_counts WHERE rel_type LIKE 'W462E%'
     EXCEPT SELECT * FROM public.w462_counted)) d;
SELECT edge_type, count FROM pdb_edge_type_counts WHERE edge_type LIKE 'W462E%' ORDER BY 1;

-- With the counts off for the session neither path counts; the scope is
-- still settled (below).  An endpoint that is not there fails the
-- statement before any of this.
BEGIN;
SET LOCAL plexaridb.skip_count_store = 'on';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462416, 9462401, 9462402, 'W462ESKIP');
SELECT count(*) AS counted_while_off FROM pdb_triple_count_deltas WHERE rel_type = 'W462ESKIP';
ROLLBACK;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (9462417, 9462401, 9462499, :many_id);

-- Scope.  The default graph: a row whose bit disagrees with its endpoints
-- is corrected, one row or several, and with the counts off.
SELECT pdb_edge_type_id('W462ESC') AS sc_id \gset
BEGIN;
SET LOCAL track_functions = 'all';
DELETE FROM w462_mark;
INSERT INTO w462_mark SELECT * FROM pg_temp.w462_calls();
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
VALUES (9462431, 9462401, 9462402, :sc_id, false);
SELECT * FROM pg_temp.w462_since() WHERE funcname LIKE '%scope%';
SET LOCAL plexaridb.skip_count_store = 'on';
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
VALUES (9462432, 9462402, 9462403, :sc_id, false);
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
VALUES (9462433, 9462403, 9462404, :sc_id, false), (9462434, 9462404, 9462401, :sc_id, false);
COMMIT;
SELECT edge_id, in_default FROM pdb_edges_topology WHERE edge_id BETWEEN 9462431 AND 9462434 ORDER BY 1;

-- While no node is in a named graph the membership table has no page, and
-- a one-row statement whose bit agrees with its endpoints is settled from
-- their two rows: the membership table is not read.  One whose bit
-- disagrees goes to the set-based function, which reads it.  (The view
-- holds what the session has not yet reported, so the reads are counted
-- from a mark.)
CREATE FUNCTION pg_temp.w462_membership_reads() RETURNS bigint LANGUAGE sql AS $$
    SELECT COALESCE(seq_scan, 0) + COALESCE(idx_scan, 0) FROM pg_stat_xact_user_tables
     WHERE relid = 'plexaridb.pdb_node_graphs'::regclass
$$;
SELECT pg_relation_size('plexaridb.pdb_node_graphs') = 0 AS no_membership_page;
BEGIN;
SELECT pg_temp.w462_membership_reads() AS r0 \gset
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
VALUES (9462435, 9462401, 9462402, :sc_id, true);
SELECT pg_temp.w462_membership_reads() - :r0 AS membership_reads_for_one_agreeing_row;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
VALUES (9462436, 9462401, 9462402, :sc_id, false);
SELECT pg_temp.w462_membership_reads() - :r0 > 0 AS a_disagreeing_row_reads_it;
COMMIT;
SELECT edge_id, in_default FROM pdb_edges_topology WHERE edge_id IN (9462435, 9462436) ORDER BY 1;

-- A named graph: endpoints that share one give the relationship its scope
-- row there; where only one endpoint is in it there is none.  9462405
-- is in the named graph alone, so a relationship to it leaves the default.
SELECT pdb_create_graph('w462_named') AS named_id \gset
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9462405, 'W462EA', ARRAY['W462EA']);
SELECT pdb_add_node_to_graph(9462401, 'w462_named') IS NOT NULL AS a_joined,
       pdb_add_node_to_graph(9462402, 'w462_named') IS NOT NULL AS b_joined,
       pdb_add_node_to_graph(9462405, 'w462_named') IS NOT NULL AS e_joined,
       pdb_remove_node_from_graph(9462405, 'default') IS NOT NULL AS e_left_default;
-- With a membership row there, a one-row statement asks the table.
BEGIN;
SELECT pg_temp.w462_membership_reads() AS r0 \gset
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
VALUES (9462437, 9462403, 9462404, :sc_id, true);
SELECT pg_temp.w462_membership_reads() - :r0 > 0 AS membership_read_once_a_graph_is_named;
COMMIT;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462441, 9462401, 9462402, 'W462ESC');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462442, 9462401, 9462403, 'W462ESC');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462443, 9462401, 9462405, 'W462ESC');
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (9462451, 9462401, 9462402, :sc_id), (9462452, 9462401, 9462403, :sc_id),
       (9462453, 9462401, 9462405, :sc_id);
SELECT t.edge_id, t.in_default, s.graph_id = :named_id AS in_named
  FROM pdb_edges_topology t LEFT JOIN pdb_edge_scope s ON s.edge_id = t.edge_id
 WHERE t.edge_id BETWEEN 9462441 AND 9462453 ORDER BY 1;

-- One statement that creates an endpoint and the relationship to it: the
-- trigger sees the endpoint.  The endpoint is created in the named graph
-- only, so the relationship's bit, written true, must come out false, and
-- its triple carries the new endpoint's label.
WITH n AS (INSERT INTO pdb_nodes (node_id, node_type, node_labels, graph_id)
           VALUES (9462406, 'W462ED', ARRAY['W462ED'], :named_id) RETURNING node_id)
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, in_default)
SELECT 9462461, 9462401, node_id, :sc_id, true FROM n;
SELECT t.in_default, s.graph_id = :named_id AS in_named
  FROM pdb_edges_topology t LEFT JOIN pdb_edge_scope s ON s.edge_id = t.edge_id WHERE t.edge_id = 9462461;
SELECT src_label, dst_label, count FROM pdb_triple_counts
 WHERE rel_type = 'W462ESC' AND dst_label = 'W462ED';

-- The triple count rows of a one-row statement are put on the delta
-- table's pages directly while it is the plain heap it is created as.  A
-- table that has gained anything an INSERT must serve is written by an
-- INSERT: a statement trigger on it fires for the one row, and the counts
-- come out the same with it and, once it is gone, without.
CREATE FUNCTION public.w462_delta_seen() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE NOTICE 'an INSERT wrote to %', TG_TABLE_NAME;
    RETURN NULL;
END $$;
CREATE TRIGGER w462_delta_seen AFTER INSERT ON pdb_triple_count_deltas
    FOR EACH STATEMENT EXECUTE FUNCTION public.w462_delta_seen();
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462462, 9462401, 9462402, 'W462EFB');
DROP TRIGGER w462_delta_seen ON pdb_triple_count_deltas;
DROP FUNCTION public.w462_delta_seen();
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (9462463, 9462401, 9462402, 'W462EFB');
SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'W462EFB';
SELECT src_label, dst_label, count FROM pdb_triple_counts WHERE rel_type = 'W462EFB' ORDER BY 1, 2;

-- The direct reads are had only where they are the statement's own: the
-- role the function runs as holds SELECT on the table and no policy
-- applies to it.  The payload's epoch trigger runs as the writing role.
-- With the hot registry holding a page and no row, the rows are judged
-- for a role that may not read the registry (it cannot be asked), not for
-- one that may, and again for that one once a policy stands between.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w462_writer;
RESET client_min_messages;
CREATE ROLE pdb_test_w462_writer;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w462_writer;
GRANT INSERT ON pdb_edge_payload TO pdb_test_w462_writer;
CREATE FUNCTION pg_temp.w462_epoch_rows_calls() RETURNS bigint LANGUAGE sql AS $$
    SELECT COALESCE((SELECT calls FROM pg_stat_xact_user_functions
                      WHERE funcname = '_pdb_store_eprop_epoch_rows'), 0)
$$;
GRANT EXECUTE ON FUNCTION pg_temp.w462_epoch_rows_calls() TO pdb_test_w462_writer;
BEGIN;
SET LOCAL track_functions = 'all';
SELECT pg_temp.w462_epoch_rows_calls() AS c0 \gset
SET LOCAL ROLE pdb_test_w462_writer;
INSERT INTO plexaridb.pdb_edge_payload (edge_id, properties) VALUES (9462431, '{"p": 1}');
RESET ROLE;
SELECT pg_temp.w462_epoch_rows_calls() - :c0 AS judged_without_select;
GRANT SELECT ON pdb_store_hot_edge_properties TO pdb_test_w462_writer;
SET LOCAL ROLE pdb_test_w462_writer;
INSERT INTO plexaridb.pdb_edge_payload (edge_id, properties) VALUES (9462432, '{"p": 1}');
RESET ROLE;
SELECT pg_temp.w462_epoch_rows_calls() - :c0 AS judged_with_select;
ALTER TABLE pdb_store_hot_edge_properties ENABLE ROW LEVEL SECURITY;
SET LOCAL ROLE pdb_test_w462_writer;
INSERT INTO plexaridb.pdb_edge_payload (edge_id, properties) VALUES (9462433, '{"p": 1}');
RESET ROLE;
SELECT pg_temp.w462_epoch_rows_calls() - :c0 AS judged_under_a_policy;
ROLLBACK;
DROP FUNCTION pg_temp.w462_epoch_rows_calls();
REVOKE ALL ON pdb_edge_payload FROM pdb_test_w462_writer;
REVOKE USAGE ON SCHEMA plexaridb FROM pdb_test_w462_writer;
DROP ROLE pdb_test_w462_writer;

-- The trigger functions refuse any other table or event.
CREATE TABLE public.w462_other (edge_id bigint, from_node bigint, to_node bigint,
                                edge_type_id smallint, in_default boolean);
CREATE TRIGGER w462_scope AFTER INSERT ON public.w462_other REFERENCING NEW TABLE AS new_edges
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_edge_scope_maintain();
INSERT INTO public.w462_other VALUES (1, 9462401, 9462402, 1, true);
DROP TRIGGER w462_scope ON public.w462_other;
CREATE TRIGGER w462_types AFTER INSERT ON public.w462_other REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_edge_type_counts_maintain_ins();
INSERT INTO public.w462_other VALUES (1, 9462401, 9462402, 1, true);
DROP TRIGGER w462_types ON public.w462_other;
CREATE TRIGGER w462_triples AFTER INSERT ON public.w462_other REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_triple_counts_maintain_ins();
INSERT INTO public.w462_other VALUES (1, 9462401, 9462402, 1, true);
DROP TABLE public.w462_other;

-- Tenant mode.  The trigger functions run as their owner, so a tenant role
-- holding no right on the count tables or the membership tables writes a
-- relationship between its own nodes, one row or two, and both are scoped
-- and counted...
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w462_tenant;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9462471, 'W462TA', ARRAY['W462TA'], '{"tenant_id": "w462_a"}'),
    (9462472, 'W462TB', ARRAY['W462TB'], '{"tenant_id": "w462_a"}'),
    (9462473, 'W462TC', ARRAY['W462TC'], '{"tenant_id": "w462_b"}');
CREATE ROLE pdb_test_w462_tenant;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w462_tenant;
GRANT SELECT, INSERT ON pdb_nodes, pdb_edges_topology TO pdb_test_w462_tenant;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := true, enforce_operations := true,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SELECT pdb_edge_type_id('W462ETEN') AS ten_id \gset
SET plexaridb.tenant_id = 'w462_a';
SET plexaridb.allowed_operations = 'all';
SET ROLE pdb_test_w462_tenant;
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (9462481, 9462471, 9462472, :ten_id);
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (9462482, 9462471, 9462472, :ten_id), (9462483, 9462472, 9462471, :ten_id);
-- ...and a relationship to another tenant's node is refused either way.
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (9462484, 9462471, 9462473, :ten_id);
INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
VALUES (9462485, 9462471, 9462473, :ten_id), (9462486, 9462473, 9462471, :ten_id);
RESET ROLE;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;
SELECT edge_id FROM pdb_edges_topology WHERE edge_id BETWEEN 9462481 AND 9462486 ORDER BY 1;
SELECT src_label, dst_label, count FROM pdb_triple_counts WHERE rel_type = 'W462ETEN' ORDER BY 1, 2;
SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'W462ETEN';
REVOKE ALL ON pdb_nodes, pdb_edges_topology FROM pdb_test_w462_tenant;
REVOKE USAGE ON SCHEMA plexaridb FROM pdb_test_w462_tenant;
DROP ROLE pdb_test_w462_tenant;

-- A Cypher call keeps parallel workers off for the rest of its transaction
-- (a parallel worker cannot call nextval) and no longer: the session's
-- setting is back at the commit and at the rollback.
SET max_parallel_workers_per_gather = 2;
BEGIN;
SELECT count(*) AS cypher_rows FROM pdb_cypher($q$ RETURN 1 AS x $q$);
SHOW max_parallel_workers_per_gather;
SELECT count(*) AS cypher_rows FROM pdb_cypher($q$ RETURN 2 AS x $q$);
SHOW max_parallel_workers_per_gather;
COMMIT;
SHOW max_parallel_workers_per_gather;
BEGIN;
SELECT count(*) AS cypher_rows FROM pdb_cypher($q$ RETURN 1 AS x $q$);
SHOW max_parallel_workers_per_gather;
ROLLBACK;
SHOW max_parallel_workers_per_gather;
RESET max_parallel_workers_per_gather;

-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type LIKE 'W459W%' OR edge_type LIKE 'W462E%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'W459W%' OR node_type LIKE 'W462%';
DROP TABLE public.w462_pairs, public.w462_counted;
DELETE FROM pdb_cdc_log WHERE entity_type LIKE 'W459W%';
SET client_min_messages = notice;
