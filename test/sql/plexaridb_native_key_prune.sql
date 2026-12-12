-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
-- ============================================================================
-- Key pruning on the native chain (plexaridb.exec_native_chain: a chain
-- of hops run in C over the store, without SQL).  When the Sort above the
-- chain orders first by a property of one of its variables that the store
-- holds, and a LIMIT keeps k rows, the chain emits only the paths whose
-- key is among the k smallest (largest, for DESC) distinct values.  Rows
-- are identical with the pruning on and off; pdb_native_topk_hits()
-- advances only when the pruning removed paths.
--
-- The graph (labels V53*, ids 953xxx): S knows F1..F8; each Fi is located
-- in a city; cities are part of countries {name}.  F1..F8 carry
-- id = 953011..953018 (unique, the ORDER BY key) and grp = 1,1,2,2,3,3,4,4
-- (ties).  F7 and F8 sit in a country the predicate rejects.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V53Knows', 'V53Located', 'V53Part');
DELETE FROM pdb_nodes WHERE node_type IN ('V53Person', 'V53City', 'V53Country');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V53Person';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 953000 + i, 'V53Person', ARRAY['V53Person'],
       jsonb_build_object('id', 953010 + i, 'nm', 'F' || i, 'grp', (i + 1) / 2)
FROM generate_series(1, 8) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (953000, 'V53Person', ARRAY['V53Person'], '{"id": 953010, "nm": "S", "grp": 0}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 953100 + i, 'V53City', ARRAY['V53City'], jsonb_build_object('name', 'C' || i)
FROM generate_series(1, 8) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (953201, 'V53Country', ARRAY['V53Country'], '{"name": "Yes"}'),
    (953202, 'V53Country', ARRAY['V53Country'], '{"name": "No"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 953000 + i, 953000, 953000 + i, 'V53Knows', '{}' FROM generate_series(1, 8) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 953100 + i, 953000 + i, 953100 + i, 'V53Located', '{}' FROM generate_series(1, 8) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 953200 + i, 953100 + i, CASE WHEN i <= 6 THEN 953201 ELSE 953202 END, 'V53Part', '{}'
FROM generate_series(1, 8) i;

-- id and grp become hot properties of the store, which the pruning reads
-- by node index.
SELECT pdb_store_register_hot_property('id', 'V53Person');
SELECT pdb_store_register_hot_property('grp', 'V53Person');
SELECT public.test_store_build() IS NOT NULL AS built;
DO $$
BEGIN
    IF (SELECT delta_pending FROM pdb_graph_store_health()) > 0 THEN
        PERFORM public.test_store_build();
    END IF;
END $$;
SELECT loaded, stale, delta_pending FROM pdb_graph_store_health();
SELECT (SELECT string_agg(graph_name, ',' ORDER BY graph_id) FROM pdb_graphs) AS graphs,
       current_setting('plexaridb.exec_native_chain') AS native_chain,
       current_setting('plexaridb.expand_csr_topology') AS csr_topology,
       current_setting('plexaridb.native_chain_key_prune') AS key_prune,
       pdb_graph_store_typed_runs() AS store_typed_runs;
RESET client_min_messages;

-- Each shape runs with the pruning on (the top-k counter advances when
-- paths were pruned) and off; the rows must match.
CREATE TEMP TABLE v53_tmp (x int);
CREATE OR REPLACE FUNCTION pg_temp.v53(q text) RETURNS TABLE(mode text, res jsonb)
LANGUAGE plpgsql AS $$
DECLARE before bigint; after bigint; nb bigint; na bigint;
BEGIN
    PERFORM set_config('plexaridb.native_chain_key_prune', 'on', true);
    before := pdb_native_topk_hits(); nb := pdb_native_chain_hits();
    RETURN QUERY SELECT 'on'::text, r FROM pdb_cypher(q) r;
    after := pdb_native_topk_hits(); na := pdb_native_chain_hits();
    RETURN QUERY SELECT 'native_chain_hits', to_jsonb(na - nb);
    RETURN QUERY SELECT 'prune_hits', to_jsonb(after - before);
    PERFORM set_config('plexaridb.native_chain_key_prune', 'off', true);
    RETURN QUERY SELECT 'off'::text, r FROM pdb_cypher(q) r;
    PERFORM set_config('plexaridb.native_chain_key_prune', 'on', true);
END $$;

-- The plan marks the pruning on the last hop.
SELECT pdb_cypher($$EXPLAIN MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN DISTINCT f.id AS fid, f.nm AS nm, k.name AS country ORDER BY f.id LIMIT 3$$) AS plan;

-- (1) DISTINCT over three variables, ORDER BY the frontier
--     variable's unique column, LIMIT 3 -- pruned to the 3 smallest ids.
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN DISTINCT f.id AS fid, f.nm AS nm, k.name AS country ORDER BY f.id LIMIT 3$$);

-- (2) DESC: the 3 largest surviving ids (F7 and F8, which the predicate
--     rejects, never count: the pruning runs after the predicate).
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN DISTINCT f.id AS fid, k.name AS country ORDER BY f.id DESC LIMIT 3$$);

-- (3) ties: grp has pairs; LIMIT 2 by grp keeps every path of the two
--     smallest distinct grp values (four persons), and the Sort and
--     Limit finish the job.
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN f.grp AS grp, f.id AS fid ORDER BY f.grp, f.id LIMIT 2$$);

-- (4) a second sort key does not matter: the first key bounds (the two
--     largest distinct grp values, four persons), the Sort orders by both.
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN f.grp AS grp, f.nm AS nm ORDER BY f.grp DESC, f.nm LIMIT 2$$);

-- (5) k not below the distinct count: nothing pruned, no hit.
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN f.id AS fid ORDER BY f.id LIMIT 10$$);

-- (6) a predicate naming two variables is decided on the built row, so
--     no pruning runs: rows identical, no hit.
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes' AND f.nm <> c.name
    RETURN f.id AS fid ORDER BY f.id LIMIT 2$$);

-- (7) a key the store does not hold (nm): unpruned, rows identical.
SELECT * FROM pg_temp.v53($$
    MATCH (s:V53Person {id: 953010})-[:V53Knows*1..2]-(f:V53Person)-[:V53Located]->(c:V53City)-[:V53Part]->(k:V53Country)
    WHERE k.name = 'Yes'
    RETURN f.nm AS nm ORDER BY f.nm LIMIT 2$$);

-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('V53Knows', 'V53Located', 'V53Part');
DELETE FROM pdb_nodes WHERE node_type IN ('V53Person', 'V53City', 'V53Country');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V53Person';
SELECT public.test_store_build() IS NOT NULL AS v53_cleanup_rebuild;
