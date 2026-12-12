-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Semantic Path Expansion
-- Tests pdb_semantic_expand: breadth-first search (BFS) traversal with per-neighbor cosine similarity scoring

-- ============================================================================
-- Setup: Create test nodes with vector embeddings and edges
-- ============================================================================
DELETE FROM pdb_edges WHERE graph_id = 1;
DELETE FROM pdb_nodes WHERE graph_id = 1;

-- Create two clusters of nodes with distinct embedding vectors:
-- Cluster A (ML topics): nodes 1-3 with similar vectors
-- Cluster B (cooking topics): nodes 4-5 with different vectors
-- Node 6: bridge node with moderate similarity to both

INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES
  (1, 'Chunk', '{"text":"machine learning basics"}'::jsonb, 1),
  (2, 'Chunk', '{"text":"neural networks"}'::jsonb, 1),
  (3, 'Chunk', '{"text":"deep learning"}'::jsonb, 1),
  (4, 'Chunk', '{"text":"cooking recipes"}'::jsonb, 1),
  (5, 'Chunk', '{"text":"baking bread"}'::jsonb, 1),
  (6, 'Chunk', '{"text":"data science applications"}'::jsonb, 1);
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES
  (1, ARRAY[0.9, 0.1, 0.0, 0.0]::real[]),
  (2, ARRAY[0.8, 0.2, 0.1, 0.0]::real[]),
  (3, ARRAY[0.7, 0.3, 0.1, 0.0]::real[]),
  (4, ARRAY[0.0, 0.0, 0.1, 0.9]::real[]),
  (5, ARRAY[0.0, 0.1, 0.1, 0.8]::real[]),
  (6, ARRAY[0.5, 0.5, 0.3, 0.3]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- Edges: 1->2->3 (ML chain), 4->5 (cooking chain), 3->6 (bridge)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
VALUES
  (1, 1, 2, 'RELATED_TO', '{}'::jsonb, 1),
  (2, 2, 3, 'RELATED_TO', '{}'::jsonb, 1),
  (3, 4, 5, 'RELATED_TO', '{}'::jsonb, 1),
  (4, 3, 6, 'RELATED_TO', '{}'::jsonb, 1);

-- ============================================================================
-- Section 1: Basic expansion from a specific start node
-- ============================================================================

-- 1a. Expand from node 1 (ML) with ML query vector, threshold 0.3
SELECT node_id, round(similarity::numeric, 2) AS sim, depth
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 2, 0.3, 10
)
ORDER BY depth, node_id;

-- 1b. Expand from node 4 (cooking) with cooking query vector
SELECT node_id, round(similarity::numeric, 2) AS sim, depth
FROM pdb_semantic_expand(
  ARRAY[0.0, 0.0, 0.1, 0.9]::real[],
  4, 2, 0.3, 10
)
ORDER BY depth, node_id;

-- ============================================================================
-- Section 2: Threshold filtering
-- ============================================================================

-- 2a. High threshold: only very similar nodes pass
SELECT node_id, round(similarity::numeric, 2) AS sim, depth
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 2, 0.95, 10
)
ORDER BY depth, node_id;

-- 2b. Very high threshold: only start node itself
SELECT COUNT(*) AS result_count
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 2, 0.999, 10
);

-- ============================================================================
-- Section 3: Depth control
-- ============================================================================

-- 3a. Depth 1: only immediate neighbors
SELECT node_id, depth
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 1, 0.3, 10
)
ORDER BY depth, node_id;

-- 3b. Depth 3: reach the bridge node
SELECT node_id, depth
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 3, 0.3, 10
)
ORDER BY depth, node_id;

-- ============================================================================
-- Section 4: Top-k limiting
-- ============================================================================

-- 4a. top_k = 2: only return best 2 results
SELECT COUNT(*) AS result_count
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 3, 0.3, 2
);

-- ============================================================================
-- Section 5: Auto-seed mode (NULL start node)
-- ============================================================================

-- 5a. NULL start node uses a k-nearest-neighbour (KNN) search to find seeds
SELECT COUNT(*) > 0 AS has_results
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  NULL, 2, 0.3, 10
);

-- ============================================================================
-- Section 6: Edge cases
-- ============================================================================

-- 6a. Non-existent start node returns only itself (similarity 0)
SELECT node_id, round(similarity::numeric, 2) AS sim, depth
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  99999, 2, 0.3, 10
);

-- 6b. Isolated node (no edges) returns only itself
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (7, 'Chunk', '{"text":"isolated"}'::jsonb, 1);
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (7, ARRAY[0.9, 0.1, 0.0, 0.0]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

SELECT node_id, depth
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  7, 2, 0.3, 10
)
ORDER BY depth, node_id;

-- ============================================================================
-- Section 7: The path column -- node ids from the seed to the row
-- ============================================================================

-- 7a. Along the chain: [1], [1,2], [1,2,3], [1,2,3,6]
SELECT node_id, depth, path
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  1, 3, 0.3, 10
)
ORDER BY depth, node_id;

-- 7b. Against edge direction: from node 3, node 2 is reached over 2->3
SELECT node_id, depth, path
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  3, 1, 0.3, 10
)
ORDER BY depth, node_id;

-- 7c. Two parents at the same depth: node 8 hangs off 1 and 3 (from seed 2),
--     and takes the smaller id as its parent
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
VALUES (8, 'Chunk', '{"text":"gradient descent"}'::jsonb, 1);
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (8, ARRAY[0.85, 0.15, 0.05, 0.0]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
VALUES (5, 3, 8, 'RELATED_TO', '{}'::jsonb, 1),
       (6, 1, 8, 'RELATED_TO', '{}'::jsonb, 1);

SELECT node_id, depth, path
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  2, 2, 0.3, 10
)
WHERE node_id = 8;

-- 7d. A seed row's path is the seed alone (KNN seeds too)
SELECT bool_and(path = '[' || node_id || ']') AS seed_paths_alone
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  NULL, 2, 0.3, 10
)
WHERE depth = 0;

-- 7e. More neighbours than the visited table holds: the expansion stops
--     admitting instead of probing a full table forever
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id)
SELECT 960000 + g, 'Leaf', '{}'::jsonb, 1 FROM generate_series(0, 9000) g;
INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT 960000 + g, ARRAY[0.9, 0.1, 0.0, 0.0]::real[] FROM generate_series(0, 9000) g
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
SELECT 960000 + g, 960000, 960000 + g, 'HAS', '{}'::jsonb, 1 FROM generate_series(1, 9000) g;

SELECT count(*) AS rows, bool_and(path LIKE '[960000%') AS paths_from_hub
FROM pdb_semantic_expand(
  ARRAY[0.9, 0.1, 0.0, 0.0]::real[],
  960000, 1, 0.3, 1000
);

DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 960000 AND 969000;

-- ============================================================================
-- Cleanup
-- ============================================================================
DELETE FROM pdb_edges WHERE graph_id = 1;
DELETE FROM pdb_nodes WHERE graph_id = 1;
