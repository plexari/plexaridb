-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ==============================================================================
-- PlexariDB Edge Cases Regression Test
-- ==============================================================================
-- This test validates PlexariDB's handling of edge cases including NULL values,
-- empty graphs, boundary values, and unusual graph structures.
-- ==============================================================================

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ==============================================================================
-- NULL Handling Tests
-- ==============================================================================

-- Test 1: Node with NULL properties component
SELECT 'Node with NULL property value' as test_description;
SELECT pdb_create_node(1, 'test', '{"name": "Test", "value": null}'::jsonb);
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 1;

-- Test 2: Query NULL properties
SELECT 'Query NULL property values' as test_description;
SELECT
    properties->>'name' as name,
    properties->>'value' as value,
    properties->'value' IS NULL as is_value_null
FROM pdb_nodes WHERE node_id = 1;

-- Test 3: Node with all NULL property values
SELECT 'Node with multiple NULL values' as test_description;
SELECT pdb_create_node(2, 'nulls', '{"a": null, "b": null, "c": null}'::jsonb);
SELECT node_id, properties FROM pdb_nodes WHERE node_id = 2;

-- Test 4: Empty vs NULL in JSONB
SELECT 'Empty vs NULL JSONB properties' as test_description;
SELECT pdb_create_node(3, 'empty', '{}'::jsonb);
SELECT
    node_id,
    properties = '{}'::jsonb as is_empty,
    properties ? 'nonexistent' as has_key
FROM pdb_nodes WHERE node_id = 3;

-- ==============================================================================
-- Empty Graph Operations
-- ==============================================================================

-- Test 5: Operations on completely empty graph
SELECT 'Empty graph operations' as test_description;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT COUNT(*) as node_count FROM pdb_nodes;
SELECT COUNT(*) as edge_count FROM pdb_edges;

-- Test 6: Create and immediately delete
SELECT 'Create and delete cycle' as test_description;
SELECT pdb_create_node(100, 'temp', '{}'::jsonb);
DELETE FROM pdb_nodes WHERE node_id = 100;
SELECT COUNT(*) as remaining_nodes FROM pdb_nodes;

-- ==============================================================================
-- Single Node Graph
-- ==============================================================================

-- Test 7: Single isolated node
SELECT 'Single isolated node' as test_description;
SELECT pdb_create_node(200, 'alone', '{"status": "isolated"}'::jsonb);

-- Test operations on single node
SELECT 'Operations on single node' as test;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(200, 'out') ORDER BY node_id) as neighbors_out;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(200, 'in') ORDER BY node_id) as neighbors_in;
SELECT pdb_bfs_traversal(200, 5) as bfs_single;
SELECT pdb_dfs_traversal(200, 5) as dfs_single;

-- Test 8: Single node with self-loop
SELECT 'Single node with self-loop' as test_description;
SELECT pdb_create_edge(200, 200, 'self', '{}'::jsonb);
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(200, 'out') ORDER BY node_id) as neighbors_with_selfloop;
SELECT pdb_bfs_traversal(200, 2) as bfs_selfloop;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- ==============================================================================
-- Boundary Value Tests
-- ==============================================================================

