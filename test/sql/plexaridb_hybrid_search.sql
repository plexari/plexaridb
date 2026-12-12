-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression test: hybrid search and reranking for retrieval-augmented
-- generation (RAG)
-- Tests: pdb_hybrid_search, pdb_rerank
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Setup: Create nodes with text-rich properties for search
-- ============================================================================
DELETE FROM pdb_edges WHERE graph_id = 1;
DELETE FROM pdb_nodes WHERE graph_id = 1;

SELECT pdb_create_node(4001, 'Document', '{"name": "ML Paper", "title": "Machine Learning Advances", "abstract": "Deep learning neural networks transform natural language processing and computer vision tasks."}'::jsonb);
SELECT pdb_create_node(4002, 'Document', '{"name": "DB Paper", "title": "Graph Database Performance", "abstract": "PostgreSQL extensions enable efficient graph traversal and pattern matching queries."}'::jsonb);
SELECT pdb_create_node(4003, 'Document', '{"name": "Fraud Report", "title": "Fraud Detection Systems", "abstract": "Machine learning algorithms detect anomalous transaction patterns in financial networks."}'::jsonb);
SELECT pdb_create_node(4004, 'Author', '{"name": "Alice Smith", "field": "machine learning"}'::jsonb);
SELECT pdb_create_node(4005, 'Author', '{"name": "Bob Jones", "field": "databases"}'::jsonb);

SELECT pdb_create_edge(4004, 4001, 'AUTHORED', '{}'::jsonb);
SELECT pdb_create_edge(4004, 4003, 'AUTHORED', '{}'::jsonb);
SELECT pdb_create_edge(4005, 4002, 'AUTHORED', '{}'::jsonb);
SELECT pdb_create_edge(4001, 4003, 'CITES', '{}'::jsonb);
SELECT pdb_create_edge(4003, 4002, 'CITES', '{}'::jsonb);

-- ============================================================================
-- Section 1: pdb_hybrid_search
-- ============================================================================

SELECT 'hybrid_search: text search returns results' AS test;
SELECT count(*) > 0 AS has_results
FROM pdb_hybrid_search('machine learning', NULL, 10, 1);

SELECT 'hybrid_search: returns all score columns' AS test;
SELECT round(graph_score::numeric, 4) AS graph_score,
       round(vector_score::numeric, 4) AS vector_score,
       round(text_score::numeric, 4) AS text_score,
       combined_score > 0 AS valid_c
FROM pdb_hybrid_search('machine learning', NULL, 5, 1) ORDER BY combined_score DESC LIMIT 1;

SELECT 'hybrid_search: ML query ranks ML paper high' AS test;
SELECT node_name FROM pdb_hybrid_search('machine learning neural networks', NULL, 1, 1);

SELECT 'hybrid_search: graph query ranks DB paper' AS test;
SELECT node_name FROM pdb_hybrid_search('graph database PostgreSQL', NULL, 1, 1);

SELECT 'hybrid_search: respects k limit' AS test;
SELECT count(*) <= 2 AS limited
FROM pdb_hybrid_search('learning', NULL, 2, 1);

SELECT 'hybrid_search: k is bounded' AS test;
-- k sizes the candidate lists; a k beyond the bound is refused rather than
-- sizing two sorted scans over the whole corpus for one call, and the
-- largest accepted k still answers.
SELECT count(*) <= 10000 AND count(*) > 0 AS largest_k_answers
FROM pdb_hybrid_search('machine learning', NULL, 10000, 1);
DO $$
BEGIN
    PERFORM count(*) FROM pdb_hybrid_search('machine learning', NULL, 10001, 1);
    RAISE NOTICE 'ERROR: k above the bound was accepted';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: k above the bound refused: %', SQLERRM;
END;
$$;
DO $$
BEGIN
    PERFORM count(*) FROM pdb_hybrid_search('machine learning', NULL, 0, 1);
    RAISE NOTICE 'ERROR: k of zero was accepted';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: k of zero refused: %', SQLERRM;
END;
$$;
SELECT 'hybrid_search: returns node metadata' AS test;
SELECT node_id IS NOT NULL AS has_id,
       node_label IS NOT NULL AS has_label
FROM pdb_hybrid_search('fraud', NULL, 1, 1);

