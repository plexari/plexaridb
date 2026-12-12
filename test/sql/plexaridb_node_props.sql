-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Node property versions in the graph store, which serves pdb_nodes.
--
-- A version is staged in the writing transaction, published at commit with
-- the topology's entries (its bytes in the blob log beside the journal
-- segment), read under the snapshot, and folded into the base's node
-- payload section at the next build.  The same rules the edge versions
-- keep: read-your-writes, rollback discards, the last version wins, a
-- tombstone hides the base's record, a rebuild carries the current version
-- and drops the tombstoned and the deleted.
--
-- V61 label and the 961xxx id block are this test's own.
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public, pg_catalog;
SET client_min_messages = warning;

DELETE FROM pdb_edges WHERE edge_type LIKE 'V61%';
DELETE FROM pdb_nodes WHERE node_type = 'V61N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT g, 'V61N', ARRAY['V61N'] FROM generate_series(961001, 961006) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (961101, 961001, 961002, 'V61K');
SET client_min_messages = notice;

-- 1. No version: NULL.  A version staged in this transaction is read back
--    before commit (read-your-writes).
SELECT pdb_node_props_read(961001) IS NULL AS no_version_yet;
BEGIN;
SELECT pdb_node_props_write(961001, '{"since": 2019}'::jsonb);
SELECT pdb_node_props_read(961001) AS staged_read;
COMMIT;
SELECT pdb_node_props_read(961001) AS committed_read;

-- 2. Rollback discards the staged version; the committed one stands.
BEGIN;
SELECT pdb_node_props_write(961001, '{"since": 1999}'::jsonb);
SELECT pdb_node_props_read(961001) AS inside_txn;
ROLLBACK;
SELECT pdb_node_props_read(961001) AS after_rollback;

-- 3. The last version wins, within a transaction and across commits.
BEGIN;
SELECT pdb_node_props_write(961001, '{"since": 2020}'::jsonb);
SELECT pdb_node_props_write(961001, '{"since": 2021}'::jsonb);
SELECT pdb_node_props_read(961001) AS last_staged_wins;
COMMIT;
SELECT pdb_node_props_write(961001, '{"since": 2022}'::jsonb);
SELECT pdb_node_props_read(961001) AS last_committed_wins;

-- 4. A tombstone: no properties.
SELECT pdb_node_props_delete(961001);
SELECT pdb_node_props_read(961001) IS NULL AS tombstoned;

-- 5. A node that does not exist takes no version.
SELECT pdb_node_props_write(961999, '{"x": 1}'::jsonb);

-- 5b. With no base yet every node is a record the delta holds.  A write and
--     a delete through pdb_node_props_write and pdb_node_props_delete are
--     what the SQL row, the property read and Cypher all read back, because
--     the write is applied as an update of the row, not as a separate
--     version that readers of the row would skip.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (961051, 'V61R', ARRAY['V61R'], '{"k": "inserted"}');
SELECT pdb_node_props_write(961051, '{"k": "written"}'::jsonb);
SELECT (SELECT properties FROM pdb_nodes WHERE node_id = 961051) AS sql_row,
       pdb_node_props_read(961051) AS props_read,
       (SELECT jsonb_agg(r) FROM pdb_cypher('MATCH (n:V61R) WHERE id(n) = 961051 RETURN n.k AS k') r) AS cypher;
SELECT pdb_node_props_delete(961051);
SELECT (SELECT properties FROM pdb_nodes WHERE node_id = 961051) AS sql_row,
       pdb_node_props_read(961051) AS props_read,
       (SELECT jsonb_agg(r) FROM pdb_cypher('MATCH (n:V61R) WHERE id(n) = 961051 RETURN n.k AS k') r) AS cypher;

-- 6. A rebuild folds the current versions into the base's node payload
--    section: 961002 keeps its version, 961003's tombstone leaves nothing,
--    961004's version goes with the node the same transaction deleted.
SELECT pdb_node_props_write(961002, '{"k": "base"}'::jsonb);
SELECT pdb_node_props_write(961003, '{"k": "gone"}'::jsonb);
SELECT pdb_node_props_delete(961003);
SELECT pdb_node_props_write(961004, '{"k": "deleted-node"}'::jsonb);
DELETE FROM pdb_nodes WHERE node_id = 961004;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- The format that introduced the section, not the current one: a later
-- bump must not edit this test (019_store_format_compat.pl owns format
-- identity).
SELECT (regexp_match(pdb_graph_store_info(), 'version=(\d+)'))[1]::int >= 31 AS carries_the_section,
       (regexp_match(pdb_graph_store_info(), 'node_payload=(\d+)'))[1]::int >= 1
         AS node_section_written;
SELECT pdb_node_props_read(961002) AS from_base,
       pdb_node_props_read(961003) IS NULL AS tombstone_folded_away,
       pdb_node_props_read(961001) IS NULL AS earlier_tombstone_stands,
       pdb_node_props_read(961004) IS NULL AS deleted_node_took_its_payload;

-- 6b. With a base, a node written since it: the same agreement.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (961052, 'V61R', ARRAY['V61R'], '{"k": "inserted"}');
SELECT pdb_node_props_write(961052, '{"k": "written"}'::jsonb);
SELECT (SELECT properties FROM pdb_nodes WHERE node_id = 961052) AS sql_row,
       pdb_node_props_read(961052) AS props_read,
       (SELECT jsonb_agg(r) FROM pdb_cypher('MATCH (n:V61R) WHERE id(n) = 961052 RETURN n.k AS k') r) AS cypher;
SELECT pdb_node_props_delete(961052);
SELECT (SELECT properties FROM pdb_nodes WHERE node_id = 961052) AS sql_row,
       pdb_node_props_read(961052) AS props_read,
       (SELECT jsonb_agg(r) FROM pdb_cypher('MATCH (n:V61R) WHERE id(n) = 961052 RETURN n.k AS k') r) AS cypher;
DELETE FROM pdb_nodes WHERE node_id IN (961051, 961052);

-- 7. Over the base: a new version replaces the base's record, a tombstone
--    hides it, and the next rebuild carries the replacement.
SELECT pdb_node_props_write(961002, '{"k": "delta-over-base"}'::jsonb);
SELECT pdb_node_props_read(961002) AS delta_over_base;
BEGIN;
SELECT pdb_node_props_delete(961002);
SELECT pdb_node_props_read(961002) IS NULL AS tombstone_over_base_in_txn;
ROLLBACK;
SELECT pdb_node_props_read(961002) AS base_replacement_after_rollback;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT pdb_node_props_read(961002) AS carried_by_rebuild;

-- 8. A node's container carries no weight, and the edge and node sections
--    are independent: an edge and a node with the same numeric key keep
--    their own versions.
SELECT pdb_edge_props_write(961101, '{"who": "edge"}'::jsonb, 2.5);
SELECT pdb_node_props_write(961005, '{"who": "node"}'::jsonb);
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT pdb_edge_props_read(961101) AS edge_side, pdb_edge_props_weight(961101) AS edge_weight,
       pdb_node_props_read(961005) AS node_side;

-- 9. Typed per-type columns and covered nodes: a
--    registered (type, key, kind) is captured as a dense column over that
--    type's range of the sorted node index, and a node whose every property
--    is such a column carries no record -- its container is assembled from
--    the columns.  The invariant the build keeps: for every node, the
--    store's container is the heap's properties, covered or not.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961011, 'V61C', ARRAY['V61C'], '{"created": 1278434544643, "ip": "10.0.0.1", "browser": "Chrome"}'),
  (961012, 'V61C', ARRAY['V61C'], '{"created": 1276824735328, "ip": "10.0.0.2", "browser": "Firefox"}'),
  (961013, 'V61C', ARRAY['V61C'], '{"created": 1276824735329, "ip": "10.0.0.3", "browser": "Chrome", "extra": 1}'),
  (961014, 'V61C', ARRAY['V61C'], '{"created": 1276824735330}'),
  (961015, 'V61C', ARRAY['V61C'], '{"created": 1.5}'),
  (961016, 'V61D', ARRAY['V61D'], '{"created": 7}');
SELECT pdb_store_register_node_column('V61C', 'created', 'int64');
SELECT pdb_store_register_node_column('V61C', 'ip', 'str');
SELECT pdb_store_register_node_column('V61C', 'browser', 'interned');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- Three of the six are covered: 961013 carries a key no column holds,
-- 961015's value is not an exact integer (which dirties the column, so
-- nothing of that type is covered), 961016 is a type with no columns.
SELECT (regexp_match(pdb_graph_store_info(), 'node_columns=(\d+)'))[1]::int AS columns_written;
SELECT count(*) AS every_node_matches_its_heap_row
  FROM pdb_nodes n
 WHERE n.node_id BETWEEN 961011 AND 961016
   AND pdb_node_props_read(n.node_id) IS NOT DISTINCT FROM n.properties;
-- A dirty column still serves its exact slots: the nodes whose
-- every property is a column are covered, the inexact one and the ones
-- with a key no column holds carry records.  A read that skipped a dirty
-- column would lose the key from every node whose record the plan had
-- already elided it from: those nodes would read the key as null.
SELECT (regexp_match(pdb_graph_store_info(), 'node_payload=(\d+)'))[1]::int >= 1 AS records_for_some,
       (regexp_match(pdb_graph_store_info(), 'node_covered=(\d+)'))[1]::int AS covered_dirty;
-- With the inexact value gone the column is clean and the nodes whose every
-- property is a column carry no record.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_id = 961015;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT (regexp_match(pdb_graph_store_info(), 'node_covered=(\d+)'))[1]::int AS covered_now;
SELECT n.node_id, pdb_node_props_read(n.node_id) IS NOT DISTINCT FROM n.properties AS matches
  FROM pdb_nodes n WHERE n.node_id BETWEEN 961011 AND 961016 ORDER BY 1;
-- An equality on a typed column that has no pairs resolves by one pass over
-- the column's values (the base's matches, plus every touched node of the
-- type), and the predicate stays in the SQL as the check: the scan fetches
-- the matches, not every row of the label.
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT r->>'id' AS id FROM pdb_cypher('MATCH (n:V61C {created: 1276824735330}) RETURN id(n) AS id') r;
SELECT r->>'id' AS id FROM pdb_cypher('MATCH (n:V61C) WHERE n.ip = ''10.0.0.2'' RETURN id(n) AS id') r;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
-- A version written over a covered node wins, and the next rebuild keeps it.
SELECT pdb_node_props_write(961011, '{"created": 1, "ip": "9.9.9.9", "browser": "Lynx", "note": "v2"}'::jsonb);
SELECT pdb_node_props_read(961011) AS version_over_covered;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT pdb_node_props_read(961011) AS carried_by_rebuild;

-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_store_node_columns WHERE node_type LIKE 'V61%';
DELETE FROM pdb_nodes WHERE node_type IN ('V61C', 'V61D');
DELETE FROM pdb_edges WHERE edge_type LIKE 'V61%';
DELETE FROM pdb_nodes WHERE node_type = 'V61N';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V61%';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;

-- 10. A property registered as a hot property is stored as a typed
-- per-type column.  Both share one capture over the node scan, one proof
-- that the column is clean and one assembler, and the column is dense over
-- its own type's range of nodes, not over every node, so other types'
-- nodes take no slot in it.
SET client_min_messages = warning;
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V61H', 'V61J');
DELETE FROM pdb_nodes WHERE node_type IN ('V61H', 'V61J');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961031, 'V61H', ARRAY['V61H'], '{"id": 11}'::jsonb),
  (961032, 'V61H', ARRAY['V61H'], '{"id": 22}'::jsonb),
  (961033, 'V61J', ARRAY['V61J'], '{"id": 33}'::jsonb);
SELECT pdb_store_register_hot_property('id', 'V61H');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- The hot property is described as a column, and only over the type it was
-- registered for: the same key on V61J is not captured.
SELECT prop_key, node_type, clean, captured
  FROM pdb_store_hot_prop_report()
 WHERE node_type IN ('V61H', 'V61J') ORDER BY 1, 2;
-- The container each node reads back is its own, covered or not.
SELECT n.node_id,
       pdb_node_props_read(n.node_id) IS NOT DISTINCT FROM n.properties AS matches
  FROM pdb_nodes n WHERE n.node_id BETWEEN 961031 AND 961033 ORDER BY 1;
-- A JSON null, a non-number and a missing key leave the slot null and the
-- column CLEAN.  This is the hot-property rule, which the typed column
-- keeps too: those rows evaluate false under the typeof guard in the SQL
-- the executor writes, so a null slot answers exactly as they do, while a
-- dirty column would refuse every predicate over one node.  A null or a
-- non-number leaves the SLOT null and never makes the column dirty.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961034, 'V61H', ARRAY['V61H'], '{"id": null}'::jsonb),
  (961035, 'V61H', ARRAY['V61H'], '{"id": "x"}'::jsonb),
  (961036, 'V61H', ARRAY['V61H'], '{"other": 5}'::jsonb);
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT prop_key, node_type, clean, captured
  FROM pdb_store_hot_prop_report() WHERE node_type = 'V61H';
SELECT n.node_id,
       pdb_node_props_read(n.node_id) IS NOT DISTINCT FROM n.properties AS matches
  FROM pdb_nodes n WHERE n.node_id BETWEEN 961031 AND 961036 ORDER BY 1;
-- A value the kind cannot hold exactly dirties the column, and a dirty
-- column answers no predicate, as a hot property's does.  Every node
-- still reads its own value: the exact slots serve, the inexact node
-- reads its record.  If 961031 read as anything but its heap row after
-- the column became dirty, an exact slot would have gone unserved and
-- its key would be lost.
SET client_min_messages = warning;
UPDATE pdb_nodes SET properties = '{"id": 1.5}'::jsonb WHERE node_id = 961032;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT prop_key, node_type, clean FROM pdb_store_hot_prop_report()
 WHERE node_type = 'V61H';
