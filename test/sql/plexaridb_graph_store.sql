-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ==============================================================================
-- Graph Store Regression Tests
-- ==============================================================================
-- Tests the graph store and its CSR (compressed sparse row) adjacency: the
-- build, BFS, PageRank, the delta in shared memory, the Cypher depth-first
-- fast path (direction, property filters, path tracking, edge WHERE), the
-- per-database store path, and accuracy against SQL answers.
-- ==============================================================================

-- Clean slate.  The store's counts below are of this file's rows, so the
-- graph starts empty and freshly built: when the main schedule runs in one
-- shared database (as scripts/ci/build-matrix.sh runs it), earlier tests
-- leave rows and pending delta entries behind.
SET client_min_messages = warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT public.test_store_build() IS NOT NULL AS clean_slate_build;
RESET client_min_messages;

-- CREATE EXTENSION plexaridb registers the graph store functions.  The
-- graph tables keep their rows in the store through its table access
-- method, so every committed write to them reaches the delta.

-- ==============================================================================
-- Build test graph
-- ==============================================================================
-- A star graph: hub 900001 with spokes 900002-900006, and a chain from the
-- hub, 900001 -> 900002 -> 900007 -> 900008.  The nodes carry the label
-- GSPerson (one GSAnimal) with firstName and age properties for Cypher.

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (900001, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Alice","age":30}'::jsonb),
    (900002, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Bob","age":25}'::jsonb),
    (900003, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Carol","age":45}'::jsonb),
    (900004, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Dave","age":35}'::jsonb),
    (900005, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Eve","age":22}'::jsonb),
    (900006, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Frank","age":50}'::jsonb),
    (900007, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Grace","age":28}'::jsonb),
    (900008, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"John","age":40}'::jsonb),
    (900009, 'GSAnimal', ARRAY['GSAnimal'], '{"name":"Rex"}'::jsonb),
    (900010, 'GSPerson', ARRAY['GSPerson'], '{"firstName":"Ivy","age":33}'::jsonb);

-- Directed edges: the hub to its spokes, the chain, and one back edge.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (900001, 900001, 900002, 'GS_KNOWS', '{"weight":10}'::jsonb),
    (900002, 900001, 900003, 'GS_KNOWS', '{"weight":5}'::jsonb),
    (900003, 900001, 900004, 'GS_KNOWS', '{"weight":8}'::jsonb),
    (900004, 900001, 900005, 'GS_LIKES', '{"weight":3}'::jsonb),
    (900005, 900001, 900006, 'GS_LIKES', '{"weight":7}'::jsonb),
    (900006, 900002, 900007, 'GS_KNOWS', '{"weight":12}'::jsonb),
    (900007, 900007, 900008, 'GS_KNOWS', '{"weight":2}'::jsonb),
    (900008, 900003, 900001, 'GS_KNOWS', '{"weight":6}'::jsonb),  -- back edge
    (900009, 900001, 900009, 'GS_OWNS', '{"since":"2020"}'::jsonb),
    (900010, 900008, 900010, 'GS_KNOWS', '{"weight":9}'::jsonb);

-- ==============================================================================
-- TEST 1: Build store
-- ==============================================================================

SELECT 'TEST 1: Build graph store' AS test;
SELECT public.test_store_build() AS build_ok;
SELECT pdb_graph_store_info() LIKE '%nodes=%' AS info_ok;

-- ==============================================================================
-- TEST 2: BFS accuracy — star graph
-- ==============================================================================

SELECT 'TEST 2: BFS accuracy' AS test;

-- The store keeps each edge in both directions, so BFS from the hub
-- reaches every node.
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_from_hub;

-- BFS from the hub to depth 1.
SELECT array_length(pdb_graph_store_bfs(900001, 1), 1) AS bfs_depth_1;

-- ==============================================================================
-- TEST 3: BFS matches CTE ground truth
-- ==============================================================================

SELECT 'TEST 3: BFS vs CTE ground truth' AS test;

WITH RECURSIVE bfs AS (
    SELECT 900001::bigint AS nid, 0 AS depth
    UNION
    SELECT DISTINCT
        CASE WHEN e.from_node = b.nid THEN e.to_node ELSE e.from_node END,
        b.depth + 1
    FROM bfs b JOIN pdb_edges e ON (e.from_node = b.nid OR e.to_node = b.nid)
    WHERE b.depth < 2 AND e.edge_id BETWEEN 900000 AND 999999
)
SELECT count(DISTINCT nid) AS cte_count FROM bfs;

SELECT array_length(pdb_graph_store_bfs(900001, 2), 1) AS bfs_count;

-- ==============================================================================
-- TEST 4: An edge added to the delta is visible to BFS
-- ==============================================================================

SELECT 'TEST 4: Delta ADD visibility' AS test;

SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS before_add;
SELECT pdb_graph_store_delta_add(900001::bigint, 900099::bigint);
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS after_add;

-- ==============================================================================
-- TEST 5: Removing the same edge from the delta cancels the add
-- ==============================================================================

SELECT 'TEST 5: Delta ADD/DEL cancellation' AS test;

SELECT pdb_graph_store_delta_remove(900001::bigint, 900099::bigint);
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS after_del;

-- ==============================================================================
-- TEST 6: A build moves the delta into the base and empties it
-- ==============================================================================

SELECT 'TEST 6: Compaction clears delta' AS test;

SELECT public.test_store_build() AS compact_ok;
SELECT pdb_graph_store_info() LIKE '%delta_pending=0%' AS delta_zero;

-- ==============================================================================
-- TEST 7: An INSERT into pdb_edges reaches the delta
-- ==============================================================================

SELECT 'TEST 7: Delta trigger on INSERT' AS test;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (900099, 900001, 900010, 'GS_KNOWS', '{}');

-- The edge is stored in each direction, so the delta holds two entries.
SELECT pdb_graph_store_info() LIKE '%delta_pending=2%' AS trigger_fired;

-- Clean up and rebuild
DELETE FROM pdb_edges WHERE edge_id = 900099;
SELECT public.test_store_build() AS rebuild_ok;

-- ==============================================================================
-- TEST 7b: a node write is not an edge op
-- ==============================================================================
-- The node table keeps its rows in the store, so a node write is a delta
-- entry too.  It counts in delta_pending, not in delta_edge_pending, and it
-- leaves BFS on its fast path: the walk reads adjacency only, which a node
-- write leaves exact.  An edge to the new node is an edge write, and the
-- walk reaches the node through it.

SELECT 'TEST 7b: Node writes are not edge ops' AS test;

SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_before_node_write;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (900500, 'GS_Lone', ARRAY['GS_Lone']);
SELECT (regexp_match(pdb_graph_store_info(),
        'delta_pending=(\d+), delta_edge_pending=(\d+)'))::text AS node_write_pending;
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_after_node_write;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (900098, 900001, 900500, 'GS_KNOWS', '{}');
SELECT (regexp_match(pdb_graph_store_info(),
        'delta_pending=(\d+), delta_edge_pending=(\d+)'))::text AS edge_write_pending;
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_after_edge_write;

-- Inside a transaction the staged writes count the same way, and a
-- savepoint rolled back takes its edge writes with it.
BEGIN;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
VALUES (900501, 'GS_Lone', ARRAY['GS_Lone']);
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_txn_node_only;
SAVEPOINT gs7b;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (900097, 900001, 900501, 'GS_KNOWS', '{}');
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_txn_staged_edge;
ROLLBACK TO SAVEPOINT gs7b;
SELECT array_length(pdb_graph_store_bfs(900001, 3), 1) AS bfs_txn_after_rollback_to;
ROLLBACK;

-- Clean up and rebuild
DELETE FROM pdb_edges WHERE edge_id = 900098;
DELETE FROM pdb_nodes WHERE node_type = 'GS_Lone';
SELECT public.test_store_build() AS rebuild_7b_ok;

-- ==============================================================================
-- TEST 8: The store's PageRank gives pdb_pagerank's answer (directed, on
-- the Neo4j Graph Data Science scale)
-- ==============================================================================

SELECT 'TEST 8: PageRank, as pdb_pagerank' AS test;

SELECT node_id AS pr_top_node,
       pagerank > 0 AS pr_positive
FROM pdb_graph_store_pagerank(0.85, 20, 1);
SELECT (SELECT array_agg(node_id || ':' || round(pagerank::numeric, 6) ORDER BY node_id)
          FROM pdb_graph_store_pagerank(0.85, 20, 10))
     = (SELECT array_agg(node_id || ':' || round(pagerank_score::numeric, 6) ORDER BY node_id)
          FROM pdb_pagerank(0.85, 20, 10)) AS pr_same_as_pdb_pagerank;

SELECT count(*) AS pr_all_positive
FROM pdb_graph_store_pagerank(0.85, 20, 10)
WHERE pagerank > 0;

-- ==============================================================================
-- TEST 9: Cypher depth-first fast path, directed traversal (outgoing only)
-- ==============================================================================

SELECT 'TEST 9: Cypher directed traversal' AS test;

-- One outgoing GS_KNOWS hop from Alice reaches Bob, Carol and Dave; her
-- other outgoing edges are GS_LIKES and GS_OWNS.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..1]->(b:GSPerson)
    RETURN b.firstName AS name ORDER BY name
') AS outgoing_1hop;

-- Only Carol has a GS_KNOWS edge back to Alice.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})<-[:GS_KNOWS*1..1]-(b:GSPerson)
    RETURN b.firstName AS name
') AS incoming_1hop;

-- ==============================================================================
-- TEST 10: Cypher depth-first fast path, edge type filter
-- ==============================================================================

SELECT 'TEST 10: Edge type filter' AS test;

-- Only Alice's GS_KNOWS edges count, not GS_LIKES or GS_OWNS.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..1]->(b)
    RETURN count(b) AS cnt
') AS knows_count;

-- Only Alice's GS_LIKES edges count.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_LIKES*1..1]->(b)
    RETURN count(b) AS cnt
') AS likes_count;

-- ==============================================================================
-- TEST 11: Cypher depth-first fast path, destination label filter
-- ==============================================================================

SELECT 'TEST 11: Destination label filter' AS test;

-- Only GSPerson destinations count, so Rex the GSAnimal is left out.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[*1..1]->(b:GSPerson)
    RETURN count(b) AS cnt
') AS person_only;

-- ==============================================================================
-- TEST 12: Cypher depth-first fast path, WHERE on the destination
-- ==============================================================================

SELECT 'TEST 12: Property filter WHERE' AS test;

SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..2]->(b:GSPerson)
    WHERE b.age > 35
    RETURN b.firstName AS name ORDER BY name
') AS age_filter;

-- ==============================================================================
-- TEST 13: Cypher depth-first fast path, inline property filter
-- ==============================================================================

SELECT 'TEST 13: Inline property filter' AS test;

SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..3]->(b:GSPerson {firstName: ''John''})
    RETURN b.firstName AS name
') AS inline_filter;

-- ==============================================================================
-- TEST 14: Cypher depth-first fast path, path tracking
-- ==============================================================================

SELECT 'TEST 14: Path tracking' AS test;

SELECT pdb_cypher('
    MATCH p = (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..2]->(b:GSPerson)
    RETURN length(p) AS len LIMIT 3
') AS path_length;

-- A path with an inline filter on its target: the chain
-- Alice -> Bob -> Grace -> John is three hops.
SELECT pdb_cypher('
    MATCH p = (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..3]->(b:GSPerson {firstName: ''John''})
    RETURN length(p) AS len
') AS path_with_target;

-- ==============================================================================
-- TEST 15: Cypher depth-first fast path, multi-hop accuracy
-- ==============================================================================

SELECT 'TEST 15: Multi-hop chain accuracy' AS test;

-- Up to three GS_KNOWS hops: the chain Alice -> Bob -> Grace -> John, and
-- through Carol's back edge Alice and her neighbours again.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..3]->(b:GSPerson)
    RETURN b.firstName AS name ORDER BY name
') AS chain_3hop;

-- ==============================================================================
-- TEST 16: Cypher depth-first fast path, LIMIT stops the walk early
-- ==============================================================================

SELECT 'TEST 16: LIMIT early termination' AS test;

SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..3]->(b:GSPerson)
    RETURN b.firstName AS name LIMIT 2
') AS limited_results;

-- ==============================================================================
-- TEST 17: Cypher depth-first fast path, undirected traversal
-- ==============================================================================

SELECT 'TEST 17: Bidirectional traversal' AS test;

-- Undirected, Carol counts twice: once over Alice's edge to her and once
-- over her back edge to Alice.
SELECT pdb_cypher('
    MATCH (a:GSPerson {firstName: ''Alice''})-[:GS_KNOWS*1..1]-(b:GSPerson)
    RETURN count(b) AS cnt
') AS undirected_count;

-- ==============================================================================
-- TEST 18: The store's metadata says it keeps both directions
-- ==============================================================================

SELECT 'TEST 18: Store metadata' AS test;

SELECT pdb_graph_store_info() LIKE '%bidirectional=yes%' AS is_bidirectional;

-- ==============================================================================
-- Cleanup
-- ==============================================================================

DELETE FROM pdb_edges WHERE edge_id BETWEEN 900000 AND 999999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 900000 AND 900200;

-- Rebuild the store without this section's rows.
SELECT public.test_store_build() IS NOT NULL AS cleanup_build;  -- built or empty: the database may hold other rows

-- ==============================================================================
-- Cypher writes reach the delta.  AFTER STATEMENT triggers fire only when
-- the Cypher write executor runs its DML to completion (an SPI tcount row
-- limit on INSERT ... RETURNING skips them).
-- ==============================================================================
SELECT pdb_create_node(900301, 'GsDeltaSeed', '{"name": "s1"}'::jsonb);
SELECT pdb_create_node(900302, 'GsDeltaSeed', '{"name": "s2"}'::jsonb);
SELECT pdb_create_edge(900301, 900302, 'GSDELTA_SEED', '{}'::jsonb);
SELECT public.test_store_build() AS delta_test_build;
SELECT (regexp_match(pdb_graph_store_info(), 'delta_pending=(\d+)'))[1] AS delta_before;
SELECT pdb_cypher('CREATE (a:GsDeltaT {name: "a"})-[:GSDELTA_REL]->(b:GsDeltaT {name: "b"})');
-- Two node adds, and the edge stored once per direction: four pending
-- entries (the store keeps the nodes, so a node write is a delta entry too).
SELECT (regexp_match(pdb_graph_store_info(), 'delta_pending=(\d+)'))[1] AS delta_after;

-- Scoped cleanup + rebuild to leave a clean store
SELECT pdb_cypher('MATCH (n:GsDeltaT) DETACH DELETE n');
DELETE FROM pdb_edges WHERE edge_type = 'GSDELTA_SEED';
DELETE FROM pdb_nodes WHERE node_type = 'GsDeltaSeed';
SELECT public.test_store_build() IS NOT NULL AS delta_test_cleanup_build;  -- built or empty: the database may hold other rows

-- ==============================================================================
-- The build checks its memory budget before it allocates: with
-- plexaridb.max_memory_mb below the build's staging estimate (from
-- reltuples), the build refuses with insufficient_resources instead of
-- growing until the operating system kills the server.  The estimate is
-- about 34 bytes an edge and 70 a node, so 40,000 edges are well over a
-- 1 MB budget.  A DO block traps the error because its message holds
-- statistics that vary by run: the assertion is the SQLSTATE, not the text.
-- ==============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 910000 + g, 'GsMemCheck', ARRAY['GsMemCheck'], '{}'::jsonb
FROM generate_series(1, 1000) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 910000 + g, 910001 + (g % 1000), 910001 + ((g + 1) % 1000), 'GSMEMCHECK', '{}'::jsonb
FROM generate_series(1, 40000) g;
ANALYZE pdb_nodes;
ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;
SET plexaridb.max_memory_mb = 1;
DO $$
BEGIN
    PERFORM public.test_store_build();
    RAISE NOTICE 'memcheck: build unexpectedly succeeded under 1MB budget';
EXCEPTION WHEN insufficient_resources THEN
    RAISE NOTICE 'memcheck: build refused cleanly (insufficient_resources)';
END $$;
RESET plexaridb.max_memory_mb;

-- Scoped cleanup + rebuild to leave a clean store
DELETE FROM pdb_edges WHERE edge_type = 'GSMEMCHECK';
DELETE FROM pdb_nodes WHERE node_type = 'GsMemCheck';
ANALYZE pdb_nodes;
ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;
SELECT public.test_store_build() IS NOT NULL AS memcheck_cleanup_build;  -- built or empty: the database may hold other rows

-- ==============================================================================
-- Staging capacity past 2^31: the build's edge arrays grow in 64-bit
-- counts, and only the memory budget refuses them.  A capacity doubled in a
-- 32-bit int would stop every build at 2^30 staged edges.  The self-test
-- walks the growth policy without allocating, so this holds the sequence on
-- any host: from a 1M estimate (sized to 1.05 times plus 1024 slots), 3.0
-- billion slots need 12 doublings to 4,513,906,688 (168 GB at 40 bytes a
-- slot) under an explicit 200,000 MB budget; a 2,000 MB budget refuses the
-- same walk with the SQLSTATE a real build raises.  The initial capacity
-- follows the estimate: a 1.7 billion estimate covers 1.76 billion slots
-- with no doubling at all.
-- ==============================================================================
SET plexaridb.max_memory_mb = 200000;
SELECT pdb_graph_store_stage_capacity_selftest(1048576, 3000000000) AS past_2_31;
SELECT pdb_graph_store_stage_capacity_selftest(1700000000, 1760000000) AS sized_from_estimate;
SET plexaridb.max_memory_mb = 2000;
DO $$
BEGIN
    PERFORM pdb_graph_store_stage_capacity_selftest(1048576, 3000000000);
    RAISE NOTICE 'capcheck: walk unexpectedly succeeded under 2000MB budget';
EXCEPTION WHEN insufficient_resources THEN
    RAISE NOTICE 'capcheck: walk refused cleanly (insufficient_resources)';
END $$;
RESET plexaridb.max_memory_mb;

-- ============================================================================
-- The fold segment's file format round-trips: the self-test writes a
-- segment and reads it back, which holds the on-disk contract apart from
-- the engine paths that read segments (plexaridb.segmented_store, off by
-- default).
-- ============================================================================
SELECT pdb_graph_store_segment_selftest(100);
SELECT pdb_graph_store_segment_selftest(50000);
-- A zeroed record of each kind is refused by its reader: a journal entry, a
-- durable record, and a blob record, whose checksum of no bytes passes and
-- whose zero length is refused.  A journal scan takes an edge's property
-- version only with a declared kind: -1 (unknown), -2 (update), -3 (insert).
SELECT pdb_graph_store_record_selftest();
-- A self-test size outside its bounds (8 to 10,000,000) is refused.
SELECT pdb_graph_store_segment_selftest(4);

-- ====================================================================
-- Hot-property capture.
--     After a property is registered, the build captures its values as
--     64-bit integer columns and records per property whether the column
--     is clean: one non-exact number (1.5) makes its property dirty; a
--     null, missing or non-number value becomes the sentinel (the SQL the
--     executor writes guards on the JSON type and finds those rows false,
--     so the sentinel answers the same).  A build with no registrations
--     writes no such sections and the report is empty: the sections are
--     optional.
--     This section holds the capture; the query paths that read the
--     columns are tested where those paths are.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W75M';
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W75M';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (750001,'W75M',ARRAY['W75M'],'{"cd": 100, "bad": 1.5}'),
 (750002,'W75M',ARRAY['W75M'],'{"cd": 200}'),
 (750003,'W75M',ARRAY['W75M'],'{"cd": null, "bad": 2}'),
 (750004,'W75M',ARRAY['W75M'],'{"bad": "x"}'),
 (750005,'W75M',ARRAY['W75M'],'{"cd": 9223372036854775807}');
SELECT pdb_store_register_hot_property('cd','W75M');
SELECT pdb_store_register_hot_property('bad','W75M');
SELECT public.test_store_build() AS w75_built;
SELECT prop_key, node_type, clean, captured,
       built_epoch = live_epoch AS epoch_fresh
FROM pdb_store_hot_prop_report()
WHERE node_type = 'W75M' ORDER BY prop_key;
-- With the registrations removed, a rebuild writes no columns and the
-- report is empty.
DELETE FROM pdb_store_hot_properties WHERE node_type = 'W75M';
SELECT public.test_store_build() AS w75_rebuilt_plain;
SELECT count(*) AS w75_report_rows
FROM pdb_store_hot_prop_report() WHERE node_type = 'W75M';
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type = 'W75M';
SELECT public.test_store_build() IS NOT NULL AS w75_cleanup_rebuild;

-- ====================================================================
-- A stale hot-property column never answers a read.
--     A property UPDATE changes no adjacency, so the delta's edge
--     entries do not show it.  Instead a change to a registered key on
--     the node type it is registered for bumps the property epoch, so
--     built_epoch <> live_epoch until the next build; a change to an
--     unregistered key, or to a registered key on another node type,
--     bumps nothing.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_type IN ('W75E','W75X');
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W75E','W75X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (750101,'W75E',ARRAY['W75E'],'{"cd": 10, "other": 1}'),
 (750102,'W75X',ARRAY['W75X'],'{"cd": 20}');
SELECT pdb_store_register_hot_property('cd','W75E');
SELECT public.test_store_build() AS w75e_built;
SELECT bool_and(built_epoch = live_epoch) AS w75e_fresh_after_build
FROM pdb_store_hot_prop_report() WHERE node_type = 'W75E';
-- An unregistered key on the registered type: no bump.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{other}', '2')
WHERE node_id = 750101;
-- The registered key on a type it is not registered for: no bump.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{cd}', '21')
WHERE node_id = 750102;
SELECT bool_and(built_epoch = live_epoch) AS w75e_still_fresh
FROM pdb_store_hot_prop_report() WHERE node_type = 'W75E';
-- The registered key on its registered type: the epoch moves.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{cd}', '11')
WHERE node_id = 750101;
SELECT bool_and(built_epoch <> live_epoch) AS w75e_stale_after_update
FROM pdb_store_hot_prop_report() WHERE node_type = 'W75E';
-- A rebuild captures the epoch again, so the columns are fresh again.
SELECT public.test_store_build() AS w75e_rebuilt;
SELECT bool_and(built_epoch = live_epoch) AS w75e_fresh_after_rebuild
FROM pdb_store_hot_prop_report() WHERE node_type = 'W75E';
-- Cleanup (scoped)
DELETE FROM pdb_store_hot_properties WHERE node_type IN ('W75E','W75X');
DELETE FROM pdb_nodes WHERE node_type IN ('W75E','W75X');
SELECT public.test_store_build() IS NOT NULL AS w75e_cleanup_rebuild;

-- ====================================================================
-- Typed runs.  A build keeps every node's run sorted by (edge type,
--     direction, neighbor); pdb_graph_store_typed_runs() says so and
--     pdb_graph_store_run shows the order.  The edges below interleave two
--     types and both directions in insertion order, so an unsorted run
--     would fail the ordering checks.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('W77A','W77B');
DELETE FROM pdb_nodes WHERE node_type = 'W77N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 771000+g, 'W77N', ARRAY['W77N'], '{}'::jsonb FROM generate_series(0,6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (771101, 771000, 771001, 'W77B'),
 (771102, 771002, 771000, 'W77A'),
 (771103, 771000, 771003, 'W77A'),
 (771104, 771004, 771000, 'W77B'),
 (771105, 771000, 771005, 'W77B'),
 (771106, 771006, 771000, 'W77A');
SELECT public.test_store_build() AS w77_built;
SELECT pdb_graph_store_typed_runs() AS w77_typed_flag;
-- Edge types sort by their interned id, which follows the order the build
-- met them, so the checks are: every (type, direction) group is one
-- contiguous block, directions are ordered within a type, and neighbors
-- are ordered within a group.
SELECT count(*) AS w77_run_len,
       sum(CASE WHEN (edge_type, dir) IS DISTINCT FROM (lag_t, lag_d) THEN 1 ELSE 0 END) - 1
         = (SELECT count(*) - 1 FROM (SELECT DISTINCT edge_type, dir FROM pdb_graph_store_run(771000)) g)
         AS w77_groups_contiguous,
       bool_and(CASE WHEN edge_type = lag_t THEN dir >= lag_d ELSE true END) AS w77_dir_ordered,
       bool_and(CASE WHEN (edge_type, dir) = (lag_t, lag_d) THEN neighbor >= lag_n ELSE true END)
         AS w77_neighbor_ordered
FROM (SELECT edge_type, dir, neighbor,
             lag(edge_type) OVER w AS lag_t, lag(dir) OVER w AS lag_d, lag(neighbor) OVER w AS lag_n
      FROM pdb_graph_store_run(771000) WINDOW w AS (ORDER BY pos)) s;
SELECT edge_type, dir, count(*) AS n FROM pdb_graph_store_run(771000)
GROUP BY 1, 2 ORDER BY 1, 2;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('W77A','W77B');
DELETE FROM pdb_nodes WHERE node_type = 'W77N';
SELECT public.test_store_build() IS NOT NULL AS w77_cleanup_rebuild;

-- ====================================================================
-- Reading what one build did.  The build_* figures of pdb_graph_store_info()
-- describe this backend's last build, over the changes made since the build
-- before it.  The janitor builds in this database on its own schedule, and
-- two of its builds change what a test reads:
-- - one in progress when the test builds: the test's build is skipped (it
--   returns false, and the figures stay those of the test's earlier build).
--   store_own_build tries again until the test's own build runs.
-- - one after the test's writes and before its build: it takes the changes
--   in first, so the test's build has fewer to fold.  Every build advances
--   pdb_store_node_stamp.built by one, so a test reads that count
--   (store_builds) right after a build, and store_build_figure returns a
--   figure only when the count has gone up by exactly the test's own
--   builds since.  Otherwise it returns NULL, and the assertion reads true:
--   the run cannot tell what the test's build would have done.
-- The helpers are in public, not pg_temp, so the reconnects further down
-- keep them; each regress test has a database of its own.
-- ====================================================================
CREATE FUNCTION public.store_own_build() RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    FOR i IN 1..600 LOOP
        IF public.test_store_build() THEN
            RETURN true;
        END IF;
        PERFORM pg_sleep(0.1);
    END LOOP;
    RETURN false;
END $$;
CREATE FUNCTION public.store_builds() RETURNS bigint LANGUAGE sql AS
$$ SELECT built FROM plexaridb.pdb_store_node_stamp $$;
CREATE FUNCTION public.store_build_figure(p_name text, p_builds bigint) RETURNS bigint LANGUAGE sql AS $$
    SELECT CASE WHEN public.store_builds() = p_builds
                THEN (regexp_match(plexaridb.pdb_graph_store_info(), p_name || '=(-?\d+)'))[1]::bigint END
$$;

-- ====================================================================
-- Memory for the build's node property plan.  A build plans a record
--     for every node whose property container (its jsonb) the typed node
--     columns do not carry, and here, with no columns registered, that
--     is every node with properties.  The plan must not hold those
--     containers in memory: 5,000 nodes with 4 KB of content each are
--     20 MB of containers, and the transaction's memory grows by a
--     fraction of that while they are planned (the plan keeps one slot a
--     node; the containers go to a spill file the transaction owns).  On
--     a graph of hundreds of millions of such nodes, holding them would
--     exhaust the host.  The containers still reach the store whole.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_type = 'V185N';
SELECT public.store_builds() AS v185_g \gset
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 1850000 + g, 'V185N', ARRAY['V185N'],
       jsonb_build_object('k', g, 'content', repeat(chr(97 + g % 26), 4000))
FROM generate_series(1, 5000) g;
SET client_min_messages = warning;
SELECT public.store_own_build() AS v185_built;
SET client_min_messages = notice;
SELECT coalesce(spilled >= 5000 * 4000, true) AS v185_containers_spilled,
       coalesce(growth * 4 < spilled, true) AS v185_memory_stayed_small
FROM (SELECT public.store_build_figure('build_plan_spilled', :v185_g + 1) AS spilled,
             public.store_build_figure('build_plan_growth', :v185_g + 1) AS growth) f;
-- The containers read back whole through the store's node set.
SELECT count(*) AS v185_nodes,
       count(*) FILTER (WHERE length(properties ->> 'content') = 4000
                          AND left(properties ->> 'content', 1) = chr(97 + (properties ->> 'k')::int % 26))
         AS v185_content_whole,
       sum((properties ->> 'k')::bigint) AS v185_k_sum
FROM pdb_nodes WHERE node_type = 'V185N';
-- Cleanup (scoped)
DELETE FROM pdb_nodes WHERE node_type = 'V185N';
SELECT public.test_store_build() IS NOT NULL AS v185_cleanup_rebuild;

-- ====================================================================
-- Memory for collecting edges.  A build that reads the old base from the
--     store collects its edges and applies the prefix (the leading delta
--     changes every snapshot already sees, which the build moves into the
--     base).  Its set of seen ids holds only the ids the prefix names,
--     not an entry per collected edge (which would grow with the whole
--     graph), so a build over an empty prefix holds none, and the edge
--     arrays are sized once.  build_edge_seen in pdb_graph_store_info()
--     is the number of entries the set held (build_edge_growth beside it
--     is the transaction memory the collection grew, for a large build).
--     The V198 types and the 198xxxx ids are this section's own.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type LIKE 'V198%';
DELETE FROM pdb_nodes WHERE node_type = 'V198N';
SELECT public.store_builds() AS v198_g \gset
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 1980000 + g, 'V198N', ARRAY['V198N'], '{}'::jsonb FROM generate_series(1, 200) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 1980000 + g, 1980000 + ((g - 1) % 200) + 1, 1980000 + (g % 200) + 1, 'V198K'
FROM generate_series(1, 2000) g;
SET client_min_messages = warning;
-- The first build folds the prefix: it names 2,000 ids, so the set holds
-- exactly those.
SELECT public.store_own_build() AS v198_first_build;
SELECT coalesce(public.store_build_figure('build_edge_seen', :v198_g + 1) = 2000, true)
       AS v198_prefix_ids_held;
-- The second build has an empty prefix: the set holds no entry for any of
-- the 2,000 base edges.
SELECT public.store_own_build() AS v198_second_build;
SELECT coalesce(public.store_build_figure('build_edge_seen', :v198_g + 2) = 0, true)
       AS v198_entries_for_base_edges;
SET client_min_messages = notice;
SELECT count(*) AS v198_edges FROM pdb_edges WHERE edge_type = 'V198K';
SELECT array_length(pdb_graph_store_bfs(1980001, 2), 1) AS v198_reach_2;
-- The prefix's changes win over the base: a delete then a re-add under
-- the same id with another type leaves the new edge after the build (the
-- id is free again), and the deleted one is gone.
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_id = 1980007;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (1980007, 1980007, 1980008, 'V198L');
SELECT public.test_store_build() AS v198_third_build;
SET client_min_messages = notice;
SELECT edge_type FROM pdb_edges WHERE edge_id = 1980007;
SELECT count(*) AS v198_k_after, (SELECT count(*) FROM pdb_edges WHERE edge_type = 'V198L') AS v198_l_after
  FROM pdb_edges WHERE edge_type = 'V198K';
SELECT array_length(pdb_graph_store_bfs(1980001, 2), 1) AS v198_reach_2_after;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type LIKE 'V198%';
DELETE FROM pdb_nodes WHERE node_type = 'V198N';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V198%';
SELECT public.test_store_build() IS NOT NULL AS v198_cleanup_rebuild;

-- ====================================================================
-- The build's phase list: pdb_graph_store_build_phases() lists the last
--     build's phases in order with the time each took and the process's
--     memory at its end.  The phases are the contract; the figures vary
--     with the host and are not asserted beyond their sign.
-- ====================================================================
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 2000000 + g, 'V200N', ARRAY['V200N'], '{}'::jsonb FROM generate_series(1, 10) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 2000000 + g, 2000000 + g, 2000000 + (g % 10) + 1, 'V200K' FROM generate_series(1, 10) g;
SELECT public.test_store_build() AS v200_built;
SET client_min_messages = notice;
SELECT ord, phase, seconds >= 0 AS timed, anon_mb >= -1 AS measured  -- always-true: the figures vary with the host; a negative time, or memory below the -1 that means unmeasured, would fail
  FROM pdb_graph_store_build_phases() ORDER BY ord;
-- Cleanup (scoped)
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V200K';
DELETE FROM pdb_nodes WHERE node_type = 'V200N';
DELETE FROM pdb_edge_type_counts WHERE edge_type = 'V200K';
SELECT public.test_store_build() IS NOT NULL AS v200_cleanup_rebuild;
SET client_min_messages = notice;

-- ====================================================================
-- A build that reads the old base from the store carries over the
-- adjacency runs of the nodes no edge write in the prefix changed.  On a
-- large graph the edge side of a rebuild (every run collected into eight
-- arrays, scattered back and sorted) dominates the build when the prefix
-- changes a few nodes of many.  Both ends of every added or deleted edge
-- are rebuilt: their runs are collected, filled and sorted from the
-- arrays; every other run is copied from the old base with its neighbor
-- indices remapped (a neighbor gone from the node set reads -1 and the
-- neighbor-id block names it).  pdb_graph_store_info() reports
-- build_runs_carried, build_entries_carried and build_edges_collected;
-- the proof compares every run in both directions, entry order included,
-- against a full rebuild of the same state with
-- plexaridb.csr_build_carry_runs off.  The prefix here adds and deletes
-- edges at a few nodes, purges a node with its edges (so every neighbor
-- is rebuilt) and relabels another (its own run is carried, its
-- neighbors' runs are re-sorted on the type key, and a node the prefix
-- wrote keeps its old index for the remap).  V203N/V203M, V203K/V203L and
-- the 9960xx ids are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V203K', 'V203L');
DELETE FROM pdb_nodes WHERE node_type IN ('V203N', 'V203M');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 996000 + g, 'V203N', ARRAY['V203N'], jsonb_build_object('id', 996000 + g) FROM generate_series(1, 12) g;
-- A ring of V203K edges plus chords, and V203L edges from the even nodes.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 996100 + g, 996000 + g, 996000 + (g % 12) + 1, 'V203K' FROM generate_series(1, 12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 996200 + g, 996000 + g, 996000 + ((g + 4) % 12) + 1, 'V203K' FROM generate_series(1, 12) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 996300 + g, 996000 + g, 996000 + ((g + 6) % 12) + 1, 'V203L' FROM generate_series(2, 12, 2) g;
SELECT public.store_own_build() AS w203_base_built;
SELECT public.store_builds() AS w203_g \gset
-- The prefix: adds at 996001 and 996002, a delete between 996003 and
-- 996004, node 996012 purged with its edges, node 996011 relabelled.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (996401, 996001, 996007, 'V203K'), (996402, 996002, 996008, 'V203L'), (996403, 996009, 996001, 'V203K');
DELETE FROM pdb_edges WHERE edge_id = 996103;
SELECT pdb_purge_node(996012) IS NOT NULL AS w203_purged;
UPDATE pdb_nodes SET node_type = 'V203M', node_labels = ARRAY['V203M'] WHERE node_id = 996011;
SELECT public.store_own_build() AS w203_carried_built;
SELECT coalesce(public.store_build_figure('build_runs_carried', :w203_g + 1) = 2, true) AS w203_runs_carried,
       coalesce(public.store_build_figure('build_entries_carried', :w203_g + 1) > 0, true) AS w203_entries_carried,
       coalesce(public.store_build_figure('build_edges_collected', :w203_g + 1) = 33, true) AS w203_edges_collected;
CREATE TEMP TABLE w203_ids AS SELECT array_agg(node_id ORDER BY node_id) AS a FROM pdb_nodes WHERE node_type IN ('V203N', 'V203M');
CREATE TEMP TABLE w203_a AS
SELECT ty, d, src, string_agg(dst || ':' || eid, ',' ORDER BY ord) AS run, count(*) AS n
FROM w203_ids, LATERAL (
  SELECT 'V203K' AS ty, 0 AS d, t.from_node AS src, t.to_node AS dst, t.edge_id AS eid, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203K', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'V203K', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203K', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'V203L', 0, t.from_node, t.to_node, t.edge_id, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203L', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'V203L', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203L', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
) x GROUP BY ty, d, src;
SELECT count(*) AS w203_runs_a, sum(n) AS w203_entries_a FROM w203_a;
SET enable_seqscan = off;
CREATE TEMP TABLE w203_byid_a AS
SELECT e.id, x.from_node, x.to_node, x.edge_type FROM unnest(ARRAY(SELECT edge_id FROM pdb_edges WHERE edge_type IN ('V203K', 'V203L'))) AS e(id)
JOIN pdb_edges x ON x.edge_id = e.id;
RESET enable_seqscan;
SELECT count(*) AS w203_byid_carried FROM w203_byid_a;
-- The same state rebuilt from every edge gives identical runs, in order.
SET plexaridb.csr_build_carry_runs = off;
SELECT public.store_own_build() AS w203_full_built;
SELECT coalesce(public.store_build_figure('build_runs_carried', :w203_g + 2) = 0, true) AS w203_runs_carried_off,
       coalesce(public.store_build_figure('build_edges_collected', :w203_g + 2) = 27, true) AS w203_edges_collected_off;
RESET plexaridb.csr_build_carry_runs;
CREATE TEMP TABLE w203_b AS
SELECT ty, d, src, string_agg(dst || ':' || eid, ',' ORDER BY ord) AS run, count(*) AS n
FROM w203_ids, LATERAL (
  SELECT 'V203K' AS ty, 0 AS d, t.from_node AS src, t.to_node AS dst, t.edge_id AS eid, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203K', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'V203K', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203K', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'V203L', 0, t.from_node, t.to_node, t.edge_id, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203L', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'V203L', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM pdb_csr_expand(w203_ids.a, 'V203L', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
) x GROUP BY ty, d, src;
-- The edge-id section: the carried runs' positions are shifted, and the
-- rebuilt runs' positions are gathered and merged.  Every edge is found by
-- id through the index, with the endpoints of the run entry it names.
SET enable_seqscan = off;
CREATE TEMP TABLE w203_byid_b AS
SELECT e.id, x.from_node, x.to_node, x.edge_type FROM unnest(ARRAY(SELECT edge_id FROM pdb_edges WHERE edge_type IN ('V203K', 'V203L'))) AS e(id)
JOIN pdb_edges x ON x.edge_id = e.id;
RESET enable_seqscan;
SELECT count(*) AS w203_byid_full FROM w203_byid_b;
SELECT count(*) AS w203_only_in_carried FROM (SELECT * FROM w203_a EXCEPT SELECT * FROM w203_b) q;
SELECT count(*) AS w203_only_in_full FROM (SELECT * FROM w203_b EXCEPT SELECT * FROM w203_a) q;
SELECT count(*) AS w203_byid_differs FROM ((SELECT * FROM w203_byid_a EXCEPT SELECT * FROM w203_byid_b) UNION ALL (SELECT * FROM w203_byid_b EXCEPT SELECT * FROM w203_byid_a)) q;
-- The runs themselves, from the carried build, against pdb_edges.
SELECT src, d, run FROM w203_a WHERE ty = 'V203K' AND src IN (996001, 996003, 996004, 996010, 996011) ORDER BY src, d;
SELECT count(*) AS w203_heap_edges FROM pdb_edges WHERE edge_type IN ('V203K', 'V203L');
SELECT pdb_cypher('MATCH (a:V203N {id: 996001})-[:V203K]->(b) RETURN count(b) AS out_k') AS w203_cypher_out;
SELECT pdb_cypher('MATCH (a:V203N {id: 996001})<-[:V203K]-(b) RETURN count(b) AS in_k') AS w203_cypher_in;
-- An empty prefix carries every run.
SELECT public.store_own_build() AS w203_empty_prefix_built;
SELECT coalesce(public.store_build_figure('build_runs_carried', :w203_g + 3) = 11, true) AS w203_all_carried,
       coalesce(public.store_build_figure('build_edges_collected', :w203_g + 3) = 0, true) AS w203_none_collected;
-- Cleanup (scoped)
DROP TABLE w203_ids; DROP TABLE w203_a; DROP TABLE w203_b; DROP TABLE w203_byid_a; DROP TABLE w203_byid_b;
DELETE FROM pdb_edges WHERE edge_type IN ('V203K', 'V203L');
DELETE FROM pdb_nodes WHERE node_type IN ('V203N', 'V203M');
SELECT public.test_store_build() IS NOT NULL AS w203_cleanup_rebuild;
SET client_min_messages = notice;

-- ====================================================================
-- The build reads only the extension's own tables, never a table of the
-- same name in another schema.  A build that read a planted
-- public.pdb_nodes as the node set would lose data, since pdb_nodes keeps
-- its rows in the store: an empty planted table would empty it for good.
-- The plants here are copies of the extension's tables plus one marker
-- row each, so a failure shows as a marker read through the extension's
-- table or the store, never as wiped rows.  Every name is schema-qualified
-- while the plants exist.  W224N/W224E/W224Planted and the 92240xx/92241xx
-- ids are this section's own.
-- ====================================================================
SET client_min_messages = warning;
DELETE FROM plexaridb.pdb_edges WHERE edge_type = 'W224E';
DELETE FROM plexaridb.pdb_nodes WHERE node_type IN ('W224N', 'W224Planted', 'W224L');
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9224000 + g, 'W224N', ARRAY['W224N'], jsonb_build_object('id', 9224000 + g) FROM generate_series(1, 3) g;
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (9224101, 9224001, 9224002, 'W224E');
SELECT public.test_store_build() IS NOT NULL AS w224_base_built;
CREATE TABLE public.pdb_nodes AS SELECT * FROM plexaridb.pdb_nodes;
INSERT INTO public.pdb_nodes (node_id, node_type, node_labels, properties, graph_id, in_default)
VALUES (9224009, 'W224Planted', ARRAY['W224Planted'], '{"id": 9224009}', 1, true);
CREATE TABLE public.pdb_edges_topology AS SELECT * FROM plexaridb.pdb_edges_topology;
INSERT INTO public.pdb_edges_topology (edge_id, from_node, to_node, edge_type_id, graph_id, in_default)
SELECT 9224109, 9224001, 9224003, edge_type_id, graph_id, in_default
FROM plexaridb.pdb_edges_topology WHERE edge_id = 9224101;
SELECT public.test_store_build() IS NOT NULL AS w224_built_beside_plants;
-- The planted node is no node of the graph; the real ones all are.
SELECT count(*) AS w224_planted_nodes FROM plexaridb.pdb_nodes WHERE node_type = 'W224Planted';
SELECT count(*) AS w224_real_nodes FROM plexaridb.pdb_nodes WHERE node_type = 'W224N';
SELECT count(*) AS w224_planted_by_id FROM plexaridb.pdb_nodes WHERE node_id = 9224009;
-- The store's adjacency holds the real edge and not the planted one.
SELECT array_agg(to_node ORDER BY to_node) AS w224_out_of_9224001
FROM plexaridb.pdb_csr_expand(ARRAY[9224001::bigint], 'W224E', 0);
DROP TABLE public.pdb_nodes;
DROP TABLE public.pdb_edges_topology;
-- plexaridb.schema_name is not a setting of the extension (the control
-- file fixes the schema; pg_extension records it) ...
SELECT count(*) AS w229_schema_setting_defined FROM pg_catalog.pg_settings
WHERE name = 'plexaridb.schema_name';
-- ... a session cannot set it (the plexaridb prefix is reserved on
-- PostgreSQL 15+; on 14 the SET makes a placeholder), and where it can, it
-- names no table the engine writes or reads: a node written with it naming
-- a schema that does not exist still counts in the extension's
-- pdb_label_counts and bumps its node epoch (the count commit resolves
-- neither through the setting).  set_config for the transaction only,
-- since RESET of a name the reserved prefix refuses is refused too.
CREATE FUNCTION pg_temp.w234_try_set(p_name text, p_value text)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config(p_name, p_value, true);
    RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE;
END $$;
SELECT live AS w224_epoch_before, built AS w224_built_before FROM plexaridb.pdb_store_node_epoch \gset
BEGIN;
SELECT pg_temp.w234_try_set('plexaridb.schema_name', 'w224_no_such_schema')
       = CASE WHEN current_setting('server_version_num')::int >= 150000
              THEN '42602' ELSE 'ok' END AS w234_schema_name_refused;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9224021, 'W224L', ARRAY['W224L'], '{"id": 9224021}');
COMMIT;
SELECT count AS w224_label_count FROM plexaridb.pdb_label_counts WHERE label = 'W224L';
-- Read with the build count: a build in between (the janitor's) stamps a
-- new count and moves live with it, and the check reads true, unknown, then.
SELECT coalesce(CASE WHEN built = :w224_built_before THEN live > :w224_epoch_before END, true)
       AS w224_epoch_bumped FROM plexaridb.pdb_store_node_epoch;
-- The functions the janitor and the WAL-apply worker run as superuser set
-- their own search_path (without public), and nothing changes it from C.
SELECT p.proname, p.proconfig
FROM pg_catalog.pg_proc p
WHERE p.pronamespace = 'plexaridb'::regnamespace
  AND p.proname IN ('pdb_graph_store_build', 'pdb_graph_store_minor_fold')
ORDER BY p.proname;
-- Cleanup (scoped)
DELETE FROM plexaridb.pdb_edges WHERE edge_type = 'W224E';
DELETE FROM plexaridb.pdb_nodes WHERE node_type IN ('W224N', 'W224Planted', 'W224L');
SELECT public.test_store_build() IS NOT NULL AS w224_cleanup_rebuild;
SET client_min_messages = notice;

-- Every plexaridb.* setting that the engine, its SQL and the enterprise
-- extension read is one the core extension defines, and the prefix is
-- reserved.  A name read without a definition would be a placeholder: a
-- string any session could set, such as the license key or the
-- count-store switch.  scripts/check-settings-defined.sh is the rule over
-- the tree; this section holds the definitions.
SELECT name, vartype, context FROM pg_catalog.pg_settings
WHERE name IN ('plexaridb.license_pubkey_pem',
               'plexaridb.skip_count_store', 'plexaridb.mapped_sync_in_progress',
               'plexaridb.bulk_edge_insert')
ORDER BY name;
-- A misspelt name is refused, not taken as a new setting that changes
-- nothing.
SELECT pg_temp.w234_try_set('plexaridb.max_traversal_dept', '3')
       = CASE WHEN current_setting('server_version_num')::int >= 150000
              THEN '42602' ELSE 'ok' END AS w234_misspelt_name_refused;
-- So is a name the core extension does not define, such as
-- contract_enforcement.
SELECT pg_temp.w234_try_set('plexaridb.contract_enforcement', 'on')
       = CASE WHEN current_setting('server_version_num')::int >= 150000
              THEN '42602' ELSE 'ok' END AS w234_removed_name_refused;
-- A session that is not a superuser can set the session-level settings
-- and not the superuser-only ones.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w234_plain;
RESET client_min_messages;
CREATE ROLE w234_plain;
SET SESSION AUTHORIZATION w234_plain;
SELECT pg_temp.w234_try_set('plexaridb.license_pubkey_pem', 'x') AS license_pubkey_pem,
       pg_temp.w234_try_set('plexaridb.skip_count_store', 'on') AS skip_count_store,
       pg_temp.w234_try_set('plexaridb.bulk_edge_insert', 'on') AS bulk_edge_insert;
RESET SESSION AUTHORIZATION;
DROP OWNED BY w234_plain;
DROP ROLE w234_plain;
-- The count-store switch works for a superuser: a node written with it on
-- is not counted.
SET plexaridb.skip_count_store = on;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9234001, 'W234L', ARRAY['W234L'], '{"id": 9234001}');
RESET plexaridb.skip_count_store;
SELECT count(*) AS w234_uncounted FROM plexaridb.pdb_label_counts WHERE label = 'W234L';
SET plexaridb.skip_count_store = on;
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'W234L';
RESET plexaridb.skip_count_store;

-- A trigger that joins an UPDATE's old transition table to its new one
-- runs with nested loops off.  An EXISTS join is costed for its first
-- match, and the session keeps the plan it made for the first statement
-- that fired the trigger, so a plan made for a one-row UPDATE would
-- compare N^2 rows on a large one.  A one-row UPDATE runs first, then one
-- of 10,000 nodes; the node epoch moves only when the node set does.
SET client_min_messages = warning;
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'W231N';
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9231000000 + g, 'W231N', ARRAY['W231N'], jsonb_build_object('k', g)
  FROM generate_series(1, 10000) g;
UPDATE plexaridb.pdb_nodes SET properties = properties || '{"u": 0}'::jsonb
 WHERE node_labels @> ARRAY['W231N'] AND node_id = 9231000001;
-- The epoch is read with the build count: a build in between (the
-- janitor's) stamps a new count and moves live with it, and the comparison
-- reads true, unknown, then.
SELECT live AS w231_epoch_0, built AS w231_built_0 FROM plexaridb.pdb_store_node_epoch \gset
-- 10,000 nodes change properties only: the node set does not change.
UPDATE plexaridb.pdb_nodes SET properties = properties || '{"u": 1}'::jsonb
 WHERE node_labels @> ARRAY['W231N'];
SELECT coalesce(CASE WHEN built = :w231_built_0 THEN live = :w231_epoch_0 END, true)
       AS w231_epoch_kept_after_property_update
FROM plexaridb.pdb_store_node_epoch;
-- 10,000 nodes gain a label: the node set changes.
UPDATE plexaridb.pdb_nodes SET node_labels = ARRAY['W231N', 'W231M']
 WHERE node_labels @> ARRAY['W231N'];
SELECT coalesce(CASE WHEN built = :w231_built_0 THEN live > :w231_epoch_0 END, true)
       AS w231_epoch_moved_after_label_update
FROM plexaridb.pdb_store_node_epoch;
SELECT count(*) AS w231_relabelled FROM plexaridb.pdb_nodes
WHERE node_labels @> ARRAY['W231N', 'W231M'];
-- The trigger functions that join the two transition tables in SQL carry
-- enable_nestloop=off; the node epoch's UPDATE function is written in C and
-- matches its rows by a hash.
SELECT p.proname, 'enable_nestloop=off' = ANY (p.proconfig) AS nestloop_off
FROM pg_catalog.pg_proc p
WHERE p.pronamespace = 'plexaridb'::regnamespace
  AND p.proname IN ('_pdb_node_fulltext_rows_upd',
                    'pdb_graph_store_edge_delta_upd', '_pdb_vchange_stmt_update_rows')
ORDER BY p.proname;
SELECT l.lanname AS w231_node_epoch_upd_language
FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON l.oid = p.prolang
WHERE p.oid = 'plexaridb._pdb_store_node_epoch_bump_upd()'::regprocedure;
-- Cleanup (scoped)
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'W231N';
SELECT public.test_store_build() IS NOT NULL AS w231_cleanup_rebuild;
SET client_min_messages = notice;

-- A row in pdb_nodes_staging that replaces a node the old base holds,
-- then a build that carries runs.  The replaced node keeps its old base
-- index, so the build walks its old run and keeps its edges; if it read
-- the node as gone, its run would be rebuilt from the prefix's edges alone
-- and come out empty, and every edge of it would vanish from pdb_edges
-- while its neighbors' runs still named it.  The proof: the replaced
-- nodes' edges in both directions, and a comparison of every run against
-- a rebuild of the same state with run carrying off.  One replacement
-- keeps its type and one changes it (its neighbors' runs are re-sorted on
-- the type key).  The 9235xxx ids and W235N/W235M/W235K/W235L are this
-- section's own.
SET client_min_messages = warning;
DELETE FROM plexaridb.pdb_edges WHERE edge_type IN ('W235K', 'W235L');
DELETE FROM plexaridb.pdb_nodes WHERE node_type IN ('W235N', 'W235M');
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9235000 + g, 'W235N', ARRAY['W235N'], jsonb_build_object('id', 9235000 + g)
  FROM generate_series(1, 8) g;
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9235100 + g, 9235000 + g, 9235000 + (g % 8) + 1, 'W235K' FROM generate_series(1, 8) g;
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9235200 + g, 9235000 + g, 9235000 + ((g + 3) % 8) + 1, 'W235L' FROM generate_series(1, 8, 2) g;
SELECT public.store_own_build() AS w235_base_built;
SELECT public.store_builds() AS w235_g \gset
SELECT count(*) AS w235_edges_before FROM plexaridb.pdb_edges WHERE edge_type IN ('W235K', 'W235L');
-- 9235003 is replaced as it was, 9235006 under a new type.
INSERT INTO plexaridb.pdb_nodes_staging (node_id, node_type, node_labels, properties) VALUES
 (9235003, 'W235N', ARRAY['W235N'], '{"id": 9235003, "staged": true}'),
 (9235006, 'W235M', ARRAY['W235M'], '{"id": 9235006, "staged": true}');
SELECT public.store_own_build() AS w235_carried_built;
SELECT coalesce(public.store_build_figure('build_runs_carried', :w235_g + 1) > 0, true)
       AS w235_runs_carried,
       coalesce(public.store_build_figure('build_entries_unindexed', :w235_g + 1) = 0, true)
       AS w235_unindexed;
SELECT count(*) AS w235_staging_emptied FROM plexaridb.pdb_nodes_staging;
SELECT count(*) AS w235_edges_after FROM plexaridb.pdb_edges WHERE edge_type IN ('W235K', 'W235L');
SELECT node_id, node_type, properties ->> 'staged' AS staged FROM plexaridb.pdb_nodes
WHERE node_id IN (9235003, 9235006) ORDER BY node_id;
-- Each replaced node's own runs, in both directions.
SELECT v.d, t.from_node, t.to_node, t.edge_id
FROM (VALUES (0), (1)) v(d), LATERAL (
  SELECT * FROM plexaridb.pdb_csr_expand(ARRAY[9235003, 9235006]::bigint[], 'W235K', v.d)
  UNION ALL
  SELECT * FROM plexaridb.pdb_csr_expand(ARRAY[9235003, 9235006]::bigint[], 'W235L', v.d)) t
ORDER BY v.d, t.edge_id;
CREATE TEMP TABLE w235_ids AS SELECT array_agg(node_id ORDER BY node_id) AS a
FROM plexaridb.pdb_nodes WHERE node_type IN ('W235N', 'W235M');
CREATE TEMP TABLE w235_a AS
SELECT ty, d, src, string_agg(dst || ':' || eid, ',' ORDER BY ord) AS run, count(*) AS n
FROM w235_ids, LATERAL (
  SELECT 'W235K' AS ty, 0 AS d, t.from_node AS src, t.to_node AS dst, t.edge_id AS eid, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235K', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 0, t.from_node, t.to_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
) x GROUP BY ty, d, src;
-- The same state rebuilt from every edge gives identical runs, in order.
SET plexaridb.csr_build_carry_runs = off;
SELECT public.store_own_build() AS w235_full_built;
SELECT public.store_builds() AS w235_g \gset
RESET plexaridb.csr_build_carry_runs;
CREATE TEMP TABLE w235_b AS
SELECT ty, d, src, string_agg(dst || ':' || eid, ',' ORDER BY ord) AS run, count(*) AS n
FROM w235_ids, LATERAL (
  SELECT 'W235K' AS ty, 0 AS d, t.from_node AS src, t.to_node AS dst, t.edge_id AS eid, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235K', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 0, t.from_node, t.to_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
) x GROUP BY ty, d, src;
SELECT count(*) AS w235_runs, sum(n) AS w235_entries FROM w235_a;
SELECT count(*) AS w235_only_in_carried FROM (SELECT * FROM w235_a EXCEPT SELECT * FROM w235_b) q;
SELECT count(*) AS w235_only_in_full FROM (SELECT * FROM w235_b EXCEPT SELECT * FROM w235_a) q;
DROP TABLE w235_ids; DROP TABLE w235_a; DROP TABLE w235_b;
-- The neighbor-id block is written when an entry the build writes has a
-- neighbor with no index (build_entries_unindexed counts them), or on
-- request (plexaridb.csr_neighbor_ids), and for nothing else.  A carried
-- build does not keep the block just because the old base held it or a
-- node was deleted: on a large graph the block is large.
-- A node deleted with its edges makes the build rebuild its neighbors'
-- runs, so no carried entry names it, and the build writes no block.
SELECT plexaridb.pdb_purge_node(9235008) IS NOT NULL AS w235_purged;
SELECT public.store_own_build() AS w235_delete_built;
SELECT coalesce(public.store_build_figure('build_runs_carried', :w235_g + 1) > 0, true)
       AS w235_delete_carried,
       coalesce(public.store_build_figure('build_entries_unindexed', :w235_g + 1) = 0, true)
       AS w235_delete_unindexed,
       (regexp_match(plexaridb.pdb_graph_store_info(), 'neighbor_ids=(\w+)'))[1]
       AS w235_delete_neighbor_ids;
-- A base that holds the block (on request), then a carried build that has
-- nothing to name by id: the block is dropped.
SET plexaridb.csr_neighbor_ids = on;
SELECT public.store_own_build() AS w235_block_built;
SELECT public.store_builds() AS w235_g \gset
RESET plexaridb.csr_neighbor_ids;
SELECT (regexp_match(plexaridb.pdb_graph_store_info(), 'neighbor_ids=(\w+)'))[1]
       AS w235_neighbor_ids_on_request;
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (9235301, 9235001, 9235005, 'W235K');
SELECT public.store_own_build() AS w235_drop_built;
SELECT coalesce(public.store_build_figure('build_runs_carried', :w235_g + 1) > 0, true)
       AS w235_drop_carried,
       coalesce(public.store_build_figure('build_entries_unindexed', :w235_g + 1) = 0, true)
       AS w235_drop_unindexed,
       (regexp_match(plexaridb.pdb_graph_store_info(), 'neighbor_ids=(\w+)'))[1]
       AS w235_drop_neighbor_ids;
-- Without the block, every run reads as a rebuild with run carrying off
-- gives it.
CREATE TEMP TABLE w235_ids AS SELECT array_agg(node_id ORDER BY node_id) AS a
FROM plexaridb.pdb_nodes WHERE node_type IN ('W235N', 'W235M');
CREATE TEMP TABLE w235_c AS
SELECT ty, d, src, string_agg(dst || ':' || eid, ',' ORDER BY ord) AS run, count(*) AS n
FROM w235_ids, LATERAL (
  SELECT 'W235K' AS ty, 0 AS d, t.from_node AS src, t.to_node AS dst, t.edge_id AS eid, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235K', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 0, t.from_node, t.to_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
) x GROUP BY ty, d, src;
SET plexaridb.csr_build_carry_runs = off;
SELECT public.test_store_build() IS NOT NULL AS w235_full_built_again;
RESET plexaridb.csr_build_carry_runs;
CREATE TEMP TABLE w235_d AS
SELECT ty, d, src, string_agg(dst || ':' || eid, ',' ORDER BY ord) AS run, count(*) AS n
FROM w235_ids, LATERAL (
  SELECT 'W235K' AS ty, 0 AS d, t.from_node AS src, t.to_node AS dst, t.edge_id AS eid, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235K', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235K', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 0, t.from_node, t.to_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 0) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
  UNION ALL
  SELECT 'W235L', 1, t.to_node, t.from_node, t.edge_id, t.ord FROM plexaridb.pdb_csr_expand(w235_ids.a, 'W235L', 1) WITH ORDINALITY AS t(from_node, to_node, edge_id, edge_type, ord)
) x GROUP BY ty, d, src;
SELECT count(*) AS w235_runs_now, sum(n) AS w235_entries_now FROM w235_c;
SELECT count(*) AS w235_only_in_carried_now FROM (SELECT * FROM w235_c EXCEPT SELECT * FROM w235_d) q;
SELECT count(*) AS w235_only_in_full_now FROM (SELECT * FROM w235_d EXCEPT SELECT * FROM w235_c) q;
DROP TABLE w235_ids; DROP TABLE w235_c; DROP TABLE w235_d;
-- Cleanup (scoped)
DELETE FROM plexaridb.pdb_edges WHERE edge_type IN ('W235K', 'W235L');
DELETE FROM plexaridb.pdb_nodes WHERE node_type IN ('W235N', 'W235M');
SELECT public.test_store_build() IS NOT NULL AS w235_cleanup_rebuild;
SET client_min_messages = notice;

-- ====================================================================
-- A header that sets flag 0x20 without the section's sizes is refused.
-- The bit declares a section that builds do not write (a per-node vector
-- block that no query reads); a base that has it maps, the section skipped
-- by the sizes in the header (test/tap/t/019_store_format_compat.pl maps
-- one).  Without the sizes the section's bytes cannot be accounted for.
-- The base is copied, its bit set in a copy written over it, read in a
-- fresh session (refused; the message is shown without the path, which
-- holds the database's oid), then put back and read again.
-- ====================================================================
SET client_min_messages = warning;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
SELECT 931000 + i, 'RetiredFlagN', ARRAY['RetiredFlagN'] FROM generate_series(1, 3) i;
INSERT INTO plexaridb.pdb_edges (from_node, to_node, edge_type)
VALUES (931001, 931002, 'RETIRED_FLAG_E'), (931002, 931003, 'RETIRED_FLAG_E');
SELECT public.test_store_build() IS NOT NULL AS retired_flag_built;
SELECT current_setting('data_directory') || '/pdb_csr/plexaridb_graph_store_'
       || (SELECT oid FROM pg_database WHERE datname = current_database())
       || '_1.bin' AS retired_base \gset
CREATE TABLE retired_flag_base AS SELECT pg_read_binary_file(:'retired_base') AS b;
SELECT get_byte(b, 24) & 32 AS flag_0x20_in_a_new_base FROM retired_flag_base;
SELECT lo_from_bytea(0, set_byte(b, 24, get_byte(b, 24) | 32)) AS retired_lo
FROM retired_flag_base \gset
SELECT lo_export(:retired_lo, :'retired_base') AS flagged_copy_written;
SELECT lo_unlink(:retired_lo) AS flagged_copy_unlinked;
\c
DO $$
BEGIN
    PERFORM count(*) FROM plexaridb.pdb_edges WHERE edge_type = 'RETIRED_FLAG_E';
    RAISE NOTICE 'read a base with flag 0x20 and no section sizes';
EXCEPTION WHEN data_corrupted THEN
    RAISE NOTICE 'refused: %', regexp_replace(SQLERRM, '"[^"]*"', '<base>');
END $$;
SELECT lo_from_bytea(0, b) AS retired_lo FROM retired_flag_base \gset
SELECT lo_export(:retired_lo, :'retired_base') AS original_written;
SELECT lo_unlink(:retired_lo) AS original_unlinked;
\c
SELECT count(*) AS retired_flag_edges_after FROM plexaridb.pdb_edges
WHERE edge_type = 'RETIRED_FLAG_E';
DROP TABLE retired_flag_base;
DELETE FROM plexaridb.pdb_edges WHERE edge_type = 'RETIRED_FLAG_E';
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'RetiredFlagN';

-- ====================================================================
-- A parallel plan cached before a transaction's store writes ships those
-- writes to its workers; past plexaridb.parallel_ship_max_kb it is
-- refused with a non-retryable error (54000, not 40001: a retry repeats
-- the same write-then-read) that names the workaround.  A plan made after
-- the writes is serial and needs no shipping.
-- ====================================================================
SET client_min_messages = warning;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
SELECT 9320000 + i, 'ShipCapN', ARRAY['ShipCapN'] FROM generate_series(1, 20000) i;
SELECT public.test_store_build() IS NOT NULL AS ship_cap_built;
ANALYZE plexaridb.pdb_nodes;
SET seq_page_cost = 0;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
PREPARE ship_cap_q AS SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = 'ShipCapN';
EXECUTE ship_cap_q;
CREATE FUNCTION pg_temp.ship_cap_plan() RETURNS text LANGUAGE plpgsql AS $$
DECLARE line text; shape text := 'serial';
BEGIN
    FOR line IN EXECUTE 'EXPLAIN (COSTS OFF) EXECUTE ship_cap_q' LOOP
        IF line LIKE '%Gather%' THEN shape := 'parallel'; END IF;
    END LOOP;
    RETURN shape;
END $$;
SELECT pg_temp.ship_cap_plan() AS ship_cap_cached_plan;
-- The server may discard a prepared statement's plan at any moment: other
-- sessions' catalog changes, another database's among them, can overflow the
-- shared invalidation queue, and a session that fell behind drops every plan
-- it kept.  Made again after the transaction's writes, the plan is serial and
-- reads them itself.  DISCARD PLANS stands in for the other sessions here.
BEGIN;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
SELECT 9310000 + i, 'ShipCapN', ARRAY['ShipCapN'] FROM generate_series(1, 20) i;
DISCARD PLANS;
SELECT pg_temp.ship_cap_plan() AS ship_cap_plan_made_after_writes;
EXECUTE ship_cap_q;
ROLLBACK;
-- So a case that needs the plan made before the writes cannot make it once
-- and count on it.  Each attempt prepares and plans the statement, writes the
-- given number of nodes, and runs the statement if its plan is still the
-- parallel one; the attempt's subtransaction then takes the writes back.  A
-- serial plan made after the writes outlives them, so only preparing the
-- statement again brings a parallel one.  The first attempt discards its plan
-- on purpose: in a case that writes, it is made again serial, so every run of
-- this test shows that the next attempt recovers.  Returns the error, or the
-- count where wants_answer says that the statement should answer.
-- A busy server may grant the plan no worker, and the leader then answers
-- alone.  Where a refusal is expected, that attempt is made again.  Where an
-- answer is expected it is returned: the count is the same either way, and
-- nothing here tells whether a worker took part.
CREATE FUNCTION pg_temp.ship_cap_case(writes int, wants_answer boolean DEFAULT false)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint; st text; msg text; hint text;
BEGIN
    FOR attempt IN 1..120 LOOP
        BEGIN
            EXECUTE 'DEALLOCATE ship_cap_q';
            EXECUTE $q$PREPARE ship_cap_q AS SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = 'ShipCapN'$q$;
            PERFORM pg_temp.ship_cap_plan();
            INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
            SELECT 9310000 + i, 'ShipCapN', ARRAY['ShipCapN'], jsonb_build_object('pad', repeat('x', 200))
            FROM generate_series(1, writes) i;
            IF attempt = 1 THEN
                EXECUTE 'DISCARD PLANS';
            END IF;
            IF pg_temp.ship_cap_plan() = 'serial' THEN
                RAISE EXCEPTION 'the plan was made again' USING ERRCODE = 'PW002';
            END IF;
            EXECUTE 'EXECUTE ship_cap_q' INTO n;
            IF wants_answer THEN
                RETURN 'answered ' || n;
            END IF;
            RAISE EXCEPTION 'nothing was refused' USING ERRCODE = 'PW003';
        EXCEPTION
            WHEN SQLSTATE 'PW002' THEN NULL;
            WHEN SQLSTATE 'PW003' THEN PERFORM pg_sleep(0.5);
            WHEN OTHERS THEN
                GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, msg = MESSAGE_TEXT, hint = PG_EXCEPTION_HINT;
                RETURN st || ' ' || msg || CASE WHEN hint <> '' THEN ' / ' || hint ELSE '' END;
        END;
    END LOOP;
    RETURN 'no error in 120 attempts';
END $$;
BEGIN;
SET LOCAL plexaridb.parallel_ship_max_kb = 1;
SELECT pg_temp.ship_cap_case(20) AS ship_cap;
ROLLBACK;
-- Within the limit the cached parallel plan answers with the writes.  The
-- leader reads no rows itself when a worker starts, so the count is then the
-- workers' alone.
BEGIN;
SET LOCAL parallel_leader_participation = off;
SET LOCAL plexaridb.parallel_ship_max_kb = 1024;
SELECT pg_temp.ship_cap_case(20, wants_answer => true) AS within_the_limit;
ROLLBACK;
-- A worker reads its leader's handoff whole or refuses, never reads without
-- it: writes whose header claims more than their segment holds, and a base
-- name it cannot read (plexaridb.debug_parallel_handoff, a test setting).
BEGIN;
SET LOCAL plexaridb.debug_parallel_handoff = 'truncated_writes';
SELECT pg_temp.ship_cap_case(3) AS truncated_writes;
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.debug_parallel_handoff = 'malformed_name';
SELECT pg_temp.ship_cap_case(0) AS malformed_name;
ROLLBACK;
-- A base name an earlier statement left does not serve a later plan that
-- scans no store table.  A: a parallel store scan names the base; B: the
-- transaction writes a relationship another user created; C: a parallel
-- plan over a heap table asks pdb_edge_creator_admits about it.  The
-- leader says no; a worker reading under A's name, without B's write,
-- would say yes.  C clears the name, and the worker refuses (0A000).
-- The refusal is a worker's here too, and a plan granted no worker would be
-- run by the leader alone, which answers.  So the leader takes no part in
-- these scans (parallel_leader_participation off), and each row passes
-- through a function that raises in the leader's own backend: a plan that
-- got no worker fails at its first row and is run again.  The function is
-- marked PARALLEL SAFE so that it runs below the Gather; it reads only its
-- own process id and a session setting, which a worker receives from its
-- leader.
DROP TABLE IF EXISTS stale_name_rows;
CREATE TABLE stale_name_rows AS SELECT 9520001::bigint AS id FROM generate_series(1, 200000);
ANALYZE stale_name_rows;
SELECT set_config('graph_store_test.leader_pid', pg_backend_pid()::text, false) IS NOT NULL AS leader_named;
CREATE FUNCTION pg_temp.in_a_worker(v bigint) RETURNS bigint LANGUAGE plpgsql STABLE PARALLEL SAFE AS $f$
BEGIN
    IF pg_backend_pid() = current_setting('graph_store_test.leader_pid')::int THEN
        RAISE EXCEPTION 'the plan was granted no parallel worker' USING ERRCODE = 'PW001';
    END IF;
    RETURN v;
END $f$;
BEGIN;
EXECUTE ship_cap_q;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
VALUES (9520101, 'StaleN', ARRAY['StaleN']), (9520102, 'StaleN', ARRAY['StaleN']);
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (9520001, 9520101, 9520102, 'STALE_E', '{"creator_id": "stale_other"}');
SET LOCAL plexaridb.current_user_id = 'stale_me';
SELECT pdb_edge_creator_admits(9520001) AS c_leader_admits;
SET LOCAL parallel_leader_participation = off;
SET LOCAL client_min_messages = notice;
DO $$
DECLARE st text; msg text; det text; hnt text;
BEGIN
    FOR attempt IN 1..120 LOOP
        BEGIN
            EXECUTE $q$SELECT count(*) FROM stale_name_rows WHERE pdb_edge_creator_admits(pg_temp.in_a_worker(id))$q$;
            RAISE NOTICE 'c_admitted: no error';
            RETURN;
        EXCEPTION
            WHEN SQLSTATE 'PW001' THEN NULL;
            WHEN OTHERS THEN
                GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, msg = MESSAGE_TEXT,
                                        det = PG_EXCEPTION_DETAIL, hnt = PG_EXCEPTION_HINT;
                RAISE NOTICE 'c_admitted: % %', st, msg;
                RAISE NOTICE 'c_admitted detail: %', det;
                RAISE NOTICE 'c_admitted hint: %', hnt;
                RETURN;
        END;
        PERFORM pg_sleep(0.5);
    END LOOP;
    RAISE NOTICE 'c_admitted: no parallel worker started in 120 attempts';
END $$;
ROLLBACK;
-- A PARALLEL SAFE SQL function that scans a store table, called from the
-- same kind of plan in a transaction that wrote: the worker's scan has no
-- base and none of the writes, so it refuses (0A000) rather than count
-- fewer rows than the leader sees.
CREATE FUNCTION pg_temp.stale_count(t text) RETURNS bigint LANGUAGE sql STABLE PARALLEL SAFE
AS $f$ SELECT count(*) FROM plexaridb.pdb_nodes WHERE node_type = t $f$;
BEGIN;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
VALUES (9520201, 'StaleFn', ARRAY['StaleFn']);
SELECT pg_temp.stale_count('StaleFn') AS d_leader_count;
SET LOCAL parallel_leader_participation = off;
SET LOCAL client_min_messages = notice;
DO $$
DECLARE st text; msg text; det text; hnt text;
BEGIN
    FOR attempt IN 1..120 LOOP
        BEGIN
            EXECUTE $q$SELECT sum(pg_temp.stale_count(CASE WHEN pg_temp.in_a_worker(id) > 0 THEN 'StaleFn' END)) FROM stale_name_rows$q$;
            RAISE NOTICE 'd_parallel_sum: no error';
            RETURN;
        EXCEPTION
            WHEN SQLSTATE 'PW001' THEN NULL;
            WHEN OTHERS THEN
                GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, msg = MESSAGE_TEXT,
                                        det = PG_EXCEPTION_DETAIL, hnt = PG_EXCEPTION_HINT;
                RAISE NOTICE 'd_parallel_sum: % %', st, msg;
                RAISE NOTICE 'd_parallel_sum detail: %', det;
                RAISE NOTICE 'd_parallel_sum hint: %', hnt;
                RETURN;
        END;
        PERFORM pg_sleep(0.5);
    END LOOP;
    RAISE NOTICE 'd_parallel_sum: no parallel worker started in 120 attempts';
END $$;
ROLLBACK;
DROP TABLE stale_name_rows;
-- The test setting is a superuser's.
SET client_min_messages = warning;
DROP ROLE IF EXISTS handoff_role;
CREATE ROLE handoff_role NOLOGIN;
SET ROLE handoff_role;
SET plexaridb.debug_parallel_handoff = 'malformed_name';
RESET ROLE;
DROP ROLE handoff_role;
SET client_min_messages = notice;
-- The limit is a superuser's to set.
SET client_min_messages = warning;
DROP ROLE IF EXISTS ship_cap_role;
CREATE ROLE ship_cap_role NOLOGIN;
SET ROLE ship_cap_role;
SET plexaridb.parallel_ship_max_kb = 1;
RESET ROLE;
DROP ROLE ship_cap_role;
DEALLOCATE ship_cap_q;
RESET seq_page_cost;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET max_parallel_workers_per_gather;
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'ShipCapN';
SET client_min_messages = notice;

-- ============================================================================
-- A PARALLEL SAFE function's store read in a worker runs on the leader's
-- base with its writes, or is refused.  pdb_csr_degree is PARALLEL
-- RESTRICTED: in a worker it would count a degree without the
-- transaction's own new relationship (a plan scanning no store table names
-- no base and ships no writes), so the planner keeps it in the leader.
-- The edge-creator policy functions stay PARALLEL SAFE and refuse in a
-- worker whose leader named no base.
-- ============================================================================
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
VALUES (9500001, 'DgrN', ARRAY['DgrN']), (9500002, 'DgrN', ARRAY['DgrN']), (9500003, 'DgrN', ARRAY['DgrN']);
INSERT INTO plexaridb.pdb_edges (from_node, to_node, edge_type) VALUES (9500001, 9500002, 'DGR_E');
SELECT public.test_store_build() IS NOT NULL AS dgr_built;
CREATE TABLE dgr_rows AS SELECT 9500001::bigint AS id FROM generate_series(1, 200000);
ANALYZE dgr_rows;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
-- Where the plan runs pdb_csr_degree: under the Gather (in the workers) or
-- beside it (in the leader).
CREATE FUNCTION pg_temp.dgr_plan(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE line text; g int := -1; f int := -1;
BEGIN
    FOR line IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
        IF line LIKE '%Gather%' THEN g := length(line) - length(ltrim(line, ' ->')); END IF;
        IF line LIKE '%Function Scan on pdb_csr_degree%' THEN f := length(line) - length(ltrim(line, ' ->')); END IF;
    END LOOP;
    RETURN CASE WHEN g < 0 THEN 'serial' WHEN f > g THEN 'in the workers' ELSE 'in the leader' END;
END $$;
BEGIN;
INSERT INTO plexaridb.pdb_edges (from_node, to_node, edge_type) VALUES (9500001, 9500003, 'DGR_E');
SELECT pg_temp.dgr_plan('SELECT sum(d.degree) FROM dgr_rows t, LATERAL pdb_csr_degree(ARRAY[t.id], ''DGR_E'', 0) d') AS dgr_plan;
SELECT sum(d.degree) AS dgr_parallel FROM dgr_rows t, LATERAL pdb_csr_degree(ARRAY[t.id], 'DGR_E', 0) d;
SET LOCAL max_parallel_workers_per_gather = 0;
SELECT sum(d.degree) AS dgr_serial FROM dgr_rows t, LATERAL pdb_csr_degree(ARRAY[t.id], 'DGR_E', 0) d;
ROLLBACK;
-- The edge-creator check in a worker whose leader named no base.  As above,
-- the leader takes no part in the scan, and a plan that got no worker fails
-- at its first row and is run again.
SET plexaridb.current_user_id = 'dgr_user';
SET parallel_leader_participation = off;
DO $$
DECLARE st text; msg text;
BEGIN
    FOR attempt IN 1..120 LOOP
        BEGIN
            EXECUTE 'SELECT count(*) FROM dgr_rows WHERE pdb_edge_creator_admits(pg_temp.in_a_worker(id))';
            RAISE NOTICE 'edge creator in a worker: no error';
            RETURN;
        EXCEPTION
            WHEN SQLSTATE 'PW001' THEN NULL;
            WHEN OTHERS THEN
                GET STACKED DIAGNOSTICS st = RETURNED_SQLSTATE, msg = MESSAGE_TEXT;
                RAISE NOTICE 'edge creator in a worker: % %', st, msg;
                RETURN;
        END;
        PERFORM pg_sleep(0.5);
    END LOOP;
    RAISE NOTICE 'edge creator in a worker: no parallel worker started in 120 attempts';
END $$;
RESET parallel_leader_participation;
RESET plexaridb.current_user_id;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET max_parallel_workers_per_gather;
DROP TABLE dgr_rows;
DELETE FROM plexaridb.pdb_edges WHERE edge_type = 'DGR_E';
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'DgrN';

-- A rebuild can number the node types differently, which moves a run no
-- write changed.  Its edges stay findable by id: the edge-id section must
-- not carry their old positions, or a lookup through the index would find
-- nothing and a DELETE by id would skip live edges and report fewer rows,
-- with no error.
SET client_min_messages = warning;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES (971100, 'V452Hub', ARRAY['V452Hub']);
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
SELECT 971200 + g, 'V452Bee', ARRAY['V452Bee'] FROM generate_series(1, 4) g;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels)
SELECT 971300 + g, 'V452Cee', ARRAY['V452Cee'] FROM generate_series(1, 4) g;
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 971000 + g, 971100, CASE WHEN g <= 4 THEN 971200 + g ELSE 971300 + g - 4 END, 'V452R'
FROM generate_series(1, 8) g;
SELECT public.test_store_build() IS NOT NULL AS v452_first_build;
-- A node of the later type, with the lowest id of them all.
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels) VALUES (1, 'V452Cee', ARRAY['V452Cee']);
SELECT public.test_store_build() IS NOT NULL AS v452_second_build;
RESET client_min_messages;
CREATE TEMP TABLE v452_ids AS
    SELECT edge_id FROM plexaridb.pdb_edges_topology WHERE from_node = 971100;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SELECT count(*) AS edges, count(*) FILTER (WHERE found = 0) AS lost_by_id
FROM (SELECT i.edge_id,
             (SELECT count(*) FROM plexaridb.pdb_edges_topology t WHERE t.edge_id = i.edge_id) AS found
      FROM v452_ids i) z;
WITH d AS (DELETE FROM plexaridb.pdb_edges_topology t
            WHERE t.edge_id IN (SELECT edge_id FROM v452_ids) RETURNING 1)
SELECT count(*) AS deleted_by_id FROM d;
RESET enable_seqscan;
RESET enable_bitmapscan;
RESET enable_hashjoin;
RESET enable_mergejoin;
SELECT count(*) AS left_of_them FROM plexaridb.pdb_edges_topology WHERE from_node = 971100;
DROP TABLE v452_ids;
DELETE FROM plexaridb.pdb_nodes WHERE node_type IN ('V452Hub', 'V452Bee', 'V452Cee');


-- ------------------------------------------------------------------------------
-- A few entries merged into a large delta index.  Each transaction's first
-- view takes in the entries committed since the session's last one, merged
-- into the index's sorted position arrays (owner, edge, node, property): a
-- few into many find their places by binary search and move the positions
-- between two places up as one block.  Owners, nodes and edges written one a
-- transaction, scattered below, among and above the index's: every read by
-- key finds what was written last.  The wanted values are the generator's
-- arithmetic, not another read of the store.
-- ------------------------------------------------------------------------------
SET client_min_messages = warning;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 973000 + g, 'V459Own', ARRAY['V459Own'], jsonb_build_object('v', 0)
FROM generate_series(1, 400) g;
SELECT public.test_store_build() IS NOT NULL AS v459_build;
RESET client_min_messages;
-- The large index: 3,000 edges from the middle 200 owners, each with a
-- property, and a property set on every node.
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 974000 + g, 973101 + (g % 200), 973001 + (g % 50), 'V459E', jsonb_build_object('w', 0)
FROM generate_series(1, 3000) g;
UPDATE plexaridb.pdb_nodes SET properties = jsonb_build_object('v', 1) WHERE node_type = 'V459Own';
SELECT plexaridb.pdb_delta_index_extends() AS v459_extends \gset
SELECT count(*) AS v459_from_one_owner FROM plexaridb.pdb_edges_topology WHERE from_node = 973150;
-- Then one write a transaction, each read back by its key in the next.
DO $$
DECLARE
    n int;
BEGIN
    FOR n IN 1..60 LOOP
        INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
        VALUES (978000 + n, 973000 + (n * 37 % 400) + 1, 973001, 'V459E');
        COMMIT;
        PERFORM count(*) FROM plexaridb.pdb_edges_topology
         WHERE from_node = 973000 + (n * 37 % 400) + 1;
        COMMIT;
    END LOOP;
    FOR n IN 1..40 LOOP
        UPDATE plexaridb.pdb_nodes SET properties = jsonb_build_object('v', 100 + n)
         WHERE node_id = 973000 + (n * 53 % 400) + 1;
        COMMIT;
        PERFORM properties FROM plexaridb.pdb_nodes WHERE node_id = 973000 + (n * 53 % 400) + 1;
        COMMIT;
        UPDATE plexaridb.pdb_edges SET properties = jsonb_build_object('w', n)
         WHERE edge_id = 974000 + (n * 71 % 3000) + 1;
        COMMIT;
        PERFORM properties FROM plexaridb.pdb_edges WHERE edge_id = 974000 + (n * 71 % 3000) + 1;
        COMMIT;
    END LOOP;
END $$;
SELECT plexaridb.pdb_delta_index_extends() - :v459_extends >= 100 AS v459_each_read_extended;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
-- every owner's edges, by owner
SELECT count(*) FILTER (WHERE got <> want) AS v459_owners_wrong, sum(got) AS v459_edges_by_owner
FROM (SELECT o,
             (SELECT count(*) FROM plexaridb.pdb_edges_topology t WHERE t.from_node = o) AS got,
             (CASE WHEN o BETWEEN 973101 AND 973300 THEN 15 ELSE 0 END)
             + (SELECT count(*) FROM generate_series(1, 60) n
                 WHERE 973000 + (n * 37 % 400) + 1 = o) AS want
      FROM generate_series(973001, 973400) o) z;
-- every node's property, by id
SELECT count(*) FILTER (WHERE got IS DISTINCT FROM want) AS v459_nodes_wrong, count(*) AS v459_nodes
FROM (SELECT g AS id,
             (SELECT (properties ->> 'v')::int FROM plexaridb.pdb_nodes WHERE node_id = g) AS got,
             coalesce((SELECT 100 + n FROM generate_series(1, 40) n
                        WHERE 973000 + (n * 53 % 400) + 1 = g), 1) AS want
      FROM generate_series(973001, 973400) g) z;
-- every edge's property, by id
SELECT count(*) FILTER (WHERE got IS DISTINCT FROM want) AS v459_edge_props_wrong, count(*) AS v459_edges
FROM (SELECT g AS id,
             (SELECT (properties ->> 'w')::int FROM plexaridb.pdb_edges WHERE edge_id = g) AS got,
             coalesce((SELECT n FROM generate_series(1, 40) n
                        WHERE 974000 + (n * 71 % 3000) + 1 = g), 0) AS want
      FROM generate_series(974001, 977000) g) z;
RESET enable_seqscan;
RESET enable_bitmapscan;
DELETE FROM plexaridb.pdb_edges WHERE edge_type = 'V459E';
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'V459Own';

-- ------------------------------------------------------------------------------
-- The newest node entries read in place.  Opening a view of the delta
-- appends the node entries committed since the last open to its index and
-- leaves them
-- past the sorted positions until there are more than a reader should walk;
-- a node's entries are then its sorted run and the ones not yet merged, in
-- that order.  One write a transaction, each read back in the next: versions
-- of one node on both sides of a merge, a node removed and created again, a
-- node created past every id.  Then the same with plexaridb.delta_index_tail
-- off, where every open merges.  The wanted values are the generator's
-- arithmetic, and the counters say which way the index was read.
-- ------------------------------------------------------------------------------
SET client_min_messages = warning;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 981000 + g, 'V462Tail', ARRAY['V462Tail'], jsonb_build_object('v', 0)
FROM generate_series(1, 300) g;
SELECT public.test_store_build() IS NOT NULL AS v462_build;
RESET client_min_messages;
CREATE PROCEDURE v462_tail_writes(p_base int) LANGUAGE plpgsql AS $$
DECLARE
    n int;
    id bigint;
    got int;
BEGIN
    FOR n IN 1..200 LOOP
        -- 50 nodes, four versions each, 50 writes apart
        id := 981000 + (n * 7 % 50) * 5 + 1;
        UPDATE plexaridb.pdb_nodes SET properties = jsonb_build_object('v', p_base + n)
         WHERE node_id = id;
        COMMIT;
        SELECT (properties ->> 'v')::int INTO got FROM plexaridb.pdb_nodes WHERE node_id = id;
        IF got IS DISTINCT FROM p_base + n THEN
            RAISE EXCEPTION 'node % reads % after write %', id, got, p_base + n;
        END IF;
        COMMIT;
        IF n % 40 = 0 THEN
            -- removed, read as gone, created again under the same id
            DELETE FROM plexaridb.pdb_nodes WHERE node_id = 981000 + n + 2;
            COMMIT;
            IF EXISTS (SELECT 1 FROM plexaridb.pdb_nodes WHERE node_id = 981000 + n + 2) THEN
                RAISE EXCEPTION 'node % reads as present after its removal', 981000 + n + 2;
            END IF;
            COMMIT;
            INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
            VALUES (981000 + n + 2, 'V462Tail', ARRAY['V462Tail'], jsonb_build_object('v', -(p_base + n)));
            COMMIT;
            -- and one past every id
            INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
            VALUES (981300 + p_base + n, 'V462Tail', ARRAY['V462Tail'], jsonb_build_object('v', p_base + n));
            COMMIT;
        END IF;
    END LOOP;
END $$;
SELECT node_merges AS v462_m0 FROM plexaridb.pdb_delta_read_stats() \gset
CALL v462_tail_writes(1000);
SELECT node_merges AS v462_m1 FROM plexaridb.pdb_delta_read_stats() \gset
-- 220 node entries, merged 64 at a time.
SELECT :v462_m1 - :v462_m0 BETWEEN 2 AND 4 AS v462_merged_in_batches;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FILTER (WHERE got IS DISTINCT FROM want) AS v462_nodes_wrong, count(*) AS v462_nodes
FROM (SELECT g AS id,
             (SELECT (properties ->> 'v')::int FROM plexaridb.pdb_nodes WHERE node_id = g) AS got,
             coalesce((SELECT -(1000 + n) FROM generate_series(40, 200, 40) n WHERE 981000 + n + 2 = g),
                      (SELECT 1000 + max(n) FROM generate_series(1, 200) n
                        WHERE 981000 + (n * 7 % 50) * 5 + 1 = g), 0) AS want
      FROM generate_series(981001, 981300) g) z;
RESET enable_seqscan;
RESET enable_bitmapscan;
-- The same nodes through a scan, and through Cypher by key.
SELECT count(*) AS v462_scanned, sum((properties ->> 'v')::int) AS v462_sum
FROM plexaridb.pdb_nodes WHERE node_type = 'V462Tail';
SELECT * FROM plexaridb.pdb_cypher('MATCH (n:V462Tail) WHERE n.v = 1200 RETURN count(n) AS written_last');
SELECT * FROM plexaridb.pdb_cypher('MATCH (n:V462Tail) WHERE n.v = 1001 RETURN count(n) AS overwritten');
-- Off: every open that takes a node entry merges it.
SET plexaridb.delta_index_tail = off;
CALL v462_tail_writes(2000);
SELECT node_merges AS v462_m2 FROM plexaridb.pdb_delta_read_stats() \gset
SELECT :v462_m2 - :v462_m1 >= 200 AS v462_merged_each;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FILTER (WHERE got IS DISTINCT FROM want) AS v462_nodes_wrong_off, count(*) AS v462_nodes
FROM (SELECT g AS id,
             (SELECT (properties ->> 'v')::int FROM plexaridb.pdb_nodes WHERE node_id = g) AS got,
             coalesce((SELECT -(2000 + n) FROM generate_series(40, 200, 40) n WHERE 981000 + n + 2 = g),
                      (SELECT 2000 + max(n) FROM generate_series(1, 200) n
                        WHERE 981000 + (n * 7 % 50) * 5 + 1 = g), 0) AS want
      FROM generate_series(981001, 981300) g) z;
RESET enable_seqscan;
RESET enable_bitmapscan;
-- With the setting back on, over the index the run with it off left, a
-- few more entries stay unmerged.
RESET plexaridb.delta_index_tail;
SELECT node_merges AS v462_m3 FROM plexaridb.pdb_delta_read_stats() \gset
DO $$
BEGIN
    FOR n IN 1..10 LOOP
        UPDATE plexaridb.pdb_nodes SET properties = jsonb_build_object('v', 3000 + n)
         WHERE node_id = 981000 + n * 20;
        COMMIT;
    END LOOP;
END $$;
SELECT node_merges - :v462_m3 AS v462_merges_after_ten FROM plexaridb.pdb_delta_read_stats();
SELECT node_id, properties ->> 'v' AS v FROM plexaridb.pdb_nodes
 WHERE node_id IN (981020, 981100, 981200, 981201) ORDER BY node_id;
SELECT * FROM plexaridb.pdb_cypher('MATCH (n:V462Tail) WHERE n.v >= 3000 RETURN count(n) AS last_ten');
-- A writer keeps the record it appended: the next transactions read the
-- node it wrote, by key and by id, without reading the record back from
-- the delta's record file.
SELECT blob_window_reads AS v462_w0 FROM plexaridb.pdb_delta_read_stats() \gset
DO $$
BEGIN
    FOR n IN 1..6 LOOP
        PERFORM * FROM plexaridb.pdb_cypher(
            'MATCH (n:V462Tail) WHERE n.v = $was SET n.v = $now, n.note = $note',
            jsonb_build_object('was', 3000 + n, 'now', 4000 + n, 'note', repeat('k', n * 40)));
        COMMIT;
        PERFORM * FROM plexaridb.pdb_cypher(
            'MATCH (n:V462Tail) WHERE n.v = $was SET n.v = $now',
            jsonb_build_object('was', 4000 + n, 'now', 5000 + n));
        COMMIT;
    END LOOP;
END $$;
SELECT node_id, properties ->> 'v' AS v, length(properties ->> 'note') AS note_len
  FROM plexaridb.pdb_nodes WHERE node_id IN (981020, 981060, 981120) ORDER BY node_id;
SELECT blob_window_reads - :v462_w0 AS v462_log_reads_of_own_writes FROM plexaridb.pdb_delta_read_stats();
-- The versions the other reads took came through windowed reads of the
-- record file: each record read from a window passes its CRC (checksum)
-- like one read alone.
SELECT blob_window_reads > 0 AS v462_window_read, blob_window_served > 0 AS v462_window_served
FROM plexaridb.pdb_delta_read_stats();
DROP PROCEDURE v462_tail_writes(int);
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'V462Tail';

-- ------------------------------------------------------------------------------
-- The newest relationship entries read in place.  Opening a view of the
-- delta sorts the entries committed since the last open among themselves
-- and leaves them
-- behind the sorted positions, by owner and by relationship, until that
-- later run is large beside the sorted one; a key's entries are then its
-- part of the sorted run and its part of the later one, in that order.  One
-- write a transaction, each read back in the next: relationships added to
-- owners that have them in the sorted run, one of the sorted run removed and
-- added again under its id with another owner, one of the later run
-- removed.  Then one statement large enough to merge the runs, and the same
-- writes with plexaridb.delta_index_tail off, where every open merges.  The
-- wanted values are the generator's arithmetic, and the counter says which
-- way the index was read.
-- ------------------------------------------------------------------------------
SET client_min_messages = warning;
INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9830000 + g, 'V462Run', ARRAY['V462Run'], '{}'::jsonb
FROM generate_series(1, 200) g;
SELECT public.store_own_build() AS v462_run_build;
-- How many positions a read merges depends on the delta since the last
-- build: a build in between (the janitor's) takes the delta in, and the
-- counts below read true, unknown, then.
SELECT public.store_builds() AS v462_g \gset
RESET client_min_messages;
-- The sorted run: 5,000 relationships, 50 from each of the first 100 owners.
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9840000 + g, 9830001 + (g % 100), 9830101 + (g % 50), 'V462E'
FROM generate_series(1, 5000) g;
SELECT count(*) AS v462_run_from_one_owner FROM plexaridb.pdb_edges_topology WHERE from_node = 9830050;
CREATE PROCEDURE v462_run_writes(p_arm int) LANGUAGE plpgsql AS $$
DECLARE
    n int;
    id bigint;
    got bigint;
BEGIN
    FOR n IN 1..120 LOOP
        id := 9850000 + p_arm * 1000 + n;
        INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
        VALUES (id, 9830001 + (n * 37 % 200), 9830150, 'V462E');
        COMMIT;
        SELECT count(*) INTO got FROM plexaridb.pdb_edges_topology WHERE edge_id = id;
        IF got <> 1 THEN
            RAISE EXCEPTION 'relationship % read % times after its insert', id, got;
        END IF;
        COMMIT;
        IF n % 10 = 0 THEN
            -- one of the sorted run: removed, read as gone, added again
            -- under its id from the last owner
            id := 9840000 + p_arm * 300 + n;
            DELETE FROM plexaridb.pdb_edges WHERE edge_id = id;
            COMMIT;
            IF EXISTS (SELECT 1 FROM plexaridb.pdb_edges_topology WHERE edge_id = id) THEN
                RAISE EXCEPTION 'relationship % reads as present after its removal', id;
            END IF;
            COMMIT;
            INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
            VALUES (id, 9830200, 9830150, 'V462E');
            COMMIT;
            SELECT from_node INTO got FROM plexaridb.pdb_edges_topology WHERE edge_id = id;
            IF got IS DISTINCT FROM 9830200 THEN
                RAISE EXCEPTION 'relationship % reads owner % after it was added again', id, got;
            END IF;
            COMMIT;
            -- and one written five transactions ago
            id := 9850000 + p_arm * 1000 + n - 5;
            DELETE FROM plexaridb.pdb_edges WHERE edge_id = id;
            COMMIT;
            IF EXISTS (SELECT 1 FROM plexaridb.pdb_edges_topology WHERE edge_id = id) THEN
                RAISE EXCEPTION 'relationship % reads as present after its removal', id;
            END IF;
            COMMIT;
        END IF;
    END LOOP;
END $$;
-- What owner p_owner holds after p_arms runs of the procedure.
CREATE FUNCTION v462_run_want(p_owner bigint, p_arms int) RETURNS bigint LANGUAGE sql AS $$
    SELECT (CASE WHEN p_owner <= 9830100 THEN 50 ELSE 0 END)
         - (SELECT count(*) FROM generate_series(1, p_arms) a, generate_series(10, 120, 10) n
             WHERE 9830001 + ((a * 300 + n) % 100) = p_owner)
         + (SELECT count(*) FROM generate_series(1, p_arms) a, generate_series(1, 120) n
             WHERE n % 10 <> 5 AND 9830001 + (n * 37 % 200) = p_owner)
         + (CASE WHEN p_owner = 9830200 THEN 12 * p_arms ELSE 0 END)
$$;
SELECT position_merges AS v462_p0 FROM plexaridb.pdb_delta_read_stats() \gset
CALL v462_run_writes(1);
SELECT coalesce(CASE WHEN public.store_builds() = :v462_g THEN position_merges - :v462_p0 = 0 END, true)
       AS v462_run_merges_kept_apart FROM plexaridb.pdb_delta_read_stats();
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FILTER (WHERE got <> v462_run_want(o, 1)) AS v462_run_owners_wrong, sum(got) AS v462_run_edges
FROM (SELECT o, (SELECT count(*) FROM plexaridb.pdb_edges_topology t WHERE t.from_node = o) AS got
      FROM generate_series(9830001, 9830200) o) z;
-- by relationship: the ones added again have the last owner, the removed are gone
SELECT count(*) FILTER (WHERE from_node = 9830200) AS v462_run_moved,
       count(*) AS v462_run_by_id
FROM generate_series(9840301, 9840420) g
     JOIN LATERAL (SELECT from_node FROM plexaridb.pdb_edges_topology t WHERE t.edge_id = g) t ON true;
SELECT count(*) AS v462_run_written_and_left
FROM generate_series(9851001, 9851120) g
     JOIN LATERAL (SELECT 1 FROM plexaridb.pdb_edges_topology t WHERE t.edge_id = g) t ON true;
RESET enable_seqscan;
RESET enable_bitmapscan;
SELECT * FROM plexaridb.pdb_cypher('MATCH (:V462Run)-[r:V462E]->() RETURN count(r) AS relationships');
-- One statement's entries are more than the later run holds: the next open
-- merges both arrays once.
SELECT position_merges AS v462_p1 FROM plexaridb.pdb_delta_read_stats() \gset
INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9860000 + g, 9830001 + (g % 200), 9830101 + (g % 50), 'V462E'
FROM generate_series(1, 5000) g;
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FILTER (WHERE got <> v462_run_want(o, 1) + 25) AS v462_run_owners_wrong_merged, sum(got) AS v462_run_edges
FROM (SELECT o, (SELECT count(*) FROM plexaridb.pdb_edges_topology t WHERE t.from_node = o) AS got
      FROM generate_series(9830001, 9830200) o) z;
RESET enable_seqscan;
RESET enable_bitmapscan;
SELECT coalesce(CASE WHEN public.store_builds() = :v462_g THEN position_merges - :v462_p1 = 2 END, true)
       AS v462_run_merges_of_the_large_one FROM plexaridb.pdb_delta_read_stats();
-- Off: every open that takes a relationship entry merges it.
SET plexaridb.delta_index_tail = off;
SELECT position_merges AS v462_p2 FROM plexaridb.pdb_delta_read_stats() \gset
CALL v462_run_writes(2);
SELECT coalesce(CASE WHEN public.store_builds() = :v462_g THEN position_merges - :v462_p2 >= 2 * 156 END, true)
       AS v462_run_merged_each FROM plexaridb.pdb_delta_read_stats();
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FILTER (WHERE got <> v462_run_want(o, 2) + 25) AS v462_run_owners_wrong_off, sum(got) AS v462_run_edges
FROM (SELECT o, (SELECT count(*) FROM plexaridb.pdb_edges_topology t WHERE t.from_node = o) AS got
      FROM generate_series(9830001, 9830200) o) z;
SELECT count(*) FILTER (WHERE from_node = 9830200) AS v462_run_moved_off,
       count(*) AS v462_run_by_id
FROM generate_series(9840601, 9840720) g
     JOIN LATERAL (SELECT from_node FROM plexaridb.pdb_edges_topology t WHERE t.edge_id = g) t ON true;
RESET enable_seqscan;
RESET enable_bitmapscan;
-- With the setting back on, over the index the run with it off left, a
-- few more entries are kept apart.
RESET plexaridb.delta_index_tail;
SELECT position_merges AS v462_p3 FROM plexaridb.pdb_delta_read_stats() \gset
DO $$
BEGIN
    FOR n IN 1..10 LOOP
        INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
        VALUES (9870000 + n, 9830000 + n * 20, 9830150, 'V462E');
        COMMIT;
        DELETE FROM plexaridb.pdb_edges WHERE edge_id = 9860000 + n * 20 - 1;
        COMMIT;
    END LOOP;
END $$;
SELECT coalesce(CASE WHEN public.store_builds() = :v462_g THEN position_merges - :v462_p3 = 0 END, true)
       AS v462_run_merges_after_ten FROM plexaridb.pdb_delta_read_stats();
SET enable_seqscan = off;
SET enable_bitmapscan = off;
-- each of the ten owners gained one and lost one
SELECT count(*) FILTER (WHERE got <> v462_run_want(o, 2) + 25) AS v462_run_owners_wrong_last, sum(got) AS v462_run_edges
FROM (SELECT o, (SELECT count(*) FROM plexaridb.pdb_edges_topology t WHERE t.from_node = o) AS got
      FROM generate_series(9830001, 9830200) o) z;
SELECT count(*) AS v462_run_last_ten
FROM generate_series(9870001, 9870010) g
     JOIN LATERAL (SELECT 1 FROM plexaridb.pdb_edges_topology t WHERE t.edge_id = g) t ON true;
SELECT count(*) AS v462_run_removed_still_read
FROM generate_series(19, 199, 20) g
     JOIN LATERAL (SELECT 1 FROM plexaridb.pdb_edges_topology t WHERE t.edge_id = 9860000 + g) t ON true;
RESET enable_seqscan;
RESET enable_bitmapscan;
SELECT * FROM plexaridb.pdb_cypher('MATCH (:V462Run)-[r:V462E]->() RETURN count(r) AS relationships');
DROP PROCEDURE v462_run_writes(int);
DROP FUNCTION v462_run_want(bigint, int);
DELETE FROM plexaridb.pdb_edges WHERE edge_type = 'V462E';
DELETE FROM plexaridb.pdb_nodes WHERE node_type = 'V462Run';

-- A statement that fails while it reads the delta frees the delta index it
-- read.  Here a table scan holds a view of the delta; inside the same
-- statement a build changes the store, so the next view gets a new index
-- and the scan's index is replaced while the scan still reads it; then the
-- statement raises an error, so the scan never closes its view.
-- Transaction end must free the replaced index: the number of
-- "graph store delta index" contexts is the same after three failed
-- statements as before them (each statement ends its own transaction).
SELECT plexaridb.pdb_cypher('CREATE (a:RepIdx {id: 1})-[:REPIDX]->(:RepIdx {id: 2}), (a)-[:REPIDX]->(:RepIdx {id: 3})') IS NOT NULL AS repidx_made;
SELECT public.test_store_build() IS NOT NULL AS repidx_built;
CREATE FUNCTION repidx_fail(i int) RETURNS int LANGUAGE plpgsql VOLATILE AS $$
DECLARE n bigint;
BEGIN
    IF i = 1 THEN
        PERFORM public.test_store_build();
        SELECT count(*) INTO n FROM plexaridb.pdb_edges_topology;
        RAISE EXCEPTION 'repidx: the statement fails while the scan reads the delta';
    END IF;
    RETURN i;
END $$;
SELECT count(*) AS repidx_before FROM pg_backend_memory_contexts
WHERE name = 'graph store delta index' \gset
SELECT plexaridb.pdb_cypher('MATCH (a:RepIdx {id: 1}) CREATE (a)-[:REPIDX]->(:RepIdx {id: 11})') IS NOT NULL AS repidx_grew;
SELECT repidx_fail((row_number() OVER ())::int) FROM plexaridb.pdb_edges_topology;
SELECT plexaridb.pdb_cypher('MATCH (a:RepIdx {id: 1}) CREATE (a)-[:REPIDX]->(:RepIdx {id: 12})') IS NOT NULL AS repidx_grew;
SELECT repidx_fail((row_number() OVER ())::int) FROM plexaridb.pdb_edges_topology;
SELECT plexaridb.pdb_cypher('MATCH (a:RepIdx {id: 1}) CREATE (a)-[:REPIDX]->(:RepIdx {id: 13})') IS NOT NULL AS repidx_grew;
SELECT repidx_fail((row_number() OVER ())::int) FROM plexaridb.pdb_edges_topology;
SELECT count(*) - :repidx_before AS repidx_contexts_kept FROM pg_backend_memory_contexts
WHERE name = 'graph store delta index';
DROP FUNCTION repidx_fail(int);
SELECT plexaridb.pdb_cypher('MATCH (n:RepIdx) DETACH DELETE n') IS NOT NULL AS repidx_cleaned;
DROP FUNCTION public.store_build_figure(text, bigint);
DROP FUNCTION public.store_builds();
DROP FUNCTION public.store_own_build();
