-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB ANN Search API Tests
-- Tests explicit ANN search functions, masked similarity, configuration, and status
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
-- Load pgvector explicitly so pdb_ann_status()->'pgvector_installed'
-- is 't' whatever ran before.
-- pgvector in public, outside the extension functions' search path:
-- the suite proves every pgvector-dependent function names the type,
-- operators and operator classes through pgvector's schema.
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create test graph with vector embeddings
-- ==============================================================================
DELETE FROM pdb_edges WHERE from_node >= 960000;
DELETE FROM pdb_nodes WHERE node_id >= 960000;

INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES
    (960001, 'Person', '{"name":"Alice"}'::jsonb, ARRAY['Person']),
    (960002, 'Person', '{"name":"Bob"}'::jsonb, ARRAY['Person']),
    (960003, 'Article', '{"name":"Doc1","category":"science"}'::jsonb, ARRAY['Article']),
    (960004, 'Article', '{"name":"Doc2","category":"tech"}'::jsonb, ARRAY['Article']),
    (960005, 'Article', '{"name":"Doc3","category":"science"}'::jsonb, ARRAY['Article']);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (960001, ARRAY[1.0, 0.0, 0.0, 0.0]::real[]),
    (960002, ARRAY[0.0, 1.0, 0.0, 0.0]::real[]),
    (960003, ARRAY[0.707, 0.707, 0.0, 0.0]::real[]),
    (960004, ARRAY[0.0, 0.0, 1.0, 0.0]::real[]),
    (960005, ARRAY[0.5, 0.5, 0.5, 0.5]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- ==============================================================================
-- Test 1: pdb_ann_search - basic cosine search (brute-force without pgvector)
-- ==============================================================================
SELECT 'Test 1: ANN search cosine' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[], 3, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 2: pdb_ann_search - euclidean metric
-- ==============================================================================
SELECT 'Test 2: ANN search euclidean' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[], 3, 'euclidean')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 3: pdb_ann_search - with force_exact option
-- ==============================================================================
SELECT 'Test 3: ANN force exact' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[], 2, 'cosine',
    '{"force_exact": true}'::jsonb)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 4: pdb_ann_search_cypher - JSONB wrapper
-- ==============================================================================
SELECT 'Test 4: ANN search Cypher JSONB' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search_cypher('[0.9, 0.1, 0.0, 0.0]'::jsonb, 3, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 5: CALL/YIELD pdb.ann_search_cypher from Cypher
-- ==============================================================================
SELECT 'Test 5: CALL ann_search_cypher' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.ann_search_cypher([0.9, 0.1, 0.0, 0.0], 2, ''cosine'') YIELD node_id, similarity RETURN node_id AS nid, similarity AS sim ORDER BY sim DESC'
);

-- ==============================================================================
-- Test 6: pdb_vector_similarity_masked - full vectors (no mask = SIMD path)
-- ==============================================================================
SELECT 'Test 6: Masked similarity no mask' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[],
    ARRAY[0.707, 0.707, 0.0, 0.0]::REAL[],
    NULL,
    'cosine'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 7: pdb_vector_similarity_masked - only first 2 dimensions
-- cosine([1.0, 0.0], [1.0, 0.0]) = 1.0 (ignoring dims 3,4)
-- ==============================================================================
SELECT 'Test 7: Masked similarity dims 1,2' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[1.0, 0.0, 0.5, 0.5]::REAL[],
    ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[],
    ARRAY[1, 2],
    'cosine'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 8: pdb_vector_similarity_masked - euclidean metric
-- euclidean([1.0, 0.0], [0.0, 0.0]) = 1.0 (ignoring dims 3,4)
-- ==============================================================================
SELECT 'Test 8: Masked euclidean dims 1,2' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[1.0, 0.0, 5.0, 5.0]::REAL[],
    ARRAY[0.0, 0.0, 0.0, 0.0]::REAL[],
    ARRAY[1, 2],
    'euclidean'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 9: pdb_vector_similarity_masked - null input returns null
-- ==============================================================================
SELECT 'Test 9: Masked similarity null' as test_description;
SELECT pdb_vector_similarity_masked(
    NULL::REAL[],
    ARRAY[1.0, 0.0]::REAL[],
    ARRAY[1],
    'cosine'
) as similarity;

-- ==============================================================================
-- Test 10: pdb_ann_search_masked - search with dimension mask
-- ==============================================================================
SELECT 'Test 10: Masked ANN search' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search_masked(
    ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[],
    3,
    ARRAY[1, 2],
    'cosine'
)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 11: pdb_ann_search_masked - no mask delegates to optimized path
-- ==============================================================================
SELECT 'Test 11: Masked ANN no mask' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search_masked(
    ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[],
    2,
    NULL,
    'cosine'
)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 12: pdb_ann_status - diagnostic
-- ==============================================================================
SELECT 'Test 12: ANN status' as test_description;
SELECT pgvector_installed, pgvector_column_exists, hnsw_index_exists,
       ivfflat_index_exists, search_method
FROM pdb_ann_status();

