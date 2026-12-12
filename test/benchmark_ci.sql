-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- benchmark_ci.sql: a timing check for continuous integration.
--
-- Creates a 10,000-node graph with 50,000 edges and times graph
-- algorithms and Cypher query shapes on it.  Each step raises a NOTICE
-- '<name>_ms: <milliseconds>', which scripts/ci/benchmark.sh reads: a step
-- over 500 ms is reported as a warning, and fails the run only when
-- EVAL_STRICT=1.

\timing off

-- Setup: the runner gives this file a database of its own
-- (scripts/ci/benchmark.sh, ci.yml) and drops it afterwards; the extension
-- is never dropped here (DROP EXTENSION belongs to TAP clusters only).
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public, pg_catalog;

-- Restart the edge id sequence.
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;

-- ============================================================================
-- Build a 10,000-node graph with ~50,000 edges (bulk insert)
-- ============================================================================

\echo '=== PlexariDB CI Benchmark (10K nodes, 50K edges) ==='
\echo ''

-- Insert the nodes in one statement over generate_series.
-- node_labels carries the label too: a Cypher MATCH finds a node by its
-- labels, not by node_type.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT
    i,
    l,
    ARRAY[l],
    jsonb_build_object(
        'name', 'node_' || i,
        'value', i % 100,
        'group', i % 50
    )
FROM generate_series(1, 10000) AS i,
     LATERAL (SELECT CASE
                         WHEN i <= 4000 THEN 'Person'
                         WHEN i <= 7000 THEN 'Company'
                         ELSE 'City'
                     END AS l) AS lab;

-- Insert the edges in one statement.
INSERT INTO pdb_edges (from_node, to_node, edge_type, properties)
SELECT
    ((i * 7 + 13) % 10000) + 1,
    ((i * 11 + 29) % 10000) + 1,
    CASE
        WHEN i % 3 = 0 THEN 'KNOWS'
        WHEN i % 3 = 1 THEN 'WORKS_AT'
        ELSE 'LIVES_IN'
    END,
    jsonb_build_object('weight', (i % 10)::float / 10.0, 'year', 2000 + (i % 25))
FROM generate_series(1, 50000) AS i;

-- Load the graph tables and their indexes into shared buffers before the
-- timings.
SELECT pdb_prewarm();

-- ============================================================================
-- Graph Algorithm Benchmarks
-- ============================================================================

-- 1. PageRank
\echo 'benchmark: pagerank'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_pagerank(0.85, 20, 10);
    t1 := clock_timestamp();
    RAISE NOTICE 'pagerank_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 2. BFS traversal
\echo 'benchmark: bfs_depth3'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_bfs_traversal(1, 3);
    t1 := clock_timestamp();
    RAISE NOTICE 'bfs_depth3_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 3. Shortest path
\echo 'benchmark: shortest_path'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_find_shortest_path(1, 5000);
    t1 := clock_timestamp();
    RAISE NOTICE 'shortest_path_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 4. Leiden community detection
\echo 'benchmark: leiden'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
    nodes integer[];
BEGIN
    SELECT array_agg(id::integer) INTO nodes FROM (
        SELECT node_id AS id FROM pdb_nodes LIMIT 2000
    ) sub;
    PERFORM * FROM pdb_leiden_communities(nodes, 1.0, 0.01, 10);
    t1 := clock_timestamp();
    RAISE NOTICE 'leiden_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 5. Triangle count
\echo 'benchmark: triangle_count'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM pdb_triangle_count(true);
    t1 := clock_timestamp();
    RAISE NOTICE 'triangle_count_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- ============================================================================
-- Cypher Query Benchmarks
-- ============================================================================

-- The Cypher steps below must time real matches: stop if Cypher does not
-- find the nodes and relationships inserted above.
DO $$
DECLARE
    persons bigint;
    knows bigint;
BEGIN
    SELECT (r->>'c')::bigint INTO persons
      FROM pdb_cypher('MATCH (a:Person) RETURN count(a) AS c', NULL) AS r;
    SELECT (r->>'c')::bigint INTO knows
      FROM pdb_cypher('MATCH (a:Person)-[k:KNOWS]->() RETURN count(k) AS c', NULL) AS r;
    IF persons <> 4000 OR knows = 0 THEN
        RAISE EXCEPTION 'benchmark graph not visible to Cypher: % Person nodes, % KNOWS relationships from them',
            persons, knows;
    END IF;
END $$;

-- 6. Cypher one-hop match
\echo 'benchmark: cypher_1hop'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_cypher(
        'MATCH (a:Person)-[:KNOWS]->(b) RETURN a.name, b.name LIMIT 100',
        NULL);
    t1 := clock_timestamp();
    RAISE NOTICE 'cypher_1hop_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 7. Cypher two-hop match
\echo 'benchmark: cypher_2hop'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_cypher(
        'MATCH (a:Person)-[:KNOWS]->(b)-[:KNOWS]->(c) RETURN a.name, c.name LIMIT 100',
        NULL);
    t1 := clock_timestamp();
    RAISE NOTICE 'cypher_2hop_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 8. Cypher three-hop match with a filter on the first node
\echo 'benchmark: cypher_3hop_pushdown'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_cypher(
        'MATCH (a:Person)-[:KNOWS]->(b)-[:KNOWS]->(c)-[:KNOWS]->(d) WHERE a.value < 10 RETURN a.name, d.name LIMIT 50',
        NULL);
    t1 := clock_timestamp();
    RAISE NOTICE 'cypher_3hop_pushdown_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 9. Cypher aggregation
\echo 'benchmark: cypher_aggregate'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_cypher(
        'MATCH (p:Person)-[:WORKS_AT]->(c:Company) RETURN c.name, count(p) AS cnt ORDER BY cnt DESC LIMIT 10',
        NULL);
    t1 := clock_timestamp();
    RAISE NOTICE 'cypher_aggregate_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 10. Cypher WHERE on a relationship property
\echo 'benchmark: cypher_edge_pushdown'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_cypher(
        'MATCH (a:Person)-[w:WORKS_AT]->(c:Company) WHERE w.year < 2010 RETURN a.name, c.name LIMIT 50',
        NULL);
    t1 := clock_timestamp();
    RAISE NOTICE 'cypher_edge_pushdown_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

-- 11. Cypher MERGE
\echo 'benchmark: cypher_merge'
DO $$
DECLARE
    t0 timestamptz := clock_timestamp();
    t1 timestamptz;
BEGIN
    PERFORM * FROM pdb_cypher(
        'MERGE (n:BenchTemp {name: ''bench_node''}) ON CREATE SET n.created = true ON MATCH SET n.updated = true RETURN n.name',
        NULL);
    t1 := clock_timestamp();
    RAISE NOTICE 'cypher_merge_ms: %', (extract(epoch from t1 - t0) * 1000)::int;
END $$;

\echo ''
\echo '=== Benchmark Complete ==='

-- Cleanup: the runner drops this database.
