-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- pdb_csr_degree / pdb_csr_topk — the graph store's typed degree, and
-- its top-k over a hot property's values, as SQL primitives.  The store
-- keeps adjacency as CSR (compressed sparse row): each node's neighbors
-- sit together in one run.
--
-- Fixture (label V49P people, V49M messages, ids 949001..):
--   p1(949001) authored m1..m5 (949101..949105, cd 10, 30, 30, 20, 40)
--   p2(949002) authored m6, m7 (949106 cd 30, 949107 cd 50)
--   p3(949003) authored nothing; p4(949004) is not in the store at all
--   m8(949108) has no cd (the column holds a no-value marker for it),
--   authored by p5(949005)
--   p1 -[V49Knows]- p2, p1 -[V49Knows]- p3
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;

DELETE FROM pdb_edges WHERE edge_type IN ('V49Author', 'V49Knows');
DELETE FROM pdb_nodes WHERE node_type IN ('V49P', 'V49M', 'V49N');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V49P', 'V49M', 'V49N');

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (949001, 'V49P', ARRAY['V49P'], '{"id": 1}'),
    (949002, 'V49P', ARRAY['V49P'], '{"id": 2}'),
    (949003, 'V49P', ARRAY['V49P'], '{"id": 3}'),
    (949005, 'V49P', ARRAY['V49P'], '{"id": 5}'),
    (949101, 'V49M', ARRAY['V49M'], '{"cd": 10}'),
    (949102, 'V49M', ARRAY['V49M'], '{"cd": 30}'),
    (949103, 'V49M', ARRAY['V49M'], '{"cd": 30}'),
    (949104, 'V49M', ARRAY['V49M'], '{"cd": 20}'),
    (949105, 'V49M', ARRAY['V49M'], '{"cd": 40}'),
    (949106, 'V49M', ARRAY['V49M'], '{"cd": 30}'),
    (949107, 'V49M', ARRAY['V49M'], '{"cd": 50}'),
    (949108, 'V49M', ARRAY['V49M'], '{}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (949101, 949101, 949001, 'V49Author'),
    (949102, 949102, 949001, 'V49Author'),
    (949103, 949103, 949001, 'V49Author'),
    (949104, 949104, 949001, 'V49Author'),
    (949105, 949105, 949001, 'V49Author'),
    (949106, 949106, 949002, 'V49Author'),
    (949107, 949107, 949002, 'V49Author'),
    (949108, 949108, 949005, 'V49Author'),
    (949201, 949001, 949002, 'V49Knows'),
    (949202, 949001, 949003, 'V49Knows');

SELECT pdb_store_register_hot_property('cd', 'V49M');
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;

-- ---------------------------------------------------------------------------
-- Degree equals the grouped count of pdb_csr_expand.
-- ---------------------------------------------------------------------------
-- Incoming V49Author per person: p1 5, p2 2, p3 0, p5 1; p4 absent.
SELECT node_id, degree
FROM pdb_csr_degree(ARRAY[949001, 949002, 949003, 949004, 949005]::bigint[], 'V49Author', 1)
ORDER BY node_id;
-- Outgoing V49Author from a person is 0; outgoing V49Knows from p1 is 2,
-- incoming V49Knows to p2 is 1.
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 0);
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001, 949002]::bigint[], 'V49Knows', 0) ORDER BY node_id;
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001, 949002]::bigint[], 'V49Knows', 1) ORDER BY node_id;
-- The parity pin itself: every (source, degree) row equals the expand count.
SELECT count(*) AS mismatches
FROM pdb_csr_degree(ARRAY[949001, 949002, 949003, 949005]::bigint[], 'V49Author', 1) d
FULL JOIN (SELECT to_node AS node_id, count(*) AS cnt
           FROM pdb_csr_expand(ARRAY[949001, 949002, 949003, 949005]::bigint[], 'V49Author', 1)
           GROUP BY to_node) x USING (node_id)
WHERE COALESCE(d.degree, 0) <> COALESCE(x.cnt, 0);
-- An unknown type refuses, as pdb_csr_expand does.
SELECT * FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Nope', 0);

