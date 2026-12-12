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

-- Test batch data import functions
-- Bulk/batch data import for large graphs

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

---------------------------------------------------
-- Section 1: pdb_batch_create_nodes - basic
---------------------------------------------------

-- Batch create 5 nodes
SELECT pdb_batch_create_nodes(
    ARRAY[100,101,102,103,104]::bigint[],
    ARRAY['Person','Person','Person','Company','Company'],
    ARRAY['{"name":"Alice","age":30}','{"name":"Bob","age":25}','{"name":"Charlie","age":35}','{"name":"TechCorp","employees":100}','{"name":"DataCo","employees":50}']::jsonb[]
);

-- Verify all 5 nodes exist
SELECT count(*) AS node_count FROM pdb_nodes WHERE node_id BETWEEN 100 AND 104;

-- Verify properties are correct
SELECT node_id, node_type, properties->>'name' AS name
FROM pdb_nodes WHERE node_id BETWEEN 100 AND 104 ORDER BY node_id;

---------------------------------------------------
-- Section 2: pdb_batch_create_nodes - upsert
---------------------------------------------------

-- Update 2 existing nodes (upsert)
SELECT pdb_batch_create_nodes(
    ARRAY[100,101]::bigint[],
    ARRAY['Person','Developer'],
    ARRAY['{"name":"Alice","age":31}','{"name":"Bob","age":26,"role":"dev"}']::jsonb[]
);

-- Verify updated values
SELECT node_id, node_type, properties->>'age' AS age
FROM pdb_nodes WHERE node_id IN (100,101) ORDER BY node_id;

---------------------------------------------------
-- Section 3: pdb_batch_create_edges - basic
---------------------------------------------------

-- Batch create 4 edges
SELECT pdb_batch_create_edges(
    ARRAY[100,100,101,102]::bigint[],
    ARRAY[101,102,102,103]::bigint[],
    ARRAY['KNOWS','KNOWS','KNOWS','WORKS_AT'],
    ARRAY['{"since":2020}','{"since":2021}','{"since":2019}','{"role":"engineer"}']::jsonb[]
);

-- Verify 4 edges exist
SELECT count(*) AS edge_count FROM pdb_edges;

-- Verify edge details
SELECT from_node, to_node, edge_type, properties->>'since' AS since
FROM pdb_edges ORDER BY from_node, to_node;

---------------------------------------------------
-- Section 4: pdb_batch_create_nodes - empty array
---------------------------------------------------

SELECT pdb_batch_create_nodes(
    ARRAY[]::bigint[],
    ARRAY[]::text[],
    ARRAY[]::jsonb[]
);

---------------------------------------------------
-- Section 5: pdb_import_json - basic
---------------------------------------------------