SELECT n.node_id,
       pdb_node_props_read(n.node_id) IS NOT DISTINCT FROM n.properties AS matches
  FROM pdb_nodes n WHERE n.node_id BETWEEN 961031 AND 961033 ORDER BY 1;

SET client_min_messages = warning;
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V61H', 'V61J');
DELETE FROM pdb_nodes WHERE node_type IN ('V61H', 'V61J');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 11. The value-sorted pairs: a column declared in
--     pdb_store_node_indexes has, at the next build, its non-null values
--     sorted -- an int64 column's (value, index) by value, a str or interned
--     column's indexes by the column's bytes -- and pdb_store_node_lookup
--     answers a range or an equality from them: the section for every node
--     the statement's view does not touch, the current record for the rest,
--     default-graph members only.  Every answer is checked against the
--     JSONB.  V61P/V61Q and the 96103x id block are this section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961031, 'V61P', ARRAY['V61P'], '{"n": 10, "s": "b", "d": "x"}'),
  (961032, 'V61P', ARRAY['V61P'], '{"n": 20, "s": "a", "d": "y"}'),
  (961033, 'V61P', ARRAY['V61P'], '{"n": 20, "s": "c", "d": "x"}'),
  (961034, 'V61P', ARRAY['V61P'], '{"n": 30, "s": "b"}'),
  (961035, 'V61P', ARRAY['V61P'], '{"s": "a", "d": "y"}'),
  (961036, 'V61Q', ARRAY['V61Q'], '{"n": 20, "s": "a", "d": "x"}');
-- a two-hop chain for the expansion below: 961031 - 961032 - 961035
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (961031001, 961031, 961032, 'V61PK'), (961031002, 961032, 961035, 'V61PK');
SELECT pdb_store_register_node_index('V61P', 'n', 'int64');
SELECT pdb_store_register_node_index('V61P', 's', 'str');
SELECT pdb_store_register_node_index('V61P', 'd', 'interned');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT (regexp_match(pdb_graph_store_info(), 'node_pairs=(\d+)'))[1]::int AS pairs_written;
-- The pairs narrow a variable-length expansion's end node before a row is
-- assembled: the set of nodes within two hops (a DISTINCT read, which
-- pdb_friends_within serves) meets the pairs' ids for s = 'a' on the CTE
-- side of the join, and only the nodes in both are fetched from the node
-- table.
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT r->>'id' AS id
FROM pdb_cypher('MATCH (a:V61P {n: 10})-[:V61PK*1..2]-(b:V61P) WHERE b.s = ''a'' RETURN DISTINCT id(b) AS id ORDER BY id') r;
-- A fixed-length chain whose end node has an equality on the pairs' key
-- resolves that node to the pairs' ids before its rows are read (the ids
-- seed the end node and the predicates stay as the check), as the scan of
-- a start node does.  Here the chain traversal written in C (native chain)
-- seeds from the end and walks backward.
SELECT r->>'id' AS id
FROM pdb_cypher('MATCH (a:V61P {n: 10})-[:V61PK]->(b)-[:V61PK]->(c:V61P {s: ''a''}) RETURN id(c) AS id') r;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
-- The chain query has run; the edges go now because the section's later
-- node deletes need them gone.
DELETE FROM pdb_edges WHERE edge_type = 'V61PK';
-- the oracle: the same question over the JSONB, and the answer through the
-- pairs, for a set of ranges and values
CREATE FUNCTION v61p_range(lo bigint, hi bigint) RETURNS bigint[] LANGUAGE sql STABLE AS $$
  SELECT COALESCE(array_agg(node_id ORDER BY node_id), '{}') FROM pdb_nodes
   WHERE node_type = 'V61P' AND in_default AND jsonb_typeof(properties->'n') = 'number'
     AND (properties->>'n')::numeric BETWEEN lo AND hi $$;
CREATE FUNCTION v61p_eq(k text, v text) RETURNS bigint[] LANGUAGE sql STABLE AS $$
  SELECT COALESCE(array_agg(node_id ORDER BY node_id), '{}') FROM pdb_nodes
   WHERE node_type = 'V61P' AND in_default AND properties->>k = v $$;
CREATE FUNCTION v61p_pairs_range(lo bigint, hi bigint) RETURNS bigint[] LANGUAGE sql STABLE AS $$
  SELECT COALESCE(array_agg(n ORDER BY n), '{}') FROM pdb_store_node_lookup('V61P', 'n', lo, hi) n $$;
CREATE FUNCTION v61p_pairs_eq(k text, v text) RETURNS bigint[] LANGUAGE sql STABLE AS $$
  SELECT COALESCE(array_agg(n ORDER BY n), '{}') FROM pdb_store_node_lookup('V61P', k, v) n $$;
CREATE TEMP TABLE v61p_q (name text, lo bigint, hi bigint, k text, v text);
INSERT INTO v61p_q VALUES
  ('n_20',    20, 20, NULL, NULL), ('n_10_20', 10, 20, NULL, NULL), ('n_all', 0, 100, NULL, NULL),
  ('n_none',  40, 50, NULL, NULL), ('n_empty', 30, 10, NULL, NULL),
  ('s_a', NULL, NULL, 's', 'a'), ('s_b', NULL, NULL, 's', 'b'), ('s_z', NULL, NULL, 's', 'z'),
  ('d_x', NULL, NULL, 'd', 'x'), ('d_y', NULL, NULL, 'd', 'y');
CREATE FUNCTION v61p_check() RETURNS TABLE(name text, by_pairs bigint[], agrees boolean) LANGUAGE sql STABLE AS $$
  SELECT name,
         CASE WHEN k IS NULL THEN v61p_pairs_range(lo, hi) ELSE v61p_pairs_eq(k, v) END,
         CASE WHEN k IS NULL THEN v61p_pairs_range(lo, hi) = v61p_range(lo, hi)
              ELSE v61p_pairs_eq(k, v) = v61p_eq(k, v) END
  FROM v61p_q ORDER BY name $$;
SELECT * FROM v61p_check();
-- writes since the build: a new node, a value changed, a key removed, a
-- node deleted, a version written over a base node -- the records answer
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961037, 'V61P', ARRAY['V61P'], '{"n": 20, "s": "a", "d": "y"}');
UPDATE pdb_nodes SET properties = '{"n": 25, "s": "b", "d": "x"}' WHERE node_id = 961032;
UPDATE pdb_nodes SET properties = '{"s": "c"}' WHERE node_id = 961033;
DELETE FROM pdb_nodes WHERE node_id = 961031;
SELECT pdb_node_props_write(961034, '{"n": 20, "s": "a", "d": "x"}'::jsonb);
SELECT * FROM v61p_check();
-- inside a writing transaction, and across a savepoint's rollback
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961038, 'V61P', ARRAY['V61P'], '{"n": 20, "s": "a", "d": "x"}');
SELECT v61p_pairs_range(20, 20) @> ARRAY[961038::bigint] AS own_insert_seen,
       v61p_pairs_range(20, 20) = v61p_range(20, 20) AS agrees;
SAVEPOINT v61p_sp;
UPDATE pdb_nodes SET properties = '{"n": 99}' WHERE node_id = 961038;
SELECT v61p_pairs_range(20, 20) @> ARRAY[961038::bigint] AS after_update;
ROLLBACK TO SAVEPOINT v61p_sp;
SELECT v61p_pairs_range(20, 20) @> ARRAY[961038::bigint] AS after_rollback_to;
ROLLBACK;
SELECT v61p_pairs_range(20, 20) @> ARRAY[961038::bigint] AS after_rollback;
-- many nodes staged in one transaction, a value changed among them, a
-- savepoint's nodes rolled back and written again: the equality's staged
-- candidates come from a value map over the staged versions, a superset
-- the exact check narrows, and every answer agrees with the JSONB
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 961100 + i, 'V61P', ARRAY['V61P'], jsonb_build_object('s', 's' || (i % 7), 'n', 1000 + i)
  FROM generate_series(1, 200) i;
SELECT v61p_pairs_eq('s', 's3') = v61p_eq('s', 's3') AS staged_agree,
       cardinality(v61p_pairs_eq('s', 's3')) AS s3_nodes;
UPDATE pdb_nodes SET properties = '{"s": "a", "n": 1003}' WHERE node_id = 961103;
SELECT v61p_pairs_eq('s', 's3') = v61p_eq('s', 's3') AS old_value_agrees,
       v61p_pairs_eq('s', 'a') = v61p_eq('s', 'a') AS new_value_agrees,
       v61p_pairs_eq('s', 'a') @> ARRAY[961103::bigint] AS changed_node_found;
SAVEPOINT v61p_sp2;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 961400 + i, 'V61P', ARRAY['V61P'], '{"s": "zz"}'::jsonb FROM generate_series(1, 50) i;
SELECT cardinality(v61p_pairs_eq('s', 'zz')) AS zz_in_savepoint;
ROLLBACK TO SAVEPOINT v61p_sp2;
SELECT cardinality(v61p_pairs_eq('s', 'zz')) AS zz_after_rollback_to,
       v61p_pairs_eq('s', 's3') = v61p_eq('s', 's3') AS kept_nodes_agree;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961451, 'V61P', ARRAY['V61P'], '{"s": "zz"}');
SELECT v61p_pairs_eq('s', 'zz') AS zz_written_again;
-- a MERGE whose rows probe the nodes earlier rows of the statement made
SELECT count(*) FROM pdb_cypher('UNWIND [961501, 961502, 961501, 961503, 961502] AS k MERGE (:V61P {n: k})');
SELECT array_agg((properties->>'n')::bigint ORDER BY node_id) AS merged_once
  FROM pdb_nodes WHERE node_type = 'V61P' AND (properties->>'n')::bigint BETWEEN 961501 AND 961503;
ROLLBACK;
-- a node that belongs only to a named graph is not returned, before and
-- after a rebuild
SET client_min_messages = warning;
SELECT pdb_create_graph('v61p_graph') IS NOT NULL AS graph_made;
SELECT pdb_create_node_in_graph(961039, 'V61P', '{"n": 20, "s": "a", "d": "x"}'::jsonb, 'v61p_graph');
SET client_min_messages = notice;
SELECT in_default AS named_graph_node_in_default FROM pdb_nodes WHERE node_id = 961039;
SELECT v61p_pairs_range(20, 20) @> ARRAY[961039::bigint] AS named_graph_node_before_build;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT v61p_pairs_range(20, 20) @> ARRAY[961039::bigint] AS named_graph_node_after_build;
-- the rebuild folded the writes into the pairs, and the answers hold
SELECT * FROM v61p_check();
-- An undeclared key, a dirty column and a mismatched kind each return no
-- answer (the lookup declines); the other columns still answer.
SELECT count(*) FROM pdb_store_node_lookup('V61P', 'other', 0, 10);
SELECT count(*) FROM pdb_store_node_lookup('V61P', 's', 0, 10);
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961040, 'V61P', ARRAY['V61P'], '{"n": 2.5}');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT count(*) FROM pdb_store_node_lookup('V61P', 'n', 0, 10);
SELECT v61p_pairs_eq('s', 'a') = v61p_eq('s', 'a') AS strings_still_answer;
-- Cleanup, scoped.
SET client_min_messages = warning;
DROP FUNCTION v61p_check();
DROP FUNCTION v61p_range(bigint, bigint);
DROP FUNCTION v61p_eq(text, text);
DROP FUNCTION v61p_pairs_range(bigint, bigint);
DROP FUNCTION v61p_pairs_eq(text, text);
DROP TABLE v61p_q;
DELETE FROM pdb_nodes WHERE node_type IN ('V61P', 'V61Q');
SELECT pdb_drop_graph('v61p_graph');
DELETE FROM pdb_store_node_columns WHERE node_type = 'V61P';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 12. The pairs at the Cypher scan: equality and top-k.  An
--     equality on a registered key -- an inline property or a pushed WHERE
--     conjunct -- resolves to node ids at emission when the loaded base
--     proves the label stands for its type, with the predicate kept as the
--     check; an ORDER BY over an int64 key the build proved numeric, with a
--     LIMIT, takes its candidates from the pairs.  Every answer equals the
--     plain scan's; the log line shows which path served it.  V61R/V61S and
--     the 96105x id block are this section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961051, 'V61R', ARRAY['V61R'], '{"n": 10, "s": "b"}'),
  (961052, 'V61R', ARRAY['V61R'], '{"n": 20, "s": "a"}'),
  (961053, 'V61R', ARRAY['V61R'], '{"n": 20, "s": "c"}'),
  (961054, 'V61R', ARRAY['V61R'], '{"n": 30, "s": "b"}'),
  (961055, 'V61R', ARRAY['V61R'], '{"s": "a", "n": null}'),
  (961056, 'V61R', ARRAY['V61R'], '{"s": "a"}'),
  (961057, 'V61S', ARRAY['V61S'], '{"n": 20, "s": "a"}');