-- ---------------------------------------------------------------------------
-- Top-k emits every candidate reaching the k-th key.
-- ---------------------------------------------------------------------------
-- p1's messages by cd descending, k = 2: 40, then 30 twice (a tie at the
-- boundary): three rows.
SELECT src_node, dst_node, key_value
FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true)
ORDER BY key_value DESC, dst_node;
-- Across p1 and p2, k = 3 descending: 50, 40, then the three 30s.
SELECT src_node, dst_node, key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 3, true)
ORDER BY key_value DESC, dst_node;
-- Ascending, k = 1: the single 10.
SELECT src_node, dst_node, key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 1, false);
-- k larger than the candidates: everything, with its edge id.
SELECT count(*) AS all_seven, min(edge_id) AS min_edge
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 100, true);
-- A source with no candidates and an absent source contribute nothing.
SELECT count(*) AS none FROM pdb_csr_topk(ARRAY[949003, 949004]::bigint[], 'V49Author', 1, 'cd', 5, true);
-- A key bound: only keys strictly inside it compete -- below it
-- descending, above it ascending -- so `cd < 40 ORDER BY cd DESC LIMIT 2`
-- is one walk of the column, rather than every message's key read
-- through a per-row function to filter and sort all the survivors.
-- Descending below 40 across p1 and p2, k = 2: the three 30s (a tie at
-- the boundary), never the 50 or the 40.
SELECT src_node, dst_node, key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 2, true, 40)
ORDER BY key_value DESC, dst_node;
-- Below 30: what is left under the tie.
SELECT src_node, dst_node, key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 5, true, 30)
ORDER BY key_value DESC, dst_node;
-- Ascending above 10, k = 1: the smallest key over 10.
SELECT src_node, dst_node, key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 1, false, 10);
-- A bound nothing clears: no rows; a NULL bound: the unbounded answer.
SELECT count(*) AS none_below FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 5, true, 0);
SELECT count(*) AS all_seven_again FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 100, true, NULL);
-- The bounded LIMIT over the primitive equals the same over the heap.
SELECT t.dst_node, t.key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 2, true, 40) t
ORDER BY t.key_value DESC, t.dst_node LIMIT 2;
SELECT e.from_node AS dst_node, (n.properties->>'cd')::bigint AS key_value
FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.from_node
WHERE e.edge_type = 'V49Author' AND e.to_node IN (949001, 949002)
  AND (n.properties->>'cd')::bigint < 40
ORDER BY 2 DESC, 1 LIMIT 2;
-- The exact LIMIT above it, the contract's point: ORDER BY cd DESC, id
-- LIMIT 2 over the primitive equals the same over the heap.
SELECT t.dst_node, t.key_value
FROM pdb_csr_topk(ARRAY[949001, 949002]::bigint[], 'V49Author', 1, 'cd', 2, true) t
ORDER BY t.key_value DESC, t.dst_node LIMIT 2;
SELECT e.from_node AS dst_node, (n.properties->>'cd')::bigint AS key_value
FROM pdb_edges e JOIN pdb_nodes n ON n.node_id = e.from_node
WHERE e.edge_type = 'V49Author' AND e.to_node IN (949001, 949002)
ORDER BY 2 DESC, 1 LIMIT 2;

-- Refusals, each an error: a candidate with no value (m8 has no cd), a key
-- that is not registered for the reached type, k below 1.
SELECT * FROM pdb_csr_topk(ARRAY[949005]::bigint[], 'V49Author', 1, 'cd', 1, true);
SELECT * FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Knows', 0, 'cd', 1, true);
SELECT * FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 0, true);

