-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The base's label-keyed section lists, per label, the node indexes that
-- carry it in their node_labels array.  pdb_label_nodes
-- answers a label from the section for every node the statement's view does
-- not touch and from the current record for the rest; pdb_node_has_label is
-- the bound-node predicate.  Every answer here is checked against the array
-- itself, on the base, on nodes written since the build, inside a writing
-- transaction and after a rollback.  The test also checks the timestamps'
-- null bitmaps: a timestamp at epoch 0 reads back as itself, not as NULL.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Fixture: three single-label types (each list is one range), a multi-label
-- node that carries LI_A beside its own type, a node with no label at all.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 990500 AND 990599;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 990500 + g, 'LI_A', ARRAY['LI_A'], jsonb_build_object('i', g) FROM generate_series(1, 5) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 990510 + g, 'LI_B', ARRAY['LI_B'], jsonb_build_object('i', g) FROM generate_series(1, 3) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (990521, 'LI_C', ARRAY['LI_C', 'LI_A'], '{}'),
       (990522, 'LI_C', ARRAY[]::text[], '{}'),
       (990523, 'LI_C', ARRAY['LI_C'], '{}');
SELECT public.test_store_build() IS NOT NULL AS li_built;
SELECT (regexp_match(pdb_graph_store_info(), 'version=(\d+)'))[1]::int >= 32 AS li_format_has_section,
       (regexp_match(pdb_graph_store_info(), 'label_index=(\d+)'))[1]::int >= 3 AS li_section;
-- The edge type names take a field for each type the store uses, not a fixed
-- table for every possible type: a store this small is well under a megabyte.
SELECT (regexp_match(pdb_graph_store_info(), 'file=([0-9.]+) MB'))[1]::numeric < 1 AS li_no_fixed_type_table;

-- The section against the array, label by label
CREATE TEMP TABLE li_check AS
SELECT l AS label,
       (SELECT array_agg(nid ORDER BY nid) FROM pdb_label_nodes(l) nid WHERE nid BETWEEN 990500 AND 990599) AS section,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_nodes WHERE node_labels @> ARRAY[l] AND node_id BETWEEN 990500 AND 990599) AS arr
FROM unnest(ARRAY['LI_A', 'LI_B', 'LI_C', 'LI_None']) l;
SELECT label, section, section IS NOT DISTINCT FROM arr AS agrees FROM li_check ORDER BY label;
DROP TABLE li_check;
-- the bound-node predicate
SELECT node_id,
       pdb_node_has_label(node_id, 'LI_A') AS a, pdb_node_has_label(node_id, 'LI_C') AS c
FROM pdb_nodes WHERE node_id IN (990501, 990521, 990522, 990523) ORDER BY node_id;
SELECT pdb_node_has_label(990599, 'LI_A') AS absent_node, pdb_node_has_label(990501, NULL) IS NULL AS null_label;

-- Writes since the build: a new node, a label added, a label removed, a node
-- deleted -- the view answers from the records for those nodes and from
-- the base for the rest
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (990531, 'LI_B', ARRAY['LI_B', 'LI_A']);
UPDATE pdb_nodes SET node_labels = ARRAY['LI_B', 'LI_A'] WHERE node_id = 990511;
UPDATE pdb_nodes SET node_labels = ARRAY[]::text[] WHERE node_id = 990502;
DELETE FROM pdb_nodes WHERE node_id = 990503;
CREATE TEMP TABLE li_check AS
SELECT l AS label,
       (SELECT array_agg(nid ORDER BY nid) FROM pdb_label_nodes(l) nid WHERE nid BETWEEN 990500 AND 990599) AS section,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_nodes WHERE node_labels @> ARRAY[l] AND node_id BETWEEN 990500 AND 990599) AS arr
FROM unnest(ARRAY['LI_A', 'LI_B', 'LI_C']) l;
SELECT label, section, section IS NOT DISTINCT FROM arr AS agrees FROM li_check ORDER BY label;
DROP TABLE li_check;
SELECT pdb_node_has_label(990511, 'LI_A') AS added, pdb_node_has_label(990502, 'LI_A') AS removed,
       pdb_node_has_label(990503, 'LI_A') AS deleted, pdb_node_has_label(990531, 'LI_A') AS new_node;