-- Test 9: Maximum integer node ID
SELECT 'Maximum integer node ID' as test_description;
SELECT pdb_create_node(2147483647, 'max_int', '{"note": "max 32-bit int"}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id = 2147483647;

-- Test 10: Node ID = 1
SELECT 'Minimum positive node ID' as test_description;
SELECT pdb_create_node(1, 'min_pos', '{}'::jsonb);
SELECT node_id FROM pdb_nodes WHERE node_id = 1;

-- Test 11: Large node ID values
SELECT 'Large node IDs' as test_description;
SELECT pdb_create_node(1000000, 'million', '{}'::jsonb);
SELECT pdb_create_node(10000000, 'ten_million', '{}'::jsonb);
SELECT COUNT(*) as large_id_nodes FROM pdb_nodes WHERE node_id > 999999;

-- Test 12: Empty string node_type
SELECT 'Empty string node_type' as test_description;
SELECT pdb_create_node(300, '', '{"note": "empty node_type"}'::jsonb);
SELECT node_id, node_type, length(node_type) as node_type_length FROM pdb_nodes WHERE node_id = 300;

-- Test 13: Very long node_type.  A node's type lives in the graph store's
-- type table, which holds 63 bytes (an identifier's length), so a longer
-- name is refused at the write rather than cut at the next build.
SELECT 'Very long node_type' as test_description;
SELECT pdb_create_node(301, repeat('A', 100), '{}'::jsonb);
SELECT node_id, length(node_type) as node_type_length FROM pdb_nodes WHERE node_id = 301;

-- Test 14: Label with special characters
SELECT 'Label with special characters' as test_description;
SELECT pdb_create_node(302, 'test-label_type.v1', '{}'::jsonb);
SELECT pdb_create_node(303, 'label with spaces', '{}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id IN (302, 303) ORDER BY node_id;

-- Test 15: Very large JSONB property
SELECT 'Very large JSONB property' as test_description;
SELECT pdb_create_node(400, 'large_prop',
    ('{"data": "' || repeat('X', 1000) || '"}')::jsonb
);
SELECT node_id, length(properties::text) as prop_size FROM pdb_nodes WHERE node_id = 400;

-- Test 16: Deeply nested JSONB
SELECT 'Deeply nested JSONB' as test_description;
SELECT pdb_create_node(401, 'nested',
    '{"l1": {"l2": {"l3": {"l4": {"l5": "deep"}}}}}'::jsonb
);
SELECT properties->'l1'->'l2'->'l3'->'l4'->>'l5' as deep_value
FROM pdb_nodes WHERE node_id = 401;

-- Test 17: JSONB with array
SELECT 'JSONB with large array' as test_description;
SELECT pdb_create_node(402, 'array',
    '{"items": [1,2,3,4,5,6,7,8,9,10]}'::jsonb
);
SELECT jsonb_array_length(properties->'items') as array_size
FROM pdb_nodes WHERE node_id = 402;

-- Test 18: Unicode in properties and node_types
SELECT 'Unicode handling' as test_description;
SELECT pdb_create_node(500, '测试', '{"name": "テスト", "emoji": "🚀🎯💻"}'::jsonb);
SELECT node_id, node_type, properties->>'name' as name, properties->>'emoji' as emoji
FROM pdb_nodes WHERE node_id = 500;

-- ==============================================================================
-- Sparse Graph Tests
-- ==============================================================================

-- Test 19: Very sparse graph (many nodes, few edges)
SELECT 'Sparse graph - 10 nodes, 1 edge' as test_description;
DELETE FROM pdb_edges WHERE from_node >= 600;
DELETE FROM pdb_nodes WHERE node_id >= 600;

DO $$
BEGIN
    FOR i IN 600..609 LOOP
        PERFORM pdb_create_node(i, 'sparse', '{}'::jsonb);
    END LOOP;
END $$;

-- Only one edge in sparse graph
SELECT pdb_create_edge(600, 601, 'single_link', '{}'::jsonb);

SELECT 'Sparse graph stats' as test;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes WHERE node_id >= 600 AND node_id < 610) as nodes,
    (SELECT COUNT(*) FROM pdb_edges WHERE from_node >= 600) as edges;

-- Test traversal on sparse graph
SELECT 'Traversal on sparse graph' as test;
SELECT array_length(pdb_bfs_traversal(600, 10), 1) as bfs_sparse;

-- ==============================================================================
-- Dense Graph Tests
-- ==============================================================================

-- Test 20: Dense graph (complete subgraph)
SELECT 'Dense graph - complete K5' as test_description;
DELETE FROM pdb_edges WHERE from_node >= 700;
DELETE FROM pdb_nodes WHERE node_id >= 700;

-- Create 5 nodes
DO $$
BEGIN
    FOR i IN 700..704 LOOP
        PERFORM pdb_create_node(i, 'dense', '{}'::jsonb);
    END LOOP;

    -- Create complete graph (all pairs connected)
    FOR i IN 700..704 LOOP
        FOR j IN 700..704 LOOP
            IF i != j THEN
                PERFORM pdb_create_edge(i, j, 'full', '{}'::jsonb);
            END IF;
        END LOOP;
    END LOOP;
END $$;

SELECT 'Dense graph stats' as test;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes WHERE node_id >= 700 AND node_id < 705) as nodes,
    (SELECT COUNT(*) FROM pdb_edges WHERE from_node >= 700 AND from_node < 705) as edges;

-- The counts above are 5 nodes and 20 edges: one edge each way between
-- every pair.
SELECT 'Dense graph traversal' as test;
SELECT array_length(pdb_bfs_traversal(700, 2), 1) as bfs_dense;

-- ==============================================================================
-- Multiple Edges Between Same Nodes
-- ==============================================================================

-- Test 21: Multiple edges with different node_types
SELECT 'Multiple edges same nodes' as test_description;
SELECT pdb_create_node(800, 'multi', '{}'::jsonb);
SELECT pdb_create_node(801, 'multi', '{}'::jsonb);

SELECT pdb_create_edge(800, 801, 'type1', '{}'::jsonb);
SELECT pdb_create_edge(800, 801, 'type2', '{}'::jsonb);
SELECT pdb_create_edge(800, 801, 'type3', '{}'::jsonb);

SELECT COUNT(*) as multi_edge_count
FROM pdb_edges
WHERE from_node = 800 AND to_node = 801;

-- ==============================================================================
-- Disconnected Graph Components
-- ==============================================================================

-- Test 22: Multiple disconnected components
SELECT 'Multiple disconnected components' as test_description;
DELETE FROM pdb_edges WHERE from_node >= 900;
DELETE FROM pdb_nodes WHERE node_id >= 900;

-- Component 1
SELECT pdb_create_node(900, 'comp1', '{}'::jsonb);
SELECT pdb_create_node(901, 'comp1', '{}'::jsonb);
SELECT pdb_create_edge(900, 901, 'link', '{}'::jsonb);

-- Component 2 (disconnected)
SELECT pdb_create_node(902, 'comp2', '{}'::jsonb);
SELECT pdb_create_node(903, 'comp2', '{}'::jsonb);
SELECT pdb_create_edge(902, 903, 'link', '{}'::jsonb);

-- Component 3 (disconnected)
SELECT pdb_create_node(904, 'comp3', '{}'::jsonb);

-- BFS stays inside its own component.
SELECT 'BFS stays within component' as test;
SELECT array_length(pdb_bfs_traversal(900, 10), 1) as bfs_component_size;

-- A shortest path between two components is an empty array.
SELECT 'Shortest path across components' as test;
SELECT pdb_find_shortest_path(900, 902) as cross_component_path;

-- ==============================================================================
-- Star Graph Pattern
-- ==============================================================================

-- Test 23: Star graph (one hub, many spokes)
SELECT 'Star graph pattern' as test_description;
DELETE FROM pdb_edges WHERE from_node = 1000 OR to_node = 1000;
DELETE FROM pdb_nodes WHERE node_id >= 1000 AND node_id <= 1010;

SELECT pdb_create_node(1000, 'hub', '{"type": "center"}'::jsonb);

DO $$
BEGIN
    FOR i IN 1001..1010 LOOP
        PERFORM pdb_create_node(i, 'spoke', '{}'::jsonb);
        PERFORM pdb_create_edge(1000, i, 'spoke', '{}'::jsonb);
    END LOOP;
END $$;

SELECT 'Star graph hub degree' as test;
SELECT COUNT(*) as hub_degree FROM pdb_edges WHERE from_node = 1000;

SELECT 'Star graph BFS' as test;
SELECT array_length(pdb_bfs_traversal(1000, 2), 1) as star_bfs_size;

-- ==============================================================================
-- Chain/Path Graph Pattern
-- ==============================================================================

-- Test 24: Long chain
SELECT 'Long chain pattern' as test_description;
DELETE FROM pdb_edges WHERE from_node >= 1100;
DELETE FROM pdb_nodes WHERE node_id >= 1100;

DO $$
BEGIN
    FOR i IN 1100..1110 LOOP
        PERFORM pdb_create_node(i, 'chain', '{}'::jsonb);
    END LOOP;

    FOR i IN 1100..1109 LOOP
        PERFORM pdb_create_edge(i, i + 1, 'next', '{}'::jsonb);
    END LOOP;
END $$;

SELECT 'Chain length via BFS' as test;
SELECT array_length(pdb_bfs_traversal(1100, 20), 1) as chain_length;

-- ==============================================================================
-- Cycle Detection Tests
-- ==============================================================================

-- Test 25: Simple triangle cycle
SELECT 'Triangle cycle' as test_description;
SELECT pdb_create_node(1200, 'cycle', '{}'::jsonb);
SELECT pdb_create_node(1201, 'cycle', '{}'::jsonb);
SELECT pdb_create_node(1202, 'cycle', '{}'::jsonb);

SELECT pdb_create_edge(1200, 1201, 'next', '{}'::jsonb);
SELECT pdb_create_edge(1201, 1202, 'next', '{}'::jsonb);
SELECT pdb_create_edge(1202, 1200, 'next', '{}'::jsonb);

SELECT 'BFS handles cycle' as test;
SELECT array_length(pdb_bfs_traversal(1200, 5), 1) as cycle_bfs_size;

-- ==============================================================================
-- Final Summary
-- ==============================================================================

SELECT 'Edge cases test summary' as summary;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes) as total_nodes,
    (SELECT COUNT(*) FROM pdb_edges) as total_edges;

-- array product / json array reductions
SELECT pdb_array_product(ARRAY[2, 3, 4]::NUMERIC[]) AS product_24;
SELECT pdb_array_product(ARRAY[]::NUMERIC[]) IS NULL AS empty_null;
SELECT pdb_json_array_product('[2, 3, 5]'::jsonb) AS json_product_30;

-- atomic property operations
INSERT INTO pdb_nodes(node_id, node_type, properties) VALUES
    (99001, 'AtomEdge', '{"counter": 0, "name": "test"}');
SELECT pdb_node_incr(99001, 'counter') AS incr_to_1;
SELECT pdb_node_incr(99001, 'counter', 5) AS incr_to_6;
SELECT pdb_node_incr(99001, 'counter', -2) AS incr_to_4;
SELECT pdb_node_setnx(99001, 'status', '"active"'::jsonb) AS setnx_ok;
SELECT pdb_node_setnx(99001, 'status', '"inactive"'::jsonb) AS setnx_fail;
SELECT pdb_node_cas(99001, 'status', '"active"'::jsonb, '"done"'::jsonb) AS cas_ok;
SELECT pdb_node_cas(99001, 'status', '"active"'::jsonb, '"other"'::jsonb) AS cas_fail;
SELECT jsonb_array_length(pdb_node_push(99001, 'tags', '"red"'::jsonb)) AS push_1;
SELECT jsonb_array_length(pdb_node_push(99001, 'tags', '"blue"'::jsonb)) AS push_2;
SELECT pdb_node_pop(99001, 'tags') AS pop_blue;
DELETE FROM pdb_nodes WHERE node_type = 'AtomEdge';

