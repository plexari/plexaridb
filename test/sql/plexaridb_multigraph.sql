-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- ==============================================================================
-- PlexariDB Multi-Graph Support Regression Test
-- ==============================================================================
-- Tests graph catalog, graph management functions, graph isolation, and
-- Cypher queries respecting current graph context.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
DELETE FROM pdb_graphs WHERE graph_name != 'default';

-- Isolation: this test asserts pdb_create_graph('social')=2 and
-- ('financial')=3.  Reset the graph_id sequence so nextval starts at 2.
SELECT setval('pdb_graphs_graph_id_seq', 1);

RESET client_min_messages;

-- ==============================================================================
-- Graph Catalog Tests
-- ==============================================================================

-- Test 1: Default graph exists
SELECT 'Default graph exists' AS test_description;
SELECT graph_name FROM pdb_graphs WHERE graph_id = 1;

-- Test 2: List graphs
SELECT 'List graphs' AS test_description;
SELECT graph_name FROM pdb_list_graphs();

-- Test 3: Create a named graph
SELECT 'Create named graph' AS test_description;
SELECT pdb_create_graph('social');

-- Test 4: Create another graph
SELECT pdb_create_graph('financial');

-- Test 5: List all graphs
SELECT 'List all graphs' AS test_description;
SELECT graph_name FROM pdb_list_graphs() ORDER BY graph_name;

-- ==============================================================================
-- Graph Isolation Tests
-- ==============================================================================