-- Inside a writing transaction the statement's own earlier writes count and
-- a savepoint's rollback takes its share back
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (990541, 'LI_A', ARRAY['LI_A']);
SELECT count(*) AS li_a_in_txn FROM pdb_label_nodes('LI_A') nid WHERE nid BETWEEN 990500 AND 990599;
SAVEPOINT li_sp;
UPDATE pdb_nodes SET node_labels = ARRAY['LI_B'] WHERE node_id = 990541;
SELECT count(*) AS li_a_after_relabel FROM pdb_label_nodes('LI_A') nid WHERE nid BETWEEN 990500 AND 990599;
ROLLBACK TO SAVEPOINT li_sp;
SELECT count(*) AS li_a_after_rollback_to FROM pdb_label_nodes('LI_A') nid WHERE nid BETWEEN 990500 AND 990599;
ROLLBACK;
SELECT count(*) AS li_a_after_rollback FROM pdb_label_nodes('LI_A') nid WHERE nid BETWEEN 990500 AND 990599;

-- A rebuild moves the writes into the section, and the answers hold
SELECT public.test_store_build() IS NOT NULL AS li_rebuilt;
CREATE TEMP TABLE li_check AS
SELECT l AS label,
       (SELECT array_agg(nid ORDER BY nid) FROM pdb_label_nodes(l) nid WHERE nid BETWEEN 990500 AND 990599) AS section,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_nodes WHERE node_labels @> ARRAY[l] AND node_id BETWEEN 990500 AND 990599) AS arr
FROM unnest(ARRAY['LI_A', 'LI_B', 'LI_C']) l;
SELECT label, section IS NOT DISTINCT FROM arr AS agrees FROM li_check ORDER BY label;
DROP TABLE li_check;

-- The label index: pdb_nodes_labels serves node_labels @> ARRAY['L'] from
-- the section, rechecked on the row.  The scan's plan uses it; an id probe
-- keeps the by-id index.  With sequential scans off every answer through
-- the index agrees with the array read by a sequential scan: on the base,
-- for ALL-of containment, for the empty array (contained by every row),
-- for an OR of labels, after each write shape, and inside a writing
-- transaction with a rolled-back savepoint.
SELECT count(*) AS li_index FROM pg_indexes
 WHERE tablename = 'pdb_nodes' AND indexname = 'pdb_nodes_labels';
