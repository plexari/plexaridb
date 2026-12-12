-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Neo4j GDS Compatibility Layer
-- Tests graph catalog, execution modes, FastRP, ML pipelines, algorithm catalog

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Setup: Clean slate
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('KNOWS', 'WORKS_AT', 'FRIEND');
DELETE FROM pdb_nodes WHERE node_type IN ('GDS_Person', 'GDS_Company', 'GDS_Test');

-- Drop existing test projections (safe if table doesn't exist yet)
DO $$
BEGIN
    IF pdb_gds_graph_exists('test_gds') THEN
        PERFORM pdb_graph_project_drop('test_gds');
    END IF;
    IF pdb_gds_graph_exists('test_gds_full') THEN
        PERFORM pdb_graph_project_drop('test_gds_full');
    END IF;
END;
$$;

-- Create test graph: 5 people in a social network
SELECT pdb_create_node(nextval('pdb_node_id_seq'), 'GDS_Test',
    '{"name": "Alice", "dept": "eng"}'::jsonb);
SELECT pdb_create_node(nextval('pdb_node_id_seq'), 'GDS_Test',
    '{"name": "Bob", "dept": "eng"}'::jsonb);
SELECT pdb_create_node(nextval('pdb_node_id_seq'), 'GDS_Test',
    '{"name": "Carol", "dept": "sales"}'::jsonb);
SELECT pdb_create_node(nextval('pdb_node_id_seq'), 'GDS_Test',
    '{"name": "Dave", "dept": "sales"}'::jsonb);
SELECT pdb_create_node(nextval('pdb_node_id_seq'), 'GDS_Test',
    '{"name": "Eve", "dept": "ops"}'::jsonb);

-- Create edges: Alice-Bob, Alice-Carol, Bob-Dave, Carol-Eve, Dave-Eve
SELECT pdb_create_edge(
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice' AND node_type = 'GDS_Test'),
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Bob' AND node_type = 'GDS_Test'),
    'FRIEND', '{}'::jsonb);
SELECT pdb_create_edge(
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice' AND node_type = 'GDS_Test'),
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Carol' AND node_type = 'GDS_Test'),
    'FRIEND', '{}'::jsonb);
SELECT pdb_create_edge(
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Bob' AND node_type = 'GDS_Test'),
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Dave' AND node_type = 'GDS_Test'),
    'FRIEND', '{}'::jsonb);
SELECT pdb_create_edge(
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Carol' AND node_type = 'GDS_Test'),
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Eve' AND node_type = 'GDS_Test'),
    'FRIEND', '{}'::jsonb);
SELECT pdb_create_edge(
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Dave' AND node_type = 'GDS_Test'),
    (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Eve' AND node_type = 'GDS_Test'),
    'FRIEND', '{}'::jsonb);

-- ============================================================================
-- Test 1: Graph catalog — project
-- ============================================================================
SELECT jsonb_typeof(pdb_gds_graph_project('test_gds',
    '{"GDS_Test": {}}'::jsonb,
    '{"FRIEND": {}}'::jsonb)) AS project_returns_object;

-- ============================================================================
-- Test 2: Graph catalog — exists
-- ============================================================================
SELECT pdb_gds_graph_exists('test_gds') AS exists_true;
SELECT pdb_gds_graph_exists('nonexistent_graph') AS exists_false;

-- ============================================================================
-- Test 3: Graph catalog — list
-- ============================================================================
SELECT count(*) > 0 AS list_has_entries FROM pdb_gds_graph_list()
WHERE graph_name = 'test_gds';

-- ============================================================================
-- Test 4: GDS run — PageRank stream mode
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'pageRank', 'stream'))->>'algorithm' = 'pageRank'
    AS pr_stream_algorithm;
SELECT (pdb_gds_run('test_gds', 'pageRank', 'stream'))->>'mode' = 'stream'
    AS pr_stream_mode;
SELECT jsonb_typeof((pdb_gds_run('test_gds', 'pageRank', 'stream'))->'results') = 'array'
    AS pr_stream_has_results;

-- ============================================================================
-- Test 5: GDS run — PageRank stats mode
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'pageRank', 'stats'))->>'mode' = 'stats'
    AS pr_stats_mode;
SELECT (pdb_gds_run('test_gds', 'pageRank', 'stats')) ? 'min'
    AS pr_stats_has_min;
SELECT (pdb_gds_run('test_gds', 'pageRank', 'stats')) ? 'max'
    AS pr_stats_has_max;
SELECT (pdb_gds_run('test_gds', 'pageRank', 'stats')) ? 'mean'
    AS pr_stats_has_mean;

-- ============================================================================
-- Test 6: GDS run — PageRank write mode
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'pageRank', 'write',
    '{"writeProperty": "gds_pr"}'::jsonb))->>'mode' = 'write'
    AS pr_write_mode;
