-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Edge property versions in the graph store.
--
-- A version is staged in the writing transaction, published at commit with
-- the topology's entries (its bytes in the blob log beside the journal
-- segment), read under the snapshot like an edge, and folded into the
-- base's payload section at the next build.  The test holds these rules:
-- a transaction reads its own writes, rollback discards, the last version wins, a
-- tombstone hides the base's record, a rebuild carries the current version
-- and drops the tombstoned and the deleted.
--
-- V60 label and the 960xxx id block are this test's own.
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public, pg_catalog;
SET client_min_messages = warning;

DELETE FROM pdb_edges WHERE edge_type LIKE 'V60%';
DELETE FROM pdb_nodes WHERE node_type = 'V60N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT g, 'V60N', ARRAY['V60N'] FROM generate_series(960001, 960006) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (960101, 960001, 960002, 'V60K'),
       (960102, 960002, 960003, 'V60K'),
       (960103, 960003, 960004, 'V60K'),
       (960104, 960004, 960005, 'V60K');
SET client_min_messages = notice;

-- 1. No version: NULL.  A version staged in this transaction is read back
--    before commit (read-your-writes), with its weight beside the properties.
SELECT pdb_edge_props_read(960101) IS NULL AS no_version_yet;
BEGIN;
SELECT pdb_edge_props_write(960101, '{"since": 2019}'::jsonb, 0.5);
SELECT pdb_edge_props_read(960101) AS staged_read, pdb_edge_props_weight(960101) AS staged_weight;
COMMIT;
SELECT pdb_edge_props_read(960101) AS committed_read;

-- 2. Rollback discards the staged version; the committed one stands.
BEGIN;
SELECT pdb_edge_props_write(960101, '{"since": 1999}'::jsonb);
SELECT pdb_edge_props_read(960101) AS inside_txn;
ROLLBACK;
SELECT pdb_edge_props_read(960101) AS after_rollback;

-- 3. The last version wins, within a transaction and across commits.
BEGIN;
SELECT pdb_edge_props_write(960101, '{"since": 2020}'::jsonb);
SELECT pdb_edge_props_write(960101, '{"since": 2021}'::jsonb);
SELECT pdb_edge_props_read(960101) AS last_staged_wins;
COMMIT;
SELECT pdb_edge_props_write(960101, '{"since": 2022}'::jsonb);
SELECT pdb_edge_props_read(960101) AS last_committed_wins;

-- 4. A tombstone: no properties, no weight.
SELECT pdb_edge_props_delete(960101);
SELECT pdb_edge_props_read(960101) IS NULL AS tombstoned, pdb_edge_props_weight(960101) IS NULL AS no_weight;

-- 5. An edge that does not exist takes no version.
SELECT pdb_edge_props_write(960999, '{"x": 1}'::jsonb);

-- 6. A rebuild folds the current versions into the base's payload section:
--    960102 keeps its version, 960103's tombstone leaves nothing, 960104's
--    version goes with the edge the same transaction deleted.
SELECT pdb_edge_props_write(960102, '{"k": "base"}'::jsonb, 2.0);
SELECT pdb_edge_props_write(960103, '{"k": "gone"}'::jsonb);
SELECT pdb_edge_props_delete(960103);
SELECT pdb_edge_props_write(960104, '{"k": "deleted-edge"}'::jsonb);
DELETE FROM pdb_edges WHERE edge_id = 960104;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- The check asks for at least the first store format with a payload
-- section, not the current format, so a later format change leaves this
-- test alone; the TAP test 019_store_format_compat.pl checks the format
-- number itself.
SELECT (regexp_match(pdb_graph_store_info(), 'version=(\d+)'))[1]::int >= 30 AS carries_the_section,
       (regexp_match(pdb_graph_store_info(), 'payload=(\d+)'))[1]::int >= 1 AS payload_section_written;
