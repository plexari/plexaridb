-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Dynamic Embedding Recomputation Tests
-- Tests auto-recomputation of vector embeddings when nodes/edges change.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Setup: clean slate
-- ============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
DELETE FROM pdb_embedding_config;

-- ============================================================================
-- Test 1: pdb_auto_embed_setup creates config and triggers
-- ============================================================================
SELECT pdb_auto_embed_setup('structural');

-- Verify config exists
SELECT algorithm, dimensions, enabled FROM pdb_embedding_config;

-- ============================================================================
-- Test 2: New node gets initial embedding [0,0,0,0] (no edges yet)
-- ============================================================================
SELECT pdb_create_node(1, 'Person', '{"name":"Alice"}');
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id = 1;

SELECT pdb_create_node(2, 'Person', '{"name":"Bob"}');
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id = 2;

-- ============================================================================
-- Test 3: Adding edge recomputes embeddings for both endpoints
-- ============================================================================
SELECT pdb_create_edge(1, 2, 'KNOWS');
-- Node 1: out_degree=1, in_degree=0
-- Node 2: out_degree=0, in_degree=1
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id IN (1, 2) ORDER BY n.node_id;

-- ============================================================================
-- Test 4: Adding more edges updates embeddings correctly
-- ============================================================================
SELECT pdb_create_node(3, 'Person', '{"name":"Carol"}');
SELECT pdb_create_edge(1, 3, 'KNOWS');
SELECT pdb_create_edge(2, 3, 'FOLLOWS');

-- Node 1: in=0, out=2, total=2, neighbors=2
-- Node 2: in=1, out=1, total=2, neighbors=2
-- Node 3: in=2, out=0, total=2, neighbors=2
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id IN (1, 2, 3) ORDER BY n.node_id;

-- ============================================================================
-- Test 5: Deleting an edge recomputes affected nodes
-- ============================================================================
DELETE FROM pdb_edges WHERE from_node = 2 AND to_node = 3;
-- Node 2: in=1, out=0, total=1, neighbors=1
-- Node 3: in=1, out=0, total=1, neighbors=1
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id IN (2, 3) ORDER BY n.node_id;

-- ============================================================================
-- Test 6: pdb_embedding_status shows correct counts
-- ============================================================================
SELECT algorithm, dimensions, enabled, total_nodes, embedded_nodes, unembedded_nodes
FROM pdb_embedding_status();

-- ============================================================================
-- Test 7: pdb_refresh_embeddings batch recomputes with full-graph algorithm
-- ============================================================================
SELECT pdb_refresh_embeddings();
-- After refresh, embeddings use structural_embedding (degree, clustering, avg_nbr_deg, triangles)
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id IN (1, 2, 3) ORDER BY n.node_id;

-- ============================================================================
-- Test 8: User-provided embedding is not overwritten
-- ============================================================================
SELECT pdb_create_node(4, 'Vector', '{}');
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (4, ARRAY[0.1, 0.2, 0.3, 0.4]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
-- Writing pdb_node_embeddings fires no node trigger, so nothing recomputes the user's value
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id = 4;

-- ============================================================================
-- Test 9: pdb_auto_embed_teardown removes triggers
-- ============================================================================
SELECT pdb_auto_embed_teardown();

-- After teardown, new nodes/edges don't trigger embedding computation
SELECT pdb_create_node(5, 'Person', '{"name":"Dave"}');
SELECT n.node_id, ne.embedding AS vector_embedding
FROM pdb_nodes n LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_id = 5;

-- ============================================================================
-- Test 10: Re-setup works after teardown
-- ============================================================================
SELECT pdb_auto_embed_setup('structural');

SELECT pdb_create_node(6, 'Person', '{"name":"Eve"}');
SELECT n.node_id,
       EXISTS (SELECT 1 FROM pdb_node_embeddings ne WHERE ne.nid = n.node_id) AS has_embedding
FROM pdb_nodes n WHERE n.node_id = 6;

-- ============================================================================
-- Test 11: Invalid algorithm rejected
-- ============================================================================
SELECT pdb_auto_embed_setup('invalid_algo');

-- ============================================================================
-- Test 12: pdb_compute_node_structural works standalone
-- ============================================================================
SELECT pdb_compute_node_structural(1);

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_auto_embed_teardown();
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
DELETE FROM pdb_embedding_config;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