SELECT (pdb_gds_run('test_gds', 'pageRank', 'write',
    '{"writeProperty": "gds_pr"}'::jsonb)) ? 'writeProperty'
    AS pr_write_has_prop;

-- ============================================================================
-- Test 7: GDS run — Louvain community detection
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'louvain', 'stream'))->>'algorithm' = 'louvain'
    AS louvain_algorithm;
SELECT jsonb_typeof((pdb_gds_run('test_gds', 'louvain', 'stream'))->'results') = 'array'
    AS louvain_has_results;

-- ============================================================================
-- Test 8: GDS run — Louvain stats mode
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'louvain', 'stats')) ? 'communityCount'
    AS louvain_stats_has_community_count;

-- ============================================================================
-- Test 9: GDS run — WCC (connected components)
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'wcc', 'stream'))->>'algorithm' = 'wcc'
    AS wcc_algorithm;

-- ============================================================================
-- Test 10: GDS run — betweenness centrality
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'betweenness', 'stream'))->>'algorithm' = 'betweenness'
    AS betweenness_algorithm;

-- ============================================================================
-- Test 11: GDS run — triangle count
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'triangleCount', 'stream'))->>'algorithm' = 'triangleCount'
    AS triangle_algorithm;

-- ============================================================================
-- Test 12: GDS run — invalid mode error
-- ============================================================================
DO $$
BEGIN
    PERFORM pdb_gds_run('test_gds', 'pageRank', 'invalid_mode');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Invalid mode rejected';
END;
$$;

-- ============================================================================
-- Test 13: GDS run — invalid algorithm error
-- ============================================================================
DO $$
BEGIN
    PERFORM pdb_gds_run('test_gds', 'notAnAlgorithm', 'stream');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Unknown algorithm rejected';
END;
$$;

-- ============================================================================
-- Test 14: GDS run — nonexistent graph error
-- ============================================================================
DO $$
BEGIN
    PERFORM pdb_gds_run('no_such_graph', 'pageRank', 'stream');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Nonexistent graph rejected';
END;
$$;

-- ============================================================================
-- Test 15: Algorithm catalog
-- ============================================================================
SELECT (pdb_gds_list_algorithms()->>'totalAlgorithms')::integer > 0
    AS catalog_has_algorithms;
SELECT pdb_gds_list_algorithms() ? 'categories'
    AS catalog_has_categories;
SELECT jsonb_typeof(pdb_gds_list_algorithms()->'algorithms') = 'array'
    AS catalog_algorithms_is_array;

-- ============================================================================
-- Test 16: Link prediction
-- ============================================================================
SELECT (pdb_gds_link_prediction('test_gds', '{"topK": 3}'::jsonb))->>'algorithm' = 'linkPrediction'
    AS lp_algorithm;
SELECT jsonb_typeof((pdb_gds_link_prediction('test_gds'))->'predictions') = 'array'
    AS lp_has_predictions;

-- Only the projection is scored.  Two nodes outside it, each joined to
-- Alice and Bob, would be the best-scored pairs of the whole graph; the
-- projection is a five-cycle, whose five unconnected pairs each share one
-- neighbor of degree 2: 0.3*(1/3) + 0.3/ln 2 + 0.2*(1/2) + 0.1 + 0.1*ln 5.
SELECT pdb_create_node(nextval('pdb_node_id_seq'), 'GDS_Outside', '{"name": "X1"}'::jsonb)
  FROM generate_series(1, 2);
SELECT count(pdb_create_edge(o.node_id, t.node_id, 'FRIEND', '{}'::jsonb))
  FROM pdb_nodes o, pdb_nodes t
 WHERE o.node_type = 'GDS_Outside' AND t.node_type = 'GDS_Test'
   AND t.properties->>'name' IN ('Alice', 'Bob');
WITH lp AS (SELECT pdb_gds_link_prediction('test_gds', '{"topK": 10}'::jsonb) AS r)
SELECT jsonb_array_length(r->'predictions') AS predicted,
       (SELECT bool_and(p->>'score' = '0.893752') FROM jsonb_array_elements(r->'predictions') p)
           AS cycle_scores,
       (SELECT bool_and(n.node_type = 'GDS_Test')
          FROM jsonb_array_elements(r->'predictions') p
          JOIN pdb_nodes n ON n.node_id IN ((p->>'node1')::bigint, (p->>'node2')::bigint))
           AS projection_only
  FROM lp;
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_type = 'GDS_Outside');
DELETE FROM pdb_nodes WHERE node_type = 'GDS_Outside';