SELECT pdb_edge_props_read(960102) AS from_base, pdb_edge_props_weight(960102) AS base_weight,
       pdb_edge_props_read(960103) IS NULL AS tombstone_folded_away,
       pdb_edge_props_read(960101) IS NULL AS earlier_tombstone_stands;

-- 7. Over the base: a new version replaces the base's record, a tombstone
--    hides it, and the next rebuild carries the replacement.
SELECT pdb_edge_props_write(960102, '{"k": "delta-over-base"}'::jsonb);
SELECT pdb_edge_props_read(960102) AS delta_over_base;
BEGIN;
SELECT pdb_edge_props_delete(960102);
SELECT pdb_edge_props_read(960102) IS NULL AS tombstone_over_base_in_txn;
ROLLBACK;
SELECT pdb_edge_props_read(960102) AS base_replacement_after_rollback;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT pdb_edge_props_read(960102) AS carried_by_rebuild;

-- 8. The table interface (the same versions through pdb_graph_am):
--    pdb_edge_payload is scanned, probed by id through pdb_graph_idx,
--    written by INSERT, UPDATE and DELETE, and read back by the row
--    triggers that fire on it.  960102 holds a base record, 960101 a
--    tombstone, 960103 nothing, 960104 is gone with its edge.
SELECT edge_id, properties, weight FROM pdb_edge_payload
 WHERE edge_id BETWEEN 960101 AND 960104 ORDER BY 1;
SET enable_seqscan = off;
EXPLAIN (COSTS OFF) SELECT properties FROM pdb_edge_payload WHERE edge_id = 960102;
SELECT properties FROM pdb_edge_payload WHERE edge_id = 960102;
RESET enable_seqscan;
-- INSERT: a row for the tombstoned edge; a second row for the id is refused
INSERT INTO pdb_edge_payload VALUES (960101, '{"k": "row"}', 0.25);
INSERT INTO pdb_edge_payload VALUES (960101, '{"k": "again"}', NULL);
-- UPDATE: a new version; the id is the row's identity and cannot move
UPDATE pdb_edge_payload SET properties = properties || '{"u": true}', weight = NULL
 WHERE edge_id = 960101;
UPDATE pdb_edge_payload SET edge_id = 960103 WHERE edge_id = 960101;
SELECT edge_id, properties, weight FROM pdb_edge_payload WHERE edge_id = 960101;
-- The view writes through: an UPDATE of a row that exists, an INSERT of
-- one that does not (the view tries UPDATE, then INSERT), and a payload set
-- back to empty removes the row.
UPDATE pdb_edges SET properties = '{"k": "via-view"}' WHERE edge_id = 960101;
UPDATE pdb_edges SET properties = '{"k": "new-row"}', weight = 3 WHERE edge_id = 960103;
SELECT edge_id, properties, weight FROM pdb_edge_payload
 WHERE edge_id IN (960101, 960103) ORDER BY 1;
UPDATE pdb_edges SET properties = '{}', weight = NULL WHERE edge_id = 960103;
SELECT count(*) AS row_removed_when_empty FROM pdb_edge_payload WHERE edge_id = 960103;
-- DELETE: the row's tombstone, read back through the table; the edge's DELETE
-- takes its base record with it, and the next rebuild writes the section
-- for the survivors only (the file is sized for the plan and given back
-- its tail).
DELETE FROM pdb_edge_payload WHERE edge_id = 960101;
SELECT pdb_edge_props_read(960101) IS NULL AS deleted_through_the_relation;
DELETE FROM pdb_edges WHERE edge_id = 960102;
SELECT count(*) AS base_record_gone_with_the_edge FROM pdb_edge_payload WHERE edge_id = 960102;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT pdb_graph_store_info() ~ 'stale=no' AS rebuilt_and_readable,
       (SELECT count(*) FROM pdb_edge_payload
         WHERE edge_id BETWEEN 960101 AND 960104) AS v60_rows_left;