-- A property write since the build does not stop the top-k: the written
-- node is a touched node of the statement's view, and its key is read from
-- its current record -- the new value orders it -- while every other
-- arrival's column value is the base's: the staleness check is per
-- arrival, not per store.
UPDATE pdb_nodes SET properties = '{"cd": 60}' WHERE node_id = 949104;
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 1, true);
-- The degree reads no column and no type: a property update and a label
-- update both leave it answering (it does not check the node epoch).
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 1);
UPDATE pdb_nodes SET node_labels = ARRAY['V49M', 'V49Extra'] WHERE node_id = 949104;
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 1);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 1, true);
-- With the epochs above stale, the top-k tests each entry by the base
-- position it already holds, against the view's touched nodes mapped to
-- positions once per call (never by the neighbor's id, which would be a
-- second random memory read per entry).  The set follows the snapshot: the same
-- rows call after call, a write in the same transaction seen by the
-- next call and gone with its rollback, a committed write to an
-- unrelated node changing nothing, a rebuild serving the same rows.
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true);
BEGIN;
UPDATE pdb_nodes SET properties = '{"cd": 5}' WHERE node_id = 949104;
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true) AS w215_in_txn;
ROLLBACK;
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true) AS w215_rolled_back;
UPDATE pdb_nodes SET node_labels = ARRAY['V49P', 'V49Extra'] WHERE node_id = 949003;
SELECT live = built AS w215_epoch_fresh FROM pdb_store_node_epoch;
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true) AS w215_unrelated_write;
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS w215_rebuilt;
RESET client_min_messages;
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true) AS w215_rebuilt_rows;
-- An edge write leaves both primitives answering until the rebuild.  They
-- carry the view's touched nodes for edges (both ends of every pending
-- add or delete) and read a touched source's adjacency through the view,
-- which merges the delta into the base run, while every other source's
-- base run is exact.  None raises "pending delta or segments".
-- (a) an edge between two nodes off the walk: the walk unchanged
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (949902, 949105, 949002, 'V49Author');
SELECT delta_pending > 0 AS w216_delta_pending FROM pdb_graph_store_health();
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 1);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true);
SELECT from_node, to_node, edge_id FROM pdb_csr_expand(ARRAY[949001]::bigint[], 'V49Author', 1) ORDER BY 1, 2, 3;
-- (b) the touched source itself: its adjacency is the view's
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949002]::bigint[], 'V49Author', 1);
SELECT from_node, to_node, edge_id FROM pdb_csr_expand(ARRAY[949002]::bigint[], 'V49Author', 1) ORDER BY 1, 2, 3;
SELECT from_node, to_node, edge_id FROM pdb_csr_expand(ARRAY[949105]::bigint[], 'V49Author', 0) ORDER BY 1, 2, 3;
-- (c) an edge added AT the walked node (a second 949104 -> 949001): its
-- degree is one more and the top-k sees the new entry, key from the column
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (949901, 949104, 949001, 'V49Author');
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 1);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 3, true);
SELECT from_node, to_node, edge_id FROM pdb_csr_expand(ARRAY[949001]::bigint[], 'V49Author', 1) ORDER BY 1, 2, 3;
-- (d) an edge deleted at the walked node (the base's 949105 -> 949001): gone
DELETE FROM pdb_edges WHERE from_node = 949105 AND to_node = 949001 AND edge_type = 'V49Author';
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 1);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 3, true);
-- (e) a node written since the build with an edge to the walked node: no
-- base index, its key read from its record
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (949401, 'V49M', ARRAY['V49M'], '{"cd": 70}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (949903, 949401, 949001, 'V49Author');
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 2, true);
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949401]::bigint[], 'V49Author', 0);
SELECT from_node, to_node, edge_id FROM pdb_csr_expand(ARRAY[949401]::bigint[], 'V49Author', 0) ORDER BY 1, 2, 3;
-- (f) a rebuild: the same answers from the base
DELETE FROM pdb_edges WHERE edge_id IN (949901, 949902, 949903);
DELETE FROM pdb_nodes WHERE node_id = 949401;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (949105, 949105, 949001, 'V49Author');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS rebuilt;
RESET client_min_messages;
SELECT node_id, degree FROM pdb_csr_degree(ARRAY[949001]::bigint[], 'V49Author', 1);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949001]::bigint[], 'V49Author', 1, 'cd', 1, true);

