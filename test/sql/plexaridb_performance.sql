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
-- PlexariDB Performance and Optimization Regression Test
-- ==============================================================================
-- Graph functions over a graph of a few hundred nodes: node and edge
-- creation in loops, PageRank, breadth-first and depth-first traversal,
-- shortest paths, a hub node and Leiden community detection; then the
-- indexes on the graph tables and the analysis and health functions.  The
-- checks compare counts and results, never timings.
-- ==============================================================================

-- Clean slate.  TRUNCATE CASCADE clears the graph tables and the
-- membership tables (pdb_node_graphs, pdb_edge_scope), and
-- pdb_memory_cleanup() drops the cached graph, so PageRank reads only the
-- graph built below.
SET client_min_messages = warning;
TRUNCATE pdb_edge_scope, pdb_edge_payload, pdb_edges_topology, pdb_node_graphs, pdb_nodes CASCADE;
SELECT pdb_memory_cleanup();
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
RESET client_min_messages;

-- ==============================================================================
-- A small graph
-- ==============================================================================

-- Test 1: 50 nodes, each linked to the next two
SELECT 'Standard optimization tier test (50 nodes)' as test_description;
DO $$
BEGIN
    FOR i IN 1..50 LOOP
        PERFORM pdb_create_node(i, 'standard', ('{"id": ' || i || '}')::jsonb);
    END LOOP;

    FOR i IN 1..50 LOOP
        FOR j IN 1..2 LOOP
            IF (i + j) <= 50 THEN
                PERFORM pdb_create_edge(i, i + j, 'link', '{}'::jsonb);
            END IF;
        END LOOP;
    END LOOP;
END $$;

SELECT COUNT(*) as nodes_created FROM pdb_nodes;
SELECT COUNT(*) as edges_created FROM pdb_edges;

-- ==============================================================================
-- Batch Operations Performance
-- ==============================================================================

-- Test 6: 150 more nodes created in a loop, for 200 in all
SELECT 'Batch node creation test (adding 150 nodes to reach 200)' as test_description;

DO $$
BEGIN
    FOR i IN 51..200 LOOP
        PERFORM pdb_create_node(i, 'batch', ('{"batch_id": ' || i || '}')::jsonb);
    END LOOP;
END $$;

SELECT COUNT(*) as batch_nodes_created FROM pdb_nodes;

-- Test 7: each new node linked to the next three
SELECT 'Batch edge creation test' as test_description;
DO $$
BEGIN
    FOR i IN 51..200 LOOP
        FOR j IN 1..3 LOOP
            IF (i + j) <= 200 THEN
                PERFORM pdb_create_edge(i, i + j, 'batch_link', '{}'::jsonb);
            END IF;
        END LOOP;
    END LOOP;
END $$;

SELECT COUNT(*) as batch_edges_created FROM pdb_edges;

-- ==============================================================================
-- PageRank on the 200-node graph
-- ==============================================================================

SELECT 'PageRank performance (200 nodes)' as test_description;
-- Build the store, so PageRank reads the 200-node graph from the base.
SELECT public.test_store_build() IS NOT NULL AS rebuilt;
SELECT COUNT(*) as pr_result_count FROM pdb_pagerank(0.85, 10, 200);

-- ==============================================================================
-- Traversal Performance Tests
-- ==============================================================================

SELECT 'BFS depth 1 performance' as test;
SELECT array_length(pdb_bfs_traversal(1, 1), 1) as bfs_d1;

SELECT 'BFS depth 5 performance' as test;
SELECT array_length(pdb_bfs_traversal(1, 5), 1) as bfs_d5;

SELECT 'BFS depth 10 performance' as test;
SELECT array_length(pdb_bfs_traversal(1, 10), 1) as bfs_d10;

SELECT 'DFS depth 1 performance' as test;
SELECT array_length(pdb_dfs_traversal(1, 1), 1) as dfs_d1;

SELECT 'DFS depth 5 performance' as test;
SELECT array_length(pdb_dfs_traversal(1, 5), 1) as dfs_d5;

SELECT 'DFS depth 10 performance' as test;
SELECT array_length(pdb_dfs_traversal(1, 10), 1) as dfs_d10;

-- ==============================================================================
-- Shortest Path Performance Tests
-- ==============================================================================