-- configurable record ID generation
SELECT pdb_get_id_strategy('nonexistent_graph') AS default_strategy;
SELECT pdb_set_id_strategy('test_graph', 'uuid');
SELECT length(pdb_generate_id('test_graph')) >= 32 AS uuid_len_ok;
SELECT pdb_set_id_strategy('test_graph', 'serial');
SELECT pdb_generate_id('test_graph') ~ '^[0-9]+$' AS serial_ok;
DELETE FROM pdb_id_config WHERE graph_name = 'test_graph';

-- graph-level variables
SELECT pdb_graph_var_set('test_version', '"1.0"'::jsonb);
SELECT pdb_graph_var_get('test_version') AS var_get;
SELECT pdb_graph_var_exists('test_version') AS exists_true;
SELECT pdb_graph_var_exists('nonexistent_var') AS exists_false;
SELECT pdb_graph_var_delete('test_version') AS deleted;
SELECT pdb_graph_var_get('test_version') IS NULL AS gone;

-- index diagnostic tools
SELECT index_name, is_valid FROM pdb_index_health() WHERE table_name = 'pdb_nodes' ORDER BY 1;
SELECT count(*) FILTER (WHERE table_name = 'pdb_nodes') <= 2 AS unused_within_nodes_indexes FROM pdb_index_unused();
SELECT index_name FROM pdb_index_bloat() WHERE table_name = 'pdb_nodes' ORDER BY 1;

-- index hints
SELECT pdb_add_index_hint('idx_regtest', 'avoid', 'default', 'test') > 0 AS hint_added;
SELECT pdb_should_use_index('idx_regtest') AS should_not_use;
SELECT pdb_add_index_hint('idx_regtest', 'force') > 0 AS hint_forced;
SELECT pdb_should_use_index('idx_regtest') AS should_use;
SELECT pdb_remove_index_hint('idx_regtest') AS hint_removed;
SELECT pdb_should_use_index('nonexistent_idx') AS default_true;

-- fuzzy match / levenshtein
SELECT pdb_levenshtein_distance('kitten', 'sitting') AS lev_dist;
SELECT pdb_fuzzy_search('pdb_nodes'::text, 'node_type'::text, 'test'::text, 0.5::real, 5, 'node_id'::text) AS fuzzy_results;

-- validate cypher
SELECT pdb_validate_cypher('MATCH (n) RETURN n') AS valid_query;
SELECT pdb_validate_cypher('INVALID SYNTAX !!!') AS invalid_query;

-- bulk execute
SELECT pdb_bulk_execute(ARRAY['SELECT 1', 'SELECT 2']) AS bulk_ok;

-- UUID utilities
SELECT pdb_uuid_valid('550e8400-e29b-41d4-a716-446655440000') AS valid_uuid;
SELECT pdb_uuid_valid('not-a-uuid') AS invalid_uuid;

-- list predicates
SELECT pdb_list_all('[1,2,3]'::jsonb, '>', '0'::jsonb) AS all_true;
SELECT pdb_list_any('[0,1,0]'::jsonb, '>', '0'::jsonb) AS any_true;
SELECT pdb_list_none('[0,0,0]'::jsonb, '>', '0'::jsonb) AS none_true;
SELECT pdb_list_single('[0,1,0]'::jsonb, '>', '0'::jsonb) AS single_true;

-- array utilities
SELECT pdb_array_sort('[3,1,2]'::jsonb) AS sorted;

-- map utilities
SELECT pdb_map_flatten('{"a": {"b": 1}}'::jsonb) AS flattened;

-- JSONB sanitize
SELECT pdb_jsonb_sanitize('{"a": 1, "b": "NaN"}'::jsonb) AS sanitized;
SELECT pdb_jsonb_has_special_values('{"a": "Infinity"}'::jsonb) AS has_special;

-- property name validation
SELECT pdb_validate_property_name('valid_name') AS valid_prop;
SELECT pdb_safe_property_name('with spaces!') AS safe_prop;

-- date utilities
SELECT pdb_date_valid('2024-01-15') AS valid_date;
SELECT pdb_date_valid('not-a-date') AS invalid_date;

-- clone node
INSERT INTO pdb_nodes(node_id, node_type, properties) VALUES (77001, 'CloneTest', '{"name": "original"}');
SELECT pdb_clone_node('pdb_nodes'::text, 77001::bigint) > 0 AS cloned;
DELETE FROM pdb_nodes WHERE node_type = 'CloneTest';

-- predicate satisfiability
SELECT pdb_predicate_satisfiable('n.age > 0 AND n.age < 100') AS satisfiable;

-- ==============================================================================
-- Operation progress tracking
-- ==============================================================================
SELECT pdb_operation_start('test_op', 100) AS op_id;
SELECT pdb_operation_update('test_op', 50) AS op_updated;
SELECT (pdb_operation_progress('test_op'))->>'pct' IS NOT NULL AS op_progress_ok;
SELECT pdb_operation_complete('test_op') AS op_complete;

-- ==============================================================================
-- Audit log functions
-- ==============================================================================
-- Returns the new audit-log row id (a monotonic sequence); assert it
-- succeeded rather than the exact value, which depends on how many audit
-- events earlier tests in the schedule logged.
SELECT pdb_audit_log_event('CREATE'::text, 'node'::text, 1::bigint, '{}'::jsonb) > 0 AS audit_logged;
SELECT count(*) AS audit_query_rows FROM pdb_audit_query('CREATE'::text);
SELECT pdb_audit_cleanup(interval '0 seconds') AS audit_cleaned;
-- The audit log's ids: each call draws a later id, and the call gives its
-- transaction a transaction id first, so no transaction holds an audit id
-- while still without one.  The log's id column defaults to the call.
SELECT pdb_audit_next_id() AS audit_id_a \gset
SELECT pdb_audit_next_id() > :audit_id_a AS audit_ids_increase;
BEGIN;
SELECT pg_current_xact_id_if_assigned() IS NULL AS audit_no_xid_before;
SELECT pdb_audit_next_id() > :audit_id_a AS audit_id_drawn;
SELECT pg_current_xact_id_if_assigned() IS NOT NULL AS audit_xid_after;
ROLLBACK;
SELECT pg_get_expr(d.adbin, d.adrelid) LIKE '%pdb_audit_next_id()' AS audit_id_default
  FROM pg_attrdef d
  JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
 WHERE d.adrelid = 'pdb_audit_log'::regclass AND a.attname = 'id';

-- ==============================================================================
-- ID generator functions
-- ==============================================================================
SELECT pdb_id_generator_create('eval_gen'::text, 'sequence'::text) AS gen_created;
SELECT pdb_id_generate('eval_gen') >= 1000 AS id_generated;
SELECT count(*) AS generators_rows FROM pdb_id_generators();
SELECT pdb_id_generator_info('eval_gen') IS NOT NULL AS gen_info_ok;

-- ==============================================================================
-- Query checkpoint functions
-- ==============================================================================

-- ==============================================================================
-- Fine-grained auditing
-- ==============================================================================
SELECT pdb_audit_record('INSERT', 'pdb_nodes', '42', NULL, '{"name":"test"}'::jsonb) > 0 AS audit_record_ok;
SELECT count(*) AS audit_summary_rows FROM pdb_audit_summary();
SELECT pdb_audit_purge('100 years') AS audit_purge;

-- JSONB escape and safe set
SELECT pdb_jsonb_escape_value('hello "world"') AS escaped_val;
SELECT pdb_jsonb_has_special_chars('hello\nworld') AS has_special;

-- multi-case evaluation
SELECT pdb_case_multi_eval(ARRAY[
  ROW('n.age > 30', 'senior')::record,
  ROW('n.age > 18', 'adult')::record
], 'unknown') IS NOT NULL AS case_multi_ok;

-- query context / stack trace
SELECT pdb_push_context('test_context') IS NOT NULL AS push_ok;
SELECT pdb_pop_context() IS NOT NULL AS pop_ok;
SELECT count(*) AS context_rows FROM pdb_query_context();

