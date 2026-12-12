-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- =============================================================================
-- Mapped Graph — Multi-schema, Composite Keys, Auto-register Tests
-- Tests: schema.table-qualified sources, composite PK/FK -> node/edge mapping,
--        cross-schema FK edges, view-as-node-source, pdb_mapped_graph_auto_register
--        discovery over a schema, Cypher traversal over composite-key nodes.
--
-- Single-column keys in the public schema are covered by
-- plexaridb_mapped_graph; this file covers schemas, composite keys and views.
-- =============================================================================

SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Clean slate
DO $$ BEGIN PERFORM pdb_mapped_graph_drop('vgm_ms');   EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN PERFORM pdb_mapped_graph_drop('vgm_ck');   EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN PERFORM pdb_mapped_graph_drop('vgm_auto'); EXCEPTION WHEN OTHERS THEN NULL; END $$;
DO $$ BEGIN PERFORM pdb_mapped_graph_drop('vgm_view'); EXCEPTION WHEN OTHERS THEN NULL; END $$;
DROP SCHEMA IF EXISTS vgm_hr CASCADE;
DROP SCHEMA IF EXISTS vgm_sales CASCADE;
DROP TABLE IF EXISTS vgm_store CASCADE;
DROP TABLE IF EXISTS vgm_region CASCADE;
RESET client_min_messages;

-- =============================================================================
-- Test 1: Multi-schema sources — tables live in a non-public schema and are
--   addressed as schema.table.  A FK within that schema becomes an edge.
-- =============================================================================