-- ---------------------------------------------------------------------------
-- The text signal through a registered full-text index: with an index over
-- the property keys this file's nodes use, the same queries rank the same
-- nodes first (the candidates come from the index's GIN instead of a
-- tsvector built for every row), and a query that matches nothing returns
-- nothing.
-- ---------------------------------------------------------------------------
SET client_min_messages = warning;
SELECT pdb_fulltext_create_index('nodes', 'hybrid_fixture', ARRAY['name', 'title', 'abstract', 'field']);
RESET client_min_messages;
SELECT 'hybrid_search: indexed text ranks the same paper first' AS test;
SELECT node_name FROM pdb_hybrid_search('machine learning neural networks', NULL, 1, 1);
SELECT node_name FROM pdb_hybrid_search('graph database PostgreSQL', NULL, 1, 1);
SELECT count(*) AS nothing_matches FROM pdb_hybrid_search('zyxwvut', NULL, 5, 1);
SELECT 'hybrid_search: the graph score is the candidate''s degree over the largest' AS test;
SELECT node_name, graph_score FROM pdb_hybrid_search('machine learning', NULL, 10, 1) ORDER BY graph_score DESC, node_name LIMIT 2;
SET client_min_messages = warning;
SELECT pdb_fulltext_drop_index('hybrid_fixture');
RESET client_min_messages;

-- ---------------------------------------------------------------------------
-- The vector signal, through the array column and then through pgvector's
-- column.  pgvector is installed in public, outside the functions' search
-- path (SET search_path = plexaridb, pg_catalog, pg_temp): the candidate
-- statement has to name the type and the distance operator through
-- pgvector's schema, and this section fails ("operator does not exist:
-- public.vector <=> public.vector") when it does not.  The calls pass a
-- real query vector, since a NULL vector would never reach that
-- statement.  Three-dimensional embeddings: the fraud report is nearest
-- the query, the ML paper next.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (4001, ARRAY[0.9, 0.1, 0.0]::REAL[]),
    (4002, ARRAY[0.0, 0.0, 1.0]::REAL[]),
    (4003, ARRAY[1.0, 0.0, 0.0]::REAL[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT 'hybrid_search: vector candidates from the array column' AS test;
SELECT node_name FROM pdb_hybrid_search(NULL, ARRAY[1.0, 0.0, 0.0]::REAL[], 2, 1);
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
SELECT pdb_vector_setup(3) IS NOT NULL AS pgvector_column_added;
RESET client_min_messages;
SELECT pdb_pgvector_schema() <> 'plexaridb' AS pgvector_outside_the_functions_search_path;
SELECT 'hybrid_search: vector candidates from pgvector''s column, pgvector in public' AS test;
SELECT node_name FROM pdb_hybrid_search(NULL, ARRAY[1.0, 0.0, 0.0]::REAL[], 2, 1);
SELECT node_name FROM pdb_hybrid_search('fraud', ARRAY[1.0, 0.0, 0.0]::REAL[], 1, 1);
-- Cleanup: drop the pgvector column and its sync trigger, and this
-- file's embeddings.
DROP TRIGGER IF EXISTS trg_pdb_vector_sync ON pdb_node_embeddings;
ALTER TABLE pdb_node_embeddings DROP COLUMN IF EXISTS pgvector_embedding;
DELETE FROM pdb_node_embeddings WHERE nid IN (4001, 4002, 4003);

-- ============================================================================
-- Section 2: pdb_rerank
-- ============================================================================

SELECT 'rerank: rrf method adds rerank_score' AS test;
SELECT (result->0) ? 'rerank_score' AS has_score
FROM (
    SELECT pdb_rerank(
        '[{"node_id":1,"label":"A","score":0.9},{"node_id":2,"label":"B","score":0.5}]'::jsonb,
        'test query',
        'rrf'
    ) AS result
) t;

SELECT 'rerank: rrf preserves all items' AS test;
SELECT jsonb_array_length(result) = 3 AS all_preserved
FROM (
    SELECT pdb_rerank(
        '[{"node_id":1,"score":0.9},{"node_id":2,"score":0.5},{"node_id":3,"score":0.1}]'::jsonb,
        'test',
        'rrf'
    ) AS result
) t;

SELECT 'rerank: diversity method works' AS test;
SELECT jsonb_array_length(result) = 2 AS has_results
FROM (
    SELECT pdb_rerank(
        '[{"node_id":1,"node_label":"A","score":0.9},{"node_id":2,"node_label":"B","score":0.5}]'::jsonb,
        'test',
        'diversity'
    ) AS result
) t;

SELECT 'rerank: empty array returns empty' AS test;
SELECT jsonb_array_length(pdb_rerank('[]'::jsonb, 'test', 'rrf')) = 0 AS empty;

SELECT 'rerank: unknown method raises error' AS test;
DO $$
BEGIN
    PERFORM pdb_rerank('[{"a":1}]'::jsonb, 'q', 'nonexistent');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught expected error';
END;
$$;