-- Clean slate for JSON import test
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_import_json('
{
    "nodes": [
        {"id": 200, "label": "City", "properties": {"name": "New York", "pop": 8336817}},
        {"id": 201, "label": "City", "properties": {"name": "Los Angeles", "pop": 3979576}},
        {"id": 202, "label": "City", "properties": {"name": "Chicago", "pop": 2693976}}
    ],
    "edges": [
        {"from": 200, "to": 201, "label": "CONNECTED_TO", "properties": {"distance": 2789}},
        {"from": 200, "to": 202, "label": "CONNECTED_TO", "properties": {"distance": 790}},
        {"from": 201, "to": 202, "label": "CONNECTED_TO", "properties": {"distance": 2015}}
    ]
}
'::jsonb);

-- Verify nodes
SELECT count(*) AS node_count FROM pdb_nodes;
SELECT node_id, node_type, properties->>'name' AS name
FROM pdb_nodes ORDER BY node_id;

-- Verify edges
SELECT count(*) AS edge_count FROM pdb_edges;
SELECT from_node, to_node, edge_type, properties->>'distance' AS distance
FROM pdb_edges ORDER BY from_node, to_node;

---------------------------------------------------
-- Section 6: pdb_import_json - nodes only
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT pdb_import_json('
{
    "nodes": [
        {"id": 300, "label": "Tag", "properties": {"name": "postgres"}},
        {"id": 301, "label": "Tag", "properties": {"name": "graph"}}
    ]
}
'::jsonb);

SELECT count(*) AS node_count FROM pdb_nodes;

---------------------------------------------------
-- Section 7: pdb_import_json - with "type" key for edges
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Some tools export "type" instead of "label" for edges
SELECT pdb_import_json('
{
    "nodes": [
        {"id": 400, "label": "A"},
        {"id": 401, "label": "B"}
    ],
    "edges": [
        {"from": 400, "to": 401, "type": "LINK"}
    ]
}
'::jsonb);

SELECT from_node, to_node, edge_type FROM pdb_edges;

---------------------------------------------------
-- Section 8: Error cases
---------------------------------------------------

-- Array length mismatch (should error)
DO $$
BEGIN
    PERFORM pdb_batch_create_nodes(
        ARRAY[1,2]::bigint[],
        ARRAY['A']::text[],
        ARRAY['{}'::jsonb]
    );
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: array mismatch caught: %', SQLERRM;
END;
$$;

-- Negative node_id (should error)
DO $$
BEGIN
    PERFORM pdb_batch_create_nodes(
        ARRAY[-1]::bigint[],
        ARRAY['Bad']::text[],
        ARRAY['{}'::jsonb]
    );
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: negative node_id caught: %', SQLERRM;
END;
$$;

-- ==============================================================================
-- Batch import functions
-- ==============================================================================
SELECT pdb_import_nodes_batch('[{"node_id": 99001, "label": "BatchTest", "properties": {"name": "A"}},{"node_id": 99002, "label": "BatchTest", "properties": {"name": "B"}}]'::jsonb) AS nodes_imported;
SELECT count(*) AS batch_nodes FROM pdb_nodes WHERE node_type = 'BatchTest';
SELECT pdb_import_edges_batch('[{"from": 99001, "to": 99002, "type": "BATCH_LINK", "properties": {}}]'::jsonb) AS edges_imported;
SELECT count(*) AS batch_edges FROM pdb_edges WHERE edge_type = 'BATCH_LINK';
DELETE FROM pdb_edges WHERE edge_type = 'BATCH_LINK';
DELETE FROM pdb_nodes WHERE node_type = 'BatchTest';

-- ==============================================================================
-- Node merge functions
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (99101, 'MergeTest', '{"name": "X", "a": 1}', ARRAY['MergeTest']),
    (99102, 'MergeTest', '{"name": "X", "b": 2}', ARRAY['MergeTest']);
SELECT pdb_merge_nodes(ARRAY[99101,99102]::bigint[]) AS merged_id;
DELETE FROM pdb_nodes WHERE node_type = 'MergeTest';

-- ==============================================================================
-- Upsert / conditional create functions
-- ==============================================================================
SELECT pdb_create_node_if_not_exists(99201, 'UpsertTest', '{"name": "A"}'::jsonb) AS created;
SELECT pdb_create_node_if_not_exists(99201, 'UpsertTest', '{"name": "A"}'::jsonb) AS already_exists;
SELECT pdb_upsert_node(99201, 'UpsertTest', '{"name": "B"}'::jsonb) AS upserted;
SELECT properties->>'name' AS updated_name FROM pdb_nodes WHERE node_id = 99201;
SELECT pdb_delete_node_if_exists(99201) AS deleted;
SELECT pdb_delete_node_if_exists(99201) AS already_gone;

-- bulk load nodes and edges (terse to suppress timestamp in error DETAIL)
\set VERBOSITY terse
SELECT pdb_bulk_load_nodes('[{"id": 59501, "label": "BulkTest", "props": {"v": 1}}, {"id": 59502, "label": "BulkTest", "props": {"v": 2}}]'::jsonb) AS bulk_nodes;
SELECT pdb_bulk_load_edges('[{"from": 59501, "to": 59502, "type": "BULK_E", "props": {}}]'::jsonb) AS bulk_edges;
\set VERBOSITY default
DELETE FROM pdb_edges WHERE edge_type = 'BULK_E';
DELETE FROM pdb_nodes WHERE node_type = 'BulkTest';

-- import/export JSONB
SELECT pdb_create_node(59601, 'ExportT', '{"name": "e1"}'::jsonb) IS NOT NULL AS export_made_1,
       pdb_create_node(59602, 'ExportT', '{"name": "e2"}'::jsonb) IS NOT NULL AS export_made_2;
SELECT e->>'node_id' AS node_id, e->>'node_type' AS node_type, e->'properties'->>'name' AS name
  FROM jsonb_array_elements(pdb_export_nodes_jsonb('ExportT')) e ORDER BY 1;
SELECT pdb_export_nodes_jsonb('ExportTNone') AS export_of_absent_type;
DELETE FROM pdb_nodes WHERE node_type = 'ExportT';

-- pdb_fast_insert_nodes inserts a node
SELECT pdb_fast_insert_nodes('FastTest'::text, '[{"name":"a"}]'::jsonb) AS fast_inserted;
SELECT properties->>'name' AS fast_name FROM pdb_nodes WHERE node_type = 'FastTest';
DELETE FROM pdb_nodes WHERE node_type = 'FastTest';

-- The call below is kept only as a comment; Section 1 runs pdb_batch_create_nodes.
-- SELECT pdb_batch_create_nodes(ARRAY[6901]::bigint[], ARRAY['BatchCr'], ARRAY['{}'::jsonb]) AS batch_create_ok;
-- DELETE FROM pdb_nodes WHERE node_type = 'BatchCr';

-- ====================================================================
-- Parallel/fast bulk import optimization
-- Verifies pdb_import_fast, pdb_import_partition, pdb_import_status.
-- ====================================================================

-- pdb_import_fast function exists
SELECT count(*) >= 1 AS import_fast_exists FROM pg_proc WHERE proname = 'pdb_import_fast';

-- pdb_import_partition function exists
SELECT count(*) >= 1 AS import_partition_exists FROM pg_proc WHERE proname = 'pdb_import_partition';

-- pdb_import_status function exists
SELECT count(*) >= 1 AS import_status_exists FROM pg_proc WHERE proname = 'pdb_import_status';

-- Fast import creates nodes and edges
-- Extract only stable fields (duration/throughput vary per run)
SELECT r->>'status' AS status,
       (r->>'nodes_imported')::int AS nodes_imported,
       (r->>'edges_imported')::int AS edges_imported
FROM (SELECT pdb_import_fast('{
    "nodes": [
        {"id": 61200, "label": "F612Test", "properties": {"name": "A"}},
        {"id": 61201, "label": "F612Test", "properties": {"name": "B"}},
        {"id": 61202, "label": "F612Test", "properties": {"name": "C"}}
    ],
    "edges": [
        {"from": 61200, "to": 61201, "label": "F612_LINK"},
        {"from": 61201, "to": 61202, "label": "F612_LINK"}
    ]
}'::jsonb) AS r) t;

-- Verify nodes created
SELECT count(*) AS node_count FROM pdb_nodes WHERE node_type = 'F612Test';

-- Verify edges created
SELECT count(*) AS edge_count FROM pdb_edges WHERE edge_type = 'F612_LINK';

-- Cleanup of the imported nodes and edges
DELETE FROM pdb_edges WHERE edge_type = 'F612_LINK';
DELETE FROM pdb_nodes WHERE node_type = 'F612Test';

-- ====================================================================
-- pdb_batch_create_nodes (JSONB labels overload) — multi-label nodes
-- A node may carry several labels (e.g. :Person:Actor); the JSONB
-- variant keeps the FULL set so Cypher can match on any of them.  The
-- TEXT[] variant keeps only the first.
-- ====================================================================

-- 972001 is multi-label, 972002 single-label.  First label -> node_type.
SELECT pdb_batch_create_nodes(
    ARRAY[972001, 972002]::bigint[],
    '[["MlPerson","MlActor"], ["MlMovie"]]'::jsonb,
    ARRAY['{"name":"Keanu"}','{"title":"Matrix"}']::jsonb[]
) AS ml_created;

-- Full label set retained; node_type is the first label.
SELECT node_id, node_type, node_labels
FROM pdb_nodes WHERE node_id IN (972001, 972002) ORDER BY node_id;

-- Cypher matches on the SECOND label of the multi-label node.
SELECT public.test_store_build();
SELECT pdb_cypher('MATCH (p:MlActor) WHERE p.name = ''Keanu'' RETURN p.name AS n');

-- Upsert path: re-running with a different label set replaces node_labels.
SELECT pdb_batch_create_nodes(
    ARRAY[972001]::bigint[],
    '[["MlPerson"]]'::jsonb,
    ARRAY['{"name":"Keanu"}']::jsonb[]
) AS ml_upserted;
SELECT node_labels FROM pdb_nodes WHERE node_id = 972001;

-- The TEXT[] (single-label) overload resolves and works too.
SELECT pdb_batch_create_nodes(
    ARRAY[972003]::bigint[],
    ARRAY['MlSolo']::text[],
    ARRAY['{}'::jsonb]
) AS single_label_ok;
SELECT node_labels FROM pdb_nodes WHERE node_id = 972003;

-- Error: labels that is not a JSON array of arrays.
\set VERBOSITY terse
DO $$
BEGIN
    PERFORM pdb_batch_create_nodes(
        ARRAY[972009]::bigint[],
        '{"not":"an array"}'::jsonb,
        ARRAY['{}'::jsonb]
    );
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: non-array labels caught';
END;
$$;
\set VERBOSITY default

DELETE FROM pdb_nodes WHERE node_id IN (972001, 972002, 972003);

-- ====================================================================
-- The node writers are written without ON CONFLICT, which needs a
-- b-tree key that the node table on the graph access method does not
-- have.  Each keeps its result: an id that exists is updated, or skipped
-- by the create-only writers; the rest are inserted; the counts stay.
-- (The concurrent half is test/isolation/specs/node_upsert_concurrent.spec.)
-- ====================================================================

-- A Cypher CREATE whose sequence value is already a node's id skips it.  The
-- sequence hands the session a block of ids, so its next is the one after a
-- draw.
CREATE TEMP TABLE v87_next AS SELECT pdb_next_node_id() + 1 AS id;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT id, 'V87Taken', ARRAY['V87Taken'] FROM v87_next
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v87_next.id);
SELECT count(*) AS created FROM pdb_cypher('CREATE (n:V87Made) RETURN n');
SELECT n.node_id > v.id AS skipped_the_taken_id
FROM pdb_nodes n, v87_next v WHERE n.node_type = 'V87Made';

-- The node a MERGE creates, likewise.
UPDATE v87_next SET id = pdb_next_node_id() + 1;
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT id, 'V87Taken', ARRAY['V87Taken'] FROM v87_next
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v87_next.id);
SELECT count(*) AS merged FROM pdb_cypher('MERGE (n:V87Merged {k: 1}) RETURN n');
SELECT n.node_id > v.id AS skipped_the_taken_id
FROM pdb_nodes n, v87_next v WHERE n.node_type = 'V87Merged';

-- pdb_create_node of an id that exists keeps the node as it is.
SELECT pdb_create_node(858701, 'V87Create', '{"v": 1}');
SELECT pdb_create_node(858701, 'V87Create', '{"v": 2}');
SELECT node_type, properties ->> 'v' AS v FROM pdb_nodes WHERE node_id = 858701;

-- pdb_import_json updates the ids that exist and counts them.
SELECT pdb_import_json('{"nodes": [{"id": 858702, "label": "V87Json", "properties": {"v": 1}}]}'::jsonb) AS first_import;
SELECT pdb_import_json('{"nodes": [{"id": 858702, "label": "V87Json", "properties": {"v": 2}},
                                   {"id": 858703, "label": "V87Json", "properties": {"v": 3}}]}'::jsonb) AS reimport;
SELECT node_id, node_labels, properties ->> 'v' AS v
FROM pdb_nodes WHERE node_type = 'V87Json' ORDER BY node_id;

-- pdb_multi_source_import likewise.
SELECT pdb_multi_source_import('{"sources": [{"name": "v87", "edges": [], "nodes": [
    {"id": 858703, "label": "V87Json", "properties": {"v": 4}},
    {"id": 858704, "label": "V87Json", "properties": {"v": 5}}]}]}'::jsonb) ->> 'nodes_merged' AS merged;