-- ============================================================================
-- Test 17: GDS run — mutate mode
-- ============================================================================
SELECT (pdb_gds_run('test_gds', 'pageRank', 'mutate',
    '{"writeProperty": "pr_mutated"}'::jsonb))->>'mode' = 'mutate'
    AS pr_mutate_mode;

-- ============================================================================
-- Test 18: Graph catalog — project with wildcard
-- ============================================================================
DO $$ BEGIN IF pdb_gds_graph_exists('test_gds_full') THEN PERFORM pdb_graph_project_drop('test_gds_full'); END IF; END; $$;
SELECT jsonb_typeof(pdb_gds_graph_project('test_gds_full')) AS wildcard_project;

-- ============================================================================
-- Test 19: Graph catalog — empty name error
-- ============================================================================
DO $$
BEGIN
    PERFORM pdb_gds_graph_project('');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Empty graph name rejected';
END;
$$;

-- ============================================================================
-- Test 20: GDS demo runs without error
-- ============================================================================
SELECT jsonb_typeof(pdb_gds_demo()) AS demo_returns_object;

-- weighted pagerank
SELECT count(*) AS weighted_pr_rows FROM pdb_pagerank_weighted();

-- personalized pagerank
SELECT count(*) AS personalized_pr_rows FROM pdb_pagerank_personalized(ARRAY[1]);

-- edge betweenness centrality
SELECT count(*) AS edge_betweenness_rows FROM pdb_edge_betweenness_centrality();

-- FastRP embeddings
SELECT count(*) AS fastrp_rows FROM pdb_fastrp(8);

-- seeded label propagation / Louvain
SELECT count(*) AS label_prop_rows FROM pdb_label_propagation_seeded();

-- memory-projected graph operations
SELECT count(*) AS projections FROM pdb_mem_project_list();

-- k-means clustering reads stored embeddings; with none stored it refuses.
SELECT count(*) AS kmeans_rows FROM pdb_kmeans(3, 8);