SELECT pdb_store_register_node_index('V61R', 'n', 'int64');
SELECT pdb_store_register_node_index('V61R', 's', 'str');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- (the store's load line names the suite's edge-type catalog: load it here,
-- under the warning level, not under the log level below)
SELECT pdb_graph_store_info() IS NOT NULL AS loaded;
SET client_min_messages = log;
SET plexaridb.log_expand_sql = on;
-- an inline property, a pushed WHERE equality (string and integer)
SELECT * FROM pdb_cypher($$MATCH (n:V61R {s: 'a'}) RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) WHERE n.n = 20 RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) WHERE n.s = 'b' AND n.n = 30 RETURN id(n) AS id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R {s: 'zz'}) RETURN count(n) AS c$$);
-- ORDER BY ... LIMIT over the int64 key, both directions, with a skip
SELECT * FROM pdb_cypher($$MATCH (n:V61R) RETURN id(n) AS id, n.n AS v ORDER BY n.n LIMIT 3$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) RETURN id(n) AS id, n.n AS v ORDER BY n.n DESC LIMIT 2$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) RETURN id(n) AS id, n.n AS v ORDER BY n.n SKIP 1 LIMIT 2$$);
-- writes since the build: the answers follow the rows, through the overlay
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961058, 'V61R', ARRAY['V61R'], '{"n": 5, "s": "a"}');
UPDATE pdb_nodes SET properties = '{"n": 20, "s": "a"}' WHERE node_id = 961051;
DELETE FROM pdb_nodes WHERE node_id = 961052;
SELECT * FROM pdb_cypher($$MATCH (n:V61R {s: 'a'}) RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) WHERE n.n = 20 RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) RETURN id(n) AS id, n.n AS v ORDER BY n.n LIMIT 2$$);
-- a node of another type carrying the label dirties the proof at the next
-- build: the scan keeps its plain SQL and still answers
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961059, 'V61S', ARRAY['V61S', 'V61R'], '{"n": 20, "s": "a"}');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- (the store's load line names the suite's edge-type catalog: load it here,
-- under the warning level, not under the log level below)
SELECT pdb_graph_store_info() IS NOT NULL AS loaded;
SET client_min_messages = log;
SELECT * FROM pdb_cypher($$MATCH (n:V61R {s: 'a'}) RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) RETURN id(n) AS id, n.n AS v ORDER BY n.n LIMIT 2$$);
-- a string in the int64 key: the column stays clean (a non-number is a
-- null slot) so the equality still resolves -- a string never equals the
-- integer -- but the key's order is no longer numeric, and the top-k keeps
-- the plain SQL
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_id = 961059;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961060, 'V61R', ARRAY['V61R'], '{"n": "twenty", "s": "a"}');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- (the store's load line names the suite's edge-type catalog: load it here,
-- under the warning level, not under the log level below)
SELECT pdb_graph_store_info() IS NOT NULL AS loaded;
SET client_min_messages = log;
SELECT * FROM pdb_cypher($$MATCH (n:V61R) WHERE n.n = 20 RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R {s: 'a'}) RETURN id(n) AS id ORDER BY id$$);
SELECT * FROM pdb_cypher($$MATCH (n:V61R) RETURN id(n) AS id ORDER BY n.n LIMIT 2$$);
SET plexaridb.log_expand_sql = off;
-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type IN ('V61R', 'V61S');
DELETE FROM pdb_store_node_columns WHERE node_type = 'V61R';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 13. A commit's property records share one blob-log fsync.  Each staged
--     node or edge version is appended to the blob log at publish; the
--     commit's records are written through one descriptor and synced
--     once, before the sidecar entries naming their offsets -- an fsync
--     per record would make a large INSERT's COMMIT pay one sync per
--     node.  The counters are the witness: the store's, which count a
--     flush whoever ran it.  The store flusher's timed flush can take the
--     commit's records between their write and the commit's own flush; the
--     commit then finds them durable and its backend counts no fsync, so
--     the backend's fsync counters are not asserted.  V61T, V61TP and the
--     96107x id block are this section's own.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type IN ('V61T', 'V61TP');
SET client_min_messages = notice;
SET plexaridb.csr_journal_flush_at_commit = on;
-- A commit under flush_at_commit returns once everything written before it
-- is durable, so no earlier write is left for a flush inside the window.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (961070, 'V61TP', ARRAY['V61TP'], '{}');
CREATE TEMP TABLE v61t_before AS SELECT * FROM pdb_store_publish_stats();
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 961070 + g, 'V61T', ARRAY['V61T'], jsonb_build_object('i', g) FROM generate_series(1, 100) g;
COMMIT;
SELECT a.publishes - b.publishes AS publishes,
       a.blob_records - b.blob_records AS blob_records,
       a.store_blob_fsyncs - b.store_blob_fsyncs AS blob_fsyncs,
       a.store_journal_fsyncs - b.store_journal_fsyncs AS journal_fsyncs,
       a.blob_fsyncs - b.blob_fsyncs <= 1 AS own_blob_fsyncs_at_most_one
FROM pdb_store_publish_stats() a, v61t_before b;
-- a commit with no property record syncs the sidecar alone
CREATE TEMP TABLE v61t_before2 AS SELECT * FROM pdb_store_publish_stats();
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (961071, 961071, 961072, 'V61T_K');
SELECT a.publishes - b.publishes AS publishes,
       a.blob_records - b.blob_records AS blob_records,
       a.store_blob_fsyncs - b.store_blob_fsyncs AS blob_fsyncs,
       a.store_journal_fsyncs - b.store_journal_fsyncs AS journal_fsyncs
FROM pdb_store_publish_stats() a, v61t_before2 b;
-- the store's counters are every session's writes: NULL to a role without
-- pg_read_all_stats, shown to one with it
SET client_min_messages = warning;
DROP ROLE IF EXISTS v61t_stats_role;
SET client_min_messages = notice;
CREATE ROLE v61t_stats_role;
GRANT USAGE ON SCHEMA plexaridb TO v61t_stats_role;
SET ROLE v61t_stats_role;
SELECT store_blob_fsyncs IS NULL AS blob_hidden, store_journal_fsyncs IS NULL AS journal_hidden
FROM pdb_store_publish_stats();
RESET ROLE;
GRANT pg_read_all_stats TO v61t_stats_role;
SET ROLE v61t_stats_role;
SELECT store_blob_fsyncs >= 1 AS blob_shown, store_journal_fsyncs >= 2 AS journal_shown
FROM pdb_store_publish_stats();
RESET ROLE;
REVOKE USAGE ON SCHEMA plexaridb FROM v61t_stats_role;
DROP ROLE v61t_stats_role;
-- the records read back
SELECT count(*) AS v61t_rows, sum((properties->>'i')::int) AS v61t_sum FROM pdb_nodes WHERE node_type = 'V61T';
DROP TABLE v61t_before; DROP TABLE v61t_before2;
RESET plexaridb.csr_journal_flush_at_commit;
-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V61T_K';
DELETE FROM pdb_nodes WHERE node_type IN ('V61T', 'V61TP');
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V61T_K';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 14. An interned column's dictionary is read through an offset index, so
--     finding a code's string costs one lookup rather than a walk of the
--     dictionary from its start, which a build's per-node assembly would
--     repeat for every covered node.  Every code of a 5,000-value
--     dictionary reads back, covered by the build and assembled by the
--     reader.  V61U and the 9611xx id block are this section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 961100000 + g, 'V61U', ARRAY['V61U'], jsonb_build_object('ip', '10.' || (g / 65536) || '.' || ((g / 256) % 256) || '.' || (g % 256))
FROM generate_series(1, 5000) g;
SELECT pdb_store_register_node_column('V61U', 'ip', 'interned');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT count(*) AS v61u_covered_all
  FROM pdb_nodes n
 WHERE n.node_type = 'V61U'
   AND pdb_node_props_read(n.node_id) IS NOT DISTINCT FROM n.properties
   AND n.properties->>'ip' = '10.' || ((n.node_id - 961100000) / 65536) || '.' || (((n.node_id - 961100000) / 256) % 256) || '.' || ((n.node_id - 961100000) % 256);
SELECT (regexp_match(pdb_graph_store_info(), 'node_covered=(\d+)'))[1]::int >= 5000 AS v61u_covered_by_columns;
-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'V61U';
DELETE FROM pdb_store_node_columns WHERE node_type = 'V61U';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 15. The columns a query needs.  A node row's properties
--     are assembled from the typed columns and the payload record; the
--     executor's plan says, at ExecutorStart, whether any scan of the node
--     table reads them, and a fetch that does not skips the assembly.  The
--     decision is logged per execution under plexaridb.log_node_columns, and
--     the rows are whole wherever the properties are read: through the scan's
--     own list, a qual, a join whose other side reads them, a correlated
--     subquery, and a cursor fetched in turn with another.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961151, 'V61W', ARRAY['V61W'], '{"k": 1}'),
  (961152, 'V61W', ARRAY['V61W'], '{"k": 2}');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- the store is mapped here, under the warning level, so its load line
-- cannot land inside the log window below
SELECT count(*) AS v61w_rows FROM pdb_nodes WHERE node_type = 'V61W';
SET plexaridb.log_node_columns = on;
SET client_min_messages = log;
-- a label count reads no properties
SELECT count(*) FROM pdb_nodes WHERE node_labels @> ARRAY['V61W']::text[];
-- nor does a scan at the plan's root whose list does not name them, by id
-- or by a list of ids, as under a sort
SELECT node_id, node_labels FROM pdb_nodes WHERE node_id = 961151;
SELECT node_id FROM pdb_nodes WHERE node_id = ANY(ARRAY[961151, 961152]::bigint[]) AND node_labels @> ARRAY['V61W']::text[];
-- a join under which the scan carries a physical target list: only the
-- labels are read above it
SELECT n.node_labels FROM (VALUES (961151), (961152)) v(id)
  JOIN pdb_nodes n ON n.node_id = v.id ORDER BY 1;
-- read through the list; a key read in a qual or a projection is served
-- from the column (section 16) and reads no container; a containment
-- qual and a join whose other side reads the container do
SELECT properties FROM pdb_nodes WHERE node_id = 961151;
SELECT count(*) FROM pdb_nodes WHERE properties->>'k' = '1';
SELECT n.properties->>'k' AS k FROM (VALUES (961151)) v(id) JOIN pdb_nodes n ON n.node_id = v.id;
SELECT count(*) FROM pdb_nodes WHERE properties @> '{"k": 1}'::jsonb AND node_type = 'V61W';
SELECT n.node_id FROM pdb_nodes n JOIN pdb_nodes m ON m.node_id = n.node_id + 1
 WHERE n.node_id = 961151 AND m.properties @> '{"k": 2}'::jsonb;
-- a correlated subquery over the same table: read (the answer is per
-- relation, the OR over its scans)
SELECT (SELECT p.properties FROM pdb_nodes p WHERE p.node_id = n.node_id) AS sub
  FROM pdb_nodes n WHERE n.node_labels @> ARRAY['V61W']::text[] ORDER BY n.node_id;
-- two cursors fetched in turn: each reads its own execution's answer
BEGIN;
DECLARE v61w_a CURSOR FOR SELECT properties FROM pdb_nodes WHERE node_type = 'V61W' ORDER BY node_id;
DECLARE v61w_b CURSOR FOR SELECT node_labels FROM pdb_nodes WHERE node_type = 'V61W' ORDER BY node_id;
FETCH 1 FROM v61w_b;
FETCH 1 FROM v61w_a;
FETCH 1 FROM v61w_b;
FETCH 1 FROM v61w_a;
CLOSE v61w_a;
CLOSE v61w_b;
COMMIT;
-- closing one cursor keeps the other's answer: the fetch from the cursor
-- still open, by id, reads no properties (the counter of rows built with
-- their properties does not move)
BEGIN;
DECLARE v61w_c CURSOR FOR SELECT node_labels FROM pdb_nodes WHERE node_id = 961151;
DECLARE v61w_d CURSOR FOR SELECT node_labels FROM pdb_nodes WHERE node_id = 961152;
SELECT pdb_tam_node_props_reads() AS v61w_r0 \gset
CLOSE v61w_c;
FETCH 1 FROM v61w_d;
SELECT pdb_tam_node_props_reads() - :v61w_r0 AS v61w_props_reads_after_close;
COMMIT;
-- a write reads the row whole
UPDATE pdb_nodes SET properties = '{"k": 3}' WHERE node_id = 961152;
SELECT properties FROM pdb_nodes WHERE node_id = 961152;
SET client_min_messages = warning;
SET plexaridb.log_node_columns = off;
DELETE FROM pdb_nodes WHERE node_type = 'V61W';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 16. One key of a node's properties from its column.  The
--     planner rewrites properties -> 'k' and properties ->> 'k' on a
--     store-backed node table into pdb_node_key_scan / _scan_text (the
--     readers by any id, pdb_node_key / _text, the same), which
--     answer from the node's typed column when the node is a covered base
--     node the view does not touch and from its record or version otherwise
--     -- the same value as the operators, so a query that reads keys alone
--     does not assemble the container.  V61X and the 96116x ids are this
--     section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961161, 'V61X', ARRAY['V61X'], '{"created": 10, "ip": "10.0.0.1", "browser": "Chrome", "extra": {"a": [1, 2]}, "nul": null, "b": true}'),
  (961162, 'V61X', ARRAY['V61X'], '{"created": 20, "ip": "10.0.0.2", "browser": "Firefox"}'),
  (961163, 'V61X', ARRAY['V61X'], '{"created": 30, "ip": "10.0.0.3", "browser": "Chrome", "note": "a record"}');
SELECT pdb_store_register_node_column('V61X', 'created', 'int64');
SELECT pdb_store_register_node_column('V61X', 'ip', 'str');
SELECT pdb_store_register_node_column('V61X', 'browser', 'interned');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT count(*) AS v61x_rows FROM pdb_nodes WHERE node_type = 'V61X';
SET client_min_messages = notice;
-- the rewrite is what the plan shows
EXPLAIN (VERBOSE, COSTS OFF)
SELECT properties->>'created', properties->'ip' FROM pdb_nodes WHERE node_id = 961161;
-- the oracle: the same reads with the rewrite off; every value agrees
-- (a typed int64, str and interned key; a nested container as text; a
-- key written as null, which the write dropped, through -> and ->>; a
-- missing key; a boolean; a node whose extra key keeps it a record)
CREATE TEMP TABLE v61x_keys AS
SELECT node_id, properties->>'created' AS c, properties->'created' AS cj,
       properties->>'ip' AS ip, properties->'browser' AS b, properties->>'extra' AS ex,
       properties->'nul' AS nj, properties->>'nul' AS nt, properties->>'missing' AS m,
       properties->>'b' AS bt, properties->>'note' AS note
  FROM pdb_nodes WHERE node_type = 'V61X';