SELECT node_id, properties ->> 'v' AS v
FROM pdb_nodes WHERE node_type = 'V87Json' ORDER BY node_id;

-- pdb_neo4j_import with preserve_ids updates a node it imported before.
SELECT result ->> 'nodes_imported' AS nodes
FROM pdb_neo4j_import('[{"type":"node","id":"858705","labels":["V87Neo"],"properties":{"v":1}}]'::jsonb,
                      '{"preserve_ids": true}'::jsonb) AS result;
SELECT result ->> 'nodes_imported' AS nodes
FROM pdb_neo4j_import('[{"type":"node","id":"858705","labels":["V87Neo"],"properties":{"v":2}}]'::jsonb,
                      '{"preserve_ids": true}'::jsonb) AS result;
SELECT node_id, node_labels, properties ->> 'v' AS v FROM pdb_nodes WHERE node_type = 'V87Neo';

-- pdb_import_fast updates the ids that exist.
SELECT pdb_import_fast('{"nodes": [{"id": 858706, "label": "V87Fast", "properties": {"v": 1}}]}'::jsonb)
       ->> 'nodes_imported' AS first_import;
SELECT pdb_import_fast('{"nodes": [{"id": 858706, "label": "V87Fast", "properties": {"v": 2}},
                                   {"id": 858707, "label": "V87Fast", "properties": {"v": 3}}]}'::jsonb)
       ->> 'nodes_imported' AS reimport;