-- memory profiling
SELECT count(*) FILTER (WHERE context_name = 'TopMemoryContext') AS top_memory_context FROM pdb_memory_contexts();
SELECT pdb_memory_summary() IS NOT NULL AS mem_summary_ok;

-- change notifications
SELECT pdb_enable_change_notifications('pdb_nodes'::text) IS NOT NULL AS notif_enabled;
SELECT pdb_disable_change_notifications('pdb_nodes'::text) IS NOT NULL AS notif_disabled;

-- graph hooks
SELECT count(*) AS hooks_rows FROM pdb_list_hooks();

-- ordered node/edge retrieval

-- faceted search, over three people of whom two share a name
SELECT pdb_create_node(58501, 'Person', '{"name": "W585Dup"}'::jsonb) IS NOT NULL AS person_1,
       pdb_create_node(58502, 'Person', '{"name": "W585Dup"}'::jsonb) IS NOT NULL AS person_2,
       pdb_create_node(58503, 'Person', '{"name": "W585Solo"}'::jsonb) IS NOT NULL AS person_3;
SELECT pdb_faceted_search('Person'::text, '{}'::jsonb) AS faceted;

-- duplicate detection and node fusion
SELECT node_a, node_b, similarity FROM pdb_find_duplicates('Person'::text, 'name'::text) ORDER BY 1, 2;
SELECT node_id FROM pdb_find_exact_duplicates('Person'::text, ARRAY['name']) ORDER BY 1;

-- cursor paginate and top-N (defined in modules/utilities/traversal.sql)
SELECT count(*) AS topn_rows FROM pdb_topn_nodes('node_type'::text, 10);

-- multi-sort (defined in modules/utilities/traversal.sql)
SELECT node_id FROM pdb_multi_sort_nodes('Person'::text, '[{"key":"node_id","dir":"asc"}]'::jsonb, 10);
DELETE FROM pdb_nodes WHERE node_id BETWEEN 58501 AND 58503;

-- external ID mapping
SELECT count(*) AS ext_ids_rows FROM pdb_list_external_ids();

-- external edge ID mapping
SELECT count(*) AS ext_edge_ids_rows FROM pdb_external_edge_ids();

-- projections and virtual edges
SELECT count(*) AS projections_rows FROM pdb_list_projections();

-- query profiling
SELECT count(*) AS profile_history_rows FROM pdb_profile_history(10);

-- result cache

-- geo utilities
-- Two GeoJSON Points, New York and Los Angeles: about 3,935 km apart.  A
-- map that is not GeoJSON is refused (the shape cases below).
SELECT round(pdb_geo_distance('{"type": "Point", "coordinates": [-74.0, 40.7]}'::jsonb,
                              '{"type": "Point", "coordinates": [-118.2, 34.0]}'::jsonb) / 1000) AS geo_dist_km;

-- ==============================================================================
-- Results that lived in an SPI connection's memory
-- ==============================================================================
-- Each function below built what it returns, or what its later calls read,
-- while its SPI connection's context was current, and read it after
-- SPI_finish deleted that context.  Freed memory often still reads right,
-- so the answers are pinned here; test/tap/t/005_algorithm_edge_cases.pl
-- runs every algorithm at a size where a second free aborts the backend.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- PageRank on a graph with no edges: every node keeps the teleport share.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'E373', ARRAY['E373'], jsonb_build_object('i', i)
  FROM generate_series(1, 3) AS i;
SELECT node_id, round(score::numeric, 6) AS score
  FROM pdb_pagerank_stream(0.85, 20)
 ORDER BY node_id;
SELECT node_id, round(pagerank_score::numeric, 6) AS score
  FROM pdb_pagerank(0.85, 20, 10)
 ORDER BY node_id;
-- The streaming form declares its columns, so Cypher can yield them.
SELECT * FROM pdb_cypher('CALL pdb.pagerank.stream() YIELD node_id, score RETURN node_id, round(score * 1000000) / 1000000 AS score ORDER BY node_id');
SELECT * FROM pdb_cypher('CALL pdb.pagerank.stream() YIELD nodeId RETURN nodeId');
-- Every function the catalog leaves without columns (its caller names them
-- in SQL) is refused by name, not inside the SQL it would run; the catalog
-- holds no other.
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CALL pdb.random_sample(''SELECT 1 AS x'', 1, 1.0) YIELD x RETURN x');
\set VERBOSITY default
SELECT string_agg(p.proname, ', ' ORDER BY p.proname) AS rows_without_columns
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace AND p.proretset
   AND p.prorettype = 'record'::regtype
   AND (p.proargmodes IS NULL OR NOT (p.proargmodes && ARRAY['o', 't', 'b']::"char"[]));

-- A single node.
DELETE FROM pdb_nodes WHERE node_id > 1;
SELECT node_id, round(score::numeric, 6) AS score
  FROM pdb_pagerank_stream(0.85, 20);
SELECT node_id, round(pagerank_score::numeric, 6) AS score
  FROM pdb_pagerank(0.85, 20, 10);

-- A path 1-2-3-4.  Label propagation over {2, 3}: the neighbors 1 and 4
-- lie outside the set and carry no label, so every community is one of the
-- set's own (an index below 2), never a value read from an unset slot.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'E373', ARRAY['E373'], jsonb_build_object('i', i)
  FROM generate_series(2, 4) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (1, 1, 2, 'link'), (2, 2, 3, 'link'), (3, 3, 4, 'link');
SELECT count(*) AS rows, bool_and(community_id BETWEEN 0 AND 1) AS own_labels
  FROM pdb_label_propagation_communities(ARRAY[2, 3], 10, 7);

-- An ACL check of a path names the blocked entity it collected.
SET plexaridb.acl_node_predicate = $$node_id <> 3$$;
SELECT pdb_acl_validate_path(
  '[{"id": 1, "type": "node"}, {"id": 3, "type": "node"}, {"id": 4, "type": "node"}]');
RESET plexaridb.acl_node_predicate;

-- An unknown algorithm is named in the error, not read from freed memory.
SELECT pdb_project_subgraph('e373', 'no_such_algorithm', 1);

-- A subgraph name is folded to lower case, as its unquoted table names are,
-- so a mixed-case name is found again by every function that takes it.
SELECT pdb_project_subgraph_from_nodes('E577Sub', ARRAY[1, 2]::bigint[]) AS projected;
SELECT pdb_project_subgraph_from_nodes('e577sub', ARRAY[1]::bigint[]);
SELECT node_count, edge_count FROM pdb_subgraph_stats('E577SUB');
SELECT pdb_drop_subgraph('E577Sub') AS dropped;
SELECT to_regclass('plexaridb.pdb_projected_e577sub_nodes') IS NULL AS gone;
-- A name long enough that PostgreSQL would cut both table names to one
-- identifier is refused; the longest name that fits is accepted.
SELECT pdb_project_subgraph_from_nodes(repeat('a', 44), ARRAY[1]::bigint[]);
SELECT pdb_project_subgraph_from_nodes(repeat('b', 43), ARRAY[1, 2]::bigint[]) AS projected;
SELECT pdb_drop_subgraph(repeat('b', 43)) AS dropped;

-- The traversal cursor's later calls read the state its first call built.
SELECT node_id, depth, node_type, has_more,
       cursor_state->'frontier' AS frontier
  FROM pdb_traversal_cursor(2, 10, 'outgoing', 1)
 ORDER BY node_id;