SET plexaridb.node_key_rewrite = off;
SELECT count(*) AS agree
  FROM v61x_keys k
  JOIN pdb_nodes n ON n.node_id = k.node_id
 WHERE (k.c, k.cj, k.ip, k.b, k.ex, k.nj, k.nt, k.m, k.bt, k.note) IS NOT DISTINCT FROM
       (n.properties->>'created', n.properties->'created', n.properties->>'ip',
        n.properties->'browser', n.properties->>'extra', n.properties->'nul',
        n.properties->>'nul', n.properties->>'missing', n.properties->>'b',
        n.properties->>'note');
SET plexaridb.node_key_rewrite = on;
SELECT node_id, c, cj, ip, b, ex, nj, nt, m, bt, note FROM v61x_keys ORDER BY node_id;
-- a query that reads keys alone assembles no container
SET plexaridb.log_node_columns = on;
SET client_min_messages = log;
SELECT node_id, properties->>'ip' AS ip FROM pdb_nodes
 WHERE node_labels @> ARRAY['V61X']::text[] ORDER BY node_id;
SET client_min_messages = notice;
SET plexaridb.log_node_columns = off;
-- a version this transaction wrote is what the key reads
BEGIN;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{ip}', '"9.9.9.9"') WHERE node_id = 961162;
SELECT node_id, properties->>'ip' AS ip, properties->>'created' AS created FROM pdb_nodes WHERE node_id = 961162;
ROLLBACK;
SELECT node_id, properties->>'ip' AS ip FROM pdb_nodes WHERE node_id = 961162;
-- A label scan reads a key per row in index order, and two keys of one
-- row: under a view with no node write the reader remembers the last
-- index and column it resolved, and answers the same as the plain JSONB
-- operators (the rewrite off) and as a fresh search.
CREATE TEMP TABLE v61x_scan AS
SELECT node_id, properties->>'ip' AS ip, properties->>'browser' AS b
  FROM pdb_nodes WHERE node_labels @> ARRAY['V61X']::text[];
SET plexaridb.node_key_rewrite = off;
SELECT count(*) AS scan_agree FROM v61x_scan s JOIN pdb_nodes n ON n.node_id = s.node_id
 WHERE (s.ip, s.b) IS NOT DISTINCT FROM (n.properties->>'ip', n.properties->>'browser');
SET plexaridb.node_key_rewrite = on;
SELECT node_id, ip, b FROM v61x_scan ORDER BY node_id;
DROP TABLE v61x_scan;
-- Once this transaction has written a node, the reader resolves every
-- node afresh, whatever it remembered.
BEGIN;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{ip}', '"8.8.8.8"') WHERE node_id = 961161;
SELECT node_id, properties->>'ip' AS ip, properties->>'browser' AS b FROM pdb_nodes
 WHERE node_labels @> ARRAY['V61X']::text[] ORDER BY node_id;