-- A column with no null at all is read without its null bitmap, one read
-- per entry (the bitmap is scanned once per backend and the answer kept
-- for this base); a rebuild that gives the column a null forgets it, and
-- the null raises an error as m8's does.  V49N's messages carry cd on every row.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (949007, 'V49P', ARRAY['V49P'], '{"id": 7}'),
    (949301, 'V49N', ARRAY['V49N'], '{"cd": 1}'),
    (949302, 'V49N', ARRAY['V49N'], '{"cd": 2}'),
    (949303, 'V49N', ARRAY['V49N'], '{"cd": 3}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (949301, 949301, 949007, 'V49Author'),
    (949302, 949302, 949007, 'V49Author'),
    (949303, 949303, 949007, 'V49Author');
SELECT pdb_store_register_hot_property('cd', 'V49N');
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS rebuilt_with_v49n;
RESET client_min_messages;
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949007]::bigint[], 'V49Author', 1, 'cd', 2, true);
UPDATE pdb_nodes SET properties = '{}' WHERE node_id = 949303;
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS rebuilt_with_a_null;
RESET client_min_messages;
SELECT * FROM pdb_csr_topk(ARRAY[949007]::bigint[], 'V49Author', 1, 'cd', 2, true);
SELECT dst_node, key_value FROM pdb_csr_topk(ARRAY[949007]::bigint[], 'V49Author', 1, 'cd', 2, false);

-- pdb_prewarm() on store-backed tables reads the base once and reports the
-- base's rows, nodes plus edges (the store's own figures: neighbor entries
-- count both directions), rather than assembling every row by a count.
SELECT pdb_prewarm() =
       (regexp_match(pdb_graph_store_info(), 'nodes=(\d+)'))[1]::bigint
     + (regexp_match(pdb_graph_store_info(), 'neighbor_entries=(\d+)'))[1]::bigint / 2
       AS prewarm_reports_the_base;

-- Both are in the inventory with planner support; neither runs in a
-- parallel worker (pdb_csr_degree is restricted: a plan that scans no store
-- table ships its workers no base and no uncommitted writes).
SELECT proname, prosupport::regproc, proparallel
FROM pg_proc WHERE pronamespace = 'plexaridb'::regnamespace
  AND proname IN ('pdb_csr_degree', 'pdb_csr_topk') ORDER BY 1;

-- Cleanup
SET client_min_messages = warning;
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('V49P', 'V49M', 'V49N');
DELETE FROM pdb_edges WHERE edge_type IN ('V49Author', 'V49Knows');
DELETE FROM pdb_nodes WHERE node_type IN ('V49P', 'V49M', 'V49N');
RESET client_min_messages;

