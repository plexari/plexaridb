-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: pdb_estimate_node_count() and pdb_estimate_edge_count()
-- Fast estimated counts using pg_class.reltuples

-- Setup: load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Clean up any test data from previous runs
SELECT pdb_cypher('MATCH (n:EstCount316) DETACH DELETE n');

-- Create some test data
SELECT pdb_cypher('CREATE (n:EstCount316 {name: "A"})');
SELECT pdb_cypher('CREATE (n:EstCount316 {name: "B"})');
SELECT pdb_cypher('CREATE (n:EstCount316 {name: "C"})');
SELECT pdb_cypher('MATCH (a:EstCount316 {name: "A"}), (b:EstCount316 {name: "B"}) CREATE (a)-[:LINK316 {w: 1}]->(b)');
SELECT pdb_cypher('MATCH (a:EstCount316 {name: "B"}), (b:EstCount316 {name: "C"}) CREATE (a)-[:LINK316 {w: 2}]->(b)');

-- Force ANALYZE to update pg_class.reltuples
ANALYZE pdb_nodes;
ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;

-- Test 1: pdb_estimate_node_count() counts the three nodes
SELECT pdb_estimate_node_count() AS node_estimate;

-- Test 2: pdb_estimate_edge_count() counts the two edges
SELECT pdb_estimate_edge_count() AS edge_estimate;

-- Test 3: pdb_estimate_node_count with label filter returns exact count
SELECT pdb_estimate_node_count('EstCount316') AS labeled_count;

-- Test 4: pdb_estimate_edge_count with type filter returns exact count
SELECT pdb_estimate_edge_count('LINK316') AS typed_count;

-- Test 5: Non-existent label returns 0
SELECT pdb_estimate_node_count('NonExistentLabel316') AS no_such_label;

-- Test 6: Non-existent edge type returns 0
SELECT pdb_estimate_edge_count('NO_SUCH_TYPE_316') AS no_such_type;

-- Test 7: an explicit NULL label or type filters nothing: the same count as
-- the call without an argument, which reaches the same single definition.
SELECT pdb_estimate_node_count(NULL) = pdb_estimate_node_count() AS null_label_counts_all,
       pdb_estimate_edge_count(NULL) = pdb_estimate_edge_count() AS null_type_counts_all;

-- Test 7b: each name has one definition, so a call without an argument is
-- never ambiguous between overloads.
SELECT p.proname, count(*) AS definitions
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'plexaridb'
   AND p.proname IN ('pdb_estimate_node_count', 'pdb_estimate_edge_count')
 GROUP BY p.proname ORDER BY p.proname;

-- Test 8: Both functions return BIGINT (can handle large counts)
SELECT pg_typeof(pdb_estimate_node_count()) AS node_type,
       pg_typeof(pdb_estimate_edge_count()) AS edge_type;

-- ==============================================================================
-- Distinct count functions
-- ==============================================================================
SELECT pdb_count_distinct_nodes() AS distinct_nodes;
SELECT pdb_count_distinct_edges() AS distinct_edges;
SELECT pdb_count_distinct_property('pdb_nodes'::text, 'name'::text) AS distinct_names;

-- Cleanup
SELECT pdb_cypher('MATCH (n:EstCount316) DETACH DELETE n');