-- 9. A deleted edge takes its payload at the delete, not only at the next
--    build: an edge that reuses the id (a reloaded fixture, a restarted
--    sequence) starts without properties, and its own payload row is not a
--    duplicate of the old one.  The case runs once with the edge in the
--    delta and once over a base record.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (960105, 960005, 960006, 'V60K', '{"gen": 1}');
DELETE FROM pdb_edges WHERE edge_id = 960105;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (960105, 960005, 960006, 'V60K');
SELECT pdb_edge_props_read(960105) IS NULL AS reused_id_starts_clean;
INSERT INTO pdb_edge_payload VALUES (960105, '{"gen": 2}', NULL);
SELECT properties FROM pdb_edges WHERE edge_id = 960105;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
DELETE FROM pdb_edges WHERE edge_id = 960105;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (960105, 960005, 960006, 'V60K', '{"gen": 3}');
SELECT properties AS over_the_base_record FROM pdb_edges WHERE edge_id = 960105;

-- 10. Covered edges: an edge whose properties are exactly the registered hot
--     edge properties' values (exact int64, weight unset) is written without a
--     record; its properties are assembled from those values.  Of the four
--     V60H edges only two qualify (the third carries another key, the
--     fourth a weight); the relation lists every edge once, by scan and by
--     id; a version over a covered edge replaces the columns' answer; a
--     deleted covered edge is gone and a reused id starts clean.
SELECT pdb_store_register_hot_edge_property('since', 'V60H');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, weight) VALUES
  (960201, 960001, 960002, 'V60H', '{"since": 2019}', NULL),
  (960202, 960002, 960003, 'V60H', '{"since": 2020}', NULL),
  (960203, 960003, 960004, 'V60H', '{"since": 2021, "x": 1}', NULL),
  (960204, 960004, 960005, 'V60H', '{"since": 2022}', 0.5);
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT (regexp_match(pdb_graph_store_info(), 'covered=(\d+)'))[1]::int AS covered;
SELECT edge_id, properties, weight FROM pdb_edge_payload
 WHERE edge_id BETWEEN 960201 AND 960204 ORDER BY 1;
SET enable_seqscan = off;
SELECT properties FROM pdb_edge_payload WHERE edge_id = 960202;
RESET enable_seqscan;
SELECT pdb_edge_props_read(960201) AS assembled, pdb_edge_props_weight(960201) IS NULL AS no_weight;
UPDATE pdb_edges SET properties = '{"since": 2019, "note": "v2"}' WHERE edge_id = 960201;
SELECT properties AS version_over_covered FROM pdb_edge_payload WHERE edge_id = 960201;
SELECT count(*) AS listed_once FROM pdb_edge_payload WHERE edge_id BETWEEN 960201 AND 960204;
DELETE FROM pdb_edges WHERE edge_id = 960202;
SELECT pdb_edge_props_read(960202) IS NULL AS deleted_covered_gone;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (960202, 960002, 960003, 'V60H');
SELECT pdb_edge_props_read(960202) IS NULL AS reused_id_clean;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT (regexp_match(pdb_graph_store_info(), 'covered=(\d+)'))[1]::int AS covered_after,
       (SELECT count(*) FROM pdb_edge_payload WHERE edge_id BETWEEN 960201 AND 960204) AS rows_after;

-- A rebuild merges the base's records, in edge-id order, with what the
-- delta changed: one replaced, one removed, one removed and written again,
-- one written and removed, one new between two of the base's, one past the
-- last, and one the delta never touched.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT g, 'V62N', ARRAY['V62N'] FROM generate_series(962001, 962008) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 962100 + g, 962000 + g, 962001 + g, 'V62K' FROM generate_series(1, 7) g;
SET client_min_messages = notice;
SELECT count(pdb_edge_props_write(962100 + g, jsonb_build_object('base', g))) AS base_records
  FROM unnest(ARRAY[1, 2, 3, 4, 6]) g;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT pdb_edge_props_write(962101, '{"replaced": 1}'::jsonb);