-- Test 6: Create nodes in default graph
SELECT 'Nodes in default graph' AS test_description;
SELECT pdb_create_node(1000, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(1001, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_edge(1000, 1001, 'KNOWS', '{"since": 2020}'::jsonb);

-- Test 7: Switch to social graph and create nodes
SET plexaridb.current_graph = 'social';
SELECT pdb_create_node(2000, 'User', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_node(2001, 'User', '{"name": "Diana"}'::jsonb);
SELECT pdb_create_edge(2000, 2001, 'FOLLOWS', '{"since": 2023}'::jsonb);

-- Test 8: Verify isolation - social graph should only see its nodes
SELECT 'Social graph nodes' AS test_description;
SELECT n.node_id, n.node_type FROM pdb_nodes n
WHERE pdb_node_is_in_graph(n.node_id, 'social')
ORDER BY n.node_id;

-- Test 9: Switch back to default and verify
SET plexaridb.current_graph = 'default';
SELECT 'Default graph nodes' AS test_description;
SELECT n.node_id, n.node_type FROM pdb_nodes n
WHERE pdb_node_in_graph_id(n.node_id, 1)
ORDER BY n.node_id;

-- Test 10: Cypher in default graph sees only default nodes
SELECT 'Cypher in default graph' AS test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name ORDER BY name');

-- Test 11: Cypher in social graph sees only social nodes
SET plexaridb.current_graph = 'social';
SELECT 'Cypher in social graph' AS test_description;
SELECT * FROM pdb_cypher('MATCH (n:User) RETURN n.name AS name ORDER BY name');

-- ==============================================================================
-- Graph Drop with Cascade
-- ==============================================================================

-- Test 12: Drop financial graph (empty)
SET plexaridb.current_graph = 'default';
SELECT 'Drop empty graph' AS test_description;
SELECT pdb_drop_graph('financial'::text, false);
SELECT graph_name FROM pdb_list_graphs() ORDER BY graph_name;

-- Test 13: Drop social graph (with data - should cascade)
SELECT 'Drop graph with data' AS test_description;
SELECT pdb_drop_graph('social'::text, false);
SELECT graph_name FROM pdb_list_graphs() ORDER BY graph_name;

-- Test 14: Verify social graph data was cascade deleted
SELECT 'Verify cascade delete' AS test_description;
SELECT COUNT(*) AS remaining_social_nodes FROM pdb_nodes WHERE graph_id NOT IN (
    SELECT graph_id FROM pdb_graphs
);

-- ==============================================================================
-- Cleanup
-- ==============================================================================

-- ==============================================================================
-- Graph copy/rename
-- ==============================================================================

-- ==============================================================================
-- Configuration functions
-- ==============================================================================
-- The list holds every plexaridb setting the server defines
SELECT count(*) > 0
       AND count(*) = (SELECT count(*) FROM pg_settings WHERE name LIKE 'plexaridb.%')
       AS config_list_is_every_setting
FROM pdb_config_list();
SELECT pdb_validate_config('plexaridb.max_memory_mb'::text, '1024'::text) AS config_valid;
-- validation reads the engine's own setting definitions: their bounds,
-- and it rejects a name the engine does not define (max_traversal_depth)
SELECT pdb_validate_config('plexaridb.cypher_max_expansion_depth', '0') AS depth_below_min;
SELECT pdb_validate_config('plexaridb.max_traversal_depth', '10') AS undefined_name;
SELECT param_type, default_value FROM pdb_config_list()
WHERE param_name = 'plexaridb.cypher_max_expansion_depth';
-- pdb_query_config sets the limit the Cypher engine enforces
SELECT pdb_query_config('max_traversal_depth', '7') ->> 'success' AS query_config_set;
SELECT current_setting('plexaridb.cypher_max_expansion_depth') AS expansion_depth;
SELECT pdb_query_config() ->> 'max_traversal_depth' AS query_config_reads;
RESET plexaridb.cypher_max_expansion_depth;

-- ==============================================================================
-- Graph-aware table partitioning
-- ==============================================================================
-- The node table is not partitioned; a partitioned table in the
-- extension's schema lists each partition with its bound.
SELECT count(*) AS node_table_partitions FROM pdb_list_partitions('pdb_nodes');
CREATE TABLE plexaridb.part_probe (g int, v text) PARTITION BY LIST (g);
CREATE TABLE plexaridb.part_probe_one PARTITION OF plexaridb.part_probe FOR VALUES IN (1);
CREATE TABLE plexaridb.part_probe_two PARTITION OF plexaridb.part_probe FOR VALUES IN (2);
SELECT partition_name, partition_expr FROM pdb_list_partitions('part_probe');
DROP TABLE plexaridb.part_probe;

-- ==============================================================================
-- Temporary session-scoped graphs
-- ==============================================================================
-- A temporary graph needs a session id; it is listed under its short
-- name until it is dropped.
SET pdb.session_id = 'sessprobe';
SELECT graph_name FROM pdb_create_temp_graph('scratch');
SELECT display_name, session_id, node_count, edge_count FROM pdb_list_temp_graphs();
SELECT pdb_drop_temp_graph('scratch') AS temp_graph_dropped;
SELECT count(*) AS temp_graphs_after_drop FROM pdb_list_temp_graphs();
RESET pdb.session_id;

-- ==============================================================================
-- A store read inside a PL/pgSQL function
-- ==============================================================================

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
SET plexaridb.current_graph = 'default';

-- A store reader asks which graph is current from inside the executor, with
-- no SPI connection of its own.  Under a PL/pgSQL statement that read
-- connects to SPI at its own nesting level: at the statement's level, SPI
-- would reset the executor memory of the query still running.
SELECT pdb_create_graph('w442g') IS NOT NULL AS graph_created;
SELECT public.test_store_build() IS NOT NULL AS store_built;
SET plexaridb.current_graph = 'w442g';
CREATE FUNCTION pg_temp.w442_rows(q text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE n bigint;
BEGIN
    EXECUTE 'SELECT count(*) FROM (' || q || ') r' INTO n;
    RETURN n;
END $f$;
-- The new graph holds no node, so the read answers no row.
SELECT pg_temp.w442_rows('SELECT node_id FROM pdb_pagerank(0.85, 20, 0)')
       AS rows_inside_plpgsql;
RESET plexaridb.current_graph;

-- ==============================================================================
-- SQL graph readers answer for one graph
-- ==============================================================================
-- The graph functions written in SQL and PL/pgSQL read the relationships
-- through the scope helpers (plexaridb._pdb_scope_topology and its
-- siblings), so each answers for the statement's graph, or for the graph
-- it is given, as the C readers do.  Two graphs: the default graph holds
-- a triangle 1-2-3 with a tail 3-4, and w600g2 a triangle 5-6-7 (node
-- ids as offsets from 9600000).  Read over both graphs' rows, every
-- answer below would be the same in each.

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
RESET plexaridb.current_graph;
SELECT pdb_create_graph('w600g2') IS NOT NULL AS graph_created;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9600000 + g, 'W600P', ARRAY['W600P'], jsonb_build_object('k', g, 'w', g * 10)
FROM generate_series(1, 7) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (9600101, 9600001, 9600002, 'W600K', '{"w": 1}'), (9600102, 9600002, 9600003, 'W600K', '{"w": 2}'),
  (9600103, 9600003, 9600001, 'W600K', '{"w": 3}'), (9600104, 9600003, 9600004, 'W600K', '{"w": 4}');
SELECT count(pdb_add_node_to_graph(9600000 + g, 'w600g2')) AS joined FROM generate_series(5, 7) g;
SELECT count(pdb_remove_node_from_graph(9600000 + g, 'default')) AS left_default FROM generate_series(5, 7) g;
SELECT count(pdb_create_edge_in_graph(a, b, 'W600K', jsonb_build_object('w', w), 'w600g2')) AS created
FROM (VALUES (9600005, 9600006, 5), (9600006, 9600007, 6), (9600007, 9600005, 7)) v(a, b, w);

-- One answer per probe, as text.
CREATE FUNCTION public.w600_probes() RETURNS TABLE (probe text, answer text)
LANGUAGE sql AS $f$
  SELECT 'density', round(plexaridb.pdb_graph_density()::numeric, 3)::text
  UNION ALL SELECT 'schema overview', (SELECT entity_count::text FROM plexaridb.pdb_schema_overview()
                                       WHERE entity_kind = 'edge' AND entity_type = 'W600K')
  UNION ALL SELECT 'estimated counts', (SELECT e->>'estimated_count' FROM jsonb_array_elements(
      plexaridb.pdb_estimated_counts()->'edges'->'by_type') e WHERE e->>'type' = 'W600K')
  UNION ALL SELECT 'metrics edges', (SELECT metric_value::text FROM plexaridb.pdb_metrics()
                                     WHERE metric_name = 'edges_total')
  UNION ALL SELECT 'median relationship w', plexaridb.pdb_median('edges', 'w', 'W600K')->>'median'
  UNION ALL SELECT 'adjacency of 3', (SELECT string_agg((neighbor_id - 9600000)::text, ',' ORDER BY neighbor_id)
                                      FROM plexaridb.pdb_adjacency_list(9600003, 'out'))
  UNION ALL SELECT 'adjacency of 5', (SELECT string_agg((neighbor_id - 9600000)::text, ',' ORDER BY neighbor_id)
                                      FROM plexaridb.pdb_adjacency_list(9600005, 'out'))
  UNION ALL SELECT 'depth-first from 5', (SELECT string_agg((node_id - 9600000)::text, ',' ORDER BY node_id)
                                          FROM plexaridb.pdb_dfs_unique(9600005, 5))
  UNION ALL SELECT 'seeded label propagation', (SELECT count(*)::text FROM plexaridb.pdb_label_propagation_seeded())
  UNION ALL SELECT 'structural embedding', (SELECT count(*)::text FROM plexaridb.pdb_large_graph_embedding('{}'))
  UNION ALL SELECT 'apoc relationships', (SELECT count(*)::text FROM plexaridb.apoc__graph_edges
                                          WHERE edge_type = 'W600K')
  UNION ALL SELECT 'rerank boost of 3', (plexaridb.pdb_rerank('[{"node_id": 9600003, "score": 1}]', NULL,
                                                              'graph_boost')->0->>'rerank_score')
  UNION ALL SELECT 'structural features of 3', plexaridb.pdb_compute_node_structural(9600003, NULL)::text
$f$;
SET client_min_messages TO warning;
CREATE TEMP TABLE w600_answers AS SELECT 'default'::text AS graph, * FROM public.w600_probes();
SET plexaridb.current_graph = 'w600g2';
INSERT INTO w600_answers SELECT 'w600g2', * FROM public.w600_probes();
RESET plexaridb.current_graph;
RESET client_min_messages;
SELECT d.probe, d.answer AS in_default, n.answer AS in_w600g2
FROM w600_answers d JOIN w600_answers n ON n.probe = d.probe AND n.graph = 'w600g2'
WHERE d.graph = 'default' ORDER BY d.probe;

-- A Cypher statement's USE reaches a SQL body it calls.
SELECT * FROM pdb_cypher($q$USE w600g2 CALL apoc.meta.stats() YIELD relCount RETURN relCount$q$);
SELECT * FROM pdb_cypher($q$CALL apoc.meta.stats() YIELD relCount RETURN relCount$q$);

-- The helper's graph argument: a graph id names that graph, NULL the
-- statement's graph, and a negative id re-resolves the statement's graph
-- as the C readers' sentinel does.
SET plexaridb.current_graph = 'w600g2';
SELECT (SELECT count(*) FROM plexaridb._pdb_scope_topology(1)) AS given_default,
       (SELECT count(*) FROM plexaridb._pdb_scope_topology(NULL)) AS statement_graph,
       (SELECT count(*) FROM plexaridb._pdb_scope_topology(-1)) AS negative_id,
       (SELECT count(*) FROM plexaridb._pdb_scope_nodes(NULL)) AS nodes,
       (SELECT count(*) FROM plexaridb._pdb_scope_edges_undirected(NULL)) AS undirected_rows,
       plexaridb._pdb_scope_graph(NULL) = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w600g2')
         AS null_resolves;
RESET plexaridb.current_graph;
-- Not STRICT, so a NULL argument is answered, not skipped; PARALLEL
-- RESTRICTED, so it runs in the leader.
SELECT proisstrict, proparallel FROM pg_proc
WHERE oid = 'plexaridb._pdb_scope_graph(integer)'::regprocedure;

-- A kept plan asks for the graph at each execution: the same generic plan
-- answers for the default graph, then for w600g2.
SET plan_cache_mode = force_generic_plan;
PREPARE w600_kept AS SELECT count(*) FROM plexaridb._pdb_scope_topology() t WHERE t.edge_type_id IS NOT NULL;
EXECUTE w600_kept;
SET plexaridb.current_graph = 'w600g2';
EXECUTE w600_kept;
RESET plexaridb.current_graph;
DEALLOCATE w600_kept;
RESET plan_cache_mode;

-- The helpers inline: a caller's qualifier reaches the topology table, no
-- function scan is left, and a literal default graph reads the membership
-- bit with no junction join.  Format-agnostic: the plan's text is searched.
CREATE FUNCTION pg_temp.w600_plan(q text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text; plan text := '';
BEGIN
  FOR r IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP plan := plan || r || E'\n'; END LOOP;
  RETURN plan;
END $f$;
SELECT position('Function Scan' IN p) = 0 AS inlined,
       position('pdb_edge_scope' IN p) = 0 AS no_junction,
       position('in_default' IN p) > 0 AS membership_bit
FROM pg_temp.w600_plan('SELECT count(*) FROM plexaridb._pdb_scope_topology(1) t WHERE t.from_node = 9600003') p;
SELECT position('Function Scan' IN p) = 0 AS inlined,
       position('pdb_edge_scope' IN p) > 0 AS junction_read
FROM pg_temp.w600_plan(format('SELECT count(*) FROM plexaridb._pdb_scope_topology(%s) t WHERE t.from_node = 9600005',
                              (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w600g2'))) p;

-- The functions that read every graph when given no graph id keep doing
-- so; each still applies the both-ends rule.  Seven relationships in all.
SELECT jsonb_array_length(pdb_export_json('{"format": "full"}')->'edges') AS export_json_edges,
       (SELECT count(*) FROM pdb_export_cypher('{}') l WHERE l LIKE '%:W600K%') AS export_cypher_edges,
       (SELECT (e->>'count')::int FROM jsonb_array_elements(pdb_schema_report(NULL)->'undeclared_types'->'edge_types') e
         WHERE e->>'type' = 'W600K') AS schema_report_edges,
       (SELECT total_count FROM pdb_property_size_stats(NULL) WHERE entity_type = 'edge') AS size_stats_edges,
       (SELECT count(*) FROM pdb_property_size_audit(NULL, 0, 100) WHERE entity_type = 'edge') AS size_audit_edges;
-- The hybrid search takes NULL as no graph, as before: no candidate is in it.
SELECT count(*) AS hybrid_rows FROM pdb_hybrid_search('W600P', NULL, 5, NULL);

-- Planted relations and an operator ahead of the catalog: the helpers
-- name every relation and operator by schema, so neither is read.
CREATE TEMP TABLE pdb_edge_scope (edge_id bigint, graph_id integer);
INSERT INTO pg_temp.pdb_edge_scope SELECT edge_id, g.graph_id FROM pdb_edges_topology, pdb_graphs g
WHERE g.graph_name = 'w600g2';
CREATE TEMP TABLE pdb_node_graphs (node_id bigint, graph_id integer);
INSERT INTO pg_temp.pdb_node_graphs SELECT node_id, g.graph_id FROM pdb_nodes, pdb_graphs g
WHERE g.graph_name = 'w600g2';
CREATE SCHEMA w600_plant;
CREATE FUNCTION w600_plant.int8eq(bigint, bigint) RETURNS boolean LANGUAGE plpgsql AS $f$
BEGIN RAISE EXCEPTION 'the planted operator ran'; END $f$;
CREATE OPERATOR w600_plant.= (LEFTARG = bigint, RIGHTARG = bigint, FUNCTION = w600_plant.int8eq);
CREATE FUNCTION w600_plant.int4eq(integer, integer) RETURNS boolean LANGUAGE plpgsql AS $f$
BEGIN RAISE EXCEPTION 'the planted operator ran'; END $f$;
CREATE OPERATOR w600_plant.= (LEFTARG = integer, RIGHTARG = integer, FUNCTION = w600_plant.int4eq);
SET search_path = pg_temp, w600_plant, pg_catalog, plexaridb;
SET plexaridb.current_graph = 'w600g2';
SELECT (SELECT count(*) FROM plexaridb._pdb_scope_topology(NULL)) AS topology,
       (SELECT count(*) FROM plexaridb._pdb_scope_edges(NULL)) AS edges,
       (SELECT count(*) FROM plexaridb._pdb_scope_nodes(NULL)) AS nodes,
       (SELECT count(*) FROM plexaridb._pdb_scope_topology(1)) AS default_topology;
RESET plexaridb.current_graph;
RESET search_path;
SET client_min_messages TO warning;
DROP SCHEMA w600_plant CASCADE;
RESET client_min_messages;
DROP TABLE pg_temp.pdb_edge_scope, pg_temp.pdb_node_graphs;

-- Under a graph projection's restriction a SQL reader cannot apply the
-- projection, so it refuses, whatever the data: over no row and with a
-- literal graph alike.
SET client_min_messages TO warning;
SELECT jsonb_typeof(pdb_gds_graph_project('w600proj')) AS projected;
RESET client_min_messages;
BEGIN;
SELECT plexaridb._pdb_gds_projection_enter('plexaridb.pdb_proj_w600proj_nodes',
                                           'plexaridb.pdb_proj_w600proj_edges') IS NULL AS entered;
SAVEPOINT s;
SELECT count(*) FROM plexaridb._pdb_scope_topology() WHERE from_node = -1;
ROLLBACK TO s;
SELECT count(*) FROM plexaridb._pdb_scope_topology(1);
ROLLBACK TO s;
SELECT count(*) FROM plexaridb._pdb_scope_nodes(1) WHERE node_id = -1;
ROLLBACK TO s;
SELECT plexaridb.pdb_graph_density();
ROLLBACK;
SELECT pdb_gds_graph_drop('w600proj') IS NOT NULL AS dropped;

DROP FUNCTION public.w600_probes();
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
