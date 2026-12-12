-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Multi-graph isolation
--
-- Checks that graph algorithms, the adjacency cache and the CSR
-- (compressed sparse row) graph store scope their work by graph
-- membership.  The membership model:
--   - node_id is globally unique across the database
--   - graphs are tags; a node can belong to multiple graphs via pdb_node_graphs
--   - edges work the same way via pdb_edge_graphs
--
-- A correctly-scoped algorithm in graph A's context must only see edges
-- that belong to graph A, even if those edges' endpoints also belong to
-- other graphs.
--
-- Every test returns the correctly scoped values; a leak across graphs
-- shows up as a wrong value in Tests 3-7.
-- ============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = notice;

-- Scoped cleanup (idempotent)
DELETE FROM pdb_edges WHERE edge_type IN ('mgiso_A', 'mgiso_B', 'mgiso_shared', 'PARENT');
DELETE FROM pdb_nodes WHERE node_type IN ('mgiso_A', 'mgiso_B', 'mgiso_shared', 'Mgiso_src_a', 'Mgiso_src_b');
DELETE FROM pdb_mapped_graph_mappings WHERE graph_name IN ('mgiso_vg_a', 'mgiso_vg_b');
DELETE FROM pdb_mapped_node_map WHERE graph_id IN
    (SELECT graph_id FROM pdb_graphs WHERE graph_name IN ('mgiso_a','mgiso_b','mgiso_vg_a','mgiso_vg_b'));
DELETE FROM pdb_graphs WHERE graph_name IN ('mgiso_a', 'mgiso_b', 'mgiso_vg_a', 'mgiso_vg_b');