SELECT pdb_edge_props_delete(962102);
SELECT pdb_edge_props_delete(962103);
SELECT pdb_edge_props_write(962103, '{"rewritten": 3}'::jsonb);
SELECT pdb_edge_props_write(962104, '{"written": 4}'::jsonb);
SELECT pdb_edge_props_delete(962104);
SELECT pdb_edge_props_write(962105, '{"new_between": 5}'::jsonb);
SELECT pdb_edge_props_write(962107, '{"new_last": 7}'::jsonb);
SELECT edge_id, properties FROM pdb_edge_payload
 WHERE edge_id BETWEEN 962101 AND 962107 ORDER BY 1;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT edge_id, properties FROM pdb_edge_payload
 WHERE edge_id BETWEEN 962101 AND 962107 ORDER BY 1;
SELECT g AS edge, pdb_edge_props_read(962100 + g) AS by_id_after_rebuild
  FROM generate_series(1, 7) g ORDER BY 1;

-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V62K';
DELETE FROM pdb_nodes WHERE node_type = 'V62N';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V62K';
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'V60H';
DELETE FROM pdb_edges WHERE edge_type LIKE 'V60%';
DELETE FROM pdb_nodes WHERE node_type = 'V60N';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V60%';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;

-- 11. A store-sourced build carries a hot edge property's pairs from the
--     old base and patches them with the delta changes the build moves in,
--     rather than scanning the topology through SQL once per registered
--     property, joined to the payload table -- a full pass over every edge
--     per property, for pairs the old base already holds.  How each change
--     counts: a version sets the value, a deleted edge drops its pair, a
--     new edge with a value joins, an edge left without a value the
--     property can prove (a payload tombstone, an added edge with no
--     payload row) dirties the property, as a join to the payload would.
--     V62 and the 9603xx ids are this section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 960300 + g, 'V62N', ARRAY['V62N'], '{}'::jsonb FROM generate_series(1, 12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 960300 + g, 960300 + g, 960300 + (g % 10) + 1, 'V62H', jsonb_build_object('since', 2000 + g)
FROM generate_series(1, 10) g;
SELECT pdb_store_register_hot_edge_property('since', 'V62H');
-- the first build captures through SQL (the old base has no slot for it)
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT clean, total FROM pdb_store_hot_eprop_report() WHERE edge_type = 'V62H';
-- the delta changes over that base: a new edge with a value, a version over an
-- old one, a deleted edge, a deleted-then-re-added id with a new value
SET client_min_messages = warning;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (960311, 960311, 960312, 'V62H', '{"since": 2011}');
UPDATE pdb_edges SET properties = '{"since": 9003}' WHERE edge_id = 960303;
DELETE FROM pdb_edges WHERE edge_id = 960305;
DELETE FROM pdb_edges WHERE edge_id = 960307;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (960307, 960307, 960308, 'V62H', '{"since": 9007}');
-- the second build carries the pairs and patches them
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT clean, total FROM pdb_store_hot_eprop_report() WHERE edge_type = 'V62H';
-- every value the store serves is the payload's: a filter on the hot
-- property and the edge's properties agree, edge by edge, and the deleted
-- one is gone
SELECT e.edge_id, pdb_edge_props_read(e.edge_id) ->> 'since' AS since
  FROM pdb_edges e WHERE e.edge_type = 'V62H' ORDER BY 1;
SELECT count(*) AS hot_gt_2005
  FROM pdb_cypher('MATCH ()-[r:V62H]->() WHERE r.since > 2005 RETURN r') r;
SELECT count(*) AS sql_gt_2005
  FROM pdb_edges e WHERE e.edge_type = 'V62H' AND (pdb_edge_props_read(e.edge_id) ->> 'since')::bigint > 2005;
SELECT r->>'since' AS by_hot_value
  FROM pdb_cypher('MATCH ()-[r:V62H]->() WHERE r.since = 9007 RETURN r.since AS since') r;
-- an added edge with no payload row dirties the carried property; gone
-- again, the next build (the old base dirty, so the build reads the values
-- through SQL)
-- is clean once more
SET client_min_messages = warning;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (960312, 960312, 960301, 'V62H');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT clean FROM pdb_store_hot_eprop_report() WHERE edge_type = 'V62H';
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_id = 960312;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT clean, total FROM pdb_store_hot_eprop_report() WHERE edge_type = 'V62H';

-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'V62H';
DELETE FROM pdb_edges WHERE edge_type = 'V62H';
DELETE FROM pdb_nodes WHERE node_type = 'V62N';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V62H';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 12. The property epoch moves once for a statement that changes an edge
--     property registered for that edge's type, however many rows it
--     changes, and not for a key registered for another type, an
--     unregistered key, or a value left as it was.  A payload row deleted
--     under a live relationship is a change.  A relationship created or
--     deleted through pdb_edges is the topology delta's to report: its
--     payload row is written before the topology row and deleted after it,
--     so the payload's trigger finds no type.  A CREATE over several rows
--     writes both in one statement, and the epoch moves once.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9459300 + i, 'W459EN', ARRAY['W459EN'], jsonb_build_object('i', i)
  FROM generate_series(1, 3) i;
SELECT pdb_store_register_hot_edge_property('w', 'W459EH');
SET client_min_messages = notice;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9459310 + i, 9459301, 9459302, 'W459EH', jsonb_build_object('w', i)
  FROM generate_series(1, 3) i;
SELECT epoch - :e0 AS insert_three_through_view FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
SELECT count(*) AS cypher_rows FROM pdb_cypher($q$
    UNWIND [1, 2] AS i MATCH (a:W459EN {i: 1}), (b:W459EN {i: 3})
    CREATE (a)-[:W459EH {w: i * 100}]->(b)$q$);
SELECT epoch - :e0 AS create_two_registered FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9459314, 9459301, 9459303, 'W459EH', '{"x": 1}'),
    (9459315, 9459301, 9459303, 'W459EO', '{"w": 1}');
