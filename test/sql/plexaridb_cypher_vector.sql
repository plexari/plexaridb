-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher vector and similarity functions, and the pgvector integration.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
-- The test loads pgvector itself, so the pgvector-detection check below
-- has the same answer wherever the test runs.  If pgvector is not
-- installed on the server, this CREATE fails and so does that check.
-- pgvector goes in public, outside the extension functions' search path:
-- the suite shows that every function that depends on pgvector names the
-- type, operators and operator classes through pgvector's schema.
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
RESET client_min_messages;

-- ==============================================================================
-- Setup: a test graph with vector embeddings
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Item', '{"name": "A"}'::jsonb);
SELECT pdb_create_node(2, 'Item', '{"name": "B"}'::jsonb);
SELECT pdb_create_node(3, 'Item', '{"name": "C"}'::jsonb);
SELECT pdb_create_node(100, 'Sentinel', '{"name": "S"}'::jsonb);

-- Assign vector embeddings
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (1, ARRAY[1.0, 0.0, 0.0]::REAL[]),
    (2, ARRAY[0.0, 1.0, 0.0]::REAL[]),
    (3, ARRAY[0.707, 0.707, 0.0]::REAL[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- ==============================================================================
-- Test: cosineSimilarity - orthogonal vectors
-- ==============================================================================
SELECT 'Test: cosine orthogonal' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN cosineSimilarity([1.0, 0.0, 0.0], [0.0, 1.0, 0.0]) AS sim'
);

-- ==============================================================================
-- Test: cosineSimilarity - identical vectors
-- ==============================================================================
SELECT 'Test: cosine identical' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN cosineSimilarity([1.0, 2.0, 3.0], [1.0, 2.0, 3.0]) AS sim'
);

-- ==============================================================================
-- Test: cosineSimilarity - opposite vectors
-- ==============================================================================
SELECT 'Test: cosine opposite' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN cosineSimilarity([1.0, 0.0], [-1.0, 0.0]) AS sim'
);

-- ==============================================================================
-- Test: euclideanDistance - known distance
-- ==============================================================================
SELECT 'Test: euclidean distance' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN euclideanDistance([0.0, 0.0], [3.0, 4.0]) AS dist'
);

-- ==============================================================================
-- Test: dotProduct
-- ==============================================================================
SELECT 'Test: dot product' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN dotProduct([1.0, 2.0, 3.0], [4.0, 5.0, 6.0]) AS dp'
);

-- ==============================================================================
-- Test: l2Norm
-- ==============================================================================
SELECT 'Test: L2 norm' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN l2Norm([3.0, 4.0]) AS norm'
);

-- ==============================================================================
-- Test: SQL vector_search function
-- ==============================================================================
SELECT 'Test: SQL vector_search' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_vector_search(ARRAY[0.9, 0.1, 0.0]::REAL[], 3, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test: SQL vector_similarity function
-- ==============================================================================
SELECT 'Test: SQL vector_similarity' as test_description;
SELECT round(pdb_vector_similarity(
    ARRAY[1.0, 0.0, 0.0]::REAL[],
    ARRAY[0.707, 0.707, 0.0]::REAL[],
    'cosine'
)::numeric, 4) as similarity;

-- The JSONB wrapper answers as the REAL[] function, for each metric
SELECT 'Test: SQL vector_similarity_cypher' as test_description;
SELECT m AS metric,
       (SELECT similarity FROM pdb_vector_similarity_cypher('[1.0, 0.0, 0.0]'::jsonb, '[0.707, 0.707, 0.0]'::jsonb, m))
         = pdb_vector_similarity(ARRAY[1.0, 0.0, 0.0]::REAL[], ARRAY[0.707, 0.707, 0.0]::REAL[], m) AS same_as_real_array
FROM unnest(ARRAY['cosine', 'euclidean']) m;

-- ==============================================================================
-- Test: CALL/YIELD vector_search_cypher (JSONB wrapper)
-- ==============================================================================
SELECT 'Test: CALL vector search' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.vector_search_cypher([0.9, 0.1, 0.0], 2, ''cosine'') YIELD node_id, similarity RETURN node_id AS nid, similarity AS sim ORDER BY sim DESC'
);

-- ==============================================================================
-- Test: pgvector detection
-- ==============================================================================
SELECT 'Test: pgvector detection' as test_description;
SELECT pdb_has_pgvector() as has_pgvector;