SELECT 'Shortest path performance tests' as test_description;

SELECT 'Short path (1 hop)' as test;
SELECT pdb_find_shortest_path(1, 2) as path_1hop;

SELECT 'Medium path (5 hops)' as test;
SELECT pdb_find_shortest_path(1, 6) as path_5hop;

SELECT 'Long path (10 hops)' as test;
SELECT pdb_find_shortest_path(1, 11) as path_10hop;

-- ==============================================================================
-- Edge Performance Tests
-- ==============================================================================

-- Test 14: a hub node linked to the first 50 nodes
SELECT 'Creating high-degree hub node' as test_description;
DELETE FROM pdb_edges WHERE from_node = 999 OR to_node = 999;
DELETE FROM pdb_nodes WHERE node_id = 999;

SELECT pdb_create_node(999, 'hub', '{"type": "central"}'::jsonb);

DO $$
BEGIN
    FOR i IN 1..50 LOOP
        IF i != 999 THEN
            PERFORM pdb_create_edge(999, i, 'hub_link', '{}'::jsonb);
        END IF;
    END LOOP;
END $$;

SELECT 'Hub node neighbor count' as test;
SELECT COUNT(*) as hub_neighbors FROM pdb_edges WHERE from_node = 999;

-- ==============================================================================
-- Query Performance Tests
-- ==============================================================================

SELECT 'Property query performance' as test_description;
SELECT COUNT(*) as nodes_with_id_prop
FROM pdb_nodes
WHERE properties ? 'id';

SELECT 'Edge join performance' as test_description;
SELECT COUNT(*) as edge_join_count
FROM pdb_edges e1
JOIN pdb_edges e2 ON e1.to_node = e2.from_node
WHERE e1.from_node = 1;

-- ==============================================================================
-- SIMD and OpenMP lines.  These statements print fixed text: they check
-- nothing about whether the build uses SIMD or OpenMP.
-- ==============================================================================

SELECT 'SIMD availability check' as test_description;
SELECT 'SIMD operations supported' as simd_status;

SELECT 'OpenMP availability check' as test_description;
SELECT 'OpenMP parallel operations supported' as openmp_status;

-- ==============================================================================
-- Leiden community detection over the 200 nodes
-- ==============================================================================

SELECT 'Leiden on 200 nodes' as test;
SELECT COUNT(*) as leiden_result FROM pdb_leiden_communities(
    (SELECT array_agg(node_id::integer) FROM pdb_nodes WHERE node_id <= 200),
    1.0, 0.01, 10
);

-- ==============================================================================
-- Final Summary
-- ==============================================================================

SELECT 'Performance test summary' as summary;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes) as total_nodes,
    (SELECT COUNT(*) FROM pdb_edges) as total_edges;

-- ====================================================================
-- The indexes the graph tables carry
-- Each is a GAI (graph adjacency index, the pdb_graph_idx access
-- method), answered from the store.
-- ====================================================================

-- The outgoing adjacency index exists: a GAI on from_node, not a
-- (from_node, edge_type) B-tree.  A filter on the relationship type reads
-- the node's run in the store and filters it, so the type needs no key
-- column of its own.
SELECT count(*) >= 1 AS has_outgoing_vc_idx
FROM pg_indexes
WHERE tablename = 'pdb_edges_topology' AND indexdef LIKE '%pdb_graph_idx%'
  AND indexdef LIKE '%from_node%';

-- The incoming adjacency index exists: a GAI on to_node
SELECT count(*) >= 1 AS has_incoming_vc_idx
FROM pg_indexes
WHERE tablename = 'pdb_edges_topology' AND indexdef LIKE '%pdb_graph_idx%'
  AND indexdef LIKE '%to_node%';

-- The payload's by-id index exists (the payload is served by
-- pdb_graph_am, and its only index is pdb_graph_idx on edge_id; there is
-- no GIN over properties)
SELECT count(*) >= 1 AS has_edge_id_idx
FROM pg_indexes
WHERE tablename = 'pdb_edge_payload' AND indexdef LIKE '%pdb_graph_idx%' AND indexdef LIKE '%edge_id%';

