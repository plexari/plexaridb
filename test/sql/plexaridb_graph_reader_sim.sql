-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- A similarity threshold on an expanded node reads the node's property.
--
-- cosineSimilarity(b.embedding, [...]) > t stays in the Filter, which reads
-- b's embedding property, whichever reader serves the Expand: the answer
-- with the CSR reader is the one without it.  Sections 1-7 hold the
-- property and the pdb_node_embeddings row the same; section 8 holds them
-- apart, where the property decides on both paths.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ====================================================================
-- Setup: a hub with 4 outgoing edges to nodes whose embeddings
-- intentionally span similar / dissimilar.  Embeddings are duplicated
-- into properties.embedding so the Filter can read them via JSONB.
-- ====================================================================
SELECT pdb_cypher('CREATE (n:M5SimT {name:''hub''})');
SELECT pdb_cypher('CREATE (n:M5SimT {name:''near''})');
SELECT pdb_cypher('CREATE (n:M5SimT {name:''far''})');
SELECT pdb_cypher('CREATE (n:M5SimT {name:''nearer''})');
SELECT pdb_cypher('CREATE (n:M5SimT {name:''opposite''})');
SELECT pdb_cypher('MATCH (h:M5SimT {name:''hub''}), (a:M5SimT {name:''near''})     CREATE (h)-[:M5_LINK]->(a)');
SELECT pdb_cypher('MATCH (h:M5SimT {name:''hub''}), (b:M5SimT {name:''far''})      CREATE (h)-[:M5_LINK]->(b)');
SELECT pdb_cypher('MATCH (h:M5SimT {name:''hub''}), (c:M5SimT {name:''nearer''})   CREATE (h)-[:M5_LINK]->(c)');
SELECT pdb_cypher('MATCH (h:M5SimT {name:''hub''}), (d:M5SimT {name:''opposite''}) CREATE (h)-[:M5_LINK]->(d)');

INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT node_id, CASE properties->>'name'
        WHEN 'hub'      THEN ARRAY[1.0, 0.0, 0.0]::real[]
        WHEN 'near'     THEN ARRAY[0.95, 0.31, 0.0]::real[]
        WHEN 'far'      THEN ARRAY[0.5, 0.5, 0.7071]::real[]
        WHEN 'nearer'   THEN ARRAY[0.99, 0.14, 0.0]::real[]
        WHEN 'opposite' THEN ARRAY[-1.0, 0.0, 0.0]::real[]
    END
FROM pdb_nodes
WHERE node_labels && ARRAY['M5SimT']
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
UPDATE pdb_nodes
SET properties = properties || jsonb_build_object('embedding',
        CASE properties->>'name'
            WHEN 'hub'      THEN ARRAY[1.0, 0.0, 0.0]
            WHEN 'near'     THEN ARRAY[0.95, 0.31, 0.0]
            WHEN 'far'      THEN ARRAY[0.5, 0.5, 0.7071]
            WHEN 'nearer'   THEN ARRAY[0.99, 0.14, 0.0]
            WHEN 'opposite' THEN ARRAY[-1.0, 0.0, 0.0]
        END)
WHERE node_labels && ARRAY['M5SimT'];

SELECT public.test_store_build() AS build_with_embeds;

-- ====================================================================
-- Differential helper: run the same query with the CSR reader off and on
-- and confirm both produce the same neighbor set.
-- ====================================================================
CREATE OR REPLACE FUNCTION m5sim_diff(query TEXT) RETURNS BOOLEAN
LANGUAGE plpgsql AS $$
DECLARE
    baseline_names TEXT[];
    pushdown_names TEXT[];
BEGIN
    -- Off: the Expand does not go through the CSR reader.
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'off', false);
    SELECT array_agg(r->>'name' ORDER BY r->>'name')
    INTO baseline_names
    FROM pdb_cypher(query) AS r;

    -- The CSR reader serves the Expand
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'csr', false);
    SELECT array_agg(r->>'name' ORDER BY r->>'name')
    INTO pushdown_names
    FROM pdb_cypher(query) AS r;

    -- Back to the default
    PERFORM set_config('plexaridb.expand_use_graph_reader', 'off', false);

    RETURN baseline_names IS NOT DISTINCT FROM pushdown_names;
END
$$;

-- ====================================================================
-- 1. Tight threshold (0.9): keeps near + nearer; drops far + opposite.
-- ====================================================================
SELECT m5sim_diff(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.9 '
 || 'RETURN b.name AS name ORDER BY name'
) AS tight_thresh_agrees;

-- ====================================================================
-- 2. Loose threshold (0.0): keeps near + nearer + far; drops opposite only.
-- ====================================================================
SELECT m5sim_diff(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.0 '
 || 'RETURN b.name AS name ORDER BY name'
) AS loose_thresh_agrees;

