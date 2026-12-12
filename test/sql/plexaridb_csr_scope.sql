-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Graph-store membership
--
-- A build of the graph store, which keeps adjacency in CSR (compressed
-- sparse row) layout, takes each edge's graph membership from
-- pdb_edge_scope, not from whether both endpoints are members.  Deriving
-- it from the endpoints would bring back an edge deleted from a named
-- graph at the next build, because both of its endpoints are still
-- members.  These cases hold that:
--
--   1. delete, then rebuild: a Cypher-deleted edge stays gone from the
--      CSR even though both endpoints remain members;
--   2. default-graph build in a multi-graph catalog: rows that belong
--      only to a named graph do not leak into the default-graph CSR.
--
-- Label prefix WO1CS is reserved for this test.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type LIKE 'WO1CSR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'WO1CS%';
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'wo1cs_a') THEN
        PERFORM pdb_drop_graph('wo1cs_a'::text, true);
    END IF;
END $$;
RESET client_min_messages;

SELECT pdb_create_graph('wo1cs_a') IS NOT NULL AS created;

-- ----------------------------------------------------------------------------
-- Case 1: unscoped edge must not resurrect through a CSR rebuild
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'wo1cs_a';
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO1CS1 {k: 1})-[:WO1CSR1]->(b:WO1CS1 {k: 2}) RETURN a');

SELECT public.test_store_build() AS built_before;
SELECT count(*) AS reach_before FROM pdb_friends_within(
    (SELECT n.node_id FROM pdb_nodes n
     WHERE n.node_labels @> ARRAY['WO1CS1'] AND (n.properties->>'k')::int = 1),
    2, 'WO1CSR1');

SELECT count(*) AS deleted FROM pdb_cypher(
    'MATCH (:WO1CS1)-[r:WO1CSR1]->() DELETE r RETURN 1 AS one');

-- Both endpoints are still members; only the edge scope row is gone.
SELECT public.test_store_build() AS built_after;
SELECT count(*) AS reach_after FROM pdb_friends_within(
    (SELECT n.node_id FROM pdb_nodes n
     WHERE n.node_labels @> ARRAY['WO1CS1'] AND (n.properties->>'k')::int = 1),
    2, 'WO1CSR1');

-- ----------------------------------------------------------------------------
-- Case 2: default-graph CSR in a multi-graph catalog respects membership
-- (rows created exclusively in wo1cs_a stay out of the default CSR)
-- ----------------------------------------------------------------------------
SELECT pdb_create_node_in_graph(942601, 'WO1CS2', '{"k": 1}', 'wo1cs_a') AS n1;
SELECT pdb_create_node_in_graph(942602, 'WO1CS2', '{"k": 2}', 'wo1cs_a') AS n2;
SELECT pdb_create_edge_in_graph(942601, 942602, 'WO1CSR2', '{}', 'wo1cs_a') IS NOT NULL AS e1;

-- Default-graph content so the default build has members (an empty build
-- invalidates the store rather than loading an empty CSR).
SET plexaridb.current_graph = 'default';
SELECT count(*) AS d_created FROM pdb_cypher(
    'CREATE (a:WO1CS3 {k: 1})-[:WO1CSR3]->(b:WO1CS3 {k: 2}) RETURN a');

SET plexaridb.current_graph = 'wo1cs_a';
SELECT public.test_store_build() AS built_named;
SELECT count(*) AS reach_named FROM pdb_friends_within(942601, 2, 'WO1CSR2');

SET plexaridb.current_graph = 'default';
SELECT public.test_store_build() AS built_default;
SELECT count(*) AS reach_default FROM pdb_friends_within(942601, 2, 'WO1CSR2');

-- ----------------------------------------------------------------------------
-- Readers that answer from the store: a triangle that exists ONLY in the
-- named graph.  The store holds every graph's edges, so every reader that
-- answers from it in the default graph -- the whole-graph triangle count,
-- the pattern match the store answers directly, and shortestPath -- must
-- apply membership and not see it.  (A gate on `graph_id == 1` alone does not scope these readers: the
-- store is not pre-scoped per graph; scripts/check-store-gates.sh keeps
-- the gate strict.)  Its own label and type: Case 2 above owns WO1CS3 /
-- WO1CSR3 in the DEFAULT graph.
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'wo1cs_a';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, graph_id)
SELECT 942610 + g, 'WO1CS4', ARRAY['WO1CS4'],
       (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'wo1cs_a')
  FROM generate_series(1, 3) g;