-- The node table's by-id index exists (pdb_nodes is served by
-- pdb_graph_am, and its indexes are pdb_nodes_pkey and pdb_nodes_labels
-- on pdb_graph_idx; there are no type or label B-trees, and a label scan
-- reads the store's list of nodes by label)
SELECT count(*) >= 1 AS has_node_id_idx
FROM pg_indexes
WHERE tablename = 'pdb_nodes' AND indexdef LIKE '%pdb_graph_idx%' AND indexdef LIKE '%node_id%';

-- ====================================================================
-- Graph analysis functions written in SQL: pdb_graph_summary,
-- pdb_degree_distribution and pdb_degree_histogram
-- ====================================================================

-- Setup: five nodes of two types, a triangle and one more edge
INSERT INTO pdb_nodes (node_id, node_type, graph_id)
SELECT v.* FROM (VALUES
    (42401, 'P424A', 1), (42402, 'P424A', 1), (42403, 'P424A', 1),
    (42404, 'P424B', 1), (42405, 'P424B', 1)) AS v (node_id, node_type, graph_id)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
    (42401, 42401, 42402, 'P424R', 1), (42402, 42402, 42403, 'P424R', 1),
    (42403, 42403, 42401, 'P424R', 1), (42404, 42404, 42405, 'P424R', 1);

-- graph_summary returns metrics
SELECT count(*) >= 5 AS summary_ok FROM pdb_graph_summary();

-- degree_distribution returns data
SELECT count(*) >= 1 AS dist_ok FROM pdb_degree_distribution();

-- degree_histogram returns per-node data
SELECT count(*) >= 5 AS hist_ok FROM pdb_degree_histogram();

-- Cleanup: the five nodes and four edges
DELETE FROM pdb_edges WHERE edge_id BETWEEN 42401 AND 42404;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 42401 AND 42405;

-- ====================================================================
-- The health and status functions return without error
-- pdb_graph_health(), pdb_metrics_json(), pdb_connection_status()
-- ====================================================================

-- graph_health returns without error
SELECT pdb_graph_health() IS NOT NULL AS health_ok;

-- Read from a built store inside PL/pgSQL, pdb_graph_health opens no SPI
-- connection, so it must not finish one: the one open is the PL/pgSQL
-- block's, and finishing it would leave the block's next statements
-- without one.
SELECT public.test_store_build() IS NOT NULL AS rebuilt_for_health;
DO $$
DECLARE
    r   record;
    k   int := 0;
    m   int;
BEGIN
    FOR r IN SELECT * FROM pdb_graph_health() LOOP
        k := k + 1;
    END LOOP;
    SELECT count(*) INTO m FROM pdb_nodes;
    RAISE NOTICE 'graph health rows read in PL/pgSQL: %, nodes a query after it counted: %', k > 0, m;
END $$;

-- metrics_json returns valid JSON
SELECT jsonb_typeof(pdb_metrics_json()::jsonb) = 'object' AS metrics_json_ok;

-- connection_status returns data
SELECT pdb_connection_status() IS NOT NULL AS conn_status_ok;

-- Time-series downsampling: LTTB (largest triangle three buckets) and
-- min-max
CREATE TEMP TABLE _ts_data AS SELECT g::float8 AS x, sin(g * 0.1) * 100 AS y FROM generate_series(1, 100) g;
SELECT count(*) AS lttb_50 FROM pdb_downsample_lttb('SELECT x, y FROM _ts_data', 'x', 'y', 50);
SELECT count(*) AS minmax_20 FROM pdb_downsample_minmax('SELECT x, y FROM _ts_data', 'x', 'y', 20);
DROP TABLE _ts_data;


-- Index build progress.  The view it reads, pg_stat_progress_create_index,
-- holds every database's index builds, so another test's CREATE INDEX
-- running beside this one shows here: the count is not this test's to
-- know.  Each row it returns names its phase.
SELECT count(*) = count(phase) AS index_builds_name_their_phase FROM pdb_index_progress();

-- statistics functions
SELECT pdb_median('pdb_nodes'::text, 'node_id'::text) AS median_3;
SELECT pdb_percentile('pdb_nodes'::text, 'node_id'::text, 0.5) AS percentile_50;

-- approximate aggregation
SELECT pdb_approx_count_distinct('SELECT node_type FROM pdb_nodes'::text) AS approx_distinct,
       (SELECT count(DISTINCT node_type) FROM pdb_nodes) AS exact_distinct;

-- Clean up
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_performance tests completed' as status;
