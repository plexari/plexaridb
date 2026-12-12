-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- A similarity predicate over an expanded node stays in the Filter:
-- cosineSimilarity(b.embedding, ...) reads the node's property, so the
-- planner never removes it and the answer is the Filter's -- a templated
-- threshold under plexaridb.cypher_lit_normalize included.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ====================================================================
-- Setup: one hub node with edges to three neighbors.  Each node's
-- `embedding` property duplicates its pdb_node_embeddings row.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_id BETWEEN 16700001 AND 16700099;
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M52T'];

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES
  (16700001, 'M52T', ARRAY['M52T'],
     jsonb_build_object('name', 'hub',
                        'embedding', ARRAY[1.0, 0.0, 0.0])),
  (16700002, 'M52T', ARRAY['M52T'],
     jsonb_build_object('name', 'near',
                        'embedding', ARRAY[0.99, 0.01, 0.0])),
  (16700003, 'M52T', ARRAY['M52T'],
     jsonb_build_object('name', 'far',
                        'embedding', ARRAY[0.0, 1.0, 0.0])),
  (16700004, 'M52T', ARRAY['M52T'],
     jsonb_build_object('name', 'opposite',
                        'embedding', ARRAY[-1.0, 0.0, 0.0]));
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
  (16700001, ARRAY[1.0, 0.0, 0.0]::real[]),
  (16700002, ARRAY[0.99, 0.01, 0.0]::real[]),
  (16700003, ARRAY[0.0, 1.0, 0.0]::real[]),
  (16700004, ARRAY[-1.0, 0.0, 0.0]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (16700001, 16700001, 16700002, 'M52_LINK', '{}'::jsonb),
  (16700002, 16700001, 16700003, 'M52_LINK', '{}'::jsonb),
  (16700003, 16700001, 16700004, 'M52_LINK', '{}'::jsonb);

SELECT public.test_store_build();

-- ====================================================================
-- 1. The Filter is in the plan.
-- ====================================================================
SET plexaridb.cypher_lit_normalize = on;
SELECT pdb_cypher_cache_clear();

SELECT (pdb_cypher_explain(
    'MATCH (h:M52T {name:''hub''})-[:M52_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.5 '
 || 'RETURN b.name AS name')
        ~ 'Filter') AS filter_present;

-- ====================================================================
-- 2. Under a count the Filter stays too: the Expand is not marked
--    skip-dst-props (skip reading the destination node's properties),
--    since the Filter reads b's property.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

SELECT (pdb_cypher_explain(
    'MATCH (h:M52T {name:''hub''})-[:M52_LINK]->(b) '
 || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.5 '
 || 'RETURN count(*) AS cnt')
        ~ 'skip-dst-props') AS expand_picks_up_skip_dst_props;

-- ====================================================================
-- 3. With plexaridb.cypher_lit_normalize on, the threshold literal is
--    captured as a parameter, so the three statements share one plan
--    cache entry.
-- ====================================================================
SELECT pdb_cypher_cache_clear();

DO $$
DECLARE
    thresh float[] := ARRAY[0.5, 0.95, 0.99];
    ti int;
BEGIN
    FOR ti IN 1..array_length(thresh, 1) LOOP
        PERFORM pdb_cypher(
            'MATCH (h:M52T {name:''hub''})-[:M52_LINK]->(b) '
         || 'WHERE cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > '
         || thresh[ti]
         || ' RETURN b.name');
    END LOOP;
END $$;

-- All three calls should share a single cache entry
-- (literal normalization captures the threshold as a parameter).
SELECT ((cs->>'entries')::int = 1) AS templated_single_entry,
       ((cs->>'hits')::int >= 2)   AS templated_hits_ge_2
FROM (SELECT pdb_cypher_cache_stats() AS cs) t;

-- ====================================================================
-- 4. The count.  The hub has three edges to neighbors with
--    similarities about 1.0, 0.0 and -1.0; threshold 0.5 keeps one.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher(
    'MATCH (a)-[:M52_LINK]->(b) '
 || 'WHERE id(a) = 16700001 '
 || '  AND cosineSimilarity(b.embedding, [1.0, 0.0, 0.0]) > 0.5 '
 || 'RETURN count(*) AS cnt') AS sim_count;

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_id BETWEEN 16700001 AND 16700099;
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M52T'];
RESET plexaridb.cypher_lit_normalize;