CREATE FUNCTION li_plan_uses(q text, needle text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE l text;
BEGIN
    FOR l IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
        IF l LIKE '%' || needle || '%' THEN RETURN true; END IF;
    END LOOP;
    RETURN false;
END $$;
-- (the regress table is small enough that a sequential scan costs less;
-- with it off the label path is the one the planner has)
SET enable_seqscan = off;
SELECT li_plan_uses($$SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['LI_A']::text[]$$,
                    'pdb_nodes_labels') AS li_scan_uses_index;
RESET enable_seqscan;
SELECT li_plan_uses($$SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['LI_A']::text[] AND node_id = 990501$$,
                    'pdb_nodes_pkey') AS li_probe_uses_pkey;
-- the oracle: the same predicate over a sequential scan
CREATE FUNCTION li_seq(pred text) RETURNS bigint[] LANGUAGE plpgsql AS $$
DECLARE r bigint[];
BEGIN
    SET LOCAL enable_indexscan = off; SET LOCAL enable_bitmapscan = off; SET LOCAL enable_seqscan = on;
    EXECUTE 'SELECT COALESCE(array_agg(node_id ORDER BY node_id), ARRAY[]::bigint[]) FROM pdb_nodes WHERE node_id BETWEEN 990500 AND 990599 AND (' || pred || ')' INTO r;
    RETURN r;
END $$;
CREATE FUNCTION li_idx(pred text) RETURNS bigint[] LANGUAGE plpgsql AS $$
DECLARE r bigint[];
BEGIN
    SET LOCAL enable_seqscan = off; SET LOCAL enable_indexscan = on; SET LOCAL enable_bitmapscan = on;
    EXECUTE 'SELECT COALESCE(array_agg(node_id ORDER BY node_id), ARRAY[]::bigint[]) FROM pdb_nodes WHERE node_id BETWEEN 990500 AND 990599 AND (' || pred || ')' INTO r;
    RETURN r;
END $$;
CREATE TEMP TABLE li_preds (name text, pred text);
INSERT INTO li_preds VALUES
  ('a',       $$node_labels @> ARRAY['LI_A']::text[]$$),
  ('b',       $$node_labels @> ARRAY['LI_B']::text[]$$),
  ('c',       $$node_labels @> ARRAY['LI_C']::text[]$$),
  ('none',    $$node_labels @> ARRAY['LI_None']::text[]$$),
  ('c_and_a', $$node_labels @> ARRAY['LI_C', 'LI_A']::text[]$$),
  ('empty',   $$node_labels @> ARRAY[]::text[]$$),
  ('b_or_c',  $$(node_labels @> ARRAY['LI_B']::text[] OR node_labels @> ARRAY['LI_C']::text[])$$),
  ('not_a',   $$NOT COALESCE(node_labels @> ARRAY['LI_A']::text[], false)$$);
SELECT name, li_idx(pred) AS through_index, li_idx(pred) = li_seq(pred) AS agrees
FROM li_preds ORDER BY name;
-- writes since the build, through the index: a new node, a label added, a
-- label removed, a node deleted
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (990561, 'LI_B', ARRAY['LI_B', 'LI_A']);
UPDATE pdb_nodes SET node_labels = ARRAY['LI_B', 'LI_A'] WHERE node_id = 990512;
UPDATE pdb_nodes SET node_labels = ARRAY['LI_C'] WHERE node_id = 990521;
DELETE FROM pdb_nodes WHERE node_id = 990531;
SELECT name, li_idx(pred) AS through_index, li_idx(pred) = li_seq(pred) AS agrees
FROM li_preds WHERE name IN ('a', 'b', 'c', 'c_and_a', 'not_a') ORDER BY name;
-- inside a writing transaction, and after a savepoint's rollback
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (990571, 'LI_A', ARRAY['LI_A']);
SELECT li_idx($$node_labels @> ARRAY['LI_A']::text[]$$) @> ARRAY[990571::bigint] AS li_idx_sees_own_insert,
       li_idx($$node_labels @> ARRAY['LI_A']::text[]$$) = li_seq($$node_labels @> ARRAY['LI_A']::text[]$$) AS agrees;
SAVEPOINT li_sp2;
UPDATE pdb_nodes SET node_labels = ARRAY['LI_B'] WHERE node_id = 990571;
SELECT li_idx($$node_labels @> ARRAY['LI_A']::text[]$$) @> ARRAY[990571::bigint] AS li_idx_after_relabel;
ROLLBACK TO SAVEPOINT li_sp2;
SELECT li_idx($$node_labels @> ARRAY['LI_A']::text[]$$) @> ARRAY[990571::bigint] AS li_idx_after_rollback_to;
ROLLBACK;
SELECT li_idx($$node_labels @> ARRAY['LI_A']::text[]$$) @> ARRAY[990571::bigint] AS li_idx_after_rollback;
-- the scan itself: MATCH answers the array, the type-only node stays out
SELECT pdb_cypher($$MATCH (n:LI_C) RETURN count(n) AS c$$) AS li_match_c;
SELECT pdb_cypher($$MATCH (n:LI_C:LI_A) RETURN count(n) AS c$$) AS li_match_c_and_a;
DROP TABLE li_preds;
DROP FUNCTION li_seq(text);
DROP FUNCTION li_idx(text);
DROP FUNCTION li_plan_uses(text, text);

-- The timestamps' null bitmaps: epoch 0 is a value, NULL stays NULL, across
-- the record and the rebuilt base
INSERT INTO pdb_nodes (node_id, node_type, node_labels, created_at, updated_at)
VALUES (990551, 'LI_T', ARRAY['LI_T'], '1970-01-01 00:00:00', NULL);
SELECT created_at, updated_at IS NULL AS updated_null FROM pdb_nodes WHERE node_id = 990551;
SELECT public.test_store_build() IS NOT NULL AS li_rebuilt_times;
SELECT created_at, updated_at IS NULL AS updated_null FROM pdb_nodes WHERE node_id = 990551;

-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_id BETWEEN 990500 AND 990599;
SELECT public.test_store_build() IS NOT NULL AS li_cleanup_rebuild;
