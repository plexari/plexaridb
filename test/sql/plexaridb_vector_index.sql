-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Vector Index Tests
-- Tests vector indexes via pgvector integration.  An index is built on
-- pdb_node_embeddings, which carries no labels or properties, so a scoped
-- index is refused; a scoped search filters through pdb_nodes instead.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Enable pgvector and create test data with embeddings
-- ==============================================================================
-- pgvector goes to public, its usual home, and OUTSIDE the functions'
-- search path (SET search_path = plexaridb, pg_catalog, pg_temp): every
-- setup, index and search below has to name the type, the operators and
-- the operator classes through pgvector's schema.  The regress database's
-- own search_path starts with plexaridb, so without the SCHEMA clause
-- pgvector would land there, and a function that failed to name
-- pgvector's schema would still pass here while failing with "type vector
-- does not exist" in a database that keeps pgvector in public.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
RESET client_min_messages;

-- pgvector is loaded and PlexariDB sees it.  This file exercises pgvector
-- itself (HNSW index creation, a vector(N) column, the <=>, <-> and <#>
-- distance operators in pdb_create_vector_index), so a server without
-- pgvector fails here at once rather than at the first call that needs it.
SELECT pdb_has_pgvector() AS pgvector_loaded;
-- The test checks that pgvector is present, not which version it is: the
-- behaviour this file covers (HNSW creation, vector(N) columns, the <=>,
-- <-> and <#> operators) is the same across pgvector releases, and a
-- pinned version would fail whenever the installed pgvector is upgraded.
-- A test that needs a minimum version asserts that minimum and says which
-- behaviour needs it.
SELECT count(*) = 1 AS vector_extension_present
FROM pg_extension WHERE extname = 'vector';
SELECT pdb_pgvector_schema() AS pgvector_schema,
       pdb_pgvector_schema() <> 'plexaridb' AS pgvector_outside_the_functions_search_path;

DELETE FROM pdb_vector_indexes;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Add the pgvector column, of three dimensions.  pdb_vector_setup raises
-- if pgvector is not installed.
SELECT pdb_vector_setup(3);

-- Create nodes with different labels and properties
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "dept": "eng"}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "dept": "eng"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "dept": "sales"}'::jsonb);
SELECT pdb_create_node(4, 'Article', '{"title": "AI", "category": "science"}'::jsonb);
SELECT pdb_create_node(5, 'Article', '{"title": "Sports", "category": "sports"}'::jsonb);
SELECT pdb_create_node(6, 'Article', '{"title": "ML", "category": "science"}'::jsonb);
SELECT pdb_create_node(7, 'Product', '{"name": "Widget"}'::jsonb);