-- ============================================================================
-- A Neo4j GDS configuration map
-- ============================================================================
-- The keys Neo4j's own procedure documents are taken, those that only tune
-- the run (concurrency, logProgress, a tolerance, a seed) without effect;
-- a key no procedure documents is refused, naming it; and a documented key
-- that would change the answer in a way this cannot honour is refused with
-- a hint rather than ignored.
SELECT jsonb_typeof((pdb_gds_run('test_gds', 'pageRank', 'stream',
    '{"concurrency": 4, "logProgress": false, "jobId": "j1", "sudo": false, "tolerance": 1e-7,
      "maxIterations": 20, "dampingFactor": 0.85, "nodeLabels": ["*"], "relationshipTypes": "*",
      "relationshipWeightProperty": null}'::jsonb))->'results') AS neo4j_pagerank_config;
SELECT jsonb_typeof((pdb_gds_run('test_gds', 'louvain', 'stream',
    '{"concurrency": 2, "maxLevels": 10, "tolerance": 0.0001, "consecutiveIds": false,
      "includeIntermediateCommunities": false}'::jsonb))->'results') AS neo4j_louvain_config;
SELECT (pdb_gds_run('test_gds', 'degree', 'stream', '{"orientation": "NATURAL"}'::jsonb))->'results' IS NOT NULL
    AS neo4j_degree_orientation;
DO $$ BEGIN
    PERFORM pdb_gds_fastrp('test_gds', '{"embeddingDimension": 8, "featureProperties": ["age"]}'::jsonb);
EXCEPTION WHEN feature_not_supported THEN RAISE NOTICE 'feature properties refused: %', SQLERRM;
END $$;
SELECT (pdb_gds_link_prediction('test_gds', '{"topN": 2, "concurrency": 1}'::jsonb))->>'topK'
    AS neo4j_link_topn;
DO $$ BEGIN
    PERFORM pdb_gds_run('test_gds', 'pageRank', 'stream', '{"maxIteration": 5}'::jsonb);
EXCEPTION WHEN invalid_parameter_value THEN RAISE NOTICE 'unknown key refused: %', SQLERRM;
END $$;
DO $$ BEGIN
    PERFORM pdb_gds_run('test_gds', 'pageRank', 'stream', '{"relationshipWeightProperty": "weight"}'::jsonb);
EXCEPTION WHEN feature_not_supported THEN RAISE NOTICE 'unhonoured key refused: %', SQLERRM;
END $$;
DO $$ BEGIN
    PERFORM pdb_gds_run('test_gds', 'wcc', 'stream', '{"nodeLabels": ["Person"]}'::jsonb);
EXCEPTION WHEN feature_not_supported THEN RAISE NOTICE 'label filter refused: %', SQLERRM;
END $$;
DO $$ BEGIN
    PERFORM pdb_gds_graph_project('test_gds_cfg', '{"GDS_Test": {}}'::jsonb, '{"FRIEND": {}}'::jsonb,
        '{"readConcurrency": 4, "nodeProperties": ["age"]}'::jsonb);
EXCEPTION WHEN feature_not_supported THEN RAISE NOTICE 'projected properties refused: %', SQLERRM;
END $$;
SELECT jsonb_typeof(pdb_gds_graph_project('test_gds_cfg', '{"GDS_Test": {}}'::jsonb, '{"FRIEND": {}}'::jsonb,
    '{"readConcurrency": 4, "logProgress": true, "validateRelationships": false}'::jsonb)) AS neo4j_project_config;
SELECT pdb_gds_graph_drop('test_gds_cfg') IS NOT NULL AS dropped_cfg;

-- ============================================================================
-- A projection that is not the whole graph restricts the algorithm
--
-- Four PRestr_A nodes in a directed cycle, a pair of PRestr_A nodes, and
-- two PRestr_B nodes joined to the cycle by one edge.  Two PRESTR_X
-- relationships the projection leaves out would change its answers: a
-- chord of the cycle, which makes a triangle, and a bridge from the cycle
-- to the pair, which makes one component of two.  The projection holds the
-- A nodes and the PRESTR relationships; every algorithm run on it must
-- answer for those six nodes and five relationships only.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, CASE WHEN g <= 959304 THEN 'PRestr_A' ELSE 'PRestr_B' END,
       ARRAY[CASE WHEN g <= 959304 THEN 'PRestr_A' ELSE 'PRestr_B' END], '{}'::jsonb
FROM generate_series(959301, 959306) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'PRestr_A', ARRAY['PRestr_A'], '{}'::jsonb FROM generate_series(959307, 959308) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
  (959301, 959302, 'PRESTR'), (959302, 959303, 'PRESTR'), (959303, 959304, 'PRESTR'),
  (959304, 959301, 'PRESTR'), (959305, 959306, 'PRESTR'), (959304, 959305, 'PRESTR'),
  (959307, 959308, 'PRESTR'),
  (959301, 959303, 'PRESTR_X'), (959304, 959307, 'PRESTR_X');
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('prestr',
    '{"PRestr_A": {}}'::jsonb, '{"PRESTR": {}}'::jsonb)) AS prestr_projected;
RESET client_min_messages;

-- The nodes each algorithm answered for, as offsets from 959300.
SELECT a.algorithm,
       (SELECT string_agg(DISTINCT ((r->>'nodeId')::bigint - 959300)::text, ',')
        FROM jsonb_array_elements(pdb_gds_run('prestr', a.algorithm, 'stream')->'results') r)
         AS answered_for
FROM (VALUES ('pageRank'), ('articleRank'), ('betweenness'), ('closeness'), ('degree'),
             ('eigenvector'), ('harmonic'), ('louvain'), ('leiden'), ('labelPropagation'),
             ('wcc'), ('knn')) AS a(algorithm)
ORDER BY 1;
-- Values the left-out relationships would change: in the projection every
-- cycle node has two relationships (the chord would give two of them
-- three), no node lies between two others more than any other (the chord
-- would favour two), there is no triangle (the chord makes one), and the
-- cycle and the pair are two components (the bridge would make one).
SELECT DISTINCT (r->>'score')::numeric AS cycle_degree
FROM jsonb_array_elements(pdb_gds_run('prestr', 'degree', 'stream',
                                      '{"orientation": "UNDIRECTED"}')->'results') r
WHERE (r->>'nodeId')::bigint BETWEEN 959301 AND 959304;
SELECT count(DISTINCT r->>'componentId') AS projection_components
FROM jsonb_array_elements(pdb_gds_run('prestr', 'wcc', 'stream')->'results') r;
SELECT count(DISTINCT r->>'score') AS distinct_cycle_betweenness
FROM jsonb_array_elements(pdb_gds_run('prestr', 'betweenness', 'stream')->'results') r
WHERE (r->>'nodeId')::bigint BETWEEN 959301 AND 959304;
SELECT sum((r->>'triangleCount')::int) AS projection_triangles
FROM jsonb_array_elements(pdb_gds_run('prestr', 'triangleCount', 'stream')->'results') r;

-- The restriction admits rows by id under the caller's view: an id placed
-- in the projection's node table for a node the current graph does not
-- hold -- here a node of another named graph -- is never answered for.
SET client_min_messages TO warning;
SELECT pdb_create_graph('prestr_other') IS NOT NULL AS other_graph_created;
RESET client_min_messages;
SET plexaridb.current_graph = 'prestr_other';
SELECT count(*) AS other_node_created
FROM pdb_cypher('CREATE (:PRestr_A {k: 1})');
SET plexaridb.current_graph = 'default';
INSERT INTO pdb_proj_prestr_nodes
SELECT node_id, 'PRestr_A', '{}'::jsonb FROM pdb_nodes
WHERE node_type = 'PRestr_A' AND NOT in_default;
SELECT a.algorithm, count(*) AS answered_for_other_graph
FROM (VALUES ('pageRank'), ('degree'), ('wcc'), ('louvain')) AS a(algorithm)
CROSS JOIN LATERAL jsonb_array_elements(pdb_gds_run('prestr', a.algorithm, 'stream')->'results') r
WHERE (r->>'nodeId')::bigint IN (SELECT node_id FROM pdb_nodes WHERE NOT in_default)
GROUP BY 1 ORDER BY 1;
-- Contract: no rows
DELETE FROM pdb_proj_prestr_nodes
WHERE node_id IN (SELECT node_id FROM pdb_nodes WHERE NOT in_default);

-- A projection name is found in this schema as a quoted identifier, never
-- spliced into SQL: a catalog row whose name holds SQL is refused for
-- having no tables, and nothing it names runs.
INSERT INTO pdb_graph_projections (name, config, node_count, edge_count)
VALUES ('x_nodes; DROP TABLE pdb_nodes; --', '{}'::jsonb, 0, 0);
DO $$ BEGIN
    PERFORM pdb_gds_run('x_nodes; DROP TABLE pdb_nodes; --', 'pageRank', 'stream');
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'hostile name refused: %', SQLERRM;
END $$;
DELETE FROM pdb_graph_projections WHERE name = 'x_nodes; DROP TABLE pdb_nodes; --';
SELECT to_regclass('plexaridb.pdb_nodes') IS NOT NULL AS nodes_table_kept;

-- The restriction's lifetime.  Leave without an enter is refused; a
-- different restriction while one is set is refused; an error ends the
-- restriction with the subtransaction or transaction it was set in; and a
-- Cypher statement run while it is set does not inherit it.
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('prestr_other_proj',
    '{"PRestr_B": {}}'::jsonb, '{"PRESTR": {}}'::jsonb)) AS other_projected;
RESET client_min_messages;
SELECT _pdb_gds_projection_leave();
BEGIN;
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_edges');
SELECT * FROM pdb_cypher('MATCH (n:PRestr_B) RETURN count(n) AS c');
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_other_proj_nodes', 'pdb_proj_prestr_other_proj_edges');
ROLLBACK;
SELECT _pdb_gds_projection_leave();
DO $$ BEGIN
    BEGIN
        PERFORM _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_edges');
        PERFORM 1 / 0;
    EXCEPTION WHEN division_by_zero THEN NULL;
    END;
    PERFORM _pdb_gds_projection_leave();
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'subtransaction ended the restriction: %', SQLERRM;
END $$;

-- Restrictions nest eight deep, with the same tables only; and only a
-- projection's own pair of tables is taken.
BEGIN;
DO $$ BEGIN
    FOR i IN 1..9 LOOP
        PERFORM _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_edges');
    END LOOP;
EXCEPTION WHEN program_limit_exceeded THEN RAISE NOTICE 'nesting refused: %', SQLERRM;
END $$;
ROLLBACK;
SELECT _pdb_gds_projection_enter('pdb_nodes', 'pdb_proj_prestr_edges');
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_edges_topology');
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_other_proj_edges');
SELECT pdb_gds_graph_drop('prestr_other_proj') IS NOT NULL AS other_dropped;
-- A projection name long enough that its tables' names would be cut is
-- refused.
SELECT pdb_graph_project(repeat('p', 49), '{}'::jsonb);

-- The results are complete before pdb_gds_run returns: a cursor fetching
-- them later sees no restriction left set.
BEGIN;
DECLARE prestr_cur CURSOR FOR
  SELECT jsonb_array_length(pdb_gds_run('prestr', 'pageRank', 'stream')->'results') AS n;
FETCH prestr_cur;
SELECT _pdb_gds_projection_leave();
ROLLBACK;

-- The answers do not change when the planner is pushed to parallel plans.
SET debug_parallel_query = on;
SELECT string_agg(DISTINCT ((r->>'nodeId')::bigint - 959300)::text, ',') AS parallel_answered_for
FROM jsonb_array_elements(pdb_gds_run('prestr', 'pageRank', 'stream')->'results') r;
RESET debug_parallel_query;

-- The restriction needs SELECT on the projection's tables.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS prestr_reader;
RESET client_min_messages;
CREATE ROLE prestr_reader;
GRANT USAGE ON SCHEMA plexaridb TO prestr_reader;
GRANT EXECUTE ON FUNCTION _pdb_gds_projection_enter(regclass, regclass) TO prestr_reader;
SET ROLE prestr_reader;
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_edges');
RESET ROLE;
DROP OWNED BY prestr_reader;
DROP ROLE prestr_reader;

-- The algorithm catalog is the dispatch.  Every name is listed once and
-- answers to none of another's aliases; pdb_gds_list_algorithms() lists
-- exactly the catalog; pdb_gds_run's branches are exactly the catalog's
-- algorithms that name it; and every one of them runs on the projection
-- in stream mode, and in stats mode where the catalog gives it one, and
-- answers for its nodes.
SELECT count(*) = count(DISTINCT name) AS names_unique,
       (SELECT count(*) FROM _pdb_gds_catalog(), unnest(aliases) a)
         = (SELECT count(DISTINCT a) FROM _pdb_gds_catalog(), unnest(aliases) a) AS aliases_unique
FROM _pdb_gds_catalog();
SELECT (SELECT array_agg(value->>'name' ORDER BY value->>'name')
          FROM jsonb_array_elements(pdb_gds_list_algorithms()->'algorithms'))
     = (SELECT array_agg(name ORDER BY name) FROM _pdb_gds_catalog()) AS listed_is_catalog;
SELECT (SELECT array_agg(DISTINCT m[1] ORDER BY m[1])
          FROM regexp_matches(
                 (SELECT prosrc FROM pg_proc
                   WHERE oid = 'plexaridb.pdb_gds_run(text,text,text,jsonb)'::regprocedure),
                 'IF canonical = ''([A-Za-z0-9]+)'' THEN', 'g') AS m)
     = (SELECT array_agg(name ORDER BY name) FROM _pdb_gds_catalog()
         WHERE procedure = 'pdb_gds_run') AS branches_are_catalog;
SELECT c.name,
       (SELECT count(DISTINCT r->>'nodeId')
          FROM jsonb_array_elements(pdb_gds_run('prestr', c.name, 'stream')->'results') r) AS nodes_answered,
       CASE WHEN 'stats' = ANY (c.modes)
            THEN pdb_gds_run('prestr', c.name, 'stats') ? 'computeMillis' END AS stats_runs
FROM _pdb_gds_catalog() c
WHERE c.procedure = 'pdb_gds_run'
ORDER BY 1;
-- No function pdb_gds_run calls an algorithm through may run in a
-- parallel worker: the restriction is this backend's, and a worker would
-- read without it.
SELECT m[1] AS parallel_safe_algorithm
FROM regexp_matches((SELECT prosrc FROM pg_proc
                      WHERE oid = 'plexaridb.pdb_gds_run(text,text,text,jsonb)'::regprocedure),
                    'FROM (pdb_[a-z0-9_]+)\(', 'g') AS m
WHERE EXISTS (SELECT 1 FROM pg_proc p
               WHERE p.proname = m[1] AND p.pronamespace = 'plexaridb'::regnamespace
                 AND p.proparallel = 's');
-- Contract: no rows
-- PUBLIC holds no write on the projection catalog or a projection's tables.
SELECT c.relname, a.privilege_type AS public_write
FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
WHERE c.relnamespace = 'plexaridb'::regnamespace
  AND (c.relname = 'pdb_graph_projections' OR c.relname LIKE 'pdb\_proj\_%')
  AND a.grantee = 0 AND a.privilege_type IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE');
-- Contract: no rows

-- A mode the catalog does not give the algorithm is refused.
SELECT pdb_gds_run('prestr', 'node2vec', 'write');

-- The restriction counts the scoped reads that took it: none between an
-- enter and its leave, some when an algorithm reads under it.  An
-- algorithm call that leaves the count at zero is refused by pdb_gds_run.
BEGIN;
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_edges');
SELECT _pdb_gds_projection_leave() AS reads_without_algorithm;
SELECT _pdb_gds_projection_enter('pdb_proj_prestr_nodes', 'pdb_proj_prestr_edges');
SELECT count(*) AS pagerank_rows FROM pdb_pagerank(0.85, 20, 100);
SELECT _pdb_gds_projection_leave() > 0 AS pagerank_took_the_restriction;
ROLLBACK;

-- A node row security hides from the caller is never answered for, by any
-- algorithm or by fastRP: the role below is not the tables' owner, so the
-- policies apply to it, and they hide node 959302 and its relationships.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS prestr_restricted;
RESET client_min_messages;
CREATE ROLE prestr_restricted;
GRANT USAGE ON SCHEMA plexaridb TO prestr_restricted;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO prestr_restricted;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO prestr_restricted;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload ENABLE ROW LEVEL SECURITY;
CREATE POLICY prestr_hide ON pdb_nodes USING (node_id <> 959302);
CREATE POLICY prestr_hide ON pdb_edges_topology USING (959302 NOT IN (from_node, to_node));
CREATE POLICY prestr_all ON pdb_edge_payload USING (true);
-- The restriction takes only tables the caller owns: the role owns the
-- projection for this probe.
ALTER TABLE pdb_proj_prestr_nodes OWNER TO prestr_restricted;
ALTER TABLE pdb_proj_prestr_edges OWNER TO prestr_restricted;
SET ROLE prestr_restricted;
SELECT c.name, bool_or(r::text LIKE '%959302%') AS names_hidden_node
FROM _pdb_gds_catalog() c
CROSS JOIN LATERAL jsonb_array_elements(pdb_gds_run('prestr', c.name, 'stream')->'results') r
WHERE c.procedure = 'pdb_gds_run'
GROUP BY 1 HAVING bool_or(r::text LIKE '%959302%')
ORDER BY 1;
-- Contract: no rows
SELECT bool_or(r::text LIKE '%959302%') AS fastrp_names_hidden_node
FROM jsonb_array_elements(pdb_gds_fastrp('prestr', '{"embeddingDimension": 4}')->'results') r;
RESET ROLE;
ALTER TABLE pdb_proj_prestr_nodes OWNER TO CURRENT_USER;
ALTER TABLE pdb_proj_prestr_edges OWNER TO CURRENT_USER;
DROP POLICY prestr_hide ON pdb_nodes;
DROP POLICY prestr_hide ON pdb_edges_topology;
DROP POLICY prestr_all ON pdb_edge_payload;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload DISABLE ROW LEVEL SECURITY;
DROP OWNED BY prestr_restricted;
DROP ROLE prestr_restricted;

-- fastRP reads the projection: six embeddings, one per projected node, of
-- the dimension asked for and unit length; one seed gives one answer and
-- another seed another; and the relationship to the node outside the
-- projection does not reach them (the same nodes projected with it give
-- 959304 another embedding).
SELECT jsonb_array_length(f->'results') AS fastrp_nodes,
       (SELECT bool_and(jsonb_array_length(r->'embedding') = 8) FROM jsonb_array_elements(f->'results') r) AS dimension_8,
       (SELECT bool_and(abs((SELECT sum((v::text)::numeric ^ 2) FROM jsonb_array_elements(r->'embedding') v) - 1) < 0.0001)
          FROM jsonb_array_elements(f->'results') r) AS unit_length,
       (SELECT string_agg(((r->>'nodeId')::bigint - 959300)::text, ',' ORDER BY r->>'nodeId')
          FROM jsonb_array_elements(f->'results') r) AS answered_for
FROM (SELECT pdb_gds_fastrp('prestr', '{"embeddingDimension": 8, "randomSeed": 7}') AS f) x;
SELECT pdb_gds_fastrp('prestr', '{"embeddingDimension": 8, "randomSeed": 7}')->'results'
     = pdb_gds_fastrp('prestr', '{"embeddingDimension": 8, "randomSeed": 7}')->'results' AS same_seed_same_answer,
       pdb_gds_fastrp('prestr', '{"embeddingDimension": 8, "randomSeed": 7}')->'results'
     = pdb_gds_fastrp('prestr', '{"embeddingDimension": 8, "randomSeed": 8}')->'results' AS other_seed_same_answer;
-- Nodes joined by relationships are closer than nodes that are not: every
-- pair within the cycle or within the pair of nodes is more alike (cosine
-- of the unit vectors) than any node of the cycle and any of the pair.
WITH e AS (
  SELECT (r->>'nodeId')::bigint - 959300 AS n,
         ARRAY(SELECT (v::text)::float8 FROM jsonb_array_elements(r->'embedding') v) AS v
  FROM jsonb_array_elements(pdb_gds_fastrp('prestr', '{"embeddingDimension": 8, "randomSeed": 7}')->'results') r
), c AS (
  SELECT a.n <= 4 AND b.n <= 4 OR a.n > 4 AND b.n > 4 AS same_component,
         (SELECT sum(x * y) FROM unnest(a.v, b.v) AS u(x, y)) AS cosine
  FROM e a JOIN e b ON a.n < b.n
)
SELECT min(cosine) FILTER (WHERE same_component)
     > max(cosine) FILTER (WHERE NOT same_component) AS connected_nodes_closer
FROM c;
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('prestr_all',
    '{"PRestr_A": {}, "PRestr_B": {}}'::jsonb, '{"PRESTR": {}}'::jsonb)) AS prestr_all_projected;
RESET client_min_messages;
SELECT (SELECT r->'embedding' FROM jsonb_array_elements(pdb_gds_fastrp('prestr', '{"embeddingDimension": 8}')->'results') r
         WHERE (r->>'nodeId')::bigint = 959304)
    <> (SELECT r->'embedding' FROM jsonb_array_elements(pdb_gds_fastrp('prestr_all', '{"embeddingDimension": 8}')->'results') r
         WHERE (r->>'nodeId')::bigint = 959304) AS outside_edge_left_out;
SELECT pdb_gds_graph_drop('prestr_all') IS NOT NULL AS prestr_all_dropped;
-- normalizationStrength is not honoured, so a value other than 0 is refused.
SELECT pdb_gds_fastrp('prestr', '{"normalizationStrength": 0.5}');

-- Degree follows Neo4j's orientation, NATURAL by default: on a star whose
-- centre has two relationships out and one in, the centre's degree is 2
-- out, 1 in and 3 undirected.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'PStar', ARRAY['PStar'], '{}'::jsonb FROM generate_series(959311, 959314) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
  (959311, 959312, 'PSTAR'), (959311, 959313, 'PSTAR'), (959314, 959311, 'PSTAR');
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('pstar', '{"PStar": {}}'::jsonb, '{"PSTAR": {}}'::jsonb)) AS pstar_projected;
RESET client_min_messages;
SELECT o.orientation,
       (SELECT (r->>'score')::numeric FROM jsonb_array_elements(pdb_gds_run('pstar', 'degree', 'stream',
                CASE WHEN o.orientation = 'default' THEN '{}'::jsonb
                     ELSE jsonb_build_object('orientation', o.orientation) END)->'results') r
         WHERE (r->>'nodeId')::bigint = 959311) AS centre_degree
