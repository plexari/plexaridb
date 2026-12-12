-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Test Neo4j Migration Toolkit

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

---------------------------------------------------
-- Section 1: pdb_neo4j_import - basic APOC format
---------------------------------------------------

-- Import nodes and relationships in Neo4j APOC JSON format
SELECT result->>'nodes_imported' AS nodes,
       result->>'edges_imported' AS edges,
       result->'labels_found' AS labels,
       result->'edge_types_found' AS edge_types
FROM pdb_neo4j_import('[
    {"type":"node","id":"0","labels":["Person"],"properties":{"name":"Alice","born":1960}},
    {"type":"node","id":"1","labels":["Person"],"properties":{"name":"Bob","born":1970}},
    {"type":"node","id":"2","labels":["Movie"],"properties":{"title":"The Matrix","released":1999}},
    {"type":"relationship","id":"10","label":"KNOWS","start":{"id":"0"},"end":{"id":"1"},"properties":{"since":2020}},
    {"type":"relationship","id":"11","label":"ACTED_IN","start":{"id":"0"},"end":{"id":"2"},"properties":{"role":"Neo"}}
]'::jsonb) AS result;

-- Verify nodes imported
SELECT count(*) AS node_count FROM pdb_nodes;

-- Verify node properties (check _neo4j_id preserved)
SELECT node_type, properties->>'name' AS name, properties->>'_neo4j_id' AS neo4j_id
FROM pdb_nodes WHERE properties->>'name' IS NOT NULL ORDER BY properties->>'name';

-- Verify edges imported
SELECT count(*) AS edge_count FROM pdb_edges;

-- Verify edge properties
SELECT edge_type, properties->>'_neo4j_id' AS neo4j_id
FROM pdb_edges ORDER BY edge_type;

---------------------------------------------------
-- Section 2: pdb_neo4j_import - multiple labels
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Node with multiple labels: the first label becomes node_type, and the
-- _neo4j_labels property keeps all of them
SELECT result->>'nodes_imported' AS nodes
FROM pdb_neo4j_import('[
    {"type":"node","id":"0","labels":["Person","Actor","Director"],"properties":{"name":"Clint"}}
]'::jsonb) AS result;

-- Check that multi-label is stored
SELECT node_type,
       properties->>'name' AS name,
       properties->'_neo4j_labels' AS all_labels
FROM pdb_nodes;

---------------------------------------------------
-- Section 3: pdb_neo4j_import - alternative format
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Alternative APOC streaming format with startNode/endNode
SELECT result->>'nodes_imported' AS nodes,
       result->>'edges_imported' AS edges
FROM pdb_neo4j_import('[
    {"type":"node","id":"5","labels":["City"],"properties":{"name":"NYC"}},
    {"type":"node","id":"6","labels":["City"],"properties":{"name":"LA"}},
    {"type":"relationship","id":"20","label":"CONNECTED_TO","startNode":"5","endNode":"6","properties":{"distance":2789}}
]'::jsonb) AS result;

-- Verify edge created
SELECT edge_type, properties->>'distance' AS distance FROM pdb_edges;

---------------------------------------------------
-- Section 4: pdb_neo4j_import - preserve_ids option
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT result->>'nodes_imported' AS nodes
FROM pdb_neo4j_import('[
    {"type":"node","id":"500","labels":["Tag"],"properties":{"name":"graph"}},
    {"type":"node","id":"501","labels":["Tag"],"properties":{"name":"database"}}
]'::jsonb, '{"preserve_ids": true}'::jsonb) AS result;

-- Verify IDs preserved
SELECT node_id, properties->>'name' AS name FROM pdb_nodes ORDER BY node_id;

---------------------------------------------------
-- Section 5: pdb_export_cypher
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Set up test data
SELECT pdb_batch_create_nodes(
    ARRAY[100,101,102]::bigint[],
    ARRAY['Person','Person','Movie'],
    ARRAY['{"name":"Alice","age":30}','{"name":"Bob","age":25}','{"title":"The Matrix"}']::jsonb[]
);

SELECT pdb_batch_create_edges(
    ARRAY[100,100]::bigint[],
    ARRAY[101,102]::bigint[],
    ARRAY['KNOWS','WATCHED'],
    ARRAY['{"since":2020}','{"rating":5}']::jsonb[]
);

-- Export as Cypher
SELECT s AS pdb_export_cypher FROM pdb_export_cypher() s ORDER BY s COLLATE "C";

-- Export with label filter
SELECT count(*) AS person_statements FROM pdb_export_cypher('{"label":"Person"}');

-- Names that are not identifiers, and strings holding a quote, a backslash,
-- a backtick and a newline: the export is valid Cypher that recreates them.
SELECT * FROM pdb_cypher('CREATE (:`My Label`:`Extra-Label` {`a b`: $s, `x``y`: [$s, 1], ok: true})-[:`HAS-PART` {`c-d`: $s}]->(:`My Label`)',
                         jsonb_build_object('s', E'it''s a \\ path `q`\nline two'));
SELECT s AS pdb_export_cypher FROM pdb_export_cypher('{"label":"My Label"}') s ORDER BY s COLLATE "C";
CREATE TEMP TABLE export_before AS
SELECT * FROM pdb_cypher('MATCH (n:`My Label`) OPTIONAL MATCH (n)-[r]->() RETURN labels(n) AS l, properties(n) AS p, type(r) AS t, properties(r) AS rp');
CREATE TEMP TABLE export_text AS
SELECT string_agg(s, E'\n' ORDER BY s LIKE 'CREATE (n%)-%', s) AS q FROM pdb_export_cypher('{"label":"My Label"}') s;
SELECT * FROM pdb_cypher('MATCH (n:`My Label`) DETACH DELETE n');
SELECT count(*) AS replayed FROM export_text, LATERAL pdb_cypher(q);
SELECT (SELECT count(*) FROM export_before) AS rows_before,
       (SELECT count(*) FROM (SELECT * FROM export_before
                              EXCEPT ALL
                              SELECT * FROM pdb_cypher('MATCH (n:`My Label`) OPTIONAL MATCH (n)-[r]->() RETURN labels(n) AS l, properties(n) AS p, type(r) AS t, properties(r) AS rp')) d) AS rows_lost;