SELECT epoch - :e0 AS insert_unregistered FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
UPDATE pdb_edge_payload SET properties = properties || '{"x": 2}'
 WHERE edge_id IN (9459311, 9459314, 9459315);
UPDATE pdb_edge_payload SET properties = properties || '{"w": 2}'
 WHERE edge_id IN (9459312, 9459315);
SELECT epoch - :e0 AS update_unchanged_or_other_type FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
UPDATE pdb_edge_payload SET properties = properties || '{"w": 9}'
 WHERE edge_id IN (9459311, 9459313);
SELECT epoch - :e0 AS update_two_registered FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
SELECT count(*) AS set_rows FROM pdb_cypher('MATCH ()-[r:W459EH]->() WHERE r.w = 9 SET r.w = 10 RETURN r');
SELECT epoch > :e0 AS cypher_set_registered_moved FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
UPDATE pdb_edge_payload SET properties = '{}' WHERE edge_id = 9459314;
DELETE FROM pdb_edge_payload WHERE edge_id = 9459315;
SELECT epoch - :e0 AS payload_gone_unregistered FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
DELETE FROM pdb_edge_payload WHERE edge_id = 9459311;
SELECT epoch - :e0 AS payload_gone_registered FROM pdb_store_prop_epoch;
SELECT epoch AS e0 FROM pdb_store_prop_epoch \gset
DELETE FROM pdb_edges WHERE edge_id = 9459312;
SELECT epoch - :e0 AS relationship_deleted FROM pdb_store_prop_epoch;

-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'W459EH';
DELETE FROM pdb_edges WHERE edge_type IN ('W459EH', 'W459EO');
DELETE FROM pdb_nodes WHERE node_type = 'W459EN';
DELETE FROM pdb_edge_type_counts WHERE edge_type IN ('W459EH', 'W459EO');
SET client_min_messages = notice;