-- ============================================================================
-- Setup: two native graphs with disjoint node IDs + one shared node
--
-- Graph A nodes: {1001, 1002, 1003}    Graph A edges: 1001->1002->1003 (w=5 each)
-- Graph B nodes: {2001, 2002, 2003}    Graph B edges: 2001->2003       (w=1)
-- Shared node:  9000 (belongs to both A and B)
--    In graph A: 9000 -> 1001 (w=50)   (reach A's subgraph through 9000)
--    In graph B: 9000 -> 2003 (w=50)   (reach B's subgraph through 9000)
--
-- A correctly-scoped Dijkstra from 9000 in graph A must only traverse
-- 9000 -> 1001 -> 1002 -> 1003 (cost 50+5+5=60).
-- A traversal that leaked across graphs would also see 9000 -> 2003
-- (graph B) and reach B's nodes through the shared node.
-- ============================================================================

DO $$
DECLARE v_a INTEGER; v_b INTEGER;
BEGIN
    v_a := pdb_create_graph('mgiso_a');
    v_b := pdb_create_graph('mgiso_b');
    PERFORM set_config('mgiso.a_id', v_a::text, false);
    PERFORM set_config('mgiso.b_id', v_b::text, false);
END $$;

-- Populate graph A (nodes 1001-1003 + shared node 9000)
SET plexaridb.current_graph = 'mgiso_a';
SELECT pdb_create_node(1001, 'mgiso_A', '{"g":"A"}'::jsonb);
SELECT pdb_create_node(1002, 'mgiso_A', '{"g":"A"}'::jsonb);
SELECT pdb_create_node(1003, 'mgiso_A', '{"g":"A"}'::jsonb);
SELECT pdb_create_node(9000, 'mgiso_shared', '{"shared":true}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight, graph_id)
SELECT nextval('pdb_edge_id_seq'), f, t, 'mgiso_A', 5.0, current_setting('mgiso.a_id')::int
FROM (VALUES (1001, 1002), (1002, 1003), (9000, 1001)) AS e(f, t);

-- Populate graph B (nodes 2001-2003 + same shared node 9000)
SET plexaridb.current_graph = 'mgiso_b';
SELECT pdb_create_node(2001, 'mgiso_B', '{"g":"B"}'::jsonb);
SELECT pdb_create_node(2002, 'mgiso_B', '{"g":"B"}'::jsonb);
SELECT pdb_create_node(2003, 'mgiso_B', '{"g":"B"}'::jsonb);
-- Shared node 9000 already exists from graph A.  Creating it again with
-- graph B current adds it to graph B's membership without overwriting its
-- properties: pdb_create_node only adds a membership to an existing node.
SELECT pdb_create_node(9000, 'mgiso_shared', '{"shared":true}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight, graph_id)
SELECT nextval('pdb_edge_id_seq'), f, t, 'mgiso_B', 1.0, current_setting('mgiso.b_id')::int
FROM (VALUES (2001, 2003), (9000, 2003)) AS e(f, t);

-- ============================================================================
-- Test 1: Raw SQL edge counts per graph (baseline)
-- ============================================================================

SELECT 'Test 1: raw SQL edge counts' AS test;

SELECT count(*) AS a_edges
FROM pdb_edges
WHERE graph_id = current_setting('mgiso.a_id')::int AND edge_type = 'mgiso_A';
-- Expected: 3 (1001->1002, 1002->1003, 9000->1001)

SELECT count(*) AS b_edges
FROM pdb_edges
WHERE graph_id = current_setting('mgiso.b_id')::int AND edge_type = 'mgiso_B';
-- Expected: 2 (2001->2003, 9000->2003)

-- ============================================================================
-- Test 2: Shared-node property preservation
--
-- Node 9000's properties stay {"shared":true} and its type stays the same
-- after it is created in both graphs.  Both calls pass the same
-- properties, so this shows the second call kept the node intact; a
-- property change on an existing node goes through pdb_update_node().
-- ============================================================================

SELECT 'Test 2: shared node 9000 properties preserved' AS test;

SELECT node_id, node_type, properties->>'shared' AS shared
FROM pdb_nodes WHERE node_id = 9000;
-- Expected: {"shared":true}, node_type preserved

-- ============================================================================
-- Test 3: Dijkstra scoped to graph A from shared node 9000
--
-- Correct: distance to 1003 is 60 (9000 ->50-> 1001 ->5-> 1002 ->5-> 1003),
--          distances to 2001, 2002, 2003 are infinite (unreachable in A).
-- A leak:  2003 found through the graph-B edge 9000 -> 2003 (cost 50),
--          or no B nodes but the wrong distances.
-- ============================================================================

SET plexaridb.current_graph = 'mgiso_a';

SELECT 'Test 3: Dijkstra scoped to graph A from 9000' AS test;

SELECT node_id, distance
FROM pdb_dijkstra(9000, ARRAY[9000, 1001, 1002, 1003, 2001, 2002, 2003]::integer[], 'outgoing')
ORDER BY node_id;
-- Correct: 9000=0, 1001=50, 1002=55, 1003=60, 2001/2002/2003 NOT in result.
-- A leak:  2003 appears with distance=50 (via 9000->2003 in graph B).

-- ============================================================================
-- Test 4: Dijkstra scoped to graph B from shared node 9000
-- ============================================================================

SET plexaridb.current_graph = 'mgiso_b';

SELECT 'Test 4: Dijkstra scoped to graph B from 9000' AS test;

SELECT node_id, distance
FROM pdb_dijkstra(9000, ARRAY[9000, 1001, 1002, 1003, 2001, 2002, 2003]::integer[], 'outgoing')
ORDER BY node_id;
-- Correct: 9000=0, 2003=50, no 1001/1002/1003.
-- A leak:  1001 found via 9000->1001 (graph A's edge).

-- ============================================================================
-- Test 5: CSR graph store BFS scoped to graph A
--
-- Depth 2 from 9000 in graph A reaches {9000, 1001, 1002} — 3 nodes.
-- A leak would also reach 2003 via graph B's edge 9000->2003.
--
-- current_graph is set BEFORE the build so the store is built for graph
-- A: the store's files are kept per graph, and a build writes the store
-- of the graph current at build time.
-- ============================================================================

SET plexaridb.current_graph = 'mgiso_a';
SELECT public.test_store_build();

SELECT 'Test 5: CSR BFS depth-2 from 9000 in graph A' AS test;

SELECT array_length(pdb_graph_store_bfs(9000, 2), 1) AS a_reachable_depth2;
-- Correct: 3 (9000, 1001, 1002)
-- A leak:  4 or more (includes 2003 from graph B)

-- ============================================================================
-- Test 6: BFS adjacency cache scoped per graph
-- ============================================================================

SELECT 'Test 6a: BFS adjacency, graph A depth-1 from 9000' AS test;
SET plexaridb.current_graph = 'mgiso_a';
SELECT array_length(pdb_bfs_traversal(9000, 1, 'outgoing'), 1) AS a_depth1;
-- Correct: 2 (9000 and neighbor 1001)

SELECT 'Test 6b: BFS adjacency, graph B depth-1 from 9000' AS test;
SET plexaridb.current_graph = 'mgiso_b';
SELECT array_length(pdb_bfs_traversal(9000, 1, 'outgoing'), 1) AS b_depth1;
-- Correct: 2 (9000 and neighbor 2003)
-- A leak:  3 (9000, 1001 from A's cached adjacency, 2003 from B)

-- ============================================================================
-- Test 7: Mapped graph projection isolation
-- ============================================================================

DROP TABLE IF EXISTS public.mgiso_src_a CASCADE;
DROP TABLE IF EXISTS public.mgiso_src_b CASCADE;

CREATE TABLE public.mgiso_src_a (id INTEGER PRIMARY KEY, parent_id INTEGER);
INSERT INTO public.mgiso_src_a VALUES (101, NULL), (102, 101), (103, 102);

CREATE TABLE public.mgiso_src_b (id INTEGER PRIMARY KEY, parent_id INTEGER);
INSERT INTO public.mgiso_src_b VALUES (201, NULL), (203, 201);

-- Mask graph_id (varies by schedule order — other tests may have created
-- graphs first).  We assert it's positive; the actual integer value is
-- captured in pdb_graphs and used by the queries below via graph_name lookup.
SELECT graph_id > 0 AS vg_a_id_ok, nodes_synced AS vg_a_nodes
FROM pdb_mapped_graph_create('mgiso_vg_a', 'mgiso_src_a', 'id');

SELECT pdb_mapped_graph_add_relation('mgiso_vg_a', 'mgiso_src_a', 'parent_id', 'mgiso_src_a', 'PARENT') AS vg_a_edges;

SELECT graph_id > 0 AS vg_b_id_ok, nodes_synced AS vg_b_nodes
FROM pdb_mapped_graph_create('mgiso_vg_b', 'mgiso_src_b', 'id');

SELECT pdb_mapped_graph_add_relation('mgiso_vg_b', 'mgiso_src_b', 'parent_id', 'mgiso_src_b', 'PARENT') AS vg_b_edges;

SELECT 'Test 7: mapped graph edges isolated by graph_id' AS test;

SELECT g.graph_name, count(e.*) AS edge_count
FROM pdb_graphs g
LEFT JOIN pdb_edge_scope es ON es.graph_id = g.graph_id
LEFT JOIN pdb_edges e ON e.edge_id = es.edge_id AND e.edge_type = 'PARENT'
WHERE g.graph_name IN ('mgiso_vg_a', 'mgiso_vg_b')
GROUP BY g.graph_name
ORDER BY g.graph_name;
-- Correct: mgiso_vg_a = 2, mgiso_vg_b = 1

-- Cleanup
SELECT pdb_mapped_graph_drop('mgiso_vg_a');
SELECT pdb_mapped_graph_drop('mgiso_vg_b');
DROP TABLE public.mgiso_src_a;
DROP TABLE public.mgiso_src_b;

-- ============================================================================
-- APOC acts in the statement's graph, as MATCH, CREATE and DELETE do: its
-- USE, or plexaridb.current_graph.  Writes land there, label / type /
-- all-row matches and the readers see only its members, deletes remove its
-- membership (a node also in another graph stays there), and no
-- relationship is left in no graph.  V362* rows and graph v362g are this
-- section's own.
-- ============================================================================
CREATE FUNCTION pg_temp.v362(q text, p jsonb DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-')
              FROM pdb_cypher(q, p) r);
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
END $$;
RESET plexaridb.current_graph;
SELECT pdb_create_graph('v362g') IS NOT NULL AS graph_created;
SELECT pg_temp.v362('CREATE (:V362A {k: 1, c: "x"})-[:V362R]->(:V362A {k: 2, c: "y"})') AS default_rows;
SET plexaridb.current_graph = 'v362g';
SELECT pg_temp.v362('CREATE (:V362A {k: 3, c: "x"})-[:V362R]->(:V362A {k: 4, c: "z"})') AS graph_rows;

-- create, under the setting and under USE
SELECT pg_temp.v362('CALL apoc.create.node([''V362N''], {k: 5}) YIELD node RETURN node.k AS k') AS create_node;
SELECT pg_temp.v362('MATCH (a:V362A {k: 3}), (b:V362N) CALL apoc.create.relationship(a, ''V362T'', {}, b) YIELD rel RETURN type(rel) AS t') AS create_rel;
SELECT pg_temp.v362('MATCH (a:V362A {k: 3})-[r:V362T]->(b:V362N) RETURN b.k AS k') AS rel_in_graph;
RESET plexaridb.current_graph;
SELECT pg_temp.v362('USE v362g CALL apoc.create.node([''V362U''], {k: 6}) YIELD node RETURN node.k AS k') AS create_under_use;
SELECT pg_temp.v362('USE v362g MATCH (n) WHERE n:V362N OR n:V362U RETURN n.k AS k') AS graph_sees;
SELECT pg_temp.v362('MATCH (n) WHERE n:V362N OR n:V362U RETURN n.k AS k') AS default_sees;

-- a relationship to a node outside the graph is refused, not left in none
SELECT node_id AS v362_d1 FROM pdb_nodes WHERE node_type = 'V362A' AND properties->>'k' = '1' \gset
SET plexaridb.current_graph = 'v362g';
SELECT pg_temp.v362('MATCH (a:V362A {k: 3}) CALL apoc.create.relationship(a, ''V362T'', {}, {_id: $d}) YIELD rel RETURN rel',
                    jsonb_build_object('d', :v362_d1))
       LIKE 'ERROR: apoc: cannot create a relationship between nodes % and %: both must be in the current graph' AS cross_graph_refused;

-- the readers answer the graph's rows
SELECT pg_temp.v362('RETURN apoc.meta.stats().labels AS l') AS meta_labels;
SELECT pg_temp.v362('CALL apoc.search.node({V362A: ''c''}, ''exact'', ''x'') YIELD node RETURN node.k AS k') AS search;
SELECT pg_temp.v362('MATCH (a:V362A {k: 3}) CALL apoc.neighbors.tohop(a, ''V362R>|V362T>'', 2) YIELD node RETURN node.k AS k') AS neighbors;
SELECT pg_temp.v362('CALL apoc.stats.degrees(''V362R'') YIELD total RETURN total') AS stats_degrees;
SELECT pg_temp.v362('RETURN apoc.map.fromNodes(''V362A'', ''k'') AS m') AS map_from_nodes;

-- refactors: rename, categorize, clone, extract, collapse, link, merge
SELECT pg_temp.v362('CALL apoc.refactor.rename.label(''V362A'', ''V362B'') YIELD total RETURN total') AS rename_total;
SELECT pg_temp.v362('CALL apoc.refactor.categorize(''c'', ''V362IN'', true, ''V362Cat'', ''name'', [], 100)') AS categorize;
SELECT pg_temp.v362('MATCH (n:V362B)-[:V362IN]->(c:V362Cat) RETURN n.k AS k, c.name AS name') AS categorized;
SELECT pg_temp.v362('MATCH (n:V362B {k: 4}) CALL apoc.refactor.cloneNodes([n], true) YIELD output RETURN output.k AS k') AS clone;
SELECT pg_temp.v362('MATCH (n:V362B {k: 4})<-[r:V362R]-() RETURN count(r) AS c') AS clone_rels;
SELECT pg_temp.v362('MATCH (:V362B {k: 3})-[r:V362T]->() CALL apoc.refactor.extractNode(r, [''V362Mid''], ''V362O'', ''V362I'') YIELD output RETURN labels(output) AS l') AS extract;
SELECT pg_temp.v362('MATCH (m:V362Mid) CALL apoc.refactor.collapseNode(m, ''V362Via'') YIELD output RETURN type(output) AS t') AS collapse;
SELECT pg_temp.v362('MATCH (:V362B {k: 3})-[:V362Via]->(b) RETURN b.k AS k') AS collapsed_path;
SELECT pg_temp.v362('MATCH (a:V362B {k: 3}), (b:V362U) CALL apoc.nodes.link([a, b], ''V362L'') RETURN 1 AS x') AS link;
SELECT pg_temp.v362('MATCH (:V362B {k: 3})-[r:V362L]->(:V362U) RETURN count(r) AS c') AS linked;
SELECT pg_temp.v362('MATCH (a:V362N), (b:V362U) CALL apoc.refactor.mergeNodes([a, b]) YIELD node RETURN node.k AS k') AS merge_nodes;
SELECT pg_temp.v362('MATCH (n) WHERE n:V362N OR n:V362U RETURN labels(n) AS l, n.k AS k') AS merged;
RESET plexaridb.current_graph;
SELECT pg_temp.v362('MATCH (n) WHERE n:V362A OR n:V362B OR n:V362Cat OR n:V362Mid RETURN labels(n) AS l, n.k AS k') AS default_untouched;

-- delete: a node in both graphs leaves the statement's graph only, with
-- its relationships there; the default graph keeps it and its own
SELECT pdb_add_node_to_graph(node_id, 'v362g') IS NOT NULL AS shared
  FROM pdb_nodes WHERE node_type = 'V362A' ORDER BY node_id;
SET plexaridb.current_graph = 'v362g';
SELECT pg_temp.v362('MATCH (n:V362A {k: 1}) CALL apoc.nodes.delete(n, 10) YIELD value RETURN value') AS deleted;
SELECT pg_temp.v362('MATCH (n:V362A) RETURN n.k AS k') AS graph_after_delete;
RESET plexaridb.current_graph;
SELECT pg_temp.v362('MATCH (a:V362A)-[:V362R]->(b:V362A) RETURN a.k AS a, b.k AS b') AS default_keeps_it;

-- no row of this section is left in no graph
SELECT count(*) AS orphans FROM pdb_scope_check() s
 WHERE s.id IN (SELECT node_id FROM pdb_nodes WHERE node_type LIKE 'V362%')
    OR s.id IN (SELECT edge_id FROM pdb_edges WHERE edge_type LIKE 'V362%');

RESET plexaridb.current_graph;
DELETE FROM pdb_edges WHERE edge_type LIKE 'V362%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'V362%';
DELETE FROM pdb_graphs WHERE graph_name = 'v362g';

-- ============================================================================
-- Teardown
-- ============================================================================

RESET plexaridb.current_graph;
DELETE FROM pdb_edges WHERE edge_type IN ('mgiso_A', 'mgiso_B', 'mgiso_shared');
DELETE FROM pdb_nodes WHERE node_type IN ('mgiso_A', 'mgiso_B', 'mgiso_shared');
DELETE FROM pdb_graphs WHERE graph_name IN ('mgiso_a', 'mgiso_b');

SELECT 'Multi-graph isolation test complete' AS status;