SELECT node_id, properties ->> 'v' AS v
FROM pdb_nodes WHERE node_type = 'V87Fast' ORDER BY node_id;

-- pdb_csv_admin_import updates an id it imported before.
SELECT pdb_csv_admin_import(ARRAY['id:ID', 'name', ':LABEL'],
                            ARRAY[ARRAY['858708', 'a', 'V87Csv']], 'nodes') ->> 'imported' AS first_import;
SELECT pdb_csv_admin_import(ARRAY['id:ID', 'name', ':LABEL'],
                            ARRAY[ARRAY['858708', 'b', 'V87Csv']], 'nodes') ->> 'imported' AS reimport;
SELECT node_id, node_labels, properties ->> 'name' AS name FROM pdb_nodes WHERE node_id = 858708;

-- pdb_import_graphml_nodes likewise.
SELECT * FROM pdb_import_graphml_nodes(
    '<graphml><graph><node id="n858709"><data key="node_type">V87Gml</data><data key="v">1</data></node></graph></graphml>');
SELECT * FROM pdb_import_graphml_nodes(
    '<graphml><graph><node id="n858709"><data key="node_type">V87Gml</data><data key="v">2</data></node></graph></graphml>');
SELECT node_id, node_type, properties ->> 'v' AS v FROM pdb_nodes WHERE node_id = 858709;