-- A level larger than the batch is returned in batches: its remainder stays
-- in the cursor_state, and the next calls return it before the level below
-- is expanded.  A star of five leaves read two at a time gives every leaf
-- once, in node id order, then the leaves' own neighbours at depth 2.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'CurStar', ARRAY['CurStar'], '{}'::jsonb FROM generate_series(931000, 931006) AS i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 931000 + i, 931000, 931000 + i, 'star' FROM generate_series(1, 5) AS i
UNION ALL SELECT 931010, 931005, 931006, 'star';
SELECT node_id, depth, has_more, cursor_state->'remainder' AS remainder
  FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2) ORDER BY node_id;
SELECT cursor_state AS curstar FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2) LIMIT 1 \gset
SELECT node_id, depth, has_more, cursor_state->'remainder' AS remainder
  FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2, :'curstar'::jsonb) ORDER BY node_id;
SELECT cursor_state AS curstar FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2, :'curstar'::jsonb) LIMIT 1 \gset
SELECT node_id, depth, has_more, cursor_state->'remainder' AS remainder
  FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2, :'curstar'::jsonb) ORDER BY node_id;
SELECT cursor_state AS curstar FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2, :'curstar'::jsonb) LIMIT 1 \gset
SELECT node_id, depth, has_more, cursor_state->'frontier' AS frontier
  FROM pdb_traversal_cursor(931000, 2, 'outgoing', 2, :'curstar'::jsonb) ORDER BY node_id;

-- A cursor_state whose arrays are longer than the batch is read at their
-- own length, not copied past an array sized by the batch.
SELECT count(*) AS from_long_frontier, bool_and(depth = 1) AS depth_one
  FROM pdb_traversal_cursor(931000, 1, 'outgoing', 2,
         jsonb_build_object('depth', 0,
                            'frontier', (SELECT jsonb_agg(g) FROM generate_series(930000, 950000) g),
                            'visited', (SELECT jsonb_agg(g) FROM generate_series(930000, 931000) g)));
SELECT pdb_traversal_cursor(931000, 1, 'outgoing', 2, '{"depth": 0, "frontier": ["x"]}');
DELETE FROM pdb_edges WHERE edge_type = 'star';
DELETE FROM pdb_nodes WHERE node_type = 'CurStar';

-- ==============================================================================
-- JSON Pointer (RFC 6901) and JSON Patch (RFC 6902)
-- ==============================================================================
-- A pointer token reads "~1" as "/" and then "~0" as "~"; "" is the whole
-- document.  RFC 6901 section 5's examples:
SELECT ptr, pdb_json_pointer_get(
         '{"foo": ["bar", "baz"], "": 0, "a/b": 1, "c%d": 2, "e^f": 3, "g|h": 4,
           "i\\j": 5, "k\"l": 6, " ": 7, "m~n": 8}'::jsonb,
         pdb_json_pointer_decode(ptr)) AS value
  FROM unnest(ARRAY['', '/foo', '/foo/0', '/', '/a~1b', '/c%d', '/e^f', '/g|h',
                    '/i\j', '/k"l', '/ ', '/m~0n', '/~01', '/foo/-', '/foo/01']) AS ptr;
-- The encoder writes every key back to the pointer that names it.
SELECT k, pdb_json_pointer_encode(ARRAY[k]) AS ptr,
       pdb_json_pointer_decode(pdb_json_pointer_encode(ARRAY[k])) = ARRAY[k] AS round_trip
  FROM unnest(ARRAY['a/b', 'm~n', '~1', '/~', '', 'plain']) AS k;

CREATE FUNCTION pg_temp.patch_try(doc jsonb, patch jsonb) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN pdb_json_patch(doc, patch)::text;
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
END;
$$;
-- The RFC 6902 appendix A examples, paths with escaped keys ("~1" for
-- "/", "~0" for "~"), and the whole-document path; each answer beside the
-- one RFC 6902 gives.
CREATE TEMP TABLE patch_cases (n int, name text, doc jsonb, patch jsonb, want text);
INSERT INTO patch_cases VALUES
  (1, 'A.1 add an object member', '{"foo": "bar"}', '[{"op": "add", "path": "/baz", "value": "qux"}]', '{"baz": "qux", "foo": "bar"}'),
  (2, 'A.2 add an array element', '{"foo": ["bar", "baz"]}', '[{"op": "add", "path": "/foo/1", "value": "qux"}]', '{"foo": ["bar", "qux", "baz"]}'),
  (3, 'A.3 remove an object member', '{"baz": "qux", "foo": "bar"}', '[{"op": "remove", "path": "/baz"}]', '{"foo": "bar"}'),
  (4, 'A.4 remove an array element', '{"foo": ["bar", "qux", "baz"]}', '[{"op": "remove", "path": "/foo/1"}]', '{"foo": ["bar", "baz"]}'),
  (5, 'A.5 replace a value', '{"baz": "qux", "foo": "bar"}', '[{"op": "replace", "path": "/baz", "value": "boo"}]', '{"baz": "boo", "foo": "bar"}'),
  (6, 'A.6 move a value', '{"foo": {"bar": "baz", "waldo": "fred"}, "qux": {"corge": "grault"}}', '[{"op": "move", "from": "/foo/waldo", "path": "/qux/thud"}]', '{"foo": {"bar": "baz"}, "qux": {"thud": "fred", "corge": "grault"}}'),
  (7, 'A.7 move an array element', '{"foo": ["all", "grass", "cows", "eat"]}', '[{"op": "move", "from": "/foo/1", "path": "/foo/3"}]', '{"foo": ["all", "cows", "eat", "grass"]}'),
  (8, 'A.8 test a value: success', '{"baz": "qux", "foo": ["a", 2, "c"]}', '[{"op": "test", "path": "/baz", "value": "qux"}, {"op": "test", "path": "/foo/1", "value": 2}]', '{"baz": "qux", "foo": ["a", 2, "c"]}'),
  (9, 'A.9 test a value: error', '{"baz": "qux"}', '[{"op": "test", "path": "/baz", "value": "bar"}]', 'ERROR: JSON Patch test failed at "/baz"'),
  (10, 'A.10 add a nested member object', '{"foo": "bar"}', '[{"op": "add", "path": "/child", "value": {"grandchild": {}}}]', '{"foo": "bar", "child": {"grandchild": {}}}'),
  (11, 'A.11 ignore unrecognized elements', '{"foo": "bar"}', '[{"op": "add", "path": "/baz", "value": "qux", "xyz": 123}]', '{"baz": "qux", "foo": "bar"}'),
  (12, 'A.12 add to a nonexistent target', '{"foo": "bar"}', '[{"op": "add", "path": "/baz/bat", "value": "qux"}]', 'ERROR: JSON Patch add at "/baz/bat": its parent does not exist or is not a container'),
  (14, 'A.14 ~ escape ordering', '{"/": 9, "~1": 10}', '[{"op": "test", "path": "/~01", "value": 10}]', '{"/": 9, "~1": 10}'),
  (15, 'A.15 a string is not a number', '{"/": 9, "~1": 10}', '[{"op": "test", "path": "/~01", "value": "10"}]', 'ERROR: JSON Patch test failed at "/~01"'),
  (16, 'A.16 add an array value', '{"foo": ["bar"]}', '[{"op": "add", "path": "/foo/-", "value": ["abc", "def"]}]', '{"foo": ["bar", ["abc", "def"]]}'),
  (20, 'replace at /a~1b', '{"a/b": 1, "a": {"b": 1}}', '[{"op": "replace", "path": "/a~1b", "value": 2}]', '{"a": {"b": 1}, "a/b": 2}'),
  (21, 'replace at /m~0n', '{"m~n": 1}', '[{"op": "replace", "path": "/m~0n", "value": 2}]', '{"m~n": 2}'),
  (22, 'copy from /a~1b', '{"a/b": 1}', '[{"op": "copy", "from": "/a~1b", "path": "/c~0d"}]', '{"a/b": 1, "c~d": 1}'),
  (23, 'replace the whole document', '{"foo": 1}', '[{"op": "replace", "path": "", "value": [1]}]', '[1]'),
  (24, 'remove a missing member', '{"foo": 1}', '[{"op": "remove", "path": "/bar"}]', 'ERROR: JSON Patch remove at "/bar": nothing is there'),
  (25, 'replace a missing member', '{"foo": 1}', '[{"op": "replace", "path": "/bar", "value": 1}]', 'ERROR: JSON Patch replace at "/bar": nothing is there'),
  (26, 'add past the end of an array', '{"foo": [1]}', '[{"op": "add", "path": "/foo/2", "value": 1}]', 'ERROR: JSON Patch add at "/foo/2": "2" is not an index of the array'),
  (27, 'move into its own child', '{"a": {"b": 1}}', '[{"op": "move", "from": "/a", "path": "/a/c"}]', 'ERROR: JSON Patch move from "/a" into its own child "/a/c"'),
  (28, 'a path without a leading slash', '{"foo": 1}', '[{"op": "remove", "path": "foo"}]', 'ERROR: JSON Pointer "foo" must be empty or start with "/"'),
  (29, 'an invalid escape', '{"foo": 1}', '[{"op": "remove", "path": "/f~2oo"}]', 'ERROR: JSON Pointer "/f~2oo" holds "~" not followed by 0 or 1'),
  (30, 'two leading slashes name the key ""', '{"": {"x": 1}}', '[{"op": "remove", "path": "//x"}]', '{"": {}}');