FROM (VALUES ('default'), ('NATURAL'), ('REVERSE'), ('UNDIRECTED')) AS o(orientation);
-- Article Rank follows the orientation the same way.  With NATURAL the
-- centre (1) passes score to the two leaves it points at (2, 3) and takes it
-- from the leaf pointing at it (4); REVERSE the other way round; UNDIRECTED
-- treats every leaf alike.
SELECT o.orientation,
       string_agg(((r->>'nodeId')::bigint - 959310)::text || '=' || (r->>'score'), ' '
                  ORDER BY (r->>'nodeId')::bigint) AS scores
FROM (VALUES ('default'), ('NATURAL'), ('REVERSE'), ('UNDIRECTED')) AS o(orientation)
CROSS JOIN LATERAL jsonb_array_elements(pdb_gds_run('pstar', 'articleRank', 'stream',
                   CASE WHEN o.orientation = 'default' THEN '{}'::jsonb
                        ELSE jsonb_build_object('orientation', o.orientation) END)->'results') r
GROUP BY o.orientation ORDER BY o.orientation;
SELECT pdb_gds_graph_drop('pstar') IS NOT NULL AS pstar_dropped;

-- Triangle counts are per node, as gds.triangleCount streams them: a
-- triangle with one more node hanging off it counts 1, 1, 1 and 0, and
-- stats mode reports the one triangle.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT g, 'PTri', ARRAY['PTri'], '{}'::jsonb FROM generate_series(959321, 959324) g;
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
  (959321, 959322, 'PTRI'), (959322, 959323, 'PTRI'), (959323, 959321, 'PTRI'), (959323, 959324, 'PTRI');
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('ptri', '{"PTri": {}}'::jsonb, '{"PTRI": {}}'::jsonb)) AS ptri_projected;
RESET client_min_messages;
SELECT (r->>'nodeId')::bigint - 959320 AS node, (r->>'triangleCount')::int AS triangles
FROM jsonb_array_elements(pdb_gds_run('ptri', 'triangleCount', 'stream')->'results') r
ORDER BY 1;
SELECT pdb_gds_run('ptri', 'triangleCount', 'stats')->>'globalTriangleCount' AS global_triangles;
SELECT pdb_gds_graph_drop('ptri') IS NOT NULL AS ptri_dropped;
DELETE FROM pdb_edges WHERE edge_type IN ('PSTAR', 'PTRI');
DELETE FROM pdb_nodes WHERE node_type IN ('PStar', 'PTri');

SELECT pdb_gds_graph_drop('prestr') IS NOT NULL AS prestr_dropped;
DELETE FROM pdb_edges WHERE edge_type IN ('PRESTR', 'PRESTR_X');
DELETE FROM pdb_nodes WHERE node_type IN ('PRestr_A', 'PRestr_B');
SELECT pdb_drop_graph('prestr_other'::text, true) AS other_graph_dropped;

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_gds_graph_drop('test_gds');
DO $$ BEGIN IF pdb_gds_graph_exists('test_gds_full') THEN PERFORM pdb_gds_graph_drop('test_gds_full'); END IF; END; $$;
DELETE FROM pdb_edges WHERE edge_type = 'FRIEND';
DELETE FROM pdb_nodes WHERE node_type = 'GDS_Test';