-- ====================================================================
-- 3. Impossible threshold (>1.0): keeps nothing.
-- ====================================================================
SELECT m5sim_diff(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 1.5 '
 || 'RETURN b.name AS name ORDER BY name'
) AS impossible_thresh_agrees;

-- ====================================================================
-- 4. Inline values (the planner accepts integer literals in the vector).
-- ====================================================================
SELECT m5sim_diff(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1, 0, 0]) > 0.5 '
 || 'RETURN b.name AS name ORDER BY name'
) AS int_vector_agrees;

-- ====================================================================
-- 5. Reversed comparator (threshold < cosineSimilarity(...)) — same
--    semantics as ">"; the planner normalizes the swap.
-- ====================================================================
SELECT m5sim_diff(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE 0.9 < cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) '
 || 'RETURN b.name AS name ORDER BY name'
) AS reversed_op_agrees;

-- ====================================================================
-- 6. The answer itself, with the CSR reader: near and nearer.
-- ====================================================================
SET plexaridb.expand_use_graph_reader = csr;
SELECT (array_agg(r->>'name' ORDER BY r->>'name') = ARRAY['near', 'nearer'])
       AS reader_on_correct
FROM pdb_cypher(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.9 '
 || 'RETURN b.name AS name ORDER BY name'
) AS r;

-- ====================================================================
-- 7. Plan shape: the Filter carries the similarity.
-- ====================================================================
SELECT pdb_cypher_explain(
    'MATCH (h:M5SimT {name:''hub''})-[:M5_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.9 '
 || 'RETURN b.name'
) ~ 'Filter' AS filter_present_in_plan;

-- ====================================================================
-- 8. The property decides, with the CSR reader off and on.  hub2's
--    neighbors hold the property and the pdb_node_embeddings row apart:
--    b1's property is [0,1,0] and its row [1,0,0]; b2 has only the row
--    [1,0,0]; b4's property is [1,0,0] and its row [0,1,0]; b3 is created
--    through Cypher after the build, with the property [0,1,0] and no row.
--    By the property only b4 passes > 0.9, both times; a path that scored
--    the rows would answer b1, b2, b3.
-- ====================================================================
RESET plexaridb.expand_use_graph_reader;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (950501, 'M5Prop', ARRAY['M5Prop'], '{"name":"hub2"}'::jsonb),
    (950502, 'M5Prop', ARRAY['M5Prop'], '{"name":"b1","embedding":[0.0,1.0,0.0]}'::jsonb),
    (950503, 'M5Prop', ARRAY['M5Prop'], '{"name":"b2"}'::jsonb),
    (950504, 'M5Prop', ARRAY['M5Prop'], '{"name":"b4","embedding":[1.0,0.0,0.0]}'::jsonb);
INSERT INTO pdb_edges (from_node, to_node, edge_type, properties) VALUES
    (950501, 950502, 'M5P_LINK', '{}'), (950501, 950503, 'M5P_LINK', '{}'),
    (950501, 950504, 'M5P_LINK', '{}');
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (950501, ARRAY[0.0, 0.0, 1.0]::real[]), (950502, ARRAY[1.0, 0.0, 0.0]::real[]),
    (950503, ARRAY[1.0, 0.0, 0.0]::real[]), (950504, ARRAY[0.0, 1.0, 0.0]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT public.test_store_build() AS m5prop_built;
SELECT pdb_cypher('MATCH (h:M5Prop {name:''hub2''}) CREATE (h)-[:M5P_LINK]->(:M5Prop {name:''b3'', embedding:[0.0, 1.0, 0.0]})') IS NOT NULL AS m5prop_b3;
SELECT pdb_cypher_cache_clear();
SELECT string_agg(r->>'name', ', ' ORDER BY r->>'name') AS m5prop_defaults
FROM pdb_cypher(
    'MATCH (h:M5Prop {name:''hub2''})-[:M5P_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.9 '
 || 'RETURN b.name AS name') AS r;
SET plexaridb.expand_use_graph_reader = csr;
SELECT pdb_cypher_cache_clear();
SELECT string_agg(r->>'name', ', ' ORDER BY r->>'name') AS m5prop_reader_on
FROM pdb_cypher(
    'MATCH (h:M5Prop {name:''hub2''})-[:M5P_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.9 '
 || 'RETURN b.name AS name') AS r;
RESET plexaridb.expand_use_graph_reader;
DELETE FROM pdb_edges WHERE from_node = 950501;
DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 950501 AND 950504;
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M5Prop'];

-- ====================================================================
-- Cleanup
-- ====================================================================
DROP FUNCTION m5sim_diff(TEXT);
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['M5SimT']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M5SimT'];