CREATE SCHEMA vgm_hr;
CREATE TABLE vgm_hr.dept (id INT PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE vgm_hr.emp  (id INT PRIMARY KEY, name TEXT NOT NULL,
                          dept_id INT REFERENCES vgm_hr.dept(id));
INSERT INTO vgm_hr.dept VALUES (1, 'Engineering'), (2, 'Sales');
INSERT INTO vgm_hr.emp  VALUES (10, 'Alice', 1), (11, 'Bob', 2);

SELECT 'Test 1: Register schema-qualified dept' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgm_ms', 'vgm_hr.dept', ARRAY['id']);

SELECT 'Test 1: Register schema-qualified emp' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgm_ms', 'vgm_hr.emp', ARRAY['id']);

SELECT 'Test 1: FK across schema-qualified tables -> WORKS_IN edges' AS test;
SELECT pdb_mapped_graph_add_relation('vgm_ms', 'vgm_hr.emp', ARRAY['dept_id'],
                                       'vgm_hr.dept', 'WORKS_IN') AS works_in_edges;

SELECT 'Test 1: WORKS_IN edge count (expect 2)' AS test;
SELECT count(*) AS works_in_count
FROM pdb_edges e JOIN pdb_graphs g ON g.graph_id = e.graph_id
WHERE g.graph_name = 'vgm_ms' AND e.edge_type = 'WORKS_IN';

SET plexaridb.current_graph = 'vgm_ms';
SELECT 'Test 1: Cypher over schema-qualified graph' AS test;
SELECT pdb_cypher('
    MATCH (e:Emp)-[:WORKS_IN]->(d:Dept) // -- label-absent: the mapped graph maps tables emp and dept to these labels
    RETURN e.name AS employee, d.name AS department
    ORDER BY e.name
');
RESET plexaridb.current_graph;

-- =============================================================================
-- Test 2: Composite primary key + composite foreign key.
--   Region is keyed by (country, region); Store references it by both columns.
-- =============================================================================

CREATE TABLE vgm_region (
    country TEXT,
    region  TEXT,
    label   TEXT NOT NULL,
    PRIMARY KEY (country, region)
);
CREATE TABLE vgm_store (
    store_id INT PRIMARY KEY,
    country  TEXT,
    region   TEXT,
    FOREIGN KEY (country, region) REFERENCES vgm_region(country, region)
);
INSERT INTO vgm_region VALUES ('US', 'West', 'US-West'), ('US', 'East', 'US-East');
INSERT INTO vgm_store  VALUES (1, 'US', 'West'), (2, 'US', 'East'), (3, 'US', 'West');

SELECT 'Test 2: Register composite-PK region' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgm_ck', 'vgm_region',
                                                   ARRAY['country', 'region']);

SELECT 'Test 2: Register store' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgm_ck', 'vgm_store', ARRAY['store_id']);

SELECT 'Test 2: Composite FK -> IN_REGION edges (expect 3)' AS test;
SELECT pdb_mapped_graph_add_relation('vgm_ck', 'vgm_store', ARRAY['country', 'region'],
                                       'vgm_region', 'IN_REGION') AS in_region_edges;

SELECT 'Test 2: IN_REGION edge count' AS test;
SELECT count(*) AS in_region_count
FROM pdb_edges e JOIN pdb_graphs g ON g.graph_id = e.graph_id
WHERE g.graph_name = 'vgm_ck' AND e.edge_type = 'IN_REGION';

-- Cypher traversal must resolve composite-key target nodes correctly.
SET plexaridb.current_graph = 'vgm_ck';
SELECT 'Test 2: Stores per region via Cypher' AS test;
SELECT pdb_cypher('
    MATCH (s:Vgm_store)-[:IN_REGION]->(r:Vgm_region) // -- label-absent: the mapped graph maps vgm_store and its region key to these labels
    RETURN r.label AS region, count(s) AS stores
    ORDER BY r.label
');
RESET plexaridb.current_graph;

-- =============================================================================
-- Test 3: Stable node_id across refresh for a composite-key node.
--   Node IDs must survive a refresh even though the key is multi-column.
-- =============================================================================

SELECT 'Test 3: Composite-key node_id stable across refresh' AS test;
DO $$
DECLARE
    v_gid    INTEGER;
    v_before BIGINT;
    v_after  BIGINT;
    -- A composite key is stored as an array: source_pk is TEXT[], not a joined string.
    v_pk     TEXT[] := ARRAY['US', 'West'];
BEGIN
    SELECT graph_id INTO v_gid FROM pdb_graphs WHERE graph_name = 'vgm_ck';
    SELECT node_id INTO v_before FROM pdb_mapped_node_map
    WHERE graph_id = v_gid AND source_table = 'vgm_region' AND source_pk = v_pk;

    PERFORM pdb_mapped_graph_refresh('vgm_ck');

    SELECT node_id INTO v_after FROM pdb_mapped_node_map
    WHERE graph_id = v_gid AND source_table = 'vgm_region' AND source_pk = v_pk;

    IF v_before IS NOT NULL AND v_before = v_after THEN
        RAISE NOTICE 'Composite-key stable IDs: OK';
    ELSE
        RAISE NOTICE 'Composite-key stable IDs: FAIL (% != %)', v_before, v_after;
    END IF;
END;
$$;

-- =============================================================================
-- Test 4: auto_register discovers every table + FK in a schema in one call.
-- =============================================================================

CREATE SCHEMA vgm_sales;
CREATE TABLE vgm_sales.customer (id INT PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE vgm_sales.orders   (id INT PRIMARY KEY,
                                 customer_id INT REFERENCES vgm_sales.customer(id),
                                 total NUMERIC);
INSERT INTO vgm_sales.customer VALUES (1, 'Acme'), (2, 'Globex');
INSERT INTO vgm_sales.orders   VALUES (100, 1, 50), (101, 1, 75), (102, 2, 20);

SELECT 'Test 4: auto_register over schema vgm_sales' AS test;
SELECT total_tables, total_fks, total_nodes, total_edges
FROM pdb_mapped_graph_auto_register('vgm_auto', ARRAY['vgm_sales']);

-- The discovered FK customer_id -> customer becomes a traversable edge.
SET plexaridb.current_graph = 'vgm_auto';
SELECT 'Test 4: Orders per customer via auto-discovered edge' AS test;
SELECT pdb_cypher('
    MATCH (o:Orders)-[r]->(c:Customer) // -- label-absent: the mapped graph maps tables orders and customer to these labels
    RETURN c.name AS customer, count(o) AS orders
    ORDER BY c.name
');
RESET plexaridb.current_graph;

-- =============================================================================
-- Test 5: A view is a valid node source (read-only; no refresh mutation).
-- =============================================================================

CREATE VIEW vgm_hr.senior_emp AS
    SELECT id, name FROM vgm_hr.emp WHERE id >= 11;

SELECT 'Test 5: Register a view as a node source' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vgm_view', 'vgm_hr.senior_emp', ARRAY['id'],
                                                   'SeniorEmp');

SELECT 'Test 5: View-sourced node count (expect 1: Bob)' AS test;
SELECT count(*) AS senior_nodes
FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vgm_view' AND n.node_type = 'SeniorEmp';

-- =============================================================================
-- Test 6: Errors for composite and schema-qualified sources
-- =============================================================================

SELECT 'Test 6: Error - non-existent id column on composite source' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_create('vgm_err', 'vgm_region',
                                      ARRAY['country', 'no_such_col']);
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT 'Test 6: Error - non-existent schema-qualified source' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_create('vgm_err', 'no_such_schema.tbl', ARRAY['id']);
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- =============================================================================
-- Cleanup
-- =============================================================================
SELECT pdb_mapped_graph_drop('vgm_ms');
SELECT pdb_mapped_graph_drop('vgm_ck');
SELECT pdb_mapped_graph_drop('vgm_auto');
SELECT pdb_mapped_graph_drop('vgm_view');

SET client_min_messages TO warning;
DROP SCHEMA IF EXISTS vgm_hr CASCADE;
DROP SCHEMA IF EXISTS vgm_sales CASCADE;
DROP TABLE IF EXISTS vgm_store CASCADE;
DROP TABLE IF EXISTS vgm_region CASCADE;
RESET client_min_messages;
