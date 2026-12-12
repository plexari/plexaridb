-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The GraphReader interface: three of the reader implementations in
-- src/engine/csr/graph_reader.c, called directly through test functions:
--
--   1. graph_reader_null  — no capabilities (caps == 0); open always
--      declines.
--   2. graph_reader_heap  — a SELECT through SPI against pdb_edges.
--   3. graph_reader_csr   — reads the graph store's base, mapped into
--      memory.
--
-- All readers must produce the same set of neighbors for a given
-- (source, edge_type) pair on the same data.  The overlay reader, which
-- adds the delta, is tested in the plexaridb_graph_reader_overlay test.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ====================================================================
-- 1. Null reader: its contract self-test (caps == 0, open declines).
-- ====================================================================
SELECT pdb_graph_reader_test_null() AS null_contract_holds;

-- ====================================================================
-- Setup: small directed graph for reader equivalence tests.
--   (n1)-[:GR2_LINK]->(n2), (n1)-[:GR2_LINK]->(n3), (n2)-[:GR2_LINK]->(n3)
-- ====================================================================
SELECT pdb_cypher('CREATE (n:GraphRdr2 {id: 1})');
SELECT pdb_cypher('CREATE (n:GraphRdr2 {id: 2})');
SELECT pdb_cypher('CREATE (n:GraphRdr2 {id: 3})');
SELECT pdb_cypher('MATCH (a:GraphRdr2 {id: 1}), (b:GraphRdr2 {id: 2}) CREATE (a)-[:GR2_LINK]->(b)');
SELECT pdb_cypher('MATCH (a:GraphRdr2 {id: 1}), (c:GraphRdr2 {id: 3}) CREATE (a)-[:GR2_LINK]->(c)');
SELECT pdb_cypher('MATCH (b:GraphRdr2 {id: 2}), (c:GraphRdr2 {id: 3}) CREATE (b)-[:GR2_LINK]->(c)');

-- Capture node IDs for later use (stable references across tests).
WITH ids AS (
    SELECT (properties->>'id')::int AS k, node_id
    FROM pdb_nodes
    WHERE node_labels && ARRAY['GraphRdr2']
)
SELECT
    (SELECT node_id FROM ids WHERE k = 1) AS n1_node_id,
    (SELECT node_id FROM ids WHERE k = 2) AS n2_node_id,
    (SELECT node_id FROM ids WHERE k = 3) AS n3_node_id
\gset

-- ====================================================================
-- 2. Heap reader: neighbor counts and structural assertions.
-- (Don't assert specific node_id values — they're sequence-generated
-- and vary by test ordering; check counts and "neighbor is one of
-- the set of nodes we created" instead.)
-- ====================================================================
SELECT count(*) AS heap_n1_neighbor_count
FROM pdb_graph_reader_test_heap(:n1_node_id, 'GR2_LINK');

-- All n1's neighbors must be in {n2, n3}
SELECT bool_and(neighbor IN (:n2_node_id, :n3_node_id)) AS heap_n1_neighbors_in_set
FROM pdb_graph_reader_test_heap(:n1_node_id, 'GR2_LINK');

SELECT count(*) AS heap_n2_neighbor_count
FROM pdb_graph_reader_test_heap(:n2_node_id, 'GR2_LINK');

-- n2's only neighbor must be n3
SELECT bool_and(neighbor = :n3_node_id) AS heap_n2_neighbors_match
FROM pdb_graph_reader_test_heap(:n2_node_id, 'GR2_LINK');

-- 0 neighbors of n3 (sink)
SELECT count(*) AS heap_n3_neighbor_count
FROM pdb_graph_reader_test_heap(:n3_node_id, 'GR2_LINK');

-- Wrong edge type: 0 neighbors
SELECT count(*) AS heap_wrong_type_count
FROM pdb_graph_reader_test_heap(:n1_node_id, 'NONEXISTENT_EDGE');

-- ====================================================================
-- 3. CSR reader: same expectations.  Build the store first.
-- ====================================================================
SELECT public.test_store_build();

SELECT count(*) AS csr_n1_neighbor_count
FROM pdb_graph_reader_test_csr(:n1_node_id, 'GR2_LINK');

SELECT bool_and(neighbor IN (:n2_node_id, :n3_node_id)) AS csr_n1_neighbors_in_set
FROM pdb_graph_reader_test_csr(:n1_node_id, 'GR2_LINK');

SELECT count(*) AS csr_n2_neighbor_count
FROM pdb_graph_reader_test_csr(:n2_node_id, 'GR2_LINK');

SELECT bool_and(neighbor = :n3_node_id) AS csr_n2_neighbors_match
FROM pdb_graph_reader_test_csr(:n2_node_id, 'GR2_LINK');

SELECT count(*) AS csr_n3_neighbor_count
FROM pdb_graph_reader_test_csr(:n3_node_id, 'GR2_LINK');

-- Wildcard edge type (NULL = no filter): same 2 neighbors of n1.
SELECT count(*) AS csr_n1_wildcard_count
FROM pdb_graph_reader_test_csr(:n1_node_id, NULL);

-- ====================================================================
-- 4. Equivalence: heap and CSR must produce identical neighbor sets
-- for every (src, edge_type) pair.
-- ====================================================================
SELECT
    (
        SELECT array_agg(neighbor ORDER BY neighbor)
        FROM pdb_graph_reader_test_heap(:n1_node_id, 'GR2_LINK')
    ) IS NOT DISTINCT FROM (
        SELECT array_agg(neighbor ORDER BY neighbor)
        FROM pdb_graph_reader_test_csr(:n1_node_id, 'GR2_LINK')
    ) AS readers_agree_n1,
    (
        SELECT array_agg(neighbor ORDER BY neighbor)
        FROM pdb_graph_reader_test_heap(:n2_node_id, 'GR2_LINK')
    ) IS NOT DISTINCT FROM (
        SELECT array_agg(neighbor ORDER BY neighbor)
        FROM pdb_graph_reader_test_csr(:n2_node_id, 'GR2_LINK')
    ) AS readers_agree_n2;

-- ====================================================================
-- 5. Edge type field populated correctly on returned rows.
-- ====================================================================
SELECT DISTINCT edge_type_out
FROM pdb_graph_reader_test_csr(:n1_node_id, 'GR2_LINK')
ORDER BY edge_type_out;

SELECT DISTINCT edge_type_out
FROM pdb_graph_reader_test_heap(:n1_node_id, 'GR2_LINK')
ORDER BY edge_type_out;

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['GraphRdr2']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['GraphRdr2'];