-- pdb_import_nodes_batch skips an id that exists and counts it skipped.
SELECT * FROM pdb_import_nodes_batch(
    '[{"node_id": 858710, "properties": {"v": 1}}, {"node_id": 858710, "properties": {"v": 2}}]'::jsonb,
    'V87Batch');
SELECT node_id, properties ->> 'v' AS v FROM pdb_nodes WHERE node_id = 858710;

-- A property set to null is a property not set, as Cypher stores it: every
-- SQL write of a map drops its top-level nulls; a null inside a list stays.
SELECT pdb_props_drop_nulls('{"a": 1, "b": null, "c": [null, 2]}') AS dropped,
       pdb_props_drop_nulls('[null]') AS not_a_map;
SELECT pdb_create_node(858801, 'V88Null', '{"a": 1, "b": null}');
SELECT pdb_create_node(858802, 'V88Null', '{"a": 2}');
SELECT pdb_create_edge(858801, 858802, 'V88_NULL', '{"w": 1, "x": null}');
SELECT pdb_create_node_in_graph(858803, 'V88Null', '{"a": 3, "b": null}');
SELECT pdb_create_edge_in_graph(858802, 858803, 'V88_NULL', '{"x": null}') > 0 AS edge_made;
SELECT pdb_update_node(858802, 'V88Null', '{"a": 22, "b": null}');
SELECT pdb_batch_create_nodes(ARRAY[858804, 858805]::bigint[], ARRAY['V88Null', 'V88Null'],
                              ARRAY['{"a": 4, "b": null}', '{"b": null}']::jsonb[]);
SELECT pdb_batch_create_nodes(ARRAY[858806]::bigint[], '[["V88Null", "V88Other"]]'::jsonb,
                              ARRAY['{"a": 6, "b": null}']::jsonb[]);
SELECT pdb_batch_create_edges(ARRAY[858804]::bigint[], ARRAY[858805]::bigint[], ARRAY['V88_NULL'],
                              ARRAY['{"w": 4, "x": null}']::jsonb[]);