ROLLBACK;
-- a node that does not exist, and the functions called directly
SELECT pdb_node_key(961199, 'ip') IS NULL AS absent_node, pdb_node_key_text(961161, 'created') AS direct;
SET client_min_messages = warning;
DROP TABLE v61x_keys;
DELETE FROM pdb_nodes WHERE node_type = 'V61X';
DELETE FROM pdb_store_node_columns WHERE node_type = 'V61X';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 17. A fused scan-and-expand probes its anchor by key.  A single-
--     direction hop off a literal {id} anchor is one fused statement; its
--     id arm is resolved from the label's registered hot column as the
--     unfused scan resolves it, so the anchor is a key probe -- without it
--     the arm is `node_id = X OR properties @> {"id":X}` under an IS TRUE
--     label test and the statement scans every node.  V61P, V61PE and the
--     96130x/96140x ids are this section's own; the ids the property
--     carries differ from the node ids, as the real LDBC load's do.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961301, 'V61P', ARRAY['V61P'], '{"id": 7, "name": "seven"}'),
  (961302, 'V61P', ARRAY['V61P'], '{"id": 8, "name": "eight"}'),
  (961303, 'V61P', ARRAY['V61P'], '{"id": 9, "name": "nine"}'),
  (961311, 'V61Q', ARRAY['V61Q'], '{"id": 11}'),
  (961312, 'V61Q', ARRAY['V61Q'], '{"id": 12}'),
  (961313, 'V61Q', ARRAY['V61Q'], '{"id": 13}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (961401, 961301, 961311, 'V61PE'),
  (961402, 961301, 961312, 'V61PE'),
  (961403, 961302, 961313, 'V61PE');
SELECT pdb_store_register_hot_property('id', 'V61P');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- the fused statement names the anchor as one key list, the literal and
-- the resolved ids (no containment arm, no disjunction: the store-backed
-- table's index serves a list, not an OR), and answers what the unfused
-- form answers
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT r->>'m' AS m FROM pdb_cypher('MATCH (n:V61P {id: 7})-[:V61PE]->(m) RETURN id(m) AS m ORDER BY m') r;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
SELECT r->>'m' AS m FROM pdb_cypher('MATCH (n:V61P {id: 7}) WITH n MATCH (n)-[:V61PE]->(m) RETURN id(m) AS m ORDER BY m') r;
SELECT r->>'m' AS m FROM pdb_cypher('MATCH (n:V61P {id: 8})-[:V61PE]->(m) RETURN id(m) AS m') r;
-- a literal equal only to a node id matches nothing: {id: N} is the
-- property, the node id is id(n)
SELECT count(*) AS by_node_id FROM pdb_cypher('MATCH (n:V61P {id: 961301})-[:V61PE]->(m) RETURN id(m) AS m') r;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V61PE';
DELETE FROM pdb_nodes WHERE node_type IN ('V61P', 'V61Q');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V61P';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V61PE';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 18. A literal id anchor through the store's value pairs.  The
--     {id: N} arm of a scan or a fused hop resolves the way any equality
--     on a registered key does: a binary search over the pairs when the
--     type has a registered node index on `id`, one pass over the typed
--     column when it has the column alone -- never a per-backend pairing
--     built over every node, whose size grows with the type and passes
--     palloc's limit on a large graph.  V61T and the 96132x ids are this
--     section's own; the ids the property carries differ from the node ids.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961321, 'V61T', ARRAY['V61T'], '{"id": 70, "name": "seventy"}'),
  (961322, 'V61T', ARRAY['V61T'], '{"id": 80, "name": "eighty"}'),
  (961323, 'V61T', ARRAY['V61T'], '{"id": 80, "name": "eighty too"}');
SELECT pdb_store_register_node_index('V61T', 'id', 'int64');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT r->>'n' AS n FROM pdb_cypher('MATCH (n:V61T {id: 80}) RETURN n.name AS n ORDER BY n') r;
SELECT count(*) AS absent FROM pdb_cypher('MATCH (n:V61T {id: 90}) RETURN n.name AS n') r;
-- After a write of the label in the session the probe still answers,
-- through the statement's view, and its ids include the node just written.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (961324, 'V61T', ARRAY['V61T'], '{"id": 80, "name": "eighty three"}');
SELECT r->>'n' AS n FROM pdb_cypher('MATCH (n:V61T {id: 80}) RETURN n.name AS n ORDER BY n') r;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'V61T';
DELETE FROM pdb_store_node_columns WHERE node_type = 'V61T';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 18b. `WHERE m.id = X` on a hop anchors as `{id: X}` does, from either
--     end.  The fused hop resolves a pushed WHERE equality on a registered
--     key through the pairs, as the plain scan does (pdb_scan_sql[pairs/id]
--     before the hop's SQL), and a fixed chain whose LAST node is named by
--     its id is planned from that node (the explain's ScanNodes is m).
--     Without them the hop would read every node of the first label and
--     filter after.  The predicate stays as the check: nodes written after the
--     build -- a string "7", a 7.0 that equals 7, another 7 -- answer as
--     the heap does, and null names no node.  V502M/V502A and the 9502xx
--     ids are this section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (950201, 'V502M', ARRAY['V502M'], '{"id": 7}'),
  (950202, 'V502M', ARRAY['V502M'], '{"id": 8}'),
  (950211, 'V502A', ARRAY['V502A'], '{"id": 1}'),
  (950212, 'V502A', ARRAY['V502A'], '{"id": 2}'),
  (950213, 'V502A', ARRAY['V502A'], '{"id": 3}'),
  (950214, 'V502A', ARRAY['V502A'], '{"id": 4}'),
  (950215, 'V502A', ARRAY['V502A'], '{"id": 5}');
SELECT count(pdb_create_edge(s, d, 'V502C', '{}'::jsonb)) AS v502_edges
FROM (VALUES (950201, 950211), (950202, 950212)) AS x(s, d);
SELECT pdb_store_register_node_index('V502M', 'id', 'int64');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
CREATE TEMP TABLE v502_q (k int PRIMARY KEY, q text, p jsonb);
INSERT INTO v502_q VALUES
  (1, 'MATCH (m:V502M {id: 7})-[:V502C]->(a:V502A) RETURN a.id AS a', NULL),
  (2, 'MATCH (m:V502M) WHERE m.id = 7 RETURN m.id AS a', NULL),
  (3, 'MATCH (m:V502M)-[:V502C]->(a) WHERE m.id = 7 RETURN a.id AS a', NULL),
  (4, 'MATCH (m:V502M)-[:V502C]->(a) WHERE m.id = $x RETURN a.id AS a', '{"x": 7}'),
  (5, 'MATCH (a:V502A)<-[:V502C]-(m:V502M) WHERE m.id = 7 RETURN a.id AS a', NULL),
  (6, 'MATCH (a:V502A)<-[:V502C]-(m:V502M {id: 7}) RETURN a.id AS a', NULL),
  (7, 'MATCH (a:V502A)<-[:V502C]-(m:V502M) WHERE m.id = $x RETURN a.id AS a', '{"x": null}'),
  (8, 'MATCH (a:V502A)<-[:V502C]-(m:V502M) WHERE m.id = ''7'' RETURN a.id AS a', NULL),
  (9, 'MATCH (a:V502A)<-[:V502C]-(m:V502M) WHERE m.id = 9 RETURN a.id AS a', NULL);
CREATE FUNCTION pg_temp.v502_run() RETURNS TABLE (k int, answer text)
LANGUAGE sql AS $$
    SELECT q.k,
           (SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-')
            FROM pdb_cypher(q.q, q.p) AS r)
    FROM v502_q q ORDER BY q.k
$$;
-- the plans: forms 5 and 6 start from m
SELECT pdb_cypher_explain(q) AS plan FROM v502_q WHERE k IN (3, 5, 6) ORDER BY k;
-- the hop's source is the pairs' ids, written either way round
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT * FROM pdb_cypher('MATCH (m:V502M)-[:V502C]->(a) WHERE m.id = 7 RETURN a.id AS a ORDER BY a');
SELECT * FROM pdb_cypher('MATCH (a:V502A)<-[:V502C]-(m:V502M) WHERE m.id = $x RETURN a.id AS a ORDER BY a', '{"x": 7}');
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
-- written after the build: "7", 7.0 and another 7, each with an author
SELECT count(*) AS written FROM pdb_cypher($$MATCH (a:V502A {id: 3}) CREATE (:V502M {id: '7'})-[:V502C]->(a)$$);
SELECT count(*) AS written FROM pdb_cypher($$MATCH (a:V502A {id: 4}) CREATE (:V502M {id: 7.0})-[:V502C]->(a)$$);
SELECT count(*) AS written FROM pdb_cypher($$MATCH (a:V502A {id: 5}) CREATE (:V502M {id: 7})-[:V502C]->(a)$$);
-- every form, then the same with the probes, the pushdown and the
-- inversion off
CREATE TEMP TABLE v502_def AS SELECT * FROM pg_temp.v502_run();
SELECT * FROM v502_def ORDER BY k;
SET plexaridb.opt_path_inversion = off;
SET plexaridb.scan_hot_id_probe = off;
SET plexaridb.optimizer_predicate_pushdown = off;
SELECT d.k, d.answer AS defaults, f.answer AS fallback
FROM v502_def d JOIN pg_temp.v502_run() f USING (k) WHERE d.answer IS DISTINCT FROM f.answer;
RESET plexaridb.opt_path_inversion;
RESET plexaridb.scan_hot_id_probe;
RESET plexaridb.optimizer_predicate_pushdown;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V502C';
DELETE FROM pdb_nodes WHERE node_type IN ('V502M', 'V502A');
DELETE FROM pdb_store_node_columns WHERE node_type = 'V502M';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 18c. An id lookup in each state of its label.  Nothing registered: the
--     map's id resolves nothing, and the label stays an indexable conjunct
--     (pdb_scan_sql[id/label]), not wrapped in IS TRUE as if the id had
--     named the rows; no index of pdb_nodes answers the id's containment,
--     so without the label the scan would read every node.  A typed column:
--     one pass over it (pdb_hot_id_probe).  A declared index, once a build
--     holds it: the pairs.  SHOW INDEXES lists the declared index only,
--     POPULATING until a build holds it -- a typed column alone is no index.
--     V503N/V503B and the 9503xx ids are this section's own.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (950301, 'V503N', ARRAY['V503N'], '{"id": 1, "k": "one"}'),
  (950302, 'V503N', ARRAY['V503N'], '{"id": 2, "k": "two"}'),
  (950311, 'V503B', ARRAY['V503B'], '{"id": 1}');
SELECT count(pdb_create_edge(950301, 950311, 'V503R', '{}'::jsonb)) AS v503_edges;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
-- nothing registered: the scan, and a hop off it
SELECT * FROM pdb_cypher('MATCH (n:V503N {id: 2}) RETURN n.k AS k');
SELECT * FROM pdb_cypher('MATCH (n:V503N {id: 1})-[:V503R]->(b) RETURN b.id AS b');
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
SELECT count(*) AS listed FROM pdb_cypher('SHOW INDEXES') r WHERE r->'labelsOrTypes' = '["V503N"]';
-- a typed column: one pass over it, and still no index
SET client_min_messages = warning;
SELECT pdb_store_register_node_column('V503N', 'id', 'int64');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT * FROM pdb_cypher('MATCH (n:V503N {id: 2}) RETURN n.k AS k');
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
SELECT count(*) AS listed FROM pdb_cypher('SHOW INDEXES') r WHERE r->'labelsOrTypes' = '["V503N"]';
-- a declared index: POPULATING until a build holds it, then the pairs
SELECT * FROM pdb_cypher('CREATE INDEX v503_id FOR (n:V503N) ON (n.id)');
SELECT r->>'name' AS name, r->>'type' AS type, r->>'state' AS state
  FROM pdb_cypher('SHOW INDEXES') r WHERE r->'labelsOrTypes' = '["V503N"]';
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT r->>'name' AS name, r->>'state' AS state
  FROM pdb_cypher('SHOW INDEXES') r WHERE r->'labelsOrTypes' = '["V503N"]';
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT * FROM pdb_cypher('MATCH (n:V503N {id: 2}) RETURN n.k AS k');
SET client_min_messages = notice;
SET plexaridb.log_expand_sql = off;
SET client_min_messages = warning;
SELECT * FROM pdb_cypher('DROP INDEX v503_id');
DELETE FROM pdb_edges WHERE edge_type = 'V503R';
DELETE FROM pdb_nodes WHERE node_type IN ('V503N', 'V503B');
DELETE FROM pdb_store_node_columns WHERE node_type = 'V503N';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 19. A node's container holds only what its typed columns do not.
--     A record holding a node's WHOLE container beside its columns would
--     store every column's value twice -- for LDBC every Post and Comment
--     (content is no column) would keep id, creationDate, locationIP,
--     browserUsed, length and language in both.  The record is
--     the remainder: the pairs the node's clean columns do not hold.  The
--     reader merges the columns back in, so a whole-row read, a single
--     key and a Cypher property are the heap's, byte for byte; a typed key
--     still answers from its column, the rest from the remainder.  V61R
--     and the 96140x ids are this section's own.
SET client_min_messages = warning;
CREATE TEMP TABLE v61r_heap (node_id bigint, properties jsonb);
INSERT INTO v61r_heap VALUES
  (961401, jsonb_build_object('created', 1278434544643, 'ip', repeat('1', 200), 'browser', 'Chrome', 'name', repeat('n', 200))),
  (961402, jsonb_build_object('created', 1278434544644, 'ip', repeat('2', 200), 'browser', 'Firefox', 'name', repeat('m', 200), 'content', 'hello')),
  (961403, jsonb_build_object('created', 1278434544645, 'ip', repeat('3', 200), 'browser', 'Chrome', 'name', repeat('o', 200), 'tags', '["a", {"b": [1, 2.50]}]'::jsonb)),
  (961404, jsonb_build_object('created', NULL, 'name', repeat('p', 200), 'note', 'created is null, ip and browser absent')),
  (961405, jsonb_build_object('created', 'not a number', 'ip', repeat('5', 200), 'browser', 'Chrome', 'name', repeat('q', 200), 'x', 1));
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT node_id, 'V61R', ARRAY['V61R'], properties FROM v61r_heap;
SELECT pdb_store_register_node_column('V61R', 'created', 'int64');
SELECT pdb_store_register_node_column('V61R', 'ip', 'str');
SELECT pdb_store_register_node_column('V61R', 'browser', 'interned');
SELECT pdb_store_register_node_column('V61R', 'name', 'str');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- one covered node; four records, together far smaller than the four whole
-- containers (each carries ~400 bytes of typed strings the columns hold)
SELECT (regexp_match(pdb_graph_store_info(), 'node_covered=(\d+)'))[1]::int AS v61r_covered,
       (regexp_match(pdb_graph_store_info(), 'node_payload=(\d+)'))[1]::int AS v61r_records,
       (regexp_match(pdb_graph_store_info(), 'node_payload_bytes=(\d+)'))[1]::int < 4 * 300 AS v61r_records_are_remainders;
-- whole rows: the store's container is the heap's, byte for byte, less the
-- top-level nulls every write drops (961404's created)
SELECT h.node_id,
       pdb_node_props_read(h.node_id) IS NOT DISTINCT FROM pdb_props_drop_nulls(h.properties) AS props_read_matches,
       n.properties IS NOT DISTINCT FROM pdb_props_drop_nulls(h.properties) AS row_matches,
       n.properties::text = pdb_props_drop_nulls(h.properties)::text AS text_matches
  FROM v61r_heap h JOIN pdb_nodes n USING (node_id) ORDER BY 1;
-- single keys: a typed key (from its column), a typed key the column holds
-- as null (961404's created: the remainder says null), typed keys absent
-- from the node (961404's ip and browser: absent), an untyped key (from
-- the remainder), a nested untyped value, and a typed key whose value the
-- column cannot hold (961405's created: the remainder's)
SELECT h.node_id,
       pdb_node_key_text(h.node_id, 'created') IS NOT DISTINCT FROM (h.properties ->> 'created') AS created_ok,
       pdb_node_key_text(h.node_id, 'ip') IS NOT DISTINCT FROM (h.properties ->> 'ip') AS ip_ok,
       pdb_node_key_text(h.node_id, 'browser') IS NOT DISTINCT FROM (h.properties ->> 'browser') AS browser_ok,
       pdb_node_key_text(h.node_id, 'content') IS NOT DISTINCT FROM (h.properties ->> 'content') AS content_ok,
       pdb_node_key(h.node_id, 'tags') IS NOT DISTINCT FROM (h.properties -> 'tags') AS tags_ok,
       pdb_node_key(h.node_id, 'ip') IS NOT DISTINCT FROM (h.properties -> 'ip') AS ip_jsonb_ok
  FROM v61r_heap h ORDER BY 1;
-- Cypher property accesses, typed and untyped, against the heap
SELECT r->>'id' AS id, r->>'created' AS created, r->>'ip' AS ip, r->>'content' AS content, r->>'tags' AS tags,
       (SELECT (h.properties->>'created') IS NOT DISTINCT FROM (r->>'created')
           AND (h.properties->>'ip') IS NOT DISTINCT FROM (r->>'ip')
           AND (h.properties->>'content') IS NOT DISTINCT FROM (r->>'content')
           AND (h.properties->>'tags') IS NOT DISTINCT FROM (r->>'tags')
          FROM v61r_heap h WHERE h.node_id = (r->>'id')::bigint) AS matches_heap
  FROM pdb_cypher('MATCH (n:V61R) RETURN id(n) AS id, n.created AS created, n.ip AS ip, n.content AS content, n.tags AS tags ORDER BY id') r;
-- a predicate on a typed key and on an untyped key both find their nodes
SELECT r->>'id' AS id FROM pdb_cypher('MATCH (n:V61R) WHERE n.created = 1278434544644 RETURN id(n) AS id') r;
SELECT r->>'id' AS id FROM pdb_cypher('MATCH (n:V61R) WHERE n.content = ''hello'' RETURN id(n) AS id') r;
SELECT r->>'id' AS id FROM pdb_cypher('MATCH (n:V61R) WHERE n.ip IS NULL RETURN id(n) AS id ORDER BY id') r;
SELECT r->>'id' AS id FROM pdb_cypher('MATCH (n:V61R) WHERE n.created IS NULL RETURN id(n) AS id ORDER BY id') r;
-- a version written over a remainder node carries the whole row, and the
-- next rebuild splits it again
SELECT pdb_node_props_write(961402, '{"created": 1278434544644, "ip": "9.9.9.9", "browser": "Lynx", "name": "v2", "content": "edited"}'::jsonb);
SELECT pdb_node_props_read(961402) AS version_over_remainder;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT pdb_node_props_read(961402) AS carried_by_rebuild,
       pdb_node_key_text(961402, 'content') AS content_after, pdb_node_key_text(961402, 'ip') AS ip_after;
-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'V61R';
DELETE FROM pdb_store_node_columns WHERE node_type = 'V61R';
DROP TABLE v61r_heap;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- 20. A store-sourced build carries an unchanged node's columns and record
--     from the old base.  Re-deriving them would form every base node's
--     container (the remainder merged over the columns), capture its
--     typed columns from it again, and read it once more in the payload
--     plan to split the same remainder off -- most of a large rebuild,
--     for nodes the prefix never touched.  A node the prefix did
--     not touch, of a type whose registered columns are the old base's
--     (same keys and kinds, clean there, none dropped), has its column
--     values copied by index and its record pointed at in the old base;
--     the prefix's nodes, and every node of a type whose registry changed,
--     take the full path.  The instrument is build_nodes_carried /
--     build_nodes_derived in pdb_graph_store_info(); the proof is the
--     heap's rows, keys and Cypher answers across the builds.  V62C and
--     the 96150x ids are this section's own.
SET client_min_messages = warning;
CREATE TEMP TABLE v62c_heap (node_id bigint, properties jsonb);
INSERT INTO v62c_heap VALUES
  (961501, jsonb_build_object('created', 1278434544643, 'ip', repeat('1', 40), 'browser', 'Chrome', 'name', 'a', 'content', 'one')),
  (961502, jsonb_build_object('created', 1278434544644, 'ip', repeat('2', 40), 'browser', 'Firefox', 'name', 'b')),
  (961503, jsonb_build_object('created', 1278434544645, 'ip', repeat('3', 40), 'browser', 'Chrome', 'name', 'c', 'tags', '["a", {"b": [1, 2.50]}]'::jsonb)),
  (961504, jsonb_build_object('created', NULL, 'name', 'd', 'note', 'created is null, ip and browser absent')),
  (961505, jsonb_build_object('created', 1278434544646, 'ip', repeat('5', 40), 'browser', 'Chrome', 'name', 'e'));
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT node_id, 'V62C', ARRAY['V62C'], properties FROM v62c_heap;
-- a second type with no columns at all: its records carry too
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (961511, 'V62D', ARRAY['V62D'], '{"k": "v", "n": 1}'), (961512, 'V62D', ARRAY['V62D'], '{"k": "w"}');
SELECT pdb_store_register_node_column('V62C', 'created', 'int64');
SELECT pdb_store_register_node_column('V62C', 'ip', 'str');
SELECT pdb_store_register_node_column('V62C', 'browser', 'interned');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
-- the empty-prefix rebuild carries every node of the base
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT (regexp_match(pdb_graph_store_info(), 'nodes=(\d+)'))[1]::int
     = (regexp_match(pdb_graph_store_info(), 'build_nodes_carried=(\d+)'))[1]::int AS v62c_all_carried,
       (regexp_match(pdb_graph_store_info(), 'build_nodes_derived=(-?\d+)'))[1]::int AS v62c_derived;
-- the rows, keys and Cypher reads are the heap's
SELECT h.node_id,
       pdb_node_props_read(h.node_id) IS NOT DISTINCT FROM h.properties AS props_read_matches,
       n.properties IS NOT DISTINCT FROM h.properties AS row_matches,
       pdb_node_key_text(h.node_id, 'created') IS NOT DISTINCT FROM (h.properties ->> 'created') AS created_ok,
       pdb_node_key_text(h.node_id, 'ip') IS NOT DISTINCT FROM (h.properties ->> 'ip') AS ip_ok,
       pdb_node_key_text(h.node_id, 'browser') IS NOT DISTINCT FROM (h.properties ->> 'browser') AS browser_ok,
       pdb_node_key(h.node_id, 'tags') IS NOT DISTINCT FROM (h.properties -> 'tags') AS tags_ok
  FROM v62c_heap h JOIN pdb_nodes n USING (node_id) ORDER BY 1;
SELECT r->>'id' AS id, r->>'browser' AS browser, r->>'content' AS content
  FROM pdb_cypher('MATCH (n:V62C) WHERE n.browser = ''Chrome'' RETURN id(n) AS id, n.browser AS browser, n.content AS content ORDER BY id') r;
SELECT pdb_node_props_read(961511) AS v62d_record, pdb_node_key_text(961512, 'k') AS v62d_key;
-- a prefix: a version over one node (a browser the dictionary did not
-- hold, a key the columns do not), a new node, a deleted node; the
-- rebuild derives the two the prefix wrote and carries the rest
SELECT pdb_node_props_write(961502, '{"created": 1278434544644, "ip": "9.9.9.9", "browser": "Lynx", "name": "b2", "content": "edited"}'::jsonb);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (961506, 'V62C', ARRAY['V62C'], '{"created": 1278434544647, "ip": "6.6.6.6", "browser": "Opera", "name": "f"}');
DELETE FROM pdb_nodes WHERE node_id = 961505;
UPDATE v62c_heap SET properties = '{"created": 1278434544644, "ip": "9.9.9.9", "browser": "Lynx", "name": "b2", "content": "edited"}'::jsonb WHERE node_id = 961502;
INSERT INTO v62c_heap VALUES (961506, '{"created": 1278434544647, "ip": "6.6.6.6", "browser": "Opera", "name": "f"}'::jsonb);
DELETE FROM v62c_heap WHERE node_id = 961505;
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT (regexp_match(pdb_graph_store_info(), 'nodes=(\d+)'))[1]::int
     - (regexp_match(pdb_graph_store_info(), 'build_nodes_carried=(\d+)'))[1]::int AS v62c_not_carried,
       (regexp_match(pdb_graph_store_info(), 'build_nodes_derived=(-?\d+)'))[1]::int AS v62c_derived_after_prefix;
SELECT h.node_id,
       pdb_node_props_read(h.node_id) IS NOT DISTINCT FROM h.properties AS props_read_matches,
       n.properties IS NOT DISTINCT FROM h.properties AS row_matches,
       pdb_node_key_text(h.node_id, 'browser') IS NOT DISTINCT FROM (h.properties ->> 'browser') AS browser_ok,
       pdb_node_key_text(h.node_id, 'content') IS NOT DISTINCT FROM (h.properties ->> 'content') AS content_ok
  FROM v62c_heap h JOIN pdb_nodes n USING (node_id) ORDER BY 1;
SELECT count(*) AS v62c_deleted_gone FROM pdb_nodes WHERE node_id = 961505;
SELECT r->>'id' AS id, r->>'browser' AS browser
  FROM pdb_cypher('MATCH (n:V62C) WHERE n.browser IN [''Lynx'', ''Opera'', ''Firefox''] RETURN id(n) AS id, n.browser AS browser ORDER BY id') r;
-- a registry change: a new column on the type sends its nodes down the
-- full path (the container is needed to capture it); the other type
-- still carries
SELECT pdb_store_register_node_column('V62C', 'name', 'str');
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT (regexp_match(pdb_graph_store_info(), 'build_nodes_derived=(-?\d+)'))[1]::int AS v62c_derived_after_registry;
SELECT h.node_id, n.properties IS NOT DISTINCT FROM h.properties AS row_matches,
       pdb_node_key_text(h.node_id, 'name') IS NOT DISTINCT FROM (h.properties ->> 'name') AS name_ok
  FROM v62c_heap h JOIN pdb_nodes n USING (node_id) ORDER BY 1;
-- and the rebuild after it carries again, the new column included
SET client_min_messages = warning;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;
SELECT (regexp_match(pdb_graph_store_info(), 'build_nodes_derived=(-?\d+)'))[1]::int AS v62c_derived_again;
SELECT h.node_id, n.properties IS NOT DISTINCT FROM h.properties AS row_matches,
       pdb_node_key_text(h.node_id, 'name') IS NOT DISTINCT FROM (h.properties ->> 'name') AS name_ok
  FROM v62c_heap h JOIN pdb_nodes n USING (node_id) ORDER BY 1;
-- Cleanup, scoped.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type IN ('V62C', 'V62D');
DELETE FROM pdb_store_node_columns WHERE node_type = 'V62C';
DROP TABLE v62c_heap;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- ============================================================================
-- A node write that changed nothing does not bump the node epoch.  A bump
-- of `pdb_store_node_epoch.live` by a DELETE that matched no row would
-- mark the base's node set stale until the next rebuild, and the paths
-- that rest on it, such as the columns and the label index, would refuse.
-- The node-DML statement triggers read
-- their transition tables and mark the transaction only for a row
-- inserted, deleted, or changed in id, type or labels; a real change
-- still bumps once per committing transaction, a marking subtransaction
-- that rolled back still bumps (stale is never wrong).  The instruments
-- are `live = built` and the anchor probe's counter.  W210P/W210Q and
-- 9950xx are this section's own.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W210P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 995000 + g, 'W210P', ARRAY['W210P'], jsonb_build_object('id', 995000 + g, 'k', g) FROM generate_series(1, 6) g;
SELECT pdb_store_register_hot_property('id', 'W210P');
SELECT public.test_store_build() IS NOT NULL AS w210_built;
SET plexaridb.expand_csr_topology = on;
SELECT live = built AS w210_fresh_0 FROM pdb_store_node_epoch;
SELECT pdb_hot_id_probe_hits() AS w210_h0 \gset
SELECT pdb_cypher('MATCH (n:W210P {id: 995003}) RETURN n.k AS k') AS w210_probe_0;
SELECT pdb_hot_id_probe_hits() - :w210_h0 AS w210_probe_hits_1;
-- (1) a DELETE that matches no row
DELETE FROM pdb_nodes WHERE node_id IN (995901, 995902);
SELECT live = built AS w210_fresh_after_noop_delete FROM pdb_store_node_epoch;
-- (2) an UPDATE that sets the type and labels to themselves
UPDATE pdb_nodes SET node_type = node_type, node_labels = node_labels WHERE node_type = 'W210P';
SELECT live = built AS w210_fresh_after_noop_update FROM pdb_store_node_epoch;
-- (3) a write to a property no column covers, and an UPDATE matching no row
UPDATE pdb_nodes SET properties = properties || '{"note": "x"}' WHERE node_id = 995002;
UPDATE pdb_nodes SET node_labels = ARRAY['W210P', 'W210X'] WHERE node_id = 995903;
SELECT live = built AS w210_fresh_after_uncovered_and_missing FROM pdb_store_node_epoch;
-- the probe still serves, the answer unchanged: the rows the no-op
-- statements rewrote are touched nodes, and a touched node joins a
-- value probe's answer only when its key under the view equals the
-- value (dropping the property arm for a resolved probe would return
-- every touched node of the label for any id)
SELECT pdb_cypher('MATCH (n:W210P {id: 995003}) RETURN n.k AS k') AS w210_probe_1;
SELECT pdb_cypher('MATCH (n:W210P {id: 995002}) RETURN n.k AS k, n.note AS note') AS w210_probe_touched;
SELECT pdb_cypher('MATCH (n:W210P {id: 995999}) RETURN count(*) AS c') AS w210_probe_absent;
SELECT pdb_hot_id_probe_hits() - :w210_h0 AS w210_probe_hits_4;
-- a real change of each kind bumps once per committing transaction
UPDATE pdb_nodes SET node_labels = ARRAY['W210P', 'W210X'] WHERE node_id = 995004;
SELECT live - built AS w210_delta_after_label_change FROM pdb_store_node_epoch;
SELECT public.test_store_build() IS NOT NULL AS w210_rebuilt_1;
UPDATE pdb_nodes SET node_type = 'W210Q', node_labels = ARRAY['W210Q'] WHERE node_id = 995005;
SELECT live - built AS w210_delta_after_type_change FROM pdb_store_node_epoch;
SELECT public.test_store_build() IS NOT NULL AS w210_rebuilt_2;
DELETE FROM pdb_nodes WHERE node_id = 995004;
SELECT live - built AS w210_delta_after_delete FROM pdb_store_node_epoch;
SELECT public.test_store_build() IS NOT NULL AS w210_rebuilt_3;
-- a marking subtransaction that rolled back still bumps at commit
BEGIN;
SAVEPOINT w210_sp;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (995010, 'W210P', ARRAY['W210P'], '{"id": 995010}');
ROLLBACK TO SAVEPOINT w210_sp;
COMMIT;
SELECT live - built AS w210_delta_after_rolled_back_mark FROM pdb_store_node_epoch;
-- With the epoch stale the probe still serves, through the statement's
-- view, and the answer is unchanged (its counter goes from four to five).
SELECT pdb_cypher('MATCH (n:W210P {id: 995003}) RETURN n.k AS k') AS w210_probe_stale;
SELECT pdb_hot_id_probe_hits() - :w210_h0 AS w210_probe_hits_still_4;
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type IN ('W210P', 'W210Q');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W210P';
SELECT public.test_store_build() IS NOT NULL AS w210_cleanup_rebuild;
RESET plexaridb.expand_csr_topology;

-- ============================================================================
-- A carried node's pass reads the old base's arrays by index instead of
-- forming its row.  Forming a heap row per carried node in a
-- store-sourced rebuild (the type name as text, a labels array, the
-- timestamps, an empty container) and reading it back through heap_getattr
-- costs time in proportion to every node the rebuild carries unchanged.
-- A carried node hands the pass its old
-- index, type id, membership, timestamps and label exception straight
-- from the old base's arrays; the type is interned once per old type,
-- the old index comes from a cursor walked beside the build's sorted id
-- set.  The proof is every value the row carried, read back through the
-- store after an empty-prefix rebuild: a node outside the default graph,
-- one with explicit timestamps, one with labels beyond its type (the
-- label index and the count store agreeing with a heap copy), and the
-- registered column served.  W204N/W204X, w204_graph and 9970xx are this
-- section's own.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W204N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, created_at, updated_at)
SELECT 997000 + g, 'W204N', ARRAY['W204N'], jsonb_build_object('id', 997000 + g, 'k', g),
       '2020-01-01 00:00:00'::timestamp + (g || ' hours')::interval,
       '2021-06-01 12:00:00'::timestamp + (g || ' minutes')::interval
FROM generate_series(1, 5) g;
-- labels beyond the type, and a node in a named graph only
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, created_at, updated_at) VALUES
  (997006, 'W204N', ARRAY['W204N', 'W204X'], '{"id": 997006, "k": 6}', '2020-02-02 02:00:00', '2021-07-07 07:00:00'),
  (997007, 'W204N', ARRAY['W204X', 'W204N'], '{"id": 997007, "k": 7}', '2020-03-03 03:00:00', '2021-08-08 08:00:00');
SELECT pdb_create_graph('w204_graph') IS NOT NULL AS w204_graph_made;
SELECT pdb_create_node_in_graph(997008, 'W204N', '{"id": 997008, "k": 8}'::jsonb, 'w204_graph') IS NOT NULL AS w204_named_node;
SELECT pdb_store_register_hot_property('k', 'W204N');
-- the first build derives every node from its row; the copy is the heap's truth
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
CREATE TEMP TABLE w204_before AS
SELECT node_id, node_type, node_labels, properties, graph_id, in_default, created_at, updated_at
FROM pdb_nodes WHERE node_type = 'W204N';
SELECT count(*) AS w204_rows, count(*) FILTER (WHERE NOT in_default) AS w204_named, count(*) FILTER (WHERE created_at IS NOT NULL) AS w204_timed FROM w204_before;
-- the second build carries every node, none of them as a row
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT (regexp_match(pdb_graph_store_info(), 'build_nodes_carried=(\d+)'))[1]::int AS w204_all_carried,
       (regexp_match(pdb_graph_store_info(), 'build_nodes_derived=(\d+)'))[1]::int AS w204_none_derived;
CREATE TEMP TABLE w204_after AS
SELECT node_id, node_type, node_labels, properties, graph_id, in_default, created_at, updated_at
FROM pdb_nodes WHERE node_type = 'W204N';
SELECT count(*) AS w204_rows_differ FROM ((SELECT * FROM w204_before EXCEPT SELECT * FROM w204_after) UNION ALL (SELECT * FROM w204_after EXCEPT SELECT * FROM w204_before)) q;
-- the label index and the count store agree with the heap copy
SELECT array_agg(n ORDER BY n) AS w204_label_index FROM pdb_label_nodes('W204X') AS n;
SELECT (SELECT count(*) FROM w204_before WHERE node_labels @> ARRAY['W204N'] AND in_default) AS w204_heap_count,
       pdb_cypher('MATCH (n:W204N) RETURN count(n) AS c') AS w204_cypher_count;
SELECT pdb_cypher('MATCH (n:W204N) WHERE n.k >= 6 RETURN n.id AS id ORDER BY id') AS w204_column_read;
SELECT node_id, created_at, updated_at, graph_id, in_default, node_labels FROM pdb_nodes WHERE node_id IN (997001, 997006, 997007) ORDER BY node_id;
SELECT node_id, graph_id, in_default, node_labels FROM pdb_nodes WHERE node_id = 997008;
-- a third build, still all carried, the same again
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT count(*) AS w204_rows_differ_again FROM ((SELECT * FROM w204_before EXCEPT SELECT node_id, node_type, node_labels, properties, graph_id, in_default, created_at, updated_at FROM pdb_nodes WHERE node_type = 'W204N') UNION ALL (SELECT node_id, node_type, node_labels, properties, graph_id, in_default, created_at, updated_at FROM pdb_nodes WHERE node_type = 'W204N' EXCEPT SELECT * FROM w204_before)) q;
-- Cleanup (scoped)
DROP TABLE w204_before; DROP TABLE w204_after;
SELECT pdb_purge_node(997008) IS NOT NULL AS w204_purged;
DELETE FROM pdb_nodes WHERE node_type = 'W204N';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W204N';
SELECT pdb_drop_graph('w204_graph') IS NOT NULL AS w204_graph_dropped;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET client_min_messages = notice;

-- ============================================================================
-- A stale node epoch turns off only what it guards.  One committed node
-- write bumps the node epoch; if every path served from the store refused
-- until the next rebuild, an anchored read would become a scan of every
-- node.  The id anchor answers under any epoch through the statement's
-- view (an untouched node's value is the base's, a touched node's is its
-- current record's; the probe declines on its own once the touched set
-- passes its limit).  The chain traversal written in C (native chain)
-- checks only the edges, carries the view's touched set, and hands the
-- query to the general executor at the first touched node it reaches.
-- The property ids here are not the node ids, so the {id: X} arm that
-- compares node ids answers nothing and the probe is what is measured.
-- W211P/W211Q/W211C/W211M/W211T, W211K/W211HC/W211RO/W211HT and 9980xx
-- are this section's own.
-- ============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W211K', 'W211HC', 'W211RO', 'W211HT');
DELETE FROM pdb_nodes WHERE node_type IN ('W211P', 'W211Q', 'W211C', 'W211M', 'W211T');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 998000 + g, 'W211P', ARRAY['W211P'], jsonb_build_object('id', 1998000 + g, 'k', g) FROM generate_series(1, 6) g;
SELECT pdb_store_register_hot_property('id', 'W211P');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET plexaridb.expand_csr_topology = on;
SELECT pdb_hot_id_probe_hits() AS w211_h0 \gset
SELECT pdb_cypher('MATCH (n:W211P {id: 1998003}) RETURN n.k AS k') AS w211_fresh;
-- a committed insert: the node epoch is stale from here, the probe serves
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (998007, 'W211P', ARRAY['W211P'], '{"id": 1998007, "k": 7}');
SELECT live = built AS w211_fresh_after_insert FROM pdb_store_node_epoch;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998003}) RETURN n.k AS k') AS w211_old_node;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998007}) RETURN n.k AS k') AS w211_new_node;
SELECT pdb_hot_id_probe_hits() - :w211_h0 AS w211_probe_hits_3;
-- a purge, a relabel and a covered write, each committed: the view answers
SELECT pdb_purge_node(998002) IS NOT NULL AS w211_purged;
UPDATE pdb_nodes SET node_type = 'W211Q', node_labels = ARRAY['W211Q'] WHERE node_id = 998004;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{id}', '1998099') WHERE node_id = 998005;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998002}) RETURN count(*) AS c') AS w211_purged_gone;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998004}) RETURN count(*) AS c') AS w211_relabelled_gone;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998005}) RETURN count(*) AS c') AS w211_old_key_gone;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998099}) RETURN n.k AS k') AS w211_new_key_found;
SELECT pdb_hot_id_probe_hits() - :w211_h0 AS w211_probe_hits_7;
-- With the probe switched off the scan answers the same.
SET plexaridb.scan_hot_id_probe = off;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998099}) RETURN n.k AS k') AS w211_new_key_rows;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998007}) RETURN n.k AS k') AS w211_new_node_rows;
SELECT pdb_cypher('MATCH (n:W211P {id: 1998004}) RETURN count(*) AS c') AS w211_relabelled_rows;
RESET plexaridb.scan_hot_id_probe;
-- The C chain traversal under a stale node epoch serves while no node it
-- reaches is touched; a relabel or a write to a covered property on the
-- chain makes it hand the query on, and the answer is unchanged.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 998100 + g, 'W211C', ARRAY['W211C'], jsonb_build_object('id', 998100 + g, 'creationDate', 1000 + g * 10) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 998200 + g, 'W211M', ARRAY['W211M'], jsonb_build_object('id', 998200 + g) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 998300 + g, 'W211T', ARRAY['W211T'], jsonb_build_object('id', 998300 + g) FROM generate_series(1, 4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (998501, 998001, 998003, 'W211K'), (998502, 998001, 998006, 'W211K');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) SELECT 998600 + g, 998100 + g, CASE WHEN g <= 3 THEN 998003 ELSE 998006 END, 'W211HC' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) SELECT 998700 + g, 998100 + g, 998200 + g, 'W211RO' FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) SELECT 998800 + g, 998200 + g, 998300 + 1 + (g - 1) % 4, 'W211HT' FROM generate_series(1, 6) g;
SELECT pdb_store_register_hot_property('id', 'W211T');
SELECT pdb_store_register_hot_property('creationDate', 'W211C');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET plexaridb.exec_native_chain = on;
SELECT pdb_native_chain_hits() AS w211_n0 \gset
SELECT pdb_cypher('MATCH (:W211P {id: 1998001})-[:W211K]->(f:W211P)<-[:W211HC]-(c:W211C)-[:W211RO]->(:W211M)-[:W211HT]->(tag:W211T) WHERE tag.id IN [998301, 998303] RETURN f.k AS fk, count(DISTINCT c) AS n ORDER BY fk') AS w211_chain_fresh;
SELECT pdb_native_chain_hits() - :w211_n0 AS w211_chain_hits_1;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (998008, 'W211P', ARRAY['W211P'], '{"id": 1998008, "k": 8}');
SELECT live = built AS w211_fresh_after_second_insert FROM pdb_store_node_epoch;
SELECT pdb_cypher('MATCH (:W211P {id: 1998001})-[:W211K]->(f:W211P)<-[:W211HC]-(c:W211C)-[:W211RO]->(:W211M)-[:W211HT]->(tag:W211T) WHERE tag.id IN [998301, 998303] RETURN f.k AS fk, count(DISTINCT c) AS n ORDER BY fk') AS w211_chain_stale_epoch;
SELECT pdb_native_chain_hits() - :w211_n0 AS w211_chain_hits_2;
UPDATE pdb_nodes SET node_labels = ARRAY['W211C', 'W211X'] WHERE node_id = 998103;
SELECT pdb_cypher('MATCH (:W211P {id: 1998001})-[:W211K]->(f:W211P)<-[:W211HC]-(c:W211C)-[:W211RO]->(:W211M)-[:W211HT]->(tag:W211T) WHERE tag.id IN [998301, 998303] RETURN f.k AS fk, count(DISTINCT c) AS n ORDER BY fk') AS w211_chain_touched;
SELECT pdb_native_chain_hits() - :w211_n0 AS w211_chain_hits_still_2;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{id}', '998399') WHERE node_id = 998301;
SELECT pdb_cypher('MATCH (:W211P {id: 1998001})-[:W211K]->(f:W211P)<-[:W211HC]-(c:W211C)-[:W211RO]->(:W211M)-[:W211HT]->(tag:W211T) WHERE tag.id IN [998399, 998303] RETURN f.k AS fk, count(DISTINCT c) AS n ORDER BY fk') AS w211_chain_covered_write;
SELECT pdb_native_chain_hits() - :w211_n0 AS w211_chain_hits_still_2b;
SET plexaridb.exec_native_chain = off;
SELECT pdb_cypher('MATCH (:W211P {id: 1998001})-[:W211K]->(f:W211P)<-[:W211HC]-(c:W211C)-[:W211RO]->(:W211M)-[:W211HT]->(tag:W211T) WHERE tag.id IN [998399, 998303] RETURN f.k AS fk, count(DISTINCT c) AS n ORDER BY fk') AS w211_chain_rows;
RESET plexaridb.exec_native_chain;
-- The top-k primitive under the stale epochs serves, and a touched node
-- it reaches has its key read from its current record (the W211C node
-- written last moves to the front).
SELECT pdb_csr_topk_hits() AS w211_t0 \gset
SELECT pdb_cypher('MATCH (p:W211P {id: 1998001})-[:W211K]->(f:W211P) MATCH (f)<-[:W211HC]-(c) RETURN c.id AS id, c.creationDate AS cd ORDER BY cd DESC LIMIT 3') AS w211_topk_stale;
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{creationDate}', '2000') WHERE node_id = 998104;
SELECT pdb_cypher('MATCH (p:W211P {id: 1998001})-[:W211K]->(f:W211P) MATCH (f)<-[:W211HC]-(c) RETURN c.id AS id, c.creationDate AS cd ORDER BY cd DESC LIMIT 3') AS w211_topk_touched;
-- A touched node whose key became null sorts first descending (Cypher
-- orders null after every value, and DESC reverses it): every LIMIT shows
-- it ahead of the values
UPDATE pdb_nodes SET properties = properties - 'creationDate' WHERE node_id = 998102;
SELECT pdb_cypher('MATCH (p:W211P {id: 1998001})-[:W211K]->(f:W211P) MATCH (f)<-[:W211HC]-(c) RETURN c.id AS id, c.creationDate AS cd ORDER BY cd DESC LIMIT 3') AS w211_topk_null_first;
SELECT pdb_cypher('MATCH (p:W211P {id: 1998001})-[:W211K]->(f:W211P) MATCH (f)<-[:W211HC]-(c) RETURN c.id AS id, c.creationDate AS cd ORDER BY cd DESC LIMIT 6') AS w211_topk_null_first_6;
SELECT pdb_csr_topk_hits() - :w211_t0 AS w211_topk_hits_4;
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (p:W211P {id: 1998001})-[:W211K]->(f:W211P) MATCH (f)<-[:W211HC]-(c) RETURN c.id AS id, c.creationDate AS cd ORDER BY cd DESC LIMIT 6') AS w211_topk_rows;
SET plexaridb.expand_csr_topology = on;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W211K', 'W211HC', 'W211RO', 'W211HT');
DELETE FROM pdb_nodes WHERE node_type IN ('W211P', 'W211Q', 'W211C', 'W211M', 'W211T');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W211P', 'W211T', 'W211C');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
RESET plexaridb.expand_csr_topology;
SET client_min_messages = notice;