-- Assign vector embeddings (3D for simplicity)
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (1, ARRAY[1.0, 0.0, 0.0]::REAL[]),
    (2, ARRAY[0.9, 0.1, 0.0]::REAL[]),
    (3, ARRAY[0.0, 1.0, 0.0]::REAL[]),
    (4, ARRAY[0.0, 0.0, 1.0]::REAL[]),
    (5, ARRAY[0.1, 0.9, 0.0]::REAL[]),
    (6, ARRAY[0.0, 0.1, 0.9]::REAL[]),
    (7, ARRAY[0.5, 0.5, 0.0]::REAL[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- The sync trigger, with pgvector outside its search path: an insert is
-- mirrored into the pgvector column by the catalog's assignment cast,
-- an update to a wrong dimension leaves the mirror NULL (the cast
-- raises, the trigger catches), the corrected update is mirrored again.
SELECT nid, pgvector_embedding::text AS mirrored
FROM pdb_node_embeddings WHERE nid IN (1, 3) ORDER BY nid;
UPDATE pdb_node_embeddings SET embedding = ARRAY[0.5, 0.5]::REAL[] WHERE nid = 7;
SELECT pgvector_embedding IS NULL AS wrong_dimension_left_null
FROM pdb_node_embeddings WHERE nid = 7;
UPDATE pdb_node_embeddings SET embedding = ARRAY[0.5, 0.5, 0.0]::REAL[] WHERE nid = 7;
SELECT pgvector_embedding::text AS mirrored_again
FROM pdb_node_embeddings WHERE nid = 7;

-- ==============================================================================
-- Test 1: An index scoped to labels is refused
-- ==============================================================================
SELECT 'Test 1: Label-scoped index refused' as test;
SELECT pdb_create_vector_index('person_idx', ARRAY['Person'], NULL, 3, 'cosine', 'hnsw');

-- ==============================================================================
-- Test 2: An index scoped to properties is refused
-- ==============================================================================
SELECT 'Test 2: Property-scoped index refused' as test;
SELECT pdb_create_vector_index('eng_idx', NULL, '{"dept":"eng"}'::jsonb, 3, 'cosine', 'hnsw');

-- ==============================================================================
-- Test 3: A refused index leaves no metadata and no index behind
-- ==============================================================================
SELECT 'Test 3: Refusal leaves nothing behind' as test;
SELECT count(*) AS refused_in_metadata
FROM pdb_vector_indexes WHERE index_name IN ('person_idx', 'eng_idx');
SELECT to_regclass('person_idx') IS NULL AND to_regclass('eng_idx') IS NULL AS no_pg_index;

-- ==============================================================================
-- Test 4: Create index with no scope (all nodes)
-- ==============================================================================
SELECT 'Test 4: Create unscoped index' as test;
SELECT pdb_create_vector_index('all_idx', NULL, NULL, 3, 'euclidean', 'hnsw');

-- ==============================================================================
-- Test 5: A second unscoped index, cosine, on the same column
-- ==============================================================================
SELECT 'Test 5: Create unscoped cosine index' as test;
SELECT pdb_create_vector_index('cos_idx', NULL, NULL, 3, 'cosine', 'hnsw');

-- ==============================================================================
-- Test 6: List all vector indexes
-- ==============================================================================
SELECT 'Test 6: List vector indexes' as test;
SELECT index_name, labels, property_filters, dims, metric, index_type, pg_index_exists
FROM pdb_list_vector_indexes()
ORDER BY index_name;
-- indexed_rows counts the rows an index holds (the embeddings with a pgvector
-- copy), not the graph's nodes: a node without an embedding is not counted.
SELECT pdb_create_node(8, 'Product', '{"name": "Unembedded"}'::jsonb);
SELECT index_name, indexed_rows,
       (SELECT count(*) FROM pdb_nodes) AS nodes
FROM pdb_list_vector_indexes()
ORDER BY index_name;
DELETE FROM pdb_nodes WHERE node_id = 8;

-- ==============================================================================
-- Test 7: Scoped vector search - Person nodes only
-- ==============================================================================
SELECT 'Test 7: Scoped search - Person only' as test;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_vector_search_scoped(ARRAY[1.0, 0.0, 0.0]::REAL[], 3, ARRAY['Person'], NULL, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 8: Scoped vector search - Article nodes only
-- ==============================================================================
SELECT 'Test 8: Scoped search - Article only' as test;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_vector_search_scoped(ARRAY[0.0, 0.0, 1.0]::REAL[], 3, ARRAY['Article'], NULL, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 9: Scoped search - science articles only
-- ==============================================================================
SELECT 'Test 9: Scoped search - science articles' as test;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_vector_search_scoped(ARRAY[0.0, 0.0, 1.0]::REAL[], 10, ARRAY['Article'], '{"category":"science"}'::jsonb, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 10: Scoped search - engineering dept only (property-only scope)
-- ==============================================================================
SELECT 'Test 10: Scoped search - eng dept' as test;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_vector_search_scoped(ARRAY[1.0, 0.0, 0.0]::REAL[], 10, NULL, '{"dept":"eng"}'::jsonb, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 11: Scoped search with no scope (all nodes) - euclidean metric
-- ==============================================================================
SELECT 'Test 11: Scoped search - all nodes, euclidean' as test;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_vector_search_scoped(ARRAY[1.0, 0.0, 0.0]::REAL[], 3, NULL, NULL, 'euclidean')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 12: Drop a vector index
-- ==============================================================================
SELECT 'Test 12: Drop vector index' as test;
SELECT pdb_drop_vector_index('cos_idx');

-- Verify it's gone from metadata and from the catalog
SELECT count(*) as remaining FROM pdb_vector_indexes WHERE index_name = 'cos_idx';
SELECT to_regclass('cos_idx') IS NULL AS pg_index_gone;

-- ==============================================================================
-- Test 13: Duplicate index name error
-- ==============================================================================
SELECT 'Test 13: Duplicate index name error' as test;
DO $$
BEGIN
    PERFORM pdb_create_vector_index('all_idx', NULL, NULL, 3, 'euclidean', 'hnsw');
    RAISE EXCEPTION 'Should have raised error for duplicate';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Correctly rejected duplicate: %', SQLERRM;
END;
$$;

-- ==============================================================================
-- Test 14: Drop non-existent index error
-- ==============================================================================
SELECT 'Test 14: Drop non-existent error' as test;
DO $$
BEGIN
    PERFORM pdb_drop_vector_index('nonexistent_idx');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Correctly rejected drop: %', SQLERRM;
END;
$$;

-- ==============================================================================
-- Test 15: Invalid index name error
-- ==============================================================================
SELECT 'Test 15: Invalid index name error' as test;
DO $$
BEGIN
    PERFORM pdb_create_vector_index('bad name!', NULL, NULL, 3);
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Correctly rejected invalid name: %', SQLERRM;
END;
$$;

-- ==============================================================================
-- Test 16: IVFFlat index type
-- ==============================================================================
SELECT 'Test 16: IVFFlat index' as test;
SELECT pdb_create_vector_index('ivf_idx', NULL, NULL, 3, 'cosine', 'ivfflat');

-- Verify it's in the list
SELECT index_name, index_type FROM pdb_list_vector_indexes() WHERE index_name = 'ivf_idx';

-- ==============================================================================
-- Test 17: pdb_vector_index_info reports the column and the HNSW index
-- ==============================================================================
SELECT 'Test 17: pdb_vector_index_info' as test;
-- the column pdb_vector_setup added, and no column-wide index yet
SELECT index_exists, pgvector_installed, pgvector_column_exists FROM pdb_vector_index_info();
SELECT pdb_vector_index_create(3, 'cosine', 'hnsw');
SELECT index_exists, index_type, ops_class, pgvector_column_exists,
       indexed_rows = (SELECT count(*) FROM pdb_node_embeddings e JOIN pdb_nodes n ON n.node_id = e.nid
                        WHERE e.pgvector_embedding IS NOT NULL) AS counts_the_mirrored_rows
FROM pdb_vector_index_info();
SELECT pdb_vector_index_drop();
SELECT index_exists FROM pdb_vector_index_info();

-- ==============================================================================
-- Cleanup
-- ==============================================================================
-- Drop all test indexes
SELECT pdb_drop_vector_index(index_name) FROM pdb_vector_indexes;

DELETE FROM pdb_vector_indexes;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Drop the pgvector column and its sync trigger, leaving the table as the
-- extension creates it
DROP TRIGGER IF EXISTS trg_pdb_vector_sync ON pdb_node_embeddings;
ALTER TABLE pdb_node_embeddings DROP COLUMN IF EXISTS pgvector_embedding;

SELECT count(*) AS partitions FROM pdb_vector_partitions();
SELECT pdb_vector_scale_info() IS NOT NULL AS scale_info_ok;

SELECT 'plexaridb_vector_index tests completed' as status;
