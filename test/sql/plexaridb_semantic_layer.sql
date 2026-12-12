-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Regression test for the Semantic SQL Layer for large language model (LLM)
-- and retrieval-augmented generation (RAG) integration
-- Tests annotations, relationship discovery, query templates, and context builder.

-- Clean up from prior runs
DELETE FROM pdb_semantic_annotations;
DELETE FROM pdb_semantic_examples;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- ============================================================
-- Setup: Create a small social graph
-- ============================================================
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Company', '{"name": "Acme Corp", "industry": "tech"}'::jsonb);
SELECT pdb_create_node(5, 'Company', '{"name": "Globex", "industry": "finance"}'::jsonb);

SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(1, 4, 'WORKS_AT', '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(2, 5, 'WORKS_AT', '{"role": "analyst"}'::jsonb);
SELECT pdb_create_edge(3, 4, 'WORKS_AT', '{"role": "manager"}'::jsonb);

-- ============================================================
-- Test 1: Semantic annotations (CRUD)
-- ============================================================

-- Add annotations
SELECT pdb_annotate('node_label', 'Person', 'A human individual in the social network');
SELECT pdb_annotate('node_label', 'Company', 'A business organization');
SELECT pdb_annotate('edge_type', 'KNOWS', 'Social connection between two people');
SELECT pdb_annotate('edge_type', 'WORKS_AT', 'Employment relationship');
SELECT pdb_annotate('property', 'Person', 'Age in years', 'age');

-- Retrieve all annotations
SELECT entity_type, entity_name, property_name, description
FROM pdb_get_annotations()
ORDER BY entity_type, entity_name, property_name NULLS FIRST;

-- Retrieve filtered annotations
SELECT entity_type, entity_name, description
FROM pdb_get_annotations('node_label')
ORDER BY entity_name;

-- Update an annotation (upsert)
SELECT pdb_annotate('node_label', 'Person', 'An individual human being in the social graph');

SELECT description FROM pdb_get_annotations('node_label', 'Person');

-- Remove an annotation
SELECT pdb_remove_annotation('property', 'Person', 'age');

SELECT COUNT(*) AS remaining FROM pdb_get_annotations('property', 'Person');

-- ============================================================
-- Test 2: Relationship pattern discovery
-- ============================================================
SELECT source_label, edge_type, target_label, edge_count
FROM pdb_semantic_relationships()
ORDER BY edge_count DESC, source_label, edge_type;

-- ============================================================
-- Test 3: Query template registry
-- ============================================================

-- Add examples
SELECT pdb_semantic_add_example(
    'Find all friends of a person',
    'MATCH (p:Person)-[:KNOWS]->(f:Person) WHERE p.name = "Alice" RETURN f.name',
    'social', 'cypher'
);

SELECT pdb_semantic_add_example(
    'Find where a person works',
    'MATCH (p:Person)-[:WORKS_AT]->(c:Company) WHERE p.name = "Bob" RETURN c.name',
    'social', 'cypher'
);

SELECT pdb_semantic_add_example(
    'Count nodes by label',
    'SELECT node_type, COUNT(*) FROM pdb_nodes GROUP BY node_type',
    'admin', 'sql'
);

-- Retrieve all examples
SELECT category, description, query_lang
FROM pdb_semantic_get_examples()
ORDER BY category, example_id;

-- Retrieve filtered by category
SELECT description, query_lang
FROM pdb_semantic_get_examples('social')
ORDER BY example_id;

-- Retrieve filtered by language
SELECT description, category
FROM pdb_semantic_get_examples(NULL, 'sql')
ORDER BY example_id;

-- Remove an example (remove the last one)
SELECT pdb_semantic_remove_example(
    (SELECT MAX(example_id) FROM pdb_semantic_examples)
);

SELECT COUNT(*) AS example_count FROM pdb_semantic_get_examples();

-- ============================================================
-- Test 4: Semantic context builder
-- ============================================================

-- Basic context (without algorithms list)
SELECT
    (ctx->'graph_summary'->>'node_count')::INT AS node_count,
    (ctx->'graph_summary'->>'edge_count')::INT AS edge_count,
    (ctx->'graph_summary'->>'label_count')::INT AS label_count,
    (ctx->'graph_summary'->>'edge_type_count')::INT AS edge_type_count,
    jsonb_array_length(ctx->'node_labels') AS label_entries,
    jsonb_array_length(ctx->'edge_types') AS edge_type_entries,
    jsonb_array_length(ctx->'relationships') AS relationship_entries,
    jsonb_array_length(ctx->'query_examples') AS example_entries,
    (ctx->'capabilities'->>'algorithm_count')::INT > 0 AS has_algorithms,
    ctx->'algorithms' IS NULL AS algorithms_omitted
FROM pdb_semantic_context() ctx;

-- Check node label details include annotations
SELECT
    elem->>'label' AS label,
    elem->>'description' IS NOT NULL AS has_description,
    jsonb_array_length(elem->'properties') > 0 AS has_properties
FROM pdb_semantic_context() ctx,
     jsonb_array_elements(ctx->'node_labels') elem
ORDER BY elem->>'label';

-- Check edge type details include annotations
SELECT
    elem->>'type' AS edge_type,
    elem->>'description' IS NOT NULL AS has_description
FROM pdb_semantic_context() ctx,
     jsonb_array_elements(ctx->'edge_types') elem
ORDER BY elem->>'type';

-- Check capabilities section
SELECT
    ctx->'capabilities'->'query_languages' ? 'cypher' AS has_cypher,
    ctx->'capabilities'->'query_languages' ? 'sql' AS has_sql,
    ctx->'capabilities'->'query_languages' ? 'pgq' AS has_pgq
FROM pdb_semantic_context() ctx;

-- ============================================================
-- Test 5: Auto-annotate (on empty graph elements)
-- ============================================================

-- Remove annotations first to test auto-generation
DELETE FROM pdb_semantic_annotations;

SELECT entity_type, entity_name, description LIKE '%instances%' AS has_count_info
FROM pdb_semantic_auto_annotate()
ORDER BY entity_type, entity_name;

-- Verify auto annotations are stored
SELECT COUNT(*) > 0 AS has_auto_annotations FROM pdb_semantic_annotations;

-- ============================================================
-- Test 6: Semantic search
-- ============================================================

-- Re-add manual annotations for search
SELECT pdb_annotate('node_label', 'Person', 'A human individual in the social network');
SELECT pdb_annotate('edge_type', 'KNOWS', 'Friendship or social connection');

-- Search by label name
SELECT match_type, match_name, relevance
FROM pdb_semantic_search('person')
ORDER BY match_type, relevance;

-- Search by annotation content
SELECT match_type, match_name, relevance
FROM pdb_semantic_search('social')
ORDER BY match_type, match_name;

-- Search by property name
SELECT match_type, match_name, relevance
FROM pdb_semantic_search('name')
ORDER BY match_type, match_name;

-- ============================================================
-- Cleanup
-- ============================================================
DELETE FROM pdb_semantic_annotations;
DELETE FROM pdb_semantic_examples;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