-- The store builds a node's object from its typed columns in jsonb's
-- key order as it reads them (by length, then bytes), with no second sort
-- of the pairs.  Columns registered out of that order -- zz, mmm, a, bb --
-- read back as the inserted object: equal to it, the same text (which
-- prints the stored key order), and each key found by its lookup (a binary
-- search over that order).  9247801 has every key in a column (the
-- columns assemble it whole); 9247802 has two more in no column, q and a
-- nested nest (the columns merged with the record's remainder in one pass
-- over the two, in key order).  W247N and 92478xx are this
-- section's own.
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W247N';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W247N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9247801, 'W247N', ARRAY['W247N'], '{"zz": 26, "mmm": 13, "a": "x", "bb": "yy"}'),
    (9247802, 'W247N', ARRAY['W247N'], '{"zz": 2, "mmm": 3, "a": "p", "bb": "qq", "q": "rest", "nest": {"k": [1, 2]}}');
SELECT pdb_store_register_hot_property('zz', 'W247N');
SELECT pdb_store_register_hot_property('mmm', 'W247N');
SELECT pdb_store_register_hot_property('a', 'W247N');
SELECT pdb_store_register_hot_property('bb', 'W247N');
SELECT public.test_store_build() IS NOT NULL AS w247_built;
RESET client_min_messages;
SELECT node_id, properties::text AS props,
       properties = CASE node_id
           WHEN 9247801 THEN '{"zz": 26, "mmm": 13, "a": "x", "bb": "yy"}'::jsonb
           ELSE '{"zz": 2, "mmm": 3, "a": "p", "bb": "qq", "q": "rest", "nest": {"k": [1, 2]}}'::jsonb END AS w247_same,
       properties->'a' AS a, properties->'bb' AS bb, properties->'zz' AS zz,
       properties->'mmm' AS mmm, properties->'q' AS q, properties->'nest' AS nest
  FROM pdb_nodes WHERE node_type = 'W247N' ORDER BY node_id;