-- The SQL walks fail closed.  pdb_find_shortest_path and
-- pdb_friends_within read edges and nodes written since the build
-- through a snapshot graph; when they cannot (here:
-- plexaridb.snapshot_graph off) and a node written since the build is in
-- the walk, they raise an error rather than answer short.
DELETE FROM pdb_edges WHERE edge_type = 'W219P';
DELETE FROM pdb_nodes WHERE node_type = 'W219P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (917981, 'W219P', ARRAY['W219P'], '{"id": 917981}'),
 (917982, 'W219P', ARRAY['W219P'], '{"id": 917982}'),
 (917983, 'W219P', ARRAY['W219P'], '{"id": 917983}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917991, 917981, 917982, 'W219P'), (917992, 917982, 917983, 'W219P');
SELECT public.test_store_build() IS NOT NULL AS w219_sp_built;
SELECT pdb_find_shortest_path(917981, 917983, 'W219P') AS w219_sp_fresh;
-- an edge at a walked node, both in the base: answered through the
-- snapshot graph
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917993, 917981, 917983, 'W219P');
SELECT pdb_find_shortest_path(917981, 917983, 'W219P') AS w219_sp_shortcut;
SELECT count(*) AS w219_fw_pending FROM pdb_friends_within(917981, 2, 'W219P');
-- a node written since the build as the target: the walk reads the snapshot
-- graph, and answers as the rebuild below does
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (917984, 'W219P', ARRAY['W219P'], '{"id": 917984}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917994, 917983, 917984, 'W219P');
SELECT pdb_find_shortest_path(917981, 917984, 'W219P') AS w219_sp_new_target;
SELECT count(*) AS w219_fw_new_node FROM pdb_friends_within(917981, 3, 'W219P');
-- and as the start node, which has no position in the base to start from
SELECT count(*) AS w219_fw_new_start FROM pdb_friends_within(917984, 1, 'W219P');
-- with no snapshot graph to read, the walk refuses: it never answers short
SET plexaridb.snapshot_graph = off;
SELECT pdb_find_shortest_path(917981, 917984, 'W219P') AS w219_sp_refused;
SELECT count(*) AS w219_fw_refused FROM pdb_friends_within(917984, 1, 'W219P');
RESET plexaridb.snapshot_graph;
-- after a rebuild both answer from the base
SELECT public.test_store_build() IS NOT NULL AS w219_sp_rebuilt;
SELECT pdb_find_shortest_path(917981, 917984, 'W219P') AS w219_sp_new_target_rebuilt;
SELECT count(*) AS w219_fw_rebuilt FROM pdb_friends_within(917981, 3, 'W219P');
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W219P';
DELETE FROM pdb_nodes WHERE node_type = 'W219P';
SELECT public.test_store_build() IS NOT NULL AS w219_sp_cleanup_rebuild;
-- The walk resolves a neighbor's id only for a row it emits and for a
-- touched neighbor of the view.  Every other entry is judged by its base
-- position and its column value alone: at scale the id is a random read
-- into a large array, and reading it for every entry on both passes
-- costs per candidate, not per row.  300 messages under one person, top
-- 20: the walk resolves the 20 ids it returns.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W236Author';
DELETE FROM pdb_nodes WHERE node_type IN ('W236P', 'W236M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W236M';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (936001, 'W236P', ARRAY['W236P'], '{"id": 1}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 936100 + g, 'W236M', ARRAY['W236M'], jsonb_build_object('cd', g)
  FROM generate_series(1, 300) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 936100 + g, 936100 + g, 936001, 'W236Author' FROM generate_series(1, 300) g;
SELECT pdb_store_register_hot_property('cd', 'W236M');
SELECT public.test_store_build() IS NOT NULL AS w236_built;
RESET client_min_messages;
SELECT pdb_csr_topk_id_reads() AS w236_r0 \gset
SELECT count(*) AS w236_rows, min(key_value) AS w236_min, max(key_value) AS w236_max
FROM pdb_csr_topk(ARRAY[936001]::bigint[], 'W236Author', 1, 'cd', 20, true);
SELECT pdb_csr_topk_id_reads() - :w236_r0 AS w236_ids_read;
-- The walk reads each entry's key once (300 reads for 300 entries): it
-- keeps, as it reads them, the entries that can still reach the k-th key,
-- and filters them at the end, rather than finding the k-th key in one
-- pass and reading every key again in a second.
SELECT pdb_csr_topk_key_reads() AS w238_k0 \gset
SELECT count(*) AS w238_rows
FROM pdb_csr_topk(ARRAY[936001]::bigint[], 'W236Author', 1, 'cd', 20, true);
SELECT pdb_csr_topk_key_reads() - :w238_k0 AS w238_keys_read;
-- ties at the k-th key are all emitted: three messages raised to the top
-- key under the view, top 2, four rows
BEGIN;
UPDATE pdb_nodes SET properties = '{"cd": 300}' WHERE node_id IN (936110, 936120, 936130);
SELECT count(*) AS w238_tied_rows, min(key_value) AS w238_tied_min
FROM pdb_csr_topk(ARRAY[936001]::bigint[], 'W236Author', 1, 'cd', 2, true);
ROLLBACK;
-- A touched neighbor still reads its current value (its id is resolved
-- to read it): inside a transaction the 150th message moves to the top.
BEGIN;
UPDATE pdb_nodes SET properties = '{"cd": 100000}' WHERE node_id = 936150;
SELECT dst_node, key_value
FROM pdb_csr_topk(ARRAY[936001]::bigint[], 'W236Author', 1, 'cd', 2, true)
ORDER BY key_value DESC;
ROLLBACK;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W236Author';
DELETE FROM pdb_nodes WHERE node_type IN ('W236P', 'W236M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W236M';
SELECT public.test_store_build() IS NOT NULL AS w236_cleanup_rebuild;
RESET client_min_messages;

-- A run longer than the walk's candidate buffer, its keys rising in
-- walk order -- the order that keeps every entry a candidate until the
-- buffer compacts -- with ties at the cut: the rows equal the table's own
-- top 20 with every tie, and each of the 4,500 keys is read once.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W238Author';
DELETE FROM pdb_nodes WHERE node_type IN ('W238P', 'W238M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W238M';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (938001, 'W238P', ARRAY['W238P'], '{"id": 1}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 938100 + g, 'W238M', ARRAY['W238M'], jsonb_build_object('cd', g / 3)
  FROM generate_series(1, 4500) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 938100 + g, 938100 + g, 938001, 'W238Author' FROM generate_series(1, 4500) g;
SELECT pdb_store_register_hot_property('cd', 'W238M');
SELECT public.test_store_build() IS NOT NULL AS w238_built;
RESET client_min_messages;
SELECT pdb_csr_topk_key_reads() AS w238_k1 \gset
CREATE TEMP TABLE w238_walk AS
SELECT dst_node, key_value
FROM pdb_csr_topk(ARRAY[938001]::bigint[], 'W238Author', 1, 'cd', 20, true);
SELECT pdb_csr_topk_key_reads() - :w238_k1 AS w238_long_keys_read;
CREATE TEMP TABLE w238_table AS
SELECT node_id AS dst_node, (properties->>'cd')::bigint AS key_value
FROM pdb_nodes WHERE node_type = 'W238M'
  AND (properties->>'cd')::bigint >= (SELECT (properties->>'cd')::bigint FROM pdb_nodes
                                      WHERE node_type = 'W238M'
                                      ORDER BY (properties->>'cd')::bigint DESC
                                      OFFSET 19 LIMIT 1);
SELECT (SELECT count(*) FROM w238_walk) AS w238_walk_rows,
       (SELECT count(*) FROM w238_table) AS w238_table_rows,
       (SELECT count(*) FROM (SELECT * FROM w238_walk EXCEPT SELECT * FROM w238_table) d) AS w238_only_walk,
       (SELECT count(*) FROM (SELECT * FROM w238_table EXCEPT SELECT * FROM w238_walk) d) AS w238_only_table;
DROP TABLE w238_walk; DROP TABLE w238_table;
-- Cleanup (scoped).  A build moves the edge deletes into the base before
-- the nodes go: a node delete checks the pending edge deletes for one
-- that names it, so thousands of each pending make the node deletes
-- slow.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W238Author';
SELECT public.test_store_build() IS NOT NULL AS w238_edges_folded;
DELETE FROM pdb_nodes WHERE node_type IN ('W238P', 'W238M');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W238M';
SELECT public.test_store_build() IS NOT NULL AS w238_cleanup_rebuild;
RESET client_min_messages;

-- ============================================================================
-- The degree is the width of a run's (type, direction) sub-range, which
-- holds every graph's edges, so it answers only where the database has a
-- single graph.  Node 9255800 has one edge in the default graph and one in
-- the named graph w255g: under w255g the expansion counts 1 and the
-- degree raises an error; in the default graph beside w255g it raises
-- too; with w255g gone it answers again, on a default-graph pair.
-- W255N/W255G and the 9255xxx ids are this section's.
-- ============================================================================
SET client_min_messages = warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w255g') THEN
        PERFORM pdb_drop_graph('w255g'::text, true);
    END IF;
END $$;
DELETE FROM pdb_edges WHERE edge_type = 'W255G';
DELETE FROM pdb_nodes WHERE node_type = 'W255N';
SELECT pdb_create_graph('w255g') > 1 AS w255_graph_created;
SELECT graph_id AS w255_gid FROM pdb_graphs WHERE graph_name = 'w255g' \gset
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
    (9255800, 'W255N', ARRAY['W255N'], '{}', :w255_gid),
    (9255801, 'W255N', ARRAY['W255N'], '{}', 1),
    (9255802, 'W255N', ARRAY['W255N'], '{}', :w255_gid);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id, properties) VALUES
    (9255891, 9255800, 9255801, 'W255G', 1, '{}'),
    (9255892, 9255800, 9255802, 'W255G', :w255_gid, '{}');
SELECT public.test_store_build() IS NOT NULL AS w255_built;
RESET client_min_messages;
SET plexaridb.current_graph = 'w255g';
SELECT count(*) AS w255_named_expand FROM pdb_csr_expand(ARRAY[9255800]::bigint[], 'W255G', 0);
\set VERBOSITY terse
SELECT * FROM pdb_csr_degree(ARRAY[9255800]::bigint[], 'W255G', 0);
RESET plexaridb.current_graph;
SELECT * FROM pdb_csr_degree(ARRAY[9255800]::bigint[], 'W255G', 0);
\set VERBOSITY default
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W255G';
SELECT pdb_drop_graph('w255g'::text, true) IS NOT NULL AS w255_graph_dropped;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9255810, 'W255N', ARRAY['W255N'], '{}'),
    (9255811, 'W255N', ARRAY['W255N'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9255893, 9255810, 9255811, 'W255G', '{}');
SELECT public.test_store_build() IS NOT NULL AS w255_rebuilt;
RESET client_min_messages;
SELECT count(*) = 1 AS w255_single_graph FROM pdb_graphs;
SELECT node_id, degree AS w255_single_graph_degree
  FROM pdb_csr_degree(ARRAY[9255810]::bigint[], 'W255G', 0);
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W255G';
DELETE FROM pdb_nodes WHERE node_type = 'W255N';
SELECT public.test_store_build() IS NOT NULL AS w255_cleanup_rebuild;
RESET client_min_messages;

-- ---------------------------------------------------------------------------
-- A node read by id finds its position in the store's sorted ids by
-- interpolation, finished by bisection.  The ids are uneven on purpose: a
-- dense block, then jumps of thousands, of billions and of a thousand
-- billion, so the interpolation guesses well in some ranges and badly in
-- others.  Each id is read through the table (an index probe per id) and
-- through Cypher: every present one is found, and no absent one -- below
-- the block, just past it, in each gap, past the largest, and below every
-- id.
-- ---------------------------------------------------------------------------
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W459N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'W459N', ARRAY['W459N'], '{}' FROM generate_series(946301, 946340) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (946345, 'W459N', ARRAY['W459N'], '{}'),
    (950000, 'W459N', ARRAY['W459N'], '{}'),
    (3000000017, 'W459N', ARRAY['W459N'], '{}'),
    (1000000000000, 'W459N', ARRAY['W459N'], '{}'),
    (1000000000001, 'W459N', ARRAY['W459N'], '{}'),
    (1000000000000003, 'W459N', ARRAY['W459N'], '{}');
SELECT public.test_store_build() IS NOT NULL AS w459n_built;
RESET client_min_messages;
CREATE TEMP TABLE w459n_ids AS
SELECT g::bigint AS id, true AS present FROM generate_series(946301, 946340) g
UNION ALL
SELECT v.id, v.present FROM (VALUES
    (946345::bigint, true), (950000, true), (3000000017, true),
    (1000000000000, true), (1000000000001, true), (1000000000000003, true),
    (-5, false), (946300, false), (946341, false), (946344, false),
    (946346, false), (949999, false), (950001, false), (2999999999, false),
    (3000000016, false), (3000000018, false), (999999999999, false),
    (1000000000002, false), (1000000000000002, false),
    (1000000000000004, false), (9000000000000000000, false)) v(id, present);
CREATE FUNCTION w459n_has(bigint) RETURNS boolean
LANGUAGE plpgsql AS $$
BEGIN
    RETURN EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = $1);
END $$;
SET enable_seqscan = off;
SELECT count(*) FILTER (WHERE w459n_has(id) IS DISTINCT FROM present) AS w459n_sql_wrong,
       count(*) FILTER (WHERE present) AS w459n_present
  FROM w459n_ids;
RESET enable_seqscan;
SELECT (SELECT array_agg(id ORDER BY id) FROM w459n_ids WHERE present)
       = (SELECT array_agg((r->>'id')::bigint ORDER BY (r->>'id')::bigint)
            FROM pdb_cypher('UNWIND $ids AS i MATCH (n) WHERE id(n) = i RETURN id(n) AS id',
                            jsonb_build_object('ids', (SELECT jsonb_agg(id) FROM w459n_ids))) r)
       AS w459n_cypher_same;
-- Cleanup (scoped)
DROP FUNCTION w459n_has(bigint);
DROP TABLE w459n_ids;
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W459N';
SELECT public.test_store_build() IS NOT NULL AS w459n_cleanup_rebuild;
RESET client_min_messages;