-- ====================================================================
-- Vector DDL Statements
-- The vector DDL (data definition) functions exist in the catalog.
-- ====================================================================

-- pdb_vector_ddl_parse exists
SELECT count(*) >= 1 AS ddl_parse_exists FROM pg_proc WHERE proname = 'pdb_vector_ddl_parse';

-- pdb_vector_ddl_create_index exists
SELECT count(*) >= 1 AS ddl_create_idx_exists FROM pg_proc WHERE proname = 'pdb_vector_ddl_create_index';

-- pdb_vector_ddl_drop_index exists
SELECT count(*) >= 1 AS ddl_drop_idx_exists FROM pg_proc WHERE proname = 'pdb_vector_ddl_drop_index';

-- pdb_vector_ddl_show_indexes exists
SELECT count(*) >= 1 AS ddl_show_idx_exists FROM pg_proc WHERE proname = 'pdb_vector_ddl_show_indexes';

-- pdb_vector_ddl_execute exists
SELECT count(*) >= 1 AS ddl_execute_exists FROM pg_proc WHERE proname = 'pdb_vector_ddl_execute';

-- ==============================================================================
-- A similarity filter on an expanded node
--
-- The similarity predicate stays in the Filter whether every node, half
-- of them or every node again holds an embedding: it reads the node's
-- property, so the plan never marks the Expand [skip-dst-props] (which
-- would leave the destination's properties unread).
--
-- Setup: the section deletes every node and edge in its database and
-- restarts the id sequences, then creates 4 V563 nodes with 4-dimensional
-- embeddings and KNOWS edges from 501 to 502/503/504.  Each node holds the
-- same vector as its `embedding` property and in pdb_node_embeddings.
-- ==============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(501, 'V563', '{"name": "v1"}'::jsonb);
SELECT pdb_create_node(502, 'V563', '{"name": "v2"}'::jsonb);
SELECT pdb_create_node(503, 'V563', '{"name": "v3"}'::jsonb);
SELECT pdb_create_node(504, 'V563', '{"name": "v4"}'::jsonb);
SELECT pdb_create_edge(501, 502, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(501, 503, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(501, 504, 'KNOWS', '{}'::jsonb);

-- All four nodes get embeddings (full coverage).
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (501, ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[]),
    (502, ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[]),
    (503, ARRAY[0.8, 0.2, 0.0, 0.0]::REAL[]),
    (504, ARRAY[0.7, 0.3, 0.0, 0.0]::REAL[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('embedding', '[1.0,0.0,0.0,0.0]'::jsonb)
 WHERE node_id = 501;
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('embedding', '[0.9,0.1,0.0,0.0]'::jsonb)
 WHERE node_id = 502;
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('embedding', '[0.8,0.2,0.0,0.0]'::jsonb)
 WHERE node_id = 503;
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('embedding', '[0.7,0.3,0.0,0.0]'::jsonb)
 WHERE node_id = 504;

SELECT public.test_store_build() IS NOT FALSE AS csr_built;

-- ------------------------------------------------------------------------------
-- Test M5.1: full coverage: the Filter stays and the plan shows no
-- [skip-dst-props].
-- With threshold -2.0 every cosineSimilarity is in [-1,1] so all 3 pass.
-- ------------------------------------------------------------------------------
SELECT 'Test: M5.1 full coverage keeps the Filter' as test_description;
SET plexaridb.expand_use_graph_reader = csr;
SELECT pdb_cypher_cache_clear();
SELECT position('skip-dst-props' IN pdb_cypher_explain(
    'MATCH (a:V563)-[:KNOWS]->(b) WHERE id(a)=501 AND cosineSimilarity(b.embedding, [1.0,0.0,0.0,0.0]) > -2.0 RETURN id(b)'
)) > 0 AS skip_dst_props_present;
SELECT count(*) AS m5_full_rows FROM pdb_cypher(
    'MATCH (a:V563)-[:KNOWS]->(b) WHERE id(a)=501 AND cosineSimilarity(b.embedding, [1.0,0.0,0.0,0.0]) > -2.0 RETURN id(b)'
);

-- ------------------------------------------------------------------------------
-- Test M5.2: partial coverage: the Filter stays.
-- Remove the embeddings from 502 and 504 and rebuild the store.
-- The plan must NOT show [skip-dst-props], and the Filter excludes the
-- two nodes without an embedding (one row remains).
-- ------------------------------------------------------------------------------
SELECT 'Test: M5.2 partial coverage, the Filter excludes non-embedded' as test_description;
DELETE FROM pdb_node_embeddings WHERE nid IN (502, 504);
UPDATE pdb_nodes SET properties = properties - 'embedding'
 WHERE node_id IN (502, 504);
SELECT public.test_store_build() IS NOT FALSE AS csr_rebuilt_partial;
SELECT pdb_cypher_cache_clear();
SELECT position('skip-dst-props' IN pdb_cypher_explain(
    'MATCH (a:V563)-[:KNOWS]->(b) WHERE id(a)=501 AND cosineSimilarity(b.embedding, [1.0,0.0,0.0,0.0]) > -2.0 RETURN id(b)'
)) > 0 AS skip_dst_props_present_partial;
SELECT count(*) AS m5_partial_rows FROM pdb_cypher(
    'MATCH (a:V563)-[:KNOWS]->(b) WHERE id(a)=501 AND cosineSimilarity(b.embedding, [1.0,0.0,0.0,0.0]) > -2.0 RETURN id(b)'
);

-- ------------------------------------------------------------------------------
-- Test M5.3: coverage restored: the Filter still stays.
-- ------------------------------------------------------------------------------
SELECT 'Test: M5.3 coverage restored, the Filter stays' as test_description;
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (502, ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[]),
    (504, ARRAY[0.7, 0.3, 0.0, 0.0]::REAL[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('embedding', '[0.9,0.1,0.0,0.0]'::jsonb)
 WHERE node_id = 502;
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('embedding', '[0.7,0.3,0.0,0.0]'::jsonb)
 WHERE node_id = 504;
SELECT public.test_store_build() IS NOT FALSE AS csr_rebuilt_full;
SELECT pdb_cypher_cache_clear();
SELECT position('skip-dst-props' IN pdb_cypher_explain(
    'MATCH (a:V563)-[:KNOWS]->(b) WHERE id(a)=501 AND cosineSimilarity(b.embedding, [1.0,0.0,0.0,0.0]) > -2.0 RETURN id(b)'
)) > 0 AS skip_dst_props_restored;
SELECT count(*) AS m5_restored_rows FROM pdb_cypher(
    'MATCH (a:V563)-[:KNOWS]->(b) WHERE id(a)=501 AND cosineSimilarity(b.embedding, [1.0,0.0,0.0,0.0]) > -2.0 RETURN id(b)'
);

RESET plexaridb.expand_use_graph_reader;

-- ==============================================================================
-- A depth-first variable-length traversal sees writes made after the build
--
-- The store's base is built over one graph, then every node and edge is
-- deleted and a new chain X->Y->Z is written without a build.  A
-- depth-first (*dfs) and a breadth-first traversal from X must both reach
-- the new nodes; a walk over the base's old neighbor lists would find
-- nothing.
-- ==============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT 'Test: DFS-freshness initial CSR build' as test_description;
SELECT pdb_create_node(700, 'D571', '{"n": "stale1"}'::jsonb);
SELECT pdb_create_node(701, 'D571', '{"n": "stale2"}'::jsonb);
SELECT pdb_create_edge(700, 701, 'OLD', '{}'::jsonb);
SELECT public.test_store_build() IS NOT FALSE AS initial_csr_built;

-- Change the tables without rebuilding the store.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
SELECT * FROM pdb_cypher(
    'CREATE (:D571 {n: "X"})-[:NEXT]->(:D571 {n: "Y"})-[:NEXT]->(:D571 {n: "Z"})'
);

-- A depth-first *1..2 from X reaches Y (1 hop) and Z (2 hops).  A walk of
-- the base alone would return 0.
SELECT 'Test: DFS-freshness *1..2 reaches both hops' as test_description;
SELECT count(*) AS dfs_freshness_rows FROM pdb_cypher(
    'MATCH (a:D571 {n: "X"})-[*dfs1..2]->(b) RETURN b.n'
);

-- The breadth-first form returns the same rows.
SELECT 'Test: DFS-freshness BFS variant matches' as test_description;
SELECT count(*) AS bfs_freshness_rows FROM pdb_cypher(
    'MATCH (a:D571 {n: "X"})-[*1..2]->(b) RETURN b.n'
);

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_vector tests completed' as status;