SELECT n, name, pg_temp.patch_try(doc, patch) AS answer,
       pg_temp.patch_try(doc, patch) = want AS right_answer
  FROM patch_cases ORDER BY n;
DROP TABLE patch_cases;

-- A diff applied to the old document gives the new one, keys holding "/"
-- and "~" included, and its paths are encoded pointers.
SELECT pdb_json_diff('{"a/b": 1, "m~n": 3}', '{"a/b": 2, "x~/y": 4}') AS diff;
SELECT pdb_json_patch(o, pdb_json_diff(o, n)) = n AS round_trip
  FROM (VALUES ('{"a/b": 1, "m~n": 3, "a": {"b": 0}}'::jsonb, '{"a/b": 2, "x~/y": 4, "a": {"b": 0}}'::jsonb),
               ('{"": 1}', '{"/": 1}'),
               ('[1, 2]', '{"k": [1, 2]}'),
               ('{"k": 1}', '{"k": 1}')) AS v(o, n);

-- pdb_node_patch writes as a property write: the engine's own keys are
-- refused, a top-level null removes its key, a value is checked, and the
-- properties stay a map.
SELECT pdb_create_node(940001, 'JP400', '{"k": 1, "a/b": 2}'::jsonb) IS NOT NULL AS created;
CREATE FUNCTION pg_temp.node_patch_try(patch jsonb) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN pdb_node_patch(940001, patch)::text;
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR: ' || SQLERRM;
END;
$$;
SELECT w, pg_temp.node_patch_try(p) AS answer FROM (VALUES
  ('add /_labels', '[{"op": "add", "path": "/_labels", "value": ["X"]}]'::jsonb),
  ('add /_id', '[{"op": "add", "path": "/_id", "value": 5}]'),
  ('add /_rev', '[{"op": "add", "path": "/_rev", "value": 5}]'),
  ('replace the whole map with an engine key', '[{"op": "replace", "path": "", "value": {"k": 1, "_uuid": "u"}}]'),
  ('replace the whole map with a list', '[{"op": "replace", "path": "", "value": [1]}]'),
  ('add a node-shaped value', '[{"op": "add", "path": "/n", "value": {"_id": 1, "_labels": ["A"]}}]'),
  ('replace /a~1b, add a user _-key, null one key', '[{"op": "replace", "path": "/a~1b", "value": 3}, {"op": "add", "path": "/_x", "value": 1}, {"op": "replace", "path": "/k", "value": null}]')
) AS t(w, p);
SELECT properties FROM pdb_nodes WHERE node_id = 940001;
DELETE FROM pdb_nodes WHERE node_id = 940001;

-- ==============================================================================
-- The store-backed algorithms answer for the caller's snapshot
-- ==============================================================================
-- PageRank, betweenness, closeness and the typed triangle count compute over
-- the graph store's base when it answers for the snapshot: nothing written
-- since the build (graph_store_answers_snapshot).  After a write they read
-- a graph built for the snapshot (plexaridb.snapshot_graph), or, with that
-- setting off, take their SQL path.  The node and relationship scan
-- counters tell the paths apart: the store path scans neither table.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
CREATE TEMP VIEW e412_answers AS
SELECT (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_pagerank(0.85, 20, 10)) AS pagerank,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_betweenness_centrality(10, 0)) AS betweenness,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_closeness_centrality(10)) AS closeness,
       pdb_triangle_count_typed('E412', true) AS triangles,
       (SELECT array_agg(node_id ORDER BY node_id)
          FROM pdb_pagerank_stream(0.85, 20)) AS stream;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'E412', ARRAY['E412'] FROM generate_series(10, 13) AS i;
SELECT count(pdb_create_edge(a, b, 'E412', '{}'::jsonb)) AS e412_edges
  FROM (VALUES (10, 11), (11, 12), (12, 10), (12, 13)) AS v(a, b);
SELECT public.test_store_build() IS NOT NULL AS e412_built;
-- Nothing written since the build: the store answers, no table is scanned.
SELECT pdb_tam_node_scans() AS e412_n0, pdb_tam_topology_scans() AS e412_t0 \gset
SELECT (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_pagerank(0.85, 20, 10)) AS pagerank,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_betweenness_centrality(10, 0)) AS betweenness,
       (SELECT array_agg(node_id ORDER BY node_id) FROM pdb_closeness_centrality(10)) AS closeness,
       pdb_triangle_count_typed('E412', true) AS triangles;
SELECT pdb_tam_node_scans() - :e412_n0 AS store_path_node_scans,
       pdb_tam_topology_scans() - :e412_t0 AS store_path_relationship_scans;
-- Writes only adding: a node, and a relationship closing a second
-- triangle.  The answers take them in, read from the snapshot graph with no
-- scan of the nodes, and the SQL path answers the same.
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (14, 'E412', ARRAY['E412']);
SELECT count(pdb_create_edge(13, 11, 'E412', '{}'::jsonb)) AS e412_edge_added;
SELECT pdb_snapshot_graph_builds() AS e412_b0 \gset
SELECT pagerank, betweenness, closeness, triangles, stream FROM e412_answers;
SELECT pdb_snapshot_graph_builds() > :e412_b0 AS snapshot_graph_read;
SET plexaridb.snapshot_graph = off;
SELECT pdb_tam_node_scans() AS e412_n0 \gset
SELECT pagerank, betweenness, closeness, triangles, stream FROM e412_answers;
SELECT pdb_tam_node_scans() - :e412_n0 > 0 AS sql_path_scans_nodes;
RESET plexaridb.snapshot_graph;
-- Built again, the store answers the same (each triangle counted once on
-- both paths); then every row deleted and a path 1 -> 2 -> 3 written: the
-- answers are the path's, as the stream's are.
SELECT public.test_store_build() IS NOT NULL AS e412_rebuilt;
SELECT pdb_tam_node_scans() AS e412_n0 \gset
SELECT pagerank, betweenness, closeness, triangles FROM e412_answers;
SELECT pdb_tam_node_scans() - :e412_n0 AS store_path_node_scans_without_stream;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT i, 'E412', ARRAY['E412'] FROM generate_series(1, 3) AS i;
SELECT count(pdb_create_edge(a, b, 'E412', '{}'::jsonb)) AS e412_path
  FROM (VALUES (1, 2), (2, 3)) AS v(a, b);