-- the same read through Cypher
SELECT r FROM pdb_cypher($Q$MATCH (n:W247N) RETURN n.zz AS zz, n.a AS a, n.mmm AS mmm, n.bb AS bb, n.q AS q, n.nest AS nest ORDER BY zz$Q$) AS r;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W247N';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W247N';
SELECT public.test_store_build() IS NOT NULL AS w247_cleanup_rebuild;
SET client_min_messages = notice;

-- ============================================================================
-- {id: N} is the PROPERTY id; id(n) is the node id.  The W351 node ids run
-- 9351001..9351008 and their id properties the other way, 9351008 down to
-- 9351001, so every literal in that range is one node's property and
-- ANOTHER node's node id; node 9351009's property is 9351100, so the
-- literal 9351009 is a node id only.  A chain by node id 1 -> 2 -> ... -> 8.
-- Each form, under each switch, against the property's answer.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9351000 + i, 'W351', ARRAY['W351'],
       jsonb_build_object('id', 9351000 + (9 - i), 'k', i % 3, 'name', 'n' || i)
  FROM generate_series(1, 8) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9351009, 'W351', ARRAY['W351'], '{"id": 9351100, "k": 0, "name": "n9"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9352000 + i, 9351000 + i, 9351001 + i, 'W351R' FROM generate_series(1, 7) i;
SET client_min_messages = notice;
CREATE FUNCTION pg_temp.w351_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-') FROM pdb_cypher(q) r $$;
CREATE TEMP TABLE w351_case (n int, shape text, q text, want text);
INSERT INTO w351_case VALUES
 (1, 'scan', $c$MATCH (x:W351 {id: 9351006}) RETURN id(x) AS n$c$, '{"n": 9351003}'),
 (2, 'count', $c$MATCH (x:W351 {id: 9351006}) RETURN count(*) AS c$c$, '{"c": 1}'),
 (3, 'grouped', $c$MATCH (x:W351 {id: 9351006}) RETURN x.k AS k, count(*) AS c$c$, '{"c": 1, "k": 0}'),
 (4, 'source hop', $c$MATCH (a:W351 {id: 9351006})-[:W351R]->(b) RETURN id(b) AS n$c$, '{"n": 9351004}'),
 (5, 'destination hop', $c$MATCH (a:W351)-[:W351R]->(b:W351 {id: 9351006}) RETURN id(a) AS n$c$, '{"n": 9351002}'),
 (6, 'shortest target', $c$MATCH p = shortestPath((a:W351 {id: 9351008})-[:W351R*]-(b:W351 {id: 9351006})) RETURN length(p) AS l, id(b) AS n$c$, '{"l": 2, "n": 9351003}'),
 (7, 'unwind anchor', $c$UNWIND [9351006, 9351009] AS pid MATCH (p:W351 {id: pid}) RETURN id(p) AS n$c$, '{"n": 9351003}'),
 (8, 'where', $c$MATCH (x:W351) WHERE x.id = 9351006 RETURN id(x) AS n$c$, '{"n": 9351003}'),
 (9, 'id()', $c$MATCH (x:W351) WHERE id(x) = 9351006 RETURN x.id AS p$c$, '{"p": 9351003}'),
 (10, 'map with k', $c$MATCH (x:W351 {id: 9351006, k: 0}) RETURN id(x) AS n$c$, '{"n": 9351003}'),
 (11, 'two hops', $c$MATCH (a:W351 {id: 9351006})-[:W351R*1..2]->(f) RETURN count(DISTINCT f) AS c$c$, '{"c": 2}'),
 (12, 'node id only', $c$MATCH (x:W351 {id: 9351009}) RETURN id(x) AS n$c$, '-'),
 (13, 'non-integer', $c$MATCH (x:W351 {id: 9351006.5}) RETURN id(x) AS n$c$, '-'),
 (14, 'id tiebreak', $c$MATCH (a:W351)-[:W351R]->(b:W351) WHERE b.k = 0 RETURN id(b) AS n, b.id AS p ORDER BY b.k DESC, b.id ASC LIMIT 1$c$, '{"n": 9351006, "p": 9351003}'),
 (15, 'unlabelled scan', $c$MATCH (x {id: 9351006}) RETURN id(x) AS n$c$, '{"n": 9351003}');
