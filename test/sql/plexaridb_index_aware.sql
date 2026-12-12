-- Copyright (c) The PlexariDB Authors
-- index-name-check: allow idx_pdb_nodes_label_idxtest
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Index-aware query generation (plexaridb.optimizer_index_aware): for an
-- Expand whose relationship the query never reads, the generated SQL
-- leaves out the edge id, so an index can answer it alone (the
-- "index-only" form).  The setting changes the SQL, never the rows;
-- Section 8 runs Section 3's pattern with it off.  Then the label-index
-- helpers, which refuse,
-- and the index advice and ANALYZE helpers.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: the setting exists and can be switched
-- ============================================================================
SHOW plexaridb.optimizer_index_aware;
SET plexaridb.optimizer_index_aware = off;
SHOW plexaridb.optimizer_index_aware;
SET plexaridb.optimizer_index_aware = on;

-- ============================================================================
-- Section 2: Setup test data (direct creation for precise control)
-- ============================================================================
SELECT pdb_create_node(39901, 'IdxTest', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(39902, 'IdxTest', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(39903, 'IdxTest', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(39904, 'IdxCo', '{"name": "Acme"}'::jsonb);
SELECT pdb_create_edge(39901, 39902, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(39901, 39903, 'KNOWS', '{"since": 2018}'::jsonb);
SELECT pdb_create_edge(39902, 39904, 'WORKS_AT', '{}'::jsonb);

-- ============================================================================
-- Section 3: Anonymous edge, which takes the index-only form
-- ============================================================================
SELECT pdb_cypher('MATCH (a:IdxTest {name: ''Alice''})-->(b:IdxTest) RETURN b.name ORDER BY b.name');

-- ============================================================================
-- Section 4: Named edge, read by the query, so no index-only form
-- ============================================================================
SELECT pdb_cypher('MATCH (a:IdxTest {name: ''Alice''})-[r:KNOWS]->(b:IdxTest) RETURN b.name, type(r) ORDER BY b.name');

-- ============================================================================
-- Section 5: Anonymous typed edge
-- ============================================================================
SELECT pdb_cypher('MATCH (a:IdxTest {name: ''Alice''})-[:KNOWS]->(b:IdxTest) RETURN b.name ORDER BY b.name');

-- ============================================================================
-- Section 6: Multi-hop anonymous
-- ============================================================================
SELECT pdb_cypher('MATCH (a:IdxTest {name: ''Alice''})-->()-->(c:IdxCo) RETURN c.name');

-- ============================================================================
-- Section 7: A path variable reads the edge, so no index-only form
-- ============================================================================
SELECT pdb_cypher('MATCH p = (a:IdxTest {name: ''Alice''})-->(b:IdxTest) RETURN length(p), b.name ORDER BY b.name');

-- ============================================================================
-- Section 8: with the setting off, the same results as Section 3
-- ============================================================================
SET plexaridb.optimizer_index_aware = off;
SELECT pdb_cypher('MATCH (a:IdxTest {name: ''Alice''})-->(b:IdxTest) RETURN b.name ORDER BY b.name');
SET plexaridb.optimizer_index_aware = on;

-- ============================================================================
-- Section 9: Label index management -- refused:
-- pdb_nodes is served by the graph store, and a label lookup is served by
-- pdb_nodes_labels from the store's list of nodes by label.  Nothing is
-- created; the drop finds nothing.
-- ============================================================================
SELECT pdb_create_label_index('IdxTest');
SELECT count(*) AS idx_exists FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_label_idxtest';
SELECT pdb_drop_label_index('IdxTest');
SELECT count(*) AS idx_gone FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_label_idxtest';

-- ============================================================================
-- Section 10: Suggest indexes
-- ============================================================================
SELECT label, node_count, has_index FROM pdb_suggest_indexes() ORDER BY label;

-- ============================================================================
-- Section 11: Ensure analyzed
-- ============================================================================
SELECT pdb_ensure_analyzed(0) AS forced_analyze;
SELECT pdb_ensure_analyzed(999999) AS fresh_analyze;

-- ==============================================================================
-- Index listing/definition functions
-- ==============================================================================
SELECT index_name, table_name FROM pdb_list_indexes() WHERE table_name = 'pdb_nodes' ORDER BY 1;
SELECT index_name, table_name FROM pdb_list_graph_indexes() ORDER BY 1;

-- ==============================================================================
-- Typed index management
-- ==============================================================================
SELECT index_name, index_type FROM pdb_index_catalog() WHERE table_name = 'pdb_nodes' ORDER BY 1;

-- index coverage and missing index suggestions
SELECT pdb_missing_indexes()->'has_gin_on_nodes' AS has_gin_on_nodes,
       jsonb_array_length(pdb_missing_indexes()->'suggestions') AS missing_suggestions;
SELECT pdb_suggest_index('MATCH (n:IdxTest) RETURN n'::text)->'labels' AS labels,
       pdb_suggest_index('MATCH (n:IdxTest) RETURN n'::text)->'suggestion_count' AS suggestion_count;

-- index usage and suggestions
SELECT index_name FROM pdb_index_usage() WHERE table_name = 'pdb_nodes' ORDER BY 1;
-- Which indexes are unused depends on the statistics collector; each row
-- the function returns carries a recommendation.
SELECT count(*) = count(recommendation) AS every_row_recommends FROM pdb_unused_indexes();
SELECT suggestion, reason FROM pdb_index_suggestions();

-- index suggest and unused
SELECT count(*) AS suggested_labels FROM pdb_suggest_indexes();

-- index priorities (pdb_index_priorities is a table)
SELECT count(*) AS priorities FROM pdb_index_priorities;

-- index recommend / selectivity
SELECT count(*) AS recommendations FROM pdb_index_recommend('pdb_nodes'::text);

-- Cleanup
DELETE FROM pdb_edges WHERE from_node BETWEEN 39901 AND 39910 OR to_node BETWEEN 39901 AND 39910;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 39901 AND 39910;