SELECT (pdb_import_json('{"nodes": [{"id": 858807, "label": "V88Null", "properties": {"a": 7, "b": null}},
                                    {"id": 858808, "label": "V88Null", "properties": {"b": null}}],
                          "edges": [{"from": 858807, "to": 858808, "label": "V88_NULL",
                                     "properties": {"w": 7, "x": null}}]}')) IS NOT NULL AS imported;
-- The store drops them for every writer: a raw INSERT, an UPDATE, the
-- edges view and the runtime-module importers too.  The importer labels its
-- node, so MATCH (n:V88Null) finds 858810.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (858809, 'V88Null', ARRAY['V88Null'], '{"a": 9, "b": null}');
UPDATE pdb_nodes SET properties = '{"a": 99, "b": null, "c": [null]}' WHERE node_id = 858809;
INSERT INTO pdb_edges (from_node, to_node, edge_type, properties)
VALUES (858809, 858801, 'V88_NULL', '{"w": 9, "x": null}');
SELECT * FROM pdb_import_nodes_batch('[{"node_id": 858810, "properties": {"a": 10, "b": null}}]'::jsonb, 'V88Null');
SELECT node_id, properties FROM pdb_nodes WHERE node_type = 'V88Null' ORDER BY node_id;
SELECT from_node, to_node, properties FROM pdb_edges WHERE edge_type = 'V88_NULL' ORDER BY from_node;
SELECT * FROM pdb_cypher('MATCH (n:V88Null) RETURN n.a AS a, keys(n) AS k ORDER BY a');
DELETE FROM pdb_edges WHERE edge_type = 'V88_NULL';
DELETE FROM pdb_nodes WHERE node_type = 'V88Null';

-- Explicit edge ids ahead of the sequence: pdb_create_edge draws past them
-- rather than failing on a duplicate id.
SELECT pdb_create_node(858901, 'V89Seq', '{}');
CREATE TEMP TABLE v89_next AS SELECT nextval('pdb_edge_id_seq') AS n;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT n + k, 858901, 858901, 'V89_SEQ' FROM v89_next, generate_series(1, 2) k;
SELECT pdb_create_edge(858901, 858901, 'V89_SEQ', '{}');
SELECT pdb_create_edge(858901, 858901, 'V89_SEQ', '{"w": 1}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT n + k, 858901, 858901, 'V89_SEQ' FROM v89_next, generate_series(5, 6) k;
SELECT pdb_batch_create_edges(ARRAY[858901]::bigint[], ARRAY[858901]::bigint[], ARRAY['V89_SEQ'],
                              ARRAY['{"w": 7}']::jsonb[]);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT n + 8, 858901, 858901, 'V89_SEQ' FROM v89_next;
SELECT pdb_import_json('{"edges": [{"from": 858901, "to": 858901, "label": "V89_SEQ",
                                    "properties": {"w": 9}}]}') IS NOT NULL AS imported;
SELECT e.edge_id - v.n AS after_drawn, e.properties
FROM pdb_edges e, v89_next v WHERE e.edge_type = 'V89_SEQ' ORDER BY e.edge_id;
DELETE FROM pdb_edges WHERE edge_type = 'V89_SEQ';
DELETE FROM pdb_nodes WHERE node_type = 'V89Seq';
DROP TABLE v89_next;

DELETE FROM pdb_nodes
WHERE node_type IN ('V87Taken', 'V87Made', 'V87Merged', 'V87Create', 'V87Json',
                    'V87Neo', 'V87Fast', 'V87Csv', 'V87Gml', 'V87Batch');
DROP TABLE v87_next;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- A snapshot keeps every label a node carries, and the restore puts them
-- back: MATCH by any of them finds the node.
SELECT pdb_create_node(859001, 'V90Snap', '{"a": 1}');
SELECT * FROM pdb_cypher('MATCH (n:V90Snap {a: 1}) SET n:V90Extra RETURN labels(n) AS l');
SELECT (pdb_create_snapshot('v90_snap')) ->> 'nodes' AS nodes;
DELETE FROM pdb_nodes WHERE node_type = 'V90Snap';
SELECT (pdb_restore_snapshot('v90_snap')) ->> 'nodes' AS nodes;
SELECT * FROM pdb_cypher('MATCH (n:V90Extra) RETURN n.a AS a, labels(n) AS l');
DELETE FROM pdb_nodes;