SELECT pdb_create_edge_in_graph(942611, 942612, 'WO1CSR4', '{}', 'wo1cs_a') IS NOT NULL AS t1;
SELECT pdb_create_edge_in_graph(942612, 942613, 'WO1CSR4', '{}', 'wo1cs_a') IS NOT NULL AS t2;
SELECT pdb_create_edge_in_graph(942613, 942611, 'WO1CSR4', '{}', 'wo1cs_a') IS NOT NULL AS t3;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT pdb_triangle_count_typed('WO1CSR4') AS named_triangles;
SELECT count(*) AS named_match_rows
  FROM pdb_cypher('MATCH (a:WO1CS4)-[:WO1CSR4]->(b:WO1CS4) RETURN a');
SELECT count(*) AS named_shortest_by_id
  FROM pdb_cypher('MATCH (a:WO1CS4), (b:WO1CS4) WHERE id(a) = 942611 AND id(b) = 942613 '
                  'MATCH p = shortestPath((a)-[:WO1CSR4*..3]-(b)) RETURN p');
SET plexaridb.current_graph = 'default';
SELECT pdb_triangle_count_typed('WO1CSR4') AS default_triangles;
SELECT count(*) AS default_match_rows
  FROM pdb_cypher('MATCH (a:WO1CS4)-[:WO1CSR4]->(b:WO1CS4) RETURN a');
SELECT count(*) AS default_shortest_by_id
  FROM pdb_cypher('MATCH (a:WO1CS4), (b:WO1CS4) WHERE id(a) = 942611 AND id(b) = 942613 '
                  'MATCH p = shortestPath((a)-[:WO1CSR4*..3]-(b)) RETURN p');

-- ----------------------------------------------------------------------------
-- ONE all-edges store, membership applied at read time.
-- Three facts this design must keep true, each guarding a way to lose edges:
--   1. the topology table returns EVERY edge when the current graph is
--      the default one -- the named graph's edge is a row of pdb_edges (a
--      store split per graph would leave it out);
--   2. a build run with the default graph current must NOT drop a named
--      graph's edge (a build that consumed the shared delta and wrote only
--      the default graph's edges would lose it, and the count would fall
--      from 1 to 0);
--   3. after that build, a reader of the store's adjacency still applies
--      membership: the default graph does not reach the named edge, the
--      named graph does.
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SELECT count(*) AS named_edge_in_topology_default_ctx
  FROM pdb_edges
 WHERE from_node = 942601 AND to_node = 942602 AND edge_type = 'WO1CSR2';
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT count(*) AS named_edge_survives_default_build
  FROM pdb_edges
 WHERE from_node = 942601 AND to_node = 942602 AND edge_type = 'WO1CSR2';
-- The base's membership section is optional: a build writes it only when
-- an entry is outside the default graph or owned by another graph.  The
-- named edge is such an entry, so this base carries the section.
SELECT pdb_graph_store_info() LIKE '%membership=yes%' AS section_written_for_named_edge;
SELECT count(*) AS reach_default_after_build
  FROM pdb_friends_within(942601, 2, 'WO1CSR2');
SET plexaridb.current_graph = 'wo1cs_a';
SELECT count(*) AS reach_named_after_build
  FROM pdb_friends_within(942601, 2, 'WO1CSR2');
SET plexaridb.current_graph = 'default';

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type LIKE 'WO1CSR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'WO1CS%';
SELECT pdb_drop_graph('wo1cs_a'::text, true);
-- Rebuild after cleanup so the CSR does not carry this test's dropped
-- rows into whatever runs next.
--
-- pdb_graph_store_build()'s own return value is NOT asserted: it reports
-- whether a build happened at all, which is a property of the WHOLE
-- database, so an expected `f` holds only when nothing else exists.
-- (`IS NOT NULL` would be worse than useless -- the function is not
-- strict and never returns NULL on any path, so it can only ever be t.)
--
-- Nor is a traversal usable: with the database otherwise empty the build
-- loads nothing and pdb_friends_within raises "graph store not loaded"
-- rather than returning zero rows, so that too depends on what else
-- exists.
--
-- What this test CAN assert without owning the whole database is that
-- its own rows are gone from the base tables the CSR is built from.
-- The rebuild is run for its EFFECT, so it is executed inside DO rather
-- than dressed up as an assertion: a tautology beside a real check reads
-- as coverage and is not.
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type LIKE 'WO1CS%')  AS own_nodes_left,
       (SELECT count(*) FROM pdb_edges WHERE edge_type LIKE 'WO1CSR%') AS own_edges_left;
RESET client_min_messages;