-- ==============================================================================
-- Test 13: pdb_ann_configure - set ef_search
-- ==============================================================================
SELECT 'Test 13: ANN configure ef_search' as test_description;
SELECT pdb_ann_configure(p_ef_search := 100) AS config_result;

-- ==============================================================================
-- Test 14: pdb_ann_configure - invalid ef_search should error
-- ==============================================================================
SELECT 'Test 14: ANN configure invalid' as test_description;
DO $$
BEGIN
    PERFORM pdb_ann_configure(p_ef_search := 99999);
    RAISE NOTICE 'ERROR: should have raised exception';
EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%ef_search must be between%' THEN
        RAISE NOTICE 'OK: invalid ef_search rejected';
    ELSE
        RAISE NOTICE 'UNEXPECTED: %', SQLERRM;
    END IF;
END $$;

-- ==============================================================================
-- Test 15: pdb_ann_search with k=1
-- ==============================================================================
SELECT 'Test 15: ANN search k=1' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[], 1, 'cosine');

-- ==============================================================================
-- Test 16: pdb_vector_similarity_masked - only 3rd and 4th dimensions
-- cosine([1.0, 0.0], [0.707, 0.707]) ≈ 0.7071
-- ==============================================================================
SELECT 'Test 16: Masked similarity dims 3,4' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[0.0, 0.0, 1.0, 0.0]::REAL[],
    ARRAY[0.0, 0.0, 0.707, 0.707]::REAL[],
    ARRAY[3, 4],
    'cosine'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 17: pdb_ann_search_masked - euclidean with mask
-- ==============================================================================
SELECT 'Test 17: Masked ANN euclidean' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search_masked(
    ARRAY[0.0, 0.0, 1.0, 0.0]::REAL[],
    3,
    ARRAY[3, 4],
    'euclidean'
)
ORDER BY similarity ASC;

-- ==============================================================================
-- Test 18: pdb_ann_configure - set probes
-- ==============================================================================
SELECT 'Test 18: ANN configure probes' as test_description;
-- The value the setting had before the call is pgvector's own default,
-- which is not the same in every pgvector version.  It is read from the
-- server here and compared with what the function reports, not written
-- down as a literal.
SELECT current_setting('ivfflat.probes', true) AS probes_before \gset
SELECT r - 'previous_probes' AS config_result,
       r->>'previous_probes' = :'probes_before' AS previous_is_the_setting_before
FROM (SELECT pdb_ann_configure(p_probes := 10) AS r) AS c;

-- ==============================================================================
-- Test 19: pdb_ann_search - default metric (cosine when NULL)
-- ==============================================================================
SELECT 'Test 19: ANN search default metric' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[], 2)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 20: pdb_ann_configure - both ef_search and probes
-- ==============================================================================
SELECT 'Test 20: ANN configure both' as test_description;
SELECT pdb_ann_configure(p_ef_search := 200, p_probes := 5) AS config_result;

-- ==============================================================================
-- Test 21: a node's embedding lives in pdb_node_embeddings
-- A write there is what a search reads, and an upsert replaces it without
-- touching the node row.  pdb_nodes.vector_embedding refuses a value, an
-- embedding with no node is refused, and a node's delete takes its
-- embedding with it.
-- ==============================================================================
SELECT 'Test 21: embedding round trip' as test_description;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (960101, 'AnnApiRoundTrip', '{"name":"rt"}'::jsonb, ARRAY['AnnApiRoundTrip']);
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (960101, ARRAY[0.1, 0.2, 0.3, 0.9]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search(ARRAY[0.1, 0.2, 0.3, 0.9]::REAL[], 1, 'cosine');

SELECT updated_at AS rt_updated_at FROM pdb_nodes WHERE node_id = 960101 \gset
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (960101, ARRAY[0.9, 0.3, 0.2, 0.1]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search(ARRAY[0.9, 0.3, 0.2, 0.1]::REAL[], 1, 'cosine');
SELECT updated_at = :'rt_updated_at' AS node_row_untouched
FROM pdb_nodes WHERE node_id = 960101;

-- pdb_nodes.vector_embedding refuses a value, on UPDATE and on INSERT, and
-- takes NULL.
UPDATE pdb_nodes SET vector_embedding = ARRAY[1, 0, 0, 0]::real[] WHERE node_id = 960101;
INSERT INTO pdb_nodes (node_id, node_type, properties, vector_embedding)
VALUES (960102, 'AnnApiRoundTrip', '{}'::jsonb, ARRAY[1, 0, 0, 0]::real[]);
UPDATE pdb_nodes SET vector_embedding = NULL WHERE node_id = 960101;

-- An embedding for a node that does not exist is refused.
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (960199, ARRAY[1, 0, 0, 0]::real[]);

-- Deleting the node deletes its embedding, and the search stops finding it.
DELETE FROM pdb_nodes WHERE node_id = 960101;
SELECT count(*) AS embeddings_left FROM pdb_node_embeddings WHERE nid = 960101;
SELECT count(*) AS still_found
FROM pdb_ann_search(ARRAY[0.9, 0.3, 0.2, 0.1]::REAL[], 10, 'cosine')
WHERE node_id = 960101;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_nodes WHERE node_id >= 960000;
SELECT 'plexaridb_ann_search_api tests completed' as status;