SELECT pagerank, betweenness, closeness, triangles, stream FROM e412_answers;
DROP VIEW e412_answers;

-- ==============================================================================
-- A JSON or Cypher argument of the wrong shape is refused
-- ==============================================================================
-- Read in the wrong shape, each of these used to answer as though asked for
-- nothing -- no rows, 0, NULL, a default, a load reported complete -- and
-- now raises, naming the argument.  Each case prints its SQLSTATE and the
-- message's first words, or the answer it gave.
CREATE FUNCTION pg_temp.w585_shape(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE 'SELECT (' || q || ')::text' INTO r;
    RETURN 'answered ' || coalesce(r, 'NULL');
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ' ' || left(SQLERRM, 70);
END $$;
SELECT pdb_create_node(585101, 'W585Shape', '{"name": "a"}'::jsonb);
SELECT c.ord, c.what, pg_temp.w585_shape(c.q) AS outcome
FROM (VALUES
  (1,  'union-find edge as an object',  $q$pdb_count_components('[{"from": 1, "to": 2}]')$q$),
  (2,  'union-find edges as an object', $q$(SELECT count(*) FROM pdb_union_find('{"a": 1}'))$q$),
  (3,  'import, a misspelt key',        $q$pdb_import_json('{"node": [{"id": 585102}]}')$q$),
  (4,  'import, a bare list',           $q$pdb_import_json('[{"id": 585102}]')$q$),
  (5,  'import, a node without an id',  $q$pdb_import_json('{"nodes": [{"label": "W585Shape"}]}')$q$),
  (6,  'multi-source, a misspelt key',  $q$pdb_multi_source_import('{"source": []}')$q$),
  (7,  'fast import, nodes as a map',   $q$pdb_import_fast('{"nodes": {"id": 1}}')$q$),
  (8,  'partition, a bare list',        $q$(SELECT count(*) FROM pdb_import_partition('[1, 2]'))$q$),
  (9,  'list predicate on a map',       $q$pdb_list_any('{"a": 1}', '>', '0')$q$),
  (10, 'line length of a map',          $q$pdb_geojson_length_km('{"w585": 1}')$q$),
  (11, 'distance to a line',            $q$pdb_geo_distance('{"type": "Point", "coordinates": [0, 0]}', '{"type": "LineString", "coordinates": [[0, 0], [1, 1]]}')$q$),
  (12, 'closest point, a MultiPoint',   $q$pdb_closest_point(0, 0, '{"type": "MultiPoint", "coordinates": [[1, 1]]}')$q$),
  (13, 'options as a list',             $q$pdb_bolt_connection_string('example.org', '[1, 2]')$q$),
  (14, 'filter as a list',              $q$(SELECT deleted_nodes FROM pdb_delete_nodes_by_type('W585Shape', '[1]'))$q$),
  (15, 'SQL for Cypher, estimate',      $q$pdb_estimate_query_memory('SELECT 1')$q$),
  (16, 'SQL for Cypher, index advice',  $q$pdb_suggest_index('SELECT 1')$q$),
  (17, 'SQL for Cypher, memory',        $q$pdb_profile_memory('SELECT 1')$q$),
  (18, 'SQL for Cypher, cursor',        $q$pdb_cypher_cursor_open('w585c', 'SELECT 1')$q$),
  (19, 'labels of a list',              $q$pdb_gql_labels('[1, 2]')$q$),
  (20, 'label of a plain map',          $q$pdb_gql_label('{"name": "a"}')$q$),
  (21, 'projection, a list of labels',  $q$pdb_mem_project('w585p', '{"node_types": ["W585Shape"]}')$q$),
  (22, 'projection, a misspelt key',    $q$pdb_projection_create('w585p', '{"node_type": "W585Shape"}')$q$),
  (23, 'view filter as a list',         $q$pdb_graphview_filter_node_count('[1]')$q$),
  (24, 'depth filter, a bare label',    $q$(SELECT count(*) FROM pdb_bfs_filtered(585101, 2, '{"1": "Person"}'))$q$),
  (25, 'cursor state, an empty map',    $q$(SELECT count(*) FROM pdb_traversal_cursor(585101, 10, 'both', 3, '{}'))$q$),
  (26, 'graph project, a list',         $q$pdb_graph_project('w585g', '[1]')$q$),
  (27, 'sort keys as a map',            $q$(SELECT count(*) FROM pdb_multi_sort_nodes('W585Shape', '{"key": "name"}'))$q$),
  (28, 'bounding box as a map',         $q$pdb_point_in_bbox(0, 0, '{"w": 1}')$q$)
) AS c(ord, what, q)
ORDER BY c.ord;

-- The same functions given the shape they take still answer.
SELECT c.ord, c.what, pg_temp.w585_shape(c.q) AS outcome
FROM (VALUES
  (1, 'union-find pairs',          $q$pdb_count_components('[[1, 2], [3, 4]]')$q$),
  (2, 'list predicate on a list',  $q$pdb_list_any('[0, 1]', '>', '0')$q$),
  (3, 'line length',               $q$round(pdb_geojson_length_km('{"type": "LineString", "coordinates": [[0, 0], [0, 1]]}')::numeric)$q$),
  (4, 'labels of a node',          $q$pdb_gql_labels('{"_id": 1, "_labels": ["A", "B"]}')$q$),
  (5, 'label of a node without one', $q$pdb_gql_label('{"_id": 1, "_labels": []}')$q$),
  (6, 'filter as a map',           $q$(SELECT deleted_nodes FROM pdb_delete_nodes_by_type('W585Shape', '{"name": "zz"}'))$q$),
  (7, 'Cypher estimate',           $q$pdb_estimate_query_memory('MATCH (n) RETURN n') ? 'estimate'$q$),
  (8, 'depth filter as lists',     $q$(SELECT count(*) FROM pdb_bfs_filtered(585101, 2, '{"1": ["Person"]}'))$q$)
) AS c(ord, what, q)
ORDER BY c.ord;
DELETE FROM pdb_nodes WHERE node_id = 585101;


-- An options map refuses a key its function does not read: a misspelt
-- option is refused, naming it, rather than dropped for its default.  One
-- case per family, each beside the same call with the key spelt right.
-- (Case 8 passes its key check and stops at the next, the graph's name.)
COPY (SELECT 'name,kind' UNION ALL SELECT 'a,x' UNION ALL SELECT 'b,y')
  TO '/tmp/w585_options.csv';
SELECT c.ord, c.what, pg_temp.w585_shape(c.q) AS outcome
FROM (VALUES
  (1,  'export, misspelt',        $q$pdb_export_json('{"limt": 1}') IS NOT NULL$q$),
  (2,  'export',                  $q$pdb_export_json('{"limit": 1, "label": "W585None"}') IS NOT NULL$q$),
  (3,  'projection, misspelt',    $q$pdb_graph_project_estimate('{"max_node": 10}') IS NOT NULL$q$),
  (4,  'projection',              $q$pdb_graph_project_estimate('{"max_nodes": 10}') IS NOT NULL$q$),
  (5,  'Bolt config, misspelt',   $q$pdb_bolt_connection_string('example.org', '{"prot": 7688}') IS NOT NULL$q$),
  (6,  'Bolt config',             $q$pdb_bolt_connection_string('example.org', '{"port": 7688}') IS NOT NULL$q$),
  (7,  'GDS config, misspelt',    $q$pdb_gds_run('w585_none', 'pagerank', 'stream', '{"maxIteration": 5}')$q$),
  (8,  'GDS config',              $q$pdb_gds_run('w585_none', 'pagerank', 'stream', '{"maxIterations": 5}')$q$),
  (9,  'traversal, misspelt',     $q$(SELECT count(*) FROM pdb_dfs_unique(585101, 1, 'global', 'outgoing', NULL, '{"max_visit": 5}'))$q$),
  (10, 'traversal',               $q$(SELECT count(*) FROM pdb_dfs_unique(585101, 1, 'global', 'outgoing', NULL, '{"max_visits": 5}'))$q$),
  (11, 'vector, misspelt',        $q$pdb_vector_validate_all('{"sample_limt": 1}') IS NOT NULL$q$),
  (12, 'vector',                  $q$pdb_vector_validate_all('{"sample_limit": 1}') IS NOT NULL$q$),
  (13, 'vector DDL, misspelt',    $q$pdb_vector_ddl_execute('CREATE VECTOR INDEX w585v FOR (n:W585Shape) ON (n.e) OPTIONS {dimz: 3}')$q$),
  (14, 'schema, misspelt',        $q$pdb_schema_assert('{"node_index": []}') IS NOT NULL$q$),
  (15, 'schema',                  $q$pdb_schema_assert('{"node_indexes": []}') IS NOT NULL$q$),
  (16, 'CSV rows, misspelt',      $q$(SELECT count(*) FROM pdb_load_csv_rows('/tmp/w585_options.csv', '{"delimeter": ","}'))$q$),
  (17, 'CSV rows',                $q$(SELECT count(*) FROM pdb_load_csv_rows('/tmp/w585_options.csv', '{"delimiter": ","}'))$q$),
  (18, 'CSV batches, misspelt',   $q$pdb_load_csv_batched('/tmp/w585_options.csv', 'create_nodes', NULL, 10, '{"default_lable": "W585Csv"}') IS NOT NULL$q$),
  (19, 'CSV batches',             $q$pdb_load_csv_batched('/tmp/w585_options.csv', 'create_nodes', NULL, 10, '{"default_label": "W585Csv", "id_field": "nid", "delimiter": ","}')->>'processed'$q$),
  (20, 'no options at all',       $q$pdb_dfs_profile(585101, 2, '{"anything": 1}') IS NOT NULL$q$)
) AS c(ord, what, q)
ORDER BY c.ord;
SELECT count(*) AS csv_nodes FROM pdb_nodes WHERE node_type = 'W585Csv';
DELETE FROM pdb_nodes WHERE node_type = 'W585Csv';

-- pdb_profile_memory counts the rows its query returns, and a query that
-- fails raises its error rather than profiling as zero rows.
SELECT pdb_cypher('CREATE (:W585Person {name: "a"}), (:W585Person {name: "b"}), (:W585Person {name: "c"})')->'nodes_created' AS created;
SELECT pdb_profile_memory('MATCH (p:W585Person) RETURN p.name')->'rows' AS profiled_rows;
SELECT pdb_profile_memory('MATCH (p:W585Person) RETURN 1 / 0') IS NOT NULL AS profiled_a_failure;
SELECT pdb_cypher('MATCH (p:W585Person) DETACH DELETE p')->'nodes_deleted' AS deleted;

-- ---------------------------------------------------------------------------
-- PostgreSQL's row security under a view that runs with its owner's rights,
-- which the enterprise masking views rely on.  It uses no extension object,
-- and sits on the main schedule so every supported PostgreSQL version runs
-- it.  A policy's subqueries read as the view's owner, through a chain of
-- three tables, while current_user stays the reader; a policy written TO a
-- role is matched against the owner, not the reader; a prepared statement
-- reused across SET ROLE judges the role at each execution; and an owner
-- without SELECT on a table a policy reads fails the view (closed).
-- ---------------------------------------------------------------------------
SET client_min_messages = warning;
DROP ROLE IF EXISTS w628p_owner;
DROP ROLE IF EXISTS w628p_a;
DROP ROLE IF EXISTS w628p_b;
RESET client_min_messages;
CREATE ROLE w628p_owner NOLOGIN;
CREATE ROLE w628p_a;
CREATE ROLE w628p_b;
CREATE TABLE public.w628p_n (id int, tenant text);   -- the nodes
CREATE TABLE public.w628p_t (id int, a int, b int);  -- relationships between them
CREATE TABLE public.w628p_p (id int, secret text);   -- the relationships' payload
INSERT INTO public.w628p_n VALUES (1, 'w628p_a'), (2, 'w628p_a'), (3, 'w628p_b');
INSERT INTO public.w628p_t VALUES (10, 1, 2), (11, 1, 3);
INSERT INTO public.w628p_p VALUES (10, 's10'), (11, 's11');
ALTER TABLE public.w628p_n ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.w628p_t ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.w628p_p ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.w628p_n FORCE ROW LEVEL SECURITY;
ALTER TABLE public.w628p_t FORCE ROW LEVEL SECURITY;
ALTER TABLE public.w628p_p FORCE ROW LEVEL SECURITY;
CREATE POLICY w628p_own ON public.w628p_n USING (tenant = current_user);
CREATE POLICY w628p_ends ON public.w628p_t
    USING (EXISTS (SELECT 1 FROM public.w628p_n n WHERE n.id = a)
           AND EXISTS (SELECT 1 FROM public.w628p_n n WHERE n.id = b));
CREATE POLICY w628p_follows ON public.w628p_p
    USING (EXISTS (SELECT 1 FROM public.w628p_t t WHERE t.id = w628p_p.id));
GRANT SELECT ON public.w628p_n, public.w628p_t, public.w628p_p TO w628p_owner;
CREATE VIEW public.w628p_v WITH (security_barrier) AS
SELECT p.id, p.secret, current_user AS reader FROM public.w628p_p p;
ALTER VIEW public.w628p_v OWNER TO w628p_owner;
GRANT SELECT ON public.w628p_v TO w628p_a, w628p_b;
-- Three levels, each judged for the reader: a sees the relationship whose
-- two ends it owns; b owns one end of the other, so sees none.
SET ROLE w628p_a;
SELECT id, secret, reader FROM public.w628p_v ORDER BY id;
RESET ROLE;
SET ROLE w628p_b;
SELECT count(*) AS b_rows FROM public.w628p_v;
RESET ROLE;
PREPARE w628p_q AS SELECT string_agg(id::text, ',' ORDER BY id) AS ids FROM public.w628p_v;
SET ROLE w628p_a;
EXECUTE w628p_q;
SET ROLE w628p_b;
EXECUTE w628p_q;
RESET ROLE;
-- A RESTRICTIVE policy TO the reader on the innermost table: a direct read
-- by the reader applies it, the view does not (matched against the owner).
CREATE POLICY w628p_to_a ON public.w628p_n AS RESTRICTIVE TO w628p_a USING (id <> 2);
GRANT SELECT ON public.w628p_n TO w628p_a;
SET ROLE w628p_a;
SELECT string_agg(id::text, ',' ORDER BY id) AS direct_nodes FROM public.w628p_n;
EXECUTE w628p_q;
RESET ROLE;
REVOKE SELECT ON public.w628p_n FROM w628p_a;
DROP POLICY w628p_to_a ON public.w628p_n;
-- The owner without SELECT on the innermost table: the view fails.
REVOKE SELECT ON public.w628p_n FROM w628p_owner;
SET ROLE w628p_a;
\set VERBOSITY terse
EXECUTE w628p_q;
\set VERBOSITY default
RESET ROLE;
DEALLOCATE w628p_q;
DROP VIEW public.w628p_v;
DROP TABLE public.w628p_p, public.w628p_t, public.w628p_n;
DROP ROLE w628p_a;
DROP ROLE w628p_b;
DROP ROLE w628p_owner;

-- Clean up
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_edge_cases tests completed' as status;