-- ============================================================================
-- A variable-length walk reads only its (type, direction) band of a run.
-- ============================================================================
-- The store sorts each node's adjacency run by (edge type, direction,
-- neighbour).  The depth-first search bisects the run for each requested
-- type and
-- direction rather than filtering entries one by one, so a hub with
-- thousands of incoming edges of another type does not pay a full pass
-- to find its one outgoing edge.  The hub below carries 120 incoming
-- V195IN edges and 12 outgoing V195OUT edges around its one V195TYPE
-- edge; the counts hold that the band holds exactly the right entries in
-- each direction, with the store built.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9195001, 'V195T', ARRAY['V195T'], '{"name": "hub"}'),
       (9195002, 'V195C', ARRAY['V195C'], '{"name": "class"}'),
       (9195003, 'V195C', ARRAY['V195C'], '{"name": "root"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9195100 + i, 'V195P', ARRAY['V195P'], '{}'::jsonb FROM generate_series(1, 120) AS i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9198100 + i, 'V195Q', ARRAY['V195Q'], '{}'::jsonb FROM generate_series(1, 12) AS i;
SELECT pdb_cypher('MATCH (h:V195T {name: ''hub''}), (c:V195C {name: ''class''}), (r:V195C {name: ''root''})
                   CREATE (h)-[:V195TYPE]->(c)-[:V195SUB]->(r)') IS NOT NULL AS v195_spine;
SELECT count(pdb_create_edge(9195100 + i, 9195001, 'V195IN', '{}'::jsonb)) AS v195_in FROM generate_series(1, 120) AS i;
SELECT count(pdb_create_edge(9195001, 9198100 + i, 'V195OUT', '{}'::jsonb)) AS v195_out FROM generate_series(1, 12) AS i;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- Outgoing typed walk from the hub: itself, the class, the root (3).
SELECT pdb_cypher('MATCH (h:V195T {name: ''hub''})-[:V195TYPE|V195SUB*0..]->(c) RETURN count(*) AS n');
-- Incoming typed walk into the root: the class and the hub (2).
SELECT pdb_cypher('MATCH (r:V195C {name: ''root''})<-[:V195TYPE|V195SUB*1..]-(x) RETURN count(*) AS n');
-- The other types from the hub, each direction: 120 in, 12 out, 132 both.
SELECT pdb_cypher('MATCH (h:V195T {name: ''hub''})<-[:V195IN*1..1]-(p) RETURN count(*) AS n');
SELECT pdb_cypher('MATCH (h:V195T {name: ''hub''})-[:V195OUT*1..1]->(q) RETURN count(*) AS n');
SELECT pdb_cypher('MATCH (h:V195T {name: ''hub''})-[:V195IN|V195OUT*1..1]-(x) RETURN count(*) AS n');
-- An untyped walk still sees the whole run: 133 neighbours at one hop.
SELECT pdb_cypher('MATCH (h:V195T {name: ''hub''})-[*1..1]-(x) RETURN count(*) AS n');
SELECT pdb_cypher('MATCH (n) WHERE n:V195T OR n:V195C OR n:V195P OR n:V195Q DETACH DELETE n') IS NOT NULL AS v195_cleanup;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;

-- ============================================================================
-- The shortest-path emitter fetches a path's edges by key lists.
-- ============================================================================
-- shortest_csr_emit_row turns the CSR search's node list into a row and
-- fetches the path's edges with one statement.  The statement names the
-- endpoints as `from_node = ANY(...) AND to_node = ANY(...)` over the
-- path's nodes, which an index on the topology can answer; an OR of
-- (from, to) pairs could not, and would read the whole edge table for
-- every path.  The C code then matches consecutive pairs of the node list
-- to decide which row backs which hop, so a row the lists admit between
-- other pairs is not used.
-- Fixed node ids so the logged statement is stable; the undirected
-- pattern is the one the CSR search serves.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9192001, 'V192N', ARRAY['V192N'], '{"id": 1}'),
       (9192002, 'V192N', ARRAY['V192N'], '{"id": 2}'),
       (9192003, 'V192N', ARRAY['V192N'], '{"id": 3}'),
       (9192004, 'V192N', ARRAY['V192N'], '{"id": 4}');
SELECT pdb_cypher('MATCH (a:V192N {id: 1}), (b:V192N {id: 2}), (c:V192N {id: 3}), (d:V192N {id: 4})
                   CREATE (a)-[:V192K]->(b)-[:V192K]->(c)-[:V192K]->(d)') IS NOT NULL AS v192_edges;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT * FROM pdb_cypher('MATCH p = shortestPath((a:V192N {id: 1})-[:V192K*..5]-(d:V192N {id: 4}))
                          RETURN length(p) AS len, [n IN nodes(p) | n.id] AS ids, [r IN relationships(p) | type(r)] AS types');
RESET client_min_messages;
RESET plexaridb.log_expand_sql;
-- Cleanup, scoped; the rebuild folds the deletion into the base.
SELECT pdb_cypher('MATCH (n:V192N) DETACH DELETE n') IS NOT NULL AS v192_cleanup;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