SELECT * FROM pdb_cypher('MATCH (n:`My Label`) DETACH DELETE n');

---------------------------------------------------
-- Section 6: pdb_export_json - PDB format
---------------------------------------------------

SELECT jsonb_array_length(pdb_export_json()->'nodes') AS node_count;
SELECT jsonb_array_length(pdb_export_json()->'edges') AS edge_count;

-- Verify structure
SELECT (pdb_export_json()->'nodes'->0) ? 'id' AS has_id,
       (pdb_export_json()->'nodes'->0) ? 'label' AS has_label,
       (pdb_export_json()->'nodes'->0) ? 'properties' AS has_props;

---------------------------------------------------
-- Section 7: pdb_export_json - Neo4j format
---------------------------------------------------

SELECT jsonb_array_length(pdb_export_json('{"format":"neo4j"}')) AS total_records;

-- Verify Neo4j node format
SELECT r->>'type' AS rec_type, r->'labels' IS NOT NULL AS has_labels
FROM jsonb_array_elements(pdb_export_json('{"format":"neo4j"}')) r
WHERE r->>'type' = 'node' LIMIT 1;

-- Verify Neo4j relationship format
SELECT r->>'type' AS rec_type, r->'start' IS NOT NULL AS has_start, r->'end' IS NOT NULL AS has_end
FROM jsonb_array_elements(pdb_export_json('{"format":"neo4j"}')) r
WHERE r->>'type' = 'relationship' LIMIT 1;

---------------------------------------------------
-- Section 8: pdb_neo4j_compat_report
---------------------------------------------------

-- Basic report structure.  has_advantages must be false: the report
-- carries no 'advantages_over_neo4j' array, as a function's output reports
-- facts about the database, not comparisons with other products.
SELECT (pdb_neo4j_compat_report()) ? 'graph_stats' AS has_stats,
       (pdb_neo4j_compat_report()) ? 'supported_features' AS has_features,
       (pdb_neo4j_compat_report()) ? 'neo4j_compatibility' AS has_compat,
       (pdb_neo4j_compat_report()) ? 'migration_steps' AS has_steps,
       (pdb_neo4j_compat_report()) ? 'advantages_over_neo4j' AS has_advantages;

-- Verify feature flags
SELECT (pdb_neo4j_compat_report()->'supported_features'->>'cypher_queries')::boolean AS cypher,
       (pdb_neo4j_compat_report()->'supported_features'->>'bolt_protocol')::boolean AS bolt,
       (pdb_neo4j_compat_report()->'supported_features'->>'vector_embeddings')::boolean AS vectors;

-- Verify graph stats reflect current data
SELECT (pdb_neo4j_compat_report()->'graph_stats'->>'total_nodes')::int AS nodes,
       (pdb_neo4j_compat_report()->'graph_stats'->>'total_edges')::int AS edges;

---------------------------------------------------
-- Section 9: import, then export (the export is counted, not reimported)
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Import Neo4j data
SELECT result->>'nodes_imported' AS step1_nodes
FROM pdb_neo4j_import('[
    {"type":"node","id":"0","labels":["Person"],"properties":{"name":"Charlie"}},
    {"type":"node","id":"1","labels":["Person"],"properties":{"name":"Diana"}},
    {"type":"relationship","id":"0","label":"FRIENDS","start":{"id":"0"},"end":{"id":"1"},"properties":{"years":5}}
]'::jsonb) AS result;

-- Export as PDB JSON
SELECT jsonb_array_length(pdb_export_json()->'nodes') AS exported_nodes;

-- Count the statements the Cypher export produces
SELECT count(*) AS cypher_statements FROM pdb_export_cypher();

---------------------------------------------------
-- Section 10: Error handling
---------------------------------------------------

-- Non-array input should error
DO $$
BEGIN
    PERFORM pdb_neo4j_import('{"type":"node"}'::jsonb);
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'PASS: non-array input caught: %', SQLERRM;
END;
$$;

-- Empty array should succeed gracefully
SELECT result->>'nodes_imported' AS nodes,
       result->>'edges_imported' AS edges
FROM pdb_neo4j_import('[]'::jsonb) AS result;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Imported nodes must be matchable by Cypher label: node_labels is
-- populated from the Neo4j labels array (all labels, not just the first).
SELECT result->>'nodes_imported' AS nodes
FROM pdb_neo4j_import('[
  {"type":"node","id":"991001","labels":["MigLblA","MigLblB"],"properties":{"name":"L1"}},
  {"type":"node","id":"991002","labels":["MigLblA"],"properties":{"name":"L2"}}
]'::jsonb, '{"preserve_ids": true}'::jsonb) AS result;
SELECT node_labels FROM pdb_nodes WHERE node_id IN (991001, 991002) ORDER BY node_id;
SELECT pdb_cypher('MATCH (n:MigLblA) RETURN n.name AS name ORDER BY name');
SELECT pdb_cypher('MATCH (n:MigLblB) RETURN n.name AS name');
DELETE FROM pdb_nodes WHERE node_id IN (991001, 991002);