CREATE TEMP TABLE w351_run (n int, setting text, rows text);
CREATE FUNCTION pg_temp.w351_pass(setting text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN
  INSERT INTO w351_run SELECT n, setting, pg_temp.w351_rows(q) FROM w351_case;
END $$;
SELECT pg_temp.w351_pass('defaults');
SET plexaridb.scan_hot_id_probe = off;
SELECT pg_temp.w351_pass('probe off');
RESET plexaridb.scan_hot_id_probe;
SET plexaridb.plan_correlated_anchor = off;
SELECT pg_temp.w351_pass('anchor off');
RESET plexaridb.plan_correlated_anchor;
SET plexaridb.optimizer_predicate_pushdown = off;
SELECT pg_temp.w351_pass('pushdown off');
RESET plexaridb.optimizer_predicate_pushdown;
-- Read from the store, with the id column registered: the probe resolves.
SET client_min_messages = warning;
SELECT pdb_store_register_hot_property('id', 'W351');
SELECT public.test_store_build() IS NOT NULL AS w351_built;
SET client_min_messages = notice;
SET plexaridb.expand_csr_topology = on;
SELECT pdb_gai_stats_reset();
SELECT pg_temp.w351_pass('store, probe');
SELECT pdb_hot_id_probe_hits() > 0 AS w351_probe_engaged;
RESET plexaridb.expand_csr_topology;
SELECT c.n, c.shape, c.want,
       bool_and(r.rows = c.want) AS w351_property_only,
       string_agg(r.setting, ', ' ORDER BY r.setting) FILTER (WHERE r.rows <> c.want) AS differs_under
  FROM w351_case c JOIN w351_run r ON r.n = c.n
 GROUP BY c.n, c.shape, c.want ORDER BY c.n;
-- a write through {id: N} lands on the node holding the property
SELECT pg_temp.w351_rows($c$MATCH (x:W351 {id: 9351006}) SET x.hit = true RETURN id(x) AS n$c$) AS w351_set;
SELECT node_id AS w351_written FROM pdb_nodes WHERE node_type = 'W351' AND properties ? 'hit' ORDER BY node_id;
DROP TABLE w351_case, w351_run;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W351R';
DELETE FROM pdb_nodes WHERE node_type = 'W351';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W351';
SELECT public.test_store_build() IS NOT NULL AS w351_cleanup_rebuild;
SET client_min_messages = notice;

-- ============================================================================
-- An id() start node of another label.  The fast paths that aggregate a
-- walk from a start node do not check its label, so they may start from
-- an id() node only when the scan has no label.  A P353 hub and a Q353
-- node have the same edges to 120 friends (enough for the fast path for
-- high-degree start nodes); each query shape runs from both, against the
-- same query with an extra condition that keeps every fast path out.
-- ============================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (9353000, 'P353', ARRAY['P353'], '{"name": "hub"}'),
 (9353900, 'Q353', ARRAY['Q353'], '{"name": "other"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9353000 + i, 'P353', ARRAY['P353'], jsonb_build_object('name', 'f' || i) FROM generate_series(1, 120) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9354000 + i, 'M353', ARRAY['M353'], jsonb_build_object('k', i % 4) FROM generate_series(1, 120) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9355000 + i, 'T353', ARRAY['T353'], jsonb_build_object('name', 't' || i) FROM generate_series(1, 5) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9356000 + i, 9353000, 9353000 + i, 'KN353' FROM generate_series(1, 120) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9357000 + i, 9353900, 9353000 + i, 'KN353' FROM generate_series(1, 120) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9358000 + i, 9354000 + i, 9353000 + i, 'CR353' FROM generate_series(1, 120) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9359000 + i, 9354000 + i, 9355000 + (i % 5) + 1, 'TG353' FROM generate_series(1, 120) i;
SELECT public.test_store_build() IS NOT NULL AS w353_built;
SET client_min_messages = notice;
CREATE FUNCTION pg_temp.w353_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-') FROM pdb_cypher(q) r $$;
CREATE TEMP TABLE w353_case (n int, shape text, q text, rowpath text);
INSERT INTO w353_case VALUES
 (1, 'tree, hub', $c$MATCH (a:P353)-[:KN353]->(f:P353)<-[:CR353]-(m:M353)-[:TG353]->(t:T353) WHERE id(a) = 9353000 RETURN t.name AS tag, count(*) AS c ORDER BY c DESC, tag LIMIT 2$c$,
     $c$MATCH (a:P353)-[:KN353]->(f:P353)<-[:CR353]-(m:M353)-[:TG353]->(t:T353) WHERE id(a) = 9353000 AND a.name IS NOT NULL RETURN t.name AS tag, count(*) AS c ORDER BY c DESC, tag LIMIT 2$c$),
 (2, 'tree, other label', $c$MATCH (a:P353)-[:KN353]->(f:P353)<-[:CR353]-(m:M353)-[:TG353]->(t:T353) WHERE id(a) = 9353900 RETURN t.name AS tag, count(*) AS c ORDER BY c DESC, tag LIMIT 2$c$,
     $c$MATCH (a:P353)-[:KN353]->(f:P353)<-[:CR353]-(m:M353)-[:TG353]->(t:T353) WHERE id(a) = 9353900 AND a.name IS NOT NULL RETURN t.name AS tag, count(*) AS c ORDER BY c DESC, tag LIMIT 2$c$),
 (3, 'hub, hub', $c$MATCH (a:P353)-[:KN353]-(f)<-[:CR353]-(m)-[:TG353]->(t) WHERE id(a) = 9353000 RETURN m.k AS g, count(DISTINCT t) AS c$c$,
     $c$MATCH (a:P353)-[:KN353]-(f)<-[:CR353]-(m)-[:TG353]->(t) WHERE id(a) = 9353000 AND a.name IS NOT NULL RETURN m.k AS g, count(DISTINCT t) AS c$c$),
 (4, 'hub, other label', $c$MATCH (a:P353)-[:KN353]-(f)<-[:CR353]-(m)-[:TG353]->(t) WHERE id(a) = 9353900 RETURN m.k AS g, count(DISTINCT t) AS c$c$,
     $c$MATCH (a:P353)-[:KN353]-(f)<-[:CR353]-(m)-[:TG353]->(t) WHERE id(a) = 9353900 AND a.name IS NOT NULL RETURN m.k AS g, count(DISTINCT t) AS c$c$);
CREATE TEMP TABLE w353_run (n int, setting text, rows text, rowpath text);
INSERT INTO w353_run SELECT n, 'defaults', pg_temp.w353_rows(q), pg_temp.w353_rows(rowpath) FROM w353_case;
SET plexaridb.cypher_lit_normalize = off;
INSERT INTO w353_run SELECT n, 'literal ids', pg_temp.w353_rows(q), pg_temp.w353_rows(rowpath) FROM w353_case;
SET plexaridb.exec_native_chain = off;
SET plexaridb.expand_csr_topology = on;
INSERT INTO w353_run SELECT n, 'store walks', pg_temp.w353_rows(q), pg_temp.w353_rows(rowpath) FROM w353_case;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.exec_native_chain;
RESET plexaridb.cypher_lit_normalize;
SELECT c.n, c.shape, bool_and(r.rows = r.rowpath) AS w353_as_row_path,
       min(r.rows) AS answer
  FROM w353_case c JOIN w353_run r ON r.n = c.n
 GROUP BY c.n, c.shape ORDER BY c.n;
DROP TABLE w353_case, w353_run;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('KN353', 'CR353', 'TG353');
DELETE FROM pdb_nodes WHERE node_type IN ('P353', 'Q353', 'M353', 'T353');
SELECT public.test_store_build() IS NOT NULL AS w353_cleanup_rebuild;
SET client_min_messages = notice;

-- ============================================================================
-- Row security and the key rewrite.  pdb_node_key and pdb_node_key_text read
-- any node by id, so they refuse while row security restricts the caller.
-- The rewrite targets pdb_node_key_scan / _scan_text, which take a
-- pdb_scan_token: a type SQL cannot make a value of, so only the planner's
-- call -- the property of the row its scan produced -- reads.  Only SELECT
-- levels are rewritten: through the rewrite, a data-modifying CTE's WITH
-- CHECK would read the store's old value and pass.  This section enables
-- row security in this test's database, so it comes last.
-- ============================================================================

-- The token, from the catalog: a base type with no binary I/O, an input
-- that raises, no cast, domain, range or column over it, nothing that
-- returns it but its input, and USAGE withheld from PUBLIC.
SELECT t.typtype, t.typreceive = 0 AS no_receive, t.typsend = 0 AS no_send,
       t.typinput::regproc AS input, t.typbyval, t.typlen
  FROM pg_type t WHERE t.oid = 'plexaridb.pdb_scan_token'::regtype;
SELECT (SELECT count(*) FROM pg_cast c
         WHERE c.castsource = 'plexaridb.pdb_scan_token'::regtype
            OR c.casttarget = 'plexaridb.pdb_scan_token'::regtype) AS casts,
       (SELECT count(*) FROM pg_type d
         WHERE d.typbasetype = 'plexaridb.pdb_scan_token'::regtype) AS domains,
       (SELECT count(*) FROM pg_range r
         WHERE r.rngsubtype = 'plexaridb.pdb_scan_token'::regtype) AS ranges,
       (SELECT count(*) FROM pg_attribute a
         WHERE a.atttypid IN ('plexaridb.pdb_scan_token'::regtype,
                              (SELECT typarray FROM pg_type
                                WHERE oid = 'plexaridb.pdb_scan_token'::regtype))
           AND NOT a.attisdropped) AS columns,
       (SELECT string_agg(p.oid::regprocedure::text, ', ') FROM pg_proc p
         WHERE p.prorettype = 'plexaridb.pdb_scan_token'::regtype) AS returned_by,
       has_type_privilege('public', 'plexaridb.pdb_scan_token', 'USAGE') AS public_usage;
SELECT 'planner'::plexaridb.pdb_scan_token;
-- The scan readers: STRICT, STABLE, not leakproof, parallel restricted, no
-- SET clause, EXECUTE to PUBLIC.
SELECT p.proname, p.proisstrict, p.provolatile, p.proleakproof, p.proparallel,
       p.proconfig IS NULL AS no_set_clause,
       has_function_privilege('public', p.oid, 'EXECUTE') AS public_execute
  FROM pg_proc p
 WHERE p.proname IN ('pdb_node_key_scan', 'pdb_node_key_scan_text')
   AND p.pronamespace = 'plexaridb'::regnamespace
 ORDER BY p.proname;
-- A call written in SQL can pass only a NULL token, and reads nothing.
SELECT pdb_node_key_scan(1, 'k', NULL) IS NULL AS scan_null,
       pdb_node_key_scan_text(1, 'k', NULL) IS NULL AS scan_text_null;
-- pdb_pagerank_stream declares its row type, so no column definition list
-- (a token among them) reaches it.
SELECT * FROM pdb_pagerank_stream(0.85, 1) AS t(a plexaridb.pdb_scan_token, b float8);
SELECT * FROM pdb_pagerank_stream(0.85, 1) AS t(a text, b text);

SET client_min_messages = warning;
SELECT pdb_enable_rls() IS NOT NULL AS w367_rls;
SELECT pdb_enable_user_isolation() IS NOT NULL AS w367_user_isolation;
DROP ROLE IF EXISTS w367_tenant;
CREATE ROLE w367_tenant;
SELECT pdb_grant_tenant_access('w367_tenant') IS NOT NULL AS w367_granted;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9367001, 'W367', ARRAY['W367'], '{"tenant_id": "ta", "creator_id": "u1", "secret": "mine"}'),
  (9367002, 'W367', ARRAY['W367'], '{"tenant_id": "tb", "creator_id": "u2", "secret": "theirs"}');
SELECT public.test_store_build() IS NOT NULL AS w367_built;
RESET client_min_messages;
-- The rewritten read names the scan reader and its token.
EXPLAIN (VERBOSE, COSTS OFF)
  SELECT properties ->> 'secret' FROM pdb_nodes WHERE node_id = 9367001;
-- A prepared read, executed as each role: answered for the role it runs as.
PREPARE w367_read AS
  SELECT properties ->> 'secret' AS secret FROM pdb_nodes
   WHERE node_type = 'W367' ORDER BY node_id;
EXECUTE w367_read;

SET plexaridb.tenant_id = 'ta';
SET plexaridb.current_user_id = 'u1';
SET ROLE w367_tenant;
SELECT count(*) AS w367_visible FROM pdb_nodes WHERE node_type = 'W367';
-- Another tenant's property by its id: refused.
SELECT pdb_node_key(9367002, 'secret');
SELECT pdb_node_key_text(9367002, 'secret');
-- Its own, through the rewrite, and filters on a key.
SELECT properties ->> 'secret' AS own FROM pdb_nodes WHERE node_type = 'W367';
SELECT count(*) AS w367_by_key FROM pdb_nodes WHERE properties ->> 'secret' IN ('mine', 'theirs');
EXECUTE w367_read;
-- An outer join's nullable side reads its key.
SELECT a.id, b.properties ->> 'secret' AS secret
  FROM (VALUES (9367001::bigint), (9367002::bigint), (1::bigint)) a(id)
  LEFT JOIN pdb_nodes b ON b.node_id = a.id ORDER BY a.id;
-- A retag of its own node inside a data-modifying CTE: refused by row
-- security's WITH CHECK, as the plain UPDATE is (creator_id, which only
-- the user-isolation policy holds).
UPDATE pdb_nodes SET properties = properties || '{"creator_id": "u2"}' WHERE node_id = 9367001;
WITH u AS (UPDATE pdb_nodes SET properties = properties || '{"creator_id": "u2"}'
           WHERE node_id = 9367001 RETURNING node_id)
SELECT count(*) AS retagged FROM u;
-- An insert inside a CTE.
WITH i AS (INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
           VALUES (9367003, 'W367', ARRAY['W367'],
                   '{"tenant_id": "ta", "creator_id": "u1", "secret": "new"}')
           RETURNING node_id)
SELECT count(*) AS inserted FROM i;
RESET ROLE;
RESET plexaridb.tenant_id;
RESET plexaridb.current_user_id;
EXECUTE w367_read;
SELECT node_id, properties ->> 'creator_id' AS creator FROM pdb_nodes
 WHERE node_type = 'W367' ORDER BY node_id;
DEALLOCATE w367_read;
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W367';
DROP OWNED BY w367_tenant;
DROP ROLE w367_tenant;
RESET client_min_messages;

