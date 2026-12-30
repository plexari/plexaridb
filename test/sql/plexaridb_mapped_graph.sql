-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- =============================================================================
-- Mapped Graph Layer Tests
-- Tests: table registration, node sync, edge sync, refresh, Cypher queries,
--        drop, error handling, stable IDs across refresh
-- =============================================================================

SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- Clean slate: remove any leftover mapped graph data
DO $$
DECLARE v_gid INTEGER;
BEGIN
    SELECT graph_id INTO v_gid FROM pdb_graphs WHERE graph_name = 'vg_test';
    IF v_gid IS NOT NULL THEN
        DELETE FROM pdb_edges WHERE graph_id = v_gid;
        DELETE FROM pdb_nodes WHERE graph_id = v_gid;
        DELETE FROM pdb_mapped_node_map WHERE graph_id = v_gid;
        DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = 'vg_test';
        DELETE FROM pdb_graphs WHERE graph_name = 'vg_test';
    END IF;
END;
$$;

DROP TABLE IF EXISTS vg_projects CASCADE;
DROP TABLE IF EXISTS vg_employees CASCADE;
DROP TABLE IF EXISTS vg_departments CASCADE;
RESET client_min_messages;

-- =============================================================================
-- Setup: create relational tables
-- =============================================================================

CREATE TABLE vg_departments (
    id    SERIAL PRIMARY KEY,
    name  TEXT NOT NULL,
    budget NUMERIC
);

CREATE TABLE vg_employees (
    id       SERIAL PRIMARY KEY,
    name     TEXT NOT NULL,
    dept_id  INTEGER REFERENCES vg_departments(id),
    salary   NUMERIC
);

CREATE TABLE vg_projects (
    id       SERIAL PRIMARY KEY,
    title    TEXT NOT NULL,
    lead_id  INTEGER REFERENCES vg_employees(id)
);

INSERT INTO vg_departments (id, name, budget) VALUES
    (1, 'Engineering', 500000),
    (2, 'Marketing',   200000),
    (3, 'Sales',       300000);

INSERT INTO vg_employees (id, name, dept_id, salary) VALUES
    (10, 'Alice',   1, 120000),
    (11, 'Bob',     1, 110000),
    (12, 'Charlie', 2, 95000),
    (13, 'Diana',   3, 105000),
    (14, 'Eve',     NULL, 90000);

INSERT INTO vg_projects (id, title, lead_id) VALUES
    (100, 'Gateway API', 10),
    (101, 'Ad Campaign', 12);

-- =============================================================================
-- Test 1: Register tables as node sources
-- =============================================================================

SELECT 'Test 1: Register departments' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vg_test', 'vg_departments', 'id');

SELECT 'Test 1: Register employees' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vg_test', 'vg_employees', 'id');

SELECT 'Test 1: Register projects' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create('vg_test', 'vg_projects', 'id');

-- =============================================================================
-- Test 2: Verify nodes were synced (direct SQL, no Cypher)
-- =============================================================================

SELECT 'Test 2: Department nodes' AS test;
SELECT count(*) AS dept_nodes
FROM pdb_nodes n
JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vg_test' AND n.node_type = 'Vg_departments';

SELECT 'Test 2: Employee nodes' AS test;
SELECT count(*) AS emp_nodes
FROM pdb_nodes n
JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vg_test' AND n.node_type = 'Vg_employees';

SELECT 'Test 2: Project nodes' AS test;
SELECT count(*) AS proj_nodes
FROM pdb_nodes n
JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vg_test' AND n.node_type = 'Vg_projects';

-- =============================================================================
-- Test 3: Add relationships (FK -> edges)
-- =============================================================================

SELECT 'Test 3: Add WORKS_IN relation' AS test;
SELECT pdb_mapped_graph_add_relation('vg_test', 'vg_employees', 'dept_id', 'vg_departments', 'WORKS_IN')
    AS works_in_edges;

SELECT 'Test 3: Add LED_BY relation' AS test;
SELECT pdb_mapped_graph_add_relation('vg_test', 'vg_projects', 'lead_id', 'vg_employees', 'LED_BY')
    AS led_by_edges;

-- =============================================================================
-- Test 4: Verify edges (4 WORKS_IN, Eve has NULL; 2 LED_BY)
-- =============================================================================

SELECT 'Test 4: WORKS_IN edge count' AS test;
SELECT count(*) AS works_in_count
FROM pdb_edges e
JOIN pdb_graphs g ON g.graph_id = e.graph_id
WHERE g.graph_name = 'vg_test' AND e.edge_type = 'WORKS_IN';

SELECT 'Test 4: LED_BY edge count' AS test;
SELECT count(*) AS led_by_count
FROM pdb_edges e
JOIN pdb_graphs g ON g.graph_id = e.graph_id
WHERE g.graph_name = 'vg_test' AND e.edge_type = 'LED_BY';

-- =============================================================================
-- Test 5: Cypher queries over mapped graph
-- =============================================================================

SET plexaridb.current_graph = 'vg_test';

SELECT 'Test 5: Cypher employee-department' AS test;
SELECT pdb_cypher('
    MATCH (e:Vg_employees)-[:WORKS_IN]->(d:Vg_departments)
    RETURN e.name AS employee, d.name AS department
    ORDER BY e.name
');

SELECT 'Test 5: Cypher multi-hop project->lead->dept' AS test;
SELECT pdb_cypher('
    MATCH (p:Vg_projects)-[:LED_BY]->(e:Vg_employees)-[:WORKS_IN]->(d:Vg_departments)
    RETURN p.title AS project, e.name AS lead, d.name AS department
    ORDER BY p.title
');

RESET plexaridb.current_graph;

-- =============================================================================
-- Test 6: List mapped graphs
-- =============================================================================

SELECT 'Test 6: Mapped graph list' AS test;
SELECT graph_name, table_count, node_count, edge_count
FROM pdb_mapped_graph_list()
WHERE graph_name = 'vg_test';

-- =============================================================================
-- Test 7: Refresh after data changes
-- =============================================================================

INSERT INTO vg_employees (id, name, dept_id, salary) VALUES (15, 'Frank', 2, 88000);

SELECT 'Test 7: Refresh after insert' AS test;
SELECT source_table, nodes_synced, edges_synced
FROM pdb_mapped_graph_refresh('vg_test')
ORDER BY source_table;

-- Verify Frank appears
SELECT 'Test 7: Employee count after refresh' AS test;
SELECT count(*) AS emp_nodes_after
FROM pdb_nodes n
JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vg_test' AND n.node_type = 'Vg_employees';

-- Verify edges updated (now 5 WORKS_IN)
SELECT 'Test 7: WORKS_IN after refresh' AS test;
SELECT count(*) AS works_in_after
FROM pdb_edges e
JOIN pdb_graphs g ON g.graph_id = e.graph_id
WHERE g.graph_name = 'vg_test' AND e.edge_type = 'WORKS_IN';

-- =============================================================================
-- Test 8: Stable IDs across refresh
-- =============================================================================

-- Verify node_id stability: save before, refresh, compare after
SELECT 'Test 8: Stable IDs' AS test;
DO $$
DECLARE
    v_before BIGINT;
    v_after  BIGINT;
    v_gid    INTEGER;
BEGIN
    SELECT graph_id INTO v_gid FROM pdb_graphs WHERE graph_name = 'vg_test';
    SELECT node_id INTO v_before FROM pdb_mapped_node_map
    WHERE source_table = 'vg_employees' AND source_pk = '10' AND graph_id = v_gid;

    PERFORM pdb_mapped_graph_refresh('vg_test');

    SELECT node_id INTO v_after FROM pdb_mapped_node_map
    WHERE source_table = 'vg_employees' AND source_pk = '10' AND graph_id = v_gid;

    IF v_before = v_after THEN
        RAISE NOTICE 'Stable IDs: OK (node_id unchanged after refresh)';
    ELSE
        RAISE NOTICE 'Stable IDs: FAIL (% != %)', v_before, v_after;
    END IF;
END;
$$;

-- =============================================================================
-- Test 9: Deleted source rows cleaned up on refresh
-- =============================================================================

DELETE FROM vg_employees WHERE id = 15;  -- Remove Frank
DO $$ BEGIN PERFORM pdb_mapped_graph_refresh('vg_test'); END; $$;

SELECT 'Test 9: Employee count after delete+refresh' AS test;
SELECT count(*) AS emp_nodes_final
FROM pdb_nodes n
JOIN pdb_graphs g ON g.graph_id = n.graph_id
WHERE g.graph_name = 'vg_test' AND n.node_type = 'Vg_employees';

-- =============================================================================
-- Test 10: Error handling
-- =============================================================================

SELECT 'Test 10: Error - non-existent table' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_create('vg_err', 'nonexistent_table', 'id');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT 'Test 10: Error - non-existent column' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_create('vg_err', 'vg_departments', 'bad_column');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT 'Test 10: Error - duplicate registration' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_create('vg_test', 'vg_departments', 'id');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT 'Test 10: Error - refresh non-existent graph' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_refresh('no_such_graph');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

SELECT 'Test 10: Error - drop non-existent graph' AS test;
DO $$
BEGIN
    PERFORM pdb_mapped_graph_drop('no_such_graph');
    RAISE NOTICE 'ERROR: should have raised';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END;
$$;

-- =============================================================================
-- Test 11: Custom label and specific properties columns
-- =============================================================================

-- Create a separate mapped graph with custom labels
DO $$
DECLARE v_gid INTEGER;
BEGIN
    SELECT graph_id INTO v_gid FROM pdb_graphs WHERE graph_name = 'vg_custom';
    IF v_gid IS NOT NULL THEN
        PERFORM pdb_mapped_graph_drop('vg_custom');
    END IF;
END;
$$;

SELECT 'Test 11: Custom label' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create(
    'vg_custom', 'vg_departments', 'id', 'Department'
);

SELECT 'Test 11: Specific properties columns' AS test;
SELECT nodes_synced FROM pdb_mapped_graph_create(
    'vg_custom', 'vg_employees', 'id', 'Staff', ARRAY['name', 'salary']
);

-- Verify custom labels work in Cypher
SET plexaridb.current_graph = 'vg_custom';

SELECT 'Test 11: Cypher with custom label Department' AS test;
SELECT pdb_cypher('MATCH (d:Department) RETURN d.name AS name ORDER BY d.name');

SELECT 'Test 11: Cypher with custom label Staff' AS test;
SELECT pdb_cypher('MATCH (s:Staff) RETURN s.name AS name ORDER BY s.name');

-- Verify specific properties: Staff should have name+salary only, not dept_id
SELECT 'Test 11: Staff properties (name+salary only)' AS test;
SELECT pdb_cypher('
    MATCH (s:Staff {name: ''Alice''})
    RETURN s.name AS name, s.salary AS salary
');

RESET plexaridb.current_graph;

-- Cleanup custom graph
SELECT pdb_mapped_graph_drop('vg_custom');

-- =============================================================================
-- Test 12: Cypher mutations against a mapped graph
--
-- A mapped graph scopes its nodes as any named graph does: Cypher
-- SET/MERGE/DELETE with it as the current graph find nodes through the
-- membership table pdb_node_graphs, not through pdb_nodes.graph_id, which
-- names only a node's home graph. The MERGE check catches a duplicate: a
-- synced node's graph_id is the mapped graph's id, but a node added with
-- pdb_add_node_to_graph keeps its own graph_id, so a MERGE that matched on
-- graph_id would miss it and create a second node.
-- =============================================================================

SET plexaridb.current_graph = 'vg_test';

-- 12a. SET on a node synced from the source table is REFUSED.
--
-- Accepting the SET would return {"role": "Engineer"} for a write that
-- never reaches plexaridb.vg_employees and that the next
-- pdb_mapped_graph_refresh() silently destroys.  The assertion is the
-- refusal: pinning the returned value would pin the data loss as correct
-- behaviour, and a fix for the loss would then read as the regression.
-- The engine raises feature_not_supported rather than lose the write.
--
-- The guard is per ROW, not per graph — see 12a-bis below, which is the
-- half that matters.
SELECT 'Test 12a: SET on synced vgraph node is refused' AS test;
DO $$
BEGIN
    PERFORM pdb_cypher('
        MATCH (e:Vg_employees {name: ''Alice''})
        SET e.role = ''Engineer''
        RETURN e.role AS role
    ');
    RAISE EXCEPTION 'expected a refusal, but the SET succeeded';
EXCEPTION WHEN feature_not_supported THEN
    RAISE NOTICE 'refused as expected';
END $$;

-- The source table is unchanged, which is the point: the write did not
-- happen anywhere, rather than happening in the copy and being lost.
--
-- Note vg_employees has no `role` column at all (id, name, dept_id,
-- salary) — so a write of that property could never reach the source
-- under any implementation; what is asserted is that the row is intact.
SELECT 'Test 12a: source row intact' AS test;
SELECT name, salary FROM plexaridb.vg_employees WHERE name = 'Alice';

-- 12a-bis. A node this test CREATED in the same registered graph is not
-- owned by the sync, so writing to it must still work.  A guard that
-- refused this would be a worse bug than the silent loss it prevents: it
-- would break annotating imported data with native nodes.
SELECT 'Test 12a-bis: non-synced node in same graph still writable' AS test;
SELECT pdb_cypher('CREATE (n:VgOwn {tag: ''mine''}) RETURN n.tag AS tag');
SELECT pdb_cypher('MATCH (n:VgOwn) SET n.tag = ''edited'' RETURN n.tag AS tag');
SELECT pdb_cypher('MATCH (n:VgOwn) DETACH DELETE n RETURN 1 AS cleaned');

-- 12a-ter. Three write shapes that a guard on the node SET n.prop path
-- alone does not cover.  Each takes its own code path and loses data
-- unless that path refuses it, so each one carries its own refusal
-- check here.
--
--   1. SET n = {map}  — whole-entity replace takes a different branch of
--      exec_set_property than SET n.prop, and rewrites EVERY property.
--   2. MERGE ... ON MATCH SET — runs through a parallel apply_*_inline
--      family, not through exec_*() at all.
--   3. relationships — pdb_mapped_node_map records nodes only, so
--      there is no edge provenance to check: an edge write on an
--      mapped graph is refused at graph level.
SELECT 'Test 12a-ter: SET n = {map} on synced node is refused' AS test;
DO $$
BEGIN
    PERFORM pdb_cypher('MATCH (e:Vg_employees {name: ''Alice''})
                        SET e = {name: ''Hacked''} RETURN 1 AS x');
    RAISE EXCEPTION 'expected a refusal, but SET n = {map} succeeded';
EXCEPTION WHEN feature_not_supported THEN
    RAISE NOTICE 'map-replace refused as expected';
END $$;

SELECT 'Test 12a-ter: MERGE ON MATCH SET on synced node is refused' AS test;
DO $$
BEGIN
    PERFORM pdb_cypher('MERGE (e:Vg_employees {name: ''Alice''})
                        ON MATCH SET e.salary = 1 RETURN 1 AS x');
    RAISE EXCEPTION 'expected a refusal, but ON MATCH SET succeeded';
EXCEPTION WHEN feature_not_supported THEN
    RAISE NOTICE 'on-match refused as expected';
END $$;

SELECT 'Test 12a-ter: relationship write in mapped graph is refused' AS test;
DO $$
BEGIN
    PERFORM pdb_cypher('MATCH ()-[r]->() SET r.probe = 1 RETURN 1 AS x');
    RAISE EXCEPTION 'expected a refusal, but the relationship SET succeeded';
EXCEPTION WHEN feature_not_supported THEN
    RAISE NOTICE 'relationship write refused as expected';
END $$;

-- Alice is untouched by all three.
SELECT 'Test 12a-ter: source row still intact' AS test;
SELECT name, salary FROM plexaridb.vg_employees WHERE name = 'Alice';

-- 12b. MERGE on an existing synced node must NOT create a duplicate.
-- Bob exists in vg_test (synced from vg_employees). MERGE by name should
-- match exactly one and return him.
SELECT 'Test 12b: MERGE existing in vgraph' AS test;
SELECT pdb_cypher('MERGE (e:Vg_employees {name: ''Bob''}) RETURN e.name AS name');

-- Verify count: still exactly one Bob in vg_test.
SELECT 'Test 12b: bob count after MERGE' AS test;
SELECT count(*) AS bob_count_in_vgtest
  FROM pdb_nodes n
  JOIN pdb_node_graphs ng ON ng.node_id = n.node_id
  JOIN pdb_graphs g ON g.graph_id = ng.graph_id
  WHERE n.properties->>'name' = 'Bob'
    AND g.graph_name = 'vg_test';

RESET plexaridb.current_graph;

-- =============================================================================
-- Test 13: Drop mapped graph
-- =============================================================================

SELECT 'Test 13: Drop mapped graph' AS test;
SELECT pdb_mapped_graph_drop('vg_test');

SELECT count(*) AS remaining_mappings
FROM pdb_mapped_graph_mappings WHERE graph_name = 'vg_test';

SELECT count(*) AS remaining_vg_nodes
FROM pdb_mapped_graph_list() WHERE graph_name = 'vg_test';

-- Source tables untouched
SELECT count(*) AS departments_intact FROM vg_departments;
SELECT count(*) AS employees_intact FROM vg_employees;

-- =============================================================================
-- A topology graph: the store holds the connections, the source its values
-- =============================================================================
CREATE SCHEMA tg;
CREATE TABLE tg.customers (id INT PRIMARY KEY, name TEXT, city TEXT, joined DATE,
                           score NUMERIC, tags TEXT[], meta JSONB);
CREATE TABLE tg.orders (id INT PRIMARY KEY, customer_id INT REFERENCES tg.customers (id),
                        total NUMERIC, status TEXT);
INSERT INTO tg.customers
SELECT i, 'c' || i, CASE WHEN i % 2 = 0 THEN 'Oslo' ELSE 'Lima' END, DATE '2020-01-01' + i,
       i * 1.5, ARRAY['a', 'b'], jsonb_build_object('k', i)
FROM generate_series(1, 200) i;
INSERT INTO tg.orders
SELECT i, 1 + i % 200, i * 2.25, CASE WHEN i % 3 = 0 THEN 'open' ELSE 'done' END
FROM generate_series(1, 600) i;

-- A plan made before any topology graph exists keeps its key rewrite, and
-- reads rightly after one is registered.
SET plan_cache_mode = force_generic_plan;
PREPARE tg_kept (TEXT) AS
    SELECT properties ->> 'name' AS name FROM pdb_nodes WHERE node_type = $1 ORDER BY 1 LIMIT 2;
EXECUTE tg_kept('TgKept');

-- The store's bytes for a node, with a copying graph as the control: if this
-- figure did not move for a copy, its standing still below would prove nothing.
SELECT public.test_store_build() AS built;
CREATE TEMP TABLE tg_bytes AS
SELECT (regexp_match(pdb_graph_store_info(), 'node_payload_bytes=(\d+)'))[1]::bigint AS before;
SELECT nodes_synced FROM pdb_mapped_graph_create('tg_copy', 'tg.customers', ARRAY['id'], 'TgCCust');
SELECT nodes_synced FROM pdb_mapped_graph_create('tg_copy', 'tg.orders', ARRAY['id'], 'TgCOrder');
SELECT pdb_mapped_graph_add_relation('tg_copy', 'tg.orders', ARRAY['customer_id'], 'tg.customers',
                                       'TG_PLACED') AS edges;
SELECT public.test_store_build() AS built;
SELECT (regexp_match(pdb_graph_store_info(), 'node_payload_bytes=(\d+)'))[1]::bigint > before
           AS a_copy_grows_the_store
FROM tg_bytes;
UPDATE tg_bytes
   SET before = (regexp_match(pdb_graph_store_info(), 'node_payload_bytes=(\d+)'))[1]::bigint;

SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_topo', 'tg.customers', ARRAY['id'], 'TgTCust');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_topo', 'tg.orders', ARRAY['id'], 'TgTOrder');
SELECT pdb_mapped_graph_add_relation('tg_topo', 'tg.orders', ARRAY['customer_id'], 'tg.customers',
                                       'TG_PLACED') AS edges;

-- A label registered for the kept plan's sake: its plan has the rewrite.
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_kept', 'tg.customers', ARRAY['id'], 'TgKept');
EXECUTE tg_kept('TgKept');
DEALLOCATE tg_kept;
RESET plan_cache_mode;
SELECT pdb_mapped_graph_drop('tg_kept');

-- Every form of read, on the copy and on the topology graph, before a build
-- and after one.  _id differs by construction.
CREATE FUNCTION public.tg_read(g TEXT, c TEXT, o TEXT) RETURNS TABLE (form TEXT, answer JSONB)
LANGUAGE plpgsql AS $$
DECLARE
    forms TEXT[][] := ARRAY[
        ['one value',   format('MATCH (n:%s) WHERE n.city = ''Oslo'' RETURN n.name AS a ORDER BY a LIMIT 3', c)],
        ['whole node',  format('MATCH (n:%s) RETURN n ORDER BY n.score DESC LIMIT 2', c)],
        ['properties',  format('MATCH (n:%s) WHERE n.name = ''c7'' RETURN properties(n) AS p', c)],
        ['keys',        format('MATCH (n:%s) WHERE n.name = ''c7'' RETURN keys(n) AS k', c)],
        ['count',       format('MATCH (n:%s) RETURN count(n) AS c', c)],
        ['count value', format('MATCH (n:%s) RETURN count(n.city) AS c', c)],
        ['group',       format('MATCH (n:%s) RETURN n.city AS c, count(*) AS k ORDER BY c', c)],
        ['hop',         format('MATCH (o:%s)-[:TG_PLACED]->(n:%s) WHERE n.name = ''c7'' RETURN o.total AS t ORDER BY t', o, c)],
        ['hop filter',  format('MATCH (o:%s)-[:TG_PLACED]->(n:%s) WHERE o.status = ''open'' AND n.city = ''Lima'' RETURN count(*) AS k', o, c)],
        ['reverse hop', format('MATCH (a:%s)<-[:TG_PLACED]-(o:%s) WHERE a.city = ''Lima'' AND o.total > 1300 RETURN a.name AS n, o.total AS t ORDER BY t LIMIT 3', c, o)],
        ['optional',    format('MATCH (a:%s) WHERE a.name = ''c9'' OPTIONAL MATCH (a)<-[:TG_PLACED]-(o:%s) RETURN a.name AS n, count(o) AS k', c, o)],
        ['aggregate',   format('MATCH (o:%s) RETURN sum(o.total) AS s, avg(o.total) AS a', o)],
        ['list and map',format('MATCH (n:%s) WHERE n.name = ''c9'' RETURN n.tags AS t, n.meta AS m, n.joined AS j', c)],
        ['missing key', format('MATCH (n:%s) WHERE n.name = ''c9'' RETURN n.nothing AS x', c)],
        ['is not null', format('MATCH (n:%s) WHERE n.city IS NOT NULL RETURN count(*) AS k', c)],
        ['distinct',    format('MATCH (n:%s) RETURN DISTINCT n.city AS c ORDER BY c', c)],
        ['order',       format('MATCH (n:%s) RETURN n.name AS a ORDER BY n.score DESC SKIP 1 LIMIT 2', c)],
        ['with',        format('MATCH (n:%s) WITH n.city AS c, max(n.score) AS m RETURN c, m ORDER BY c', c)],
        ['variable',    format('MATCH (o:%s)-[:TG_PLACED*1..1]->(n:%s) WHERE n.name = ''c7'' RETURN count(o) AS k', o, c)]
    ];
    i INT;
BEGIN
    PERFORM set_config('plexaridb.current_graph', g, true);
    FOR i IN 1 .. array_length(forms, 1) LOOP
        form := forms[i][1];
        SELECT jsonb_agg(x.r - '_id') INTO answer
        FROM (SELECT jsonb_strip_nulls(pdb_cypher(forms[i][2])::jsonb) AS r) x;
        RETURN NEXT;
    END LOOP;
END $$;
CREATE VIEW public.tg_differs AS
SELECT form, c.answer AS copy, t.answer AS topology
FROM public.tg_read('tg_copy', 'TgCCust', 'TgCOrder') c
JOIN public.tg_read('tg_topo', 'TgTCust', 'TgTOrder') t USING (form)
WHERE c.answer IS DISTINCT FROM t.answer
  AND form <> 'whole node';

SELECT count(*) AS forms_read FROM public.tg_read('tg_topo', 'TgTCust', 'TgTOrder') WHERE answer IS NOT NULL;
SELECT * FROM public.tg_differs;
SELECT public.test_store_build() AS built;
SELECT * FROM public.tg_differs;
SELECT answer -> 0 -> 'n' -> 'name' AS whole_node_name, answer -> 0 -> 'n' -> 'tags' AS whole_node_tags
FROM public.tg_read('tg_topo', 'TgTCust', 'TgTOrder') WHERE form = 'whole node';

-- The store took no value: 800 topology nodes add an empty container each, a
-- few bytes a node whatever the row holds.
SELECT ((regexp_match(pdb_graph_store_info(), 'node_payload_bytes=(\d+)'))[1]::bigint - before) / 800 < 16
           AS the_store_holds_no_value
FROM tg_bytes;

-- ANALYZE reads no source: nothing of it reaches pg_stats.
UPDATE tg.customers SET name = 'tg_stat_marker', city = 'tg_stat_marker';
ANALYZE pdb_nodes;
SELECT count(*) AS stats_naming_the_source
FROM pg_stats
WHERE tablename = 'pdb_nodes'
  AND (most_common_vals::text LIKE '%tg_stat_marker%' OR histogram_bounds::text LIKE '%tg_stat_marker%');
UPDATE tg.customers SET name = 'c' || id, city = CASE WHEN id % 2 = 0 THEN 'Oslo' ELSE 'Lima' END;

-- A value is the source's, with no refresh, under the statement's snapshot,
-- and a rollback takes it back.
SET plexaridb.current_graph = 'tg_topo';
UPDATE tg.customers SET name = 'renamed' WHERE id = 1;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 1.5 RETURN n.name AS name');
BEGIN;
UPDATE tg.customers SET name = 'in a transaction' WHERE id = 1;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 1.5 RETURN n.name AS name');
ROLLBACK;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 1.5 RETURN n.name AS name');
UPDATE tg.customers SET name = 'c1' WHERE id = 1;

-- A row the snapshot cannot see is no row where values are read, and is still
-- counted where they are not, until the graph catches up.
DELETE FROM tg.orders WHERE customer_id = 2;
DELETE FROM tg.customers WHERE id = 2;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) RETURN count(n.name) AS with_a_value');
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) RETURN count(n) AS nodes');
INSERT INTO tg.customers VALUES (2000, 'new', 'Oslo', NULL, 3000, NULL, NULL);
RESET plexaridb.current_graph;
SELECT sum(nodes_synced) AS synced FROM pdb_mapped_graph_refresh('tg_topo');
SET plexaridb.current_graph = 'tg_topo';
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) RETURN count(n) AS nodes_after_refresh');
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 3000 RETURN n.name AS name');
RESET plexaridb.current_graph;

-- A property write goes to the source row (plexaridb_topology_writes has every
-- form), rolled back here; a label write stays refused, and SQL's own read of
-- the row sees the source too.
SET plexaridb.current_graph = 'tg_topo';
BEGIN;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 SET n.name = ''x'' RETURN n.name AS written');
ROLLBACK;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 SET n:TgSecond');
RESET plexaridb.current_graph;
SELECT properties ->> 'name' AS sql_read FROM pdb_nodes WHERE node_type = 'TgTCust' AND properties ->> 'city' = 'Lima' ORDER BY 1 LIMIT 1;
SELECT pdb_node_props_read(node_id) ->> 'name' AS by_id FROM pdb_mapped_node_map
 WHERE source_table = 'customers' AND source_pk = ARRAY['3'] AND graph_id = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'tg_topo');

-- A scan past one read-ahead window, a rescan, and a parallel scan.
CREATE TABLE tg.big (id INT PRIMARY KEY, v INT);
INSERT INTO tg.big SELECT i, i FROM generate_series(1, 2500) i;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_big', 'tg.big', ARRAY['id'], 'TgBig');
SELECT sum((properties ->> 'v')::int) AS window_sum, (SELECT sum(v) FROM tg.big) AS source_sum
FROM pdb_nodes WHERE node_type = 'TgBig';
SELECT g, x.s FROM generate_series(1, 2) g,
LATERAL (SELECT sum((properties ->> 'v')::int) + g * 0 AS s FROM pdb_nodes WHERE node_type = 'TgBig') x;
SELECT public.test_store_build() AS built;
ALTER TABLE pdb_nodes SET (parallel_workers = 2);
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SET cpu_tuple_cost = 10;
SET cpu_operator_cost = 10;
-- The plan must be a parallel one, or the sum below proves nothing.
EXPLAIN (COSTS OFF) SELECT sum((properties ->> 'v')::int) FROM pdb_nodes WHERE node_type = 'TgBig';
SELECT sum((properties ->> 'v')::int) AS parallel_sum FROM pdb_nodes WHERE node_type = 'TgBig';
RESET cpu_tuple_cost;
RESET cpu_operator_cost;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET max_parallel_workers_per_gather;
RESET enable_indexscan;
RESET enable_bitmapscan;
ALTER TABLE pdb_nodes RESET (parallel_workers);

-- Keys of other types, a composite key, and named columns.
CREATE TABLE tg.ckey (a TEXT, b UUID, c NUMERIC, note TEXT, secret TEXT, PRIMARY KEY (a, b, c));
INSERT INTO tg.ckey VALUES ('x y''z', '00000000-0000-0000-0000-00000000000a', 1.50, 'n', 's');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_ckey', 'tg.ckey', ARRAY['a', 'b', 'c'], 'TgCkey', ARRAY['note']);
SET plexaridb.current_graph = 'tg_ckey';
SELECT * FROM pdb_cypher('MATCH (n:TgCkey) RETURN properties(n) AS p');
RESET plexaridb.current_graph;

-- A query for one label reads no other label's source: this role may read
-- neither table, and a native label beside a topology graph answers.
CREATE TABLE tg.closed (id INT PRIMARY KEY, x TEXT);
INSERT INTO tg.closed VALUES (1, 'closed');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_closed', 'tg.closed', ARRAY['id'], 'TgClosed');
SELECT * FROM pdb_cypher('CREATE (:TgNative {v: 7})');
SET client_min_messages = error;
DROP ROLE IF EXISTS tg_label;
RESET client_min_messages;
CREATE ROLE tg_label NOLOGIN;
SELECT pdb_grant_tenant_access('tg_label');
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SET ROLE tg_label;
SELECT properties ->> 'v' AS native_read_by_a_seq_scan FROM pdb_nodes WHERE node_labels @> ARRAY['TgNative'];
RESET ROLE;
RESET enable_indexscan;
RESET enable_bitmapscan;
DROP OWNED BY tg_label;
DROP ROLE tg_label;
SELECT * FROM pdb_cypher('MATCH (n:TgNative) DELETE n');
SELECT pdb_mapped_graph_drop('tg_closed');

-- A registered source followed by its OID: a rename follows it, and a table
-- made under the old name is not read.
SET plexaridb.current_graph = 'tg_ckey';
SELECT * FROM pdb_cypher('MATCH (n:TgCkey) RETURN n.note AS before_the_rename');
RESET plexaridb.current_graph;
ALTER TABLE tg.ckey RENAME TO ckey2;
CREATE TABLE tg.ckey (a TEXT, b UUID, c NUMERIC, note TEXT);
INSERT INTO tg.ckey VALUES ('x y''z', '00000000-0000-0000-0000-00000000000a', 1.50, 'an impostor');
SET plexaridb.current_graph = 'tg_ckey';
SELECT * FROM pdb_cypher('MATCH (n:TgCkey) RETURN n.note AS note');
RESET plexaridb.current_graph;
DROP TABLE tg.ckey;
-- The registered table is held by its anchor: a plain DROP is refused, and
-- CASCADE takes its nodes out of the graph in the same statement.
DROP TABLE tg.ckey2;
SET client_min_messages = warning;
DROP TABLE tg.ckey2 CASCADE;
RESET client_min_messages;
SET plexaridb.current_graph = 'tg_ckey';
SELECT * FROM pdb_cypher('MATCH (n:TgCkey) RETURN n.note AS note');
RESET plexaridb.current_graph;
SELECT pdb_mapped_graph_drop('tg_ckey');

-- A value's cast that reads a topology graph is refused, not recursed into.
CREATE TYPE tg.reader AS ENUM ('a');
CREATE FUNCTION tg.reader_json(tg.reader) RETURNS JSON LANGUAGE plpgsql AS $$
BEGIN
    PERFORM properties FROM plexaridb.pdb_nodes WHERE node_type = 'TgBig' LIMIT 1;
    RETURN '1'::json;
END $$;
CREATE CAST (tg.reader AS JSON) WITH FUNCTION tg.reader_json(tg.reader);
CREATE TABLE tg.loopy (id INT PRIMARY KEY, r tg.reader);
INSERT INTO tg.loopy VALUES (1, 'a');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_loop', 'tg.loopy', ARRAY['id'], 'TgLoop');
SELECT properties FROM pdb_nodes WHERE node_type = 'TgLoop';
SELECT pdb_mapped_graph_drop('tg_loop');

-- Privileges.  The map stays closed to a role, and the source's own grants
-- decide its values.
SET client_min_messages = error;
DROP ROLE IF EXISTS tg_reader;
RESET client_min_messages;
CREATE ROLE tg_reader NOLOGIN;
SELECT pdb_grant_tenant_access('tg_reader');
GRANT USAGE ON SCHEMA tg TO tg_reader;
SET ROLE tg_reader;
SET plexaridb.current_graph = 'tg_topo';
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 RETURN n.name AS name');
RESET ROLE;
GRANT SELECT ON tg.customers, tg.orders TO tg_reader;
SET ROLE tg_reader;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 RETURN n.name AS name');
SELECT count(*) FROM pdb_mapped_node_map;
RESET ROLE;
REVOKE SELECT ON tg.customers FROM tg_reader;

-- A definer does not lift its caller past the source's grants.
CREATE FUNCTION tg.definer_read() RETURNS TEXT LANGUAGE sql SECURITY DEFINER AS $$
    SELECT properties ->> 'name' FROM plexaridb.pdb_nodes WHERE node_type = 'TgTCust' ORDER BY 1 LIMIT 1;
$$;
GRANT EXECUTE ON FUNCTION tg.definer_read() TO tg_reader;
SELECT tg.definer_read() AS the_owner_reads;
SET ROLE tg_reader;
SELECT tg.definer_read() AS a_role_without_the_grant;
RESET ROLE;
DROP FUNCTION tg.definer_read();

-- Nor does a caller lift a definer.  A definer's code can keep what it reads,
-- and so can a materialized view its owner defined and an administrator
-- refreshes: each runs as a role the source does not grant, and reading with
-- the caller's rights would hand that role the values.
SET client_min_messages = warning;
DROP ROLE IF EXISTS tg_keeper;
RESET client_min_messages;
CREATE ROLE tg_keeper NOLOGIN;
SELECT pdb_grant_tenant_access('tg_keeper') IS NOT NULL AS keeper_granted;
CREATE SCHEMA tgk AUTHORIZATION tg_keeper;
GRANT USAGE ON SCHEMA tg TO tg_keeper;
SET ROLE tg_keeper;
SELECT properties ->> 'name' AS keeper_reads FROM plexaridb.pdb_nodes WHERE node_type = 'TgTCust' LIMIT 1;
CREATE TABLE tgk.kept (v text);
CREATE FUNCTION tgk.keep() RETURNS void LANGUAGE sql SECURITY DEFINER AS $$
    INSERT INTO tgk.kept SELECT properties ->> 'name' FROM plexaridb.pdb_nodes WHERE node_type = 'TgTCust';
$$;
CREATE MATERIALIZED VIEW tgk.view_kept AS
    SELECT properties ->> 'name' AS v FROM plexaridb.pdb_nodes WHERE node_type = 'TgTCust' WITH NO DATA;
RESET ROLE;
SELECT tgk.keep() AS administrator_runs_the_definer;
REFRESH MATERIALIZED VIEW tgk.view_kept;
SET ROLE tg_keeper;
SELECT count(*) AS kept_nothing FROM tgk.kept;
RESET ROLE;
-- Granted, both may read.
GRANT SELECT ON tg.customers TO tg_keeper;
SELECT tgk.keep() AS now_allowed;
SELECT count(*) > 0 AS kept_once_granted FROM tgk.kept;
REVOKE SELECT ON tg.customers FROM tg_keeper;
DROP SCHEMA tgk CASCADE;
REVOKE USAGE ON SCHEMA tg FROM tg_keeper;
DROP OWNED BY tg_keeper;
DROP ROLE tg_keeper;

REVOKE SELECT ON tg.customers FROM tg_reader;
GRANT SELECT (id, name) ON tg.customers TO tg_reader;
SET ROLE tg_reader;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 RETURN n.name AS name');
RESET ROLE;
GRANT SELECT ON tg.customers TO tg_reader;

-- Row security turned on after registration: a node the role's policy hides
-- is no node to it, counted or not (plexaridb_topology_rls tests the rest).
ALTER TABLE tg.customers ENABLE ROW LEVEL SECURITY;
CREATE POLICY tg_some ON tg.customers TO tg_reader USING (id < 3);
SET ROLE tg_reader;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) RETURN count(n) AS seen');
RESET ROLE;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) RETURN count(n) AS all_of_them');
SELECT count(*) FILTER (WHERE id < 3) AS the_policy_shows, count(*) AS rows_in_table FROM tg.customers;
SELECT * FROM pdb_cypher('MATCH (n:TgTCust) WHERE n.score = 4.5 RETURN n.name AS owner_is_not_restricted');
DROP POLICY tg_some ON tg.customers;
ALTER TABLE tg.customers DISABLE ROW LEVEL SECURITY;
RESET plexaridb.current_graph;
DROP OWNED BY tg_reader;
DROP ROLE tg_reader;

-- Registration refuses what it could not read rightly.
\set VERBOSITY terse
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'customers', ARRAY['id']);
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.nothing', ARRAY['id']);
CREATE TABLE tg.nokey (a INT, b TEXT);
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.nokey', ARRAY['a']);
CREATE VIEW tg.aview AS SELECT * FROM tg.customers;
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.aview', ARRAY['id']);
CREATE TABLE tg.secured (id INT PRIMARY KEY);
ALTER TABLE tg.secured ENABLE ROW LEVEL SECURITY, FORCE ROW LEVEL SECURITY;
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.secured', ARRAY['id']);
CREATE TABLE tg.dated (d DATE PRIMARY KEY);
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.dated', ARRAY['d']);
CREATE TABLE tg.nullable (id INT UNIQUE);
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.nullable', ARRAY['id']);
-- A key the replica identity does not cover: a decoded delete would carry
-- no value for it.  A unique key outside the primary key is refused in
-- both modes; the same key is accepted once it is the identity's index, or
-- under REPLICA IDENTITY FULL.
CREATE TABLE tg.ident (id INT PRIMARY KEY, code TEXT NOT NULL UNIQUE);
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.ident', ARRAY['code']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.ident', ARRAY['code']);
SELECT * FROM pdb_mapped_graph_create_c('tg_bad', 'tg.ident', ARRAY['code']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.ident', ARRAY['id', 'code']);
ALTER TABLE tg.ident REPLICA IDENTITY NOTHING;
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.ident', ARRAY['id']);
ALTER TABLE tg.ident REPLICA IDENTITY USING INDEX ident_code_key;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tg_ident', 'tg.ident', ARRAY['code']);
CREATE TABLE tg.identfull (code TEXT);
ALTER TABLE tg.identfull REPLICA IDENTITY FULL;
SELECT nodes_synced FROM pdb_mapped_graph_create('tg_identf', 'tg.identfull', ARRAY['code']);
SELECT pdb_mapped_graph_drop('tg_ident');
SELECT pdb_mapped_graph_drop('tg_identf');
-- A key type whose text the change triggers, the WAL apply worker and the
-- sync spell differently is refused in both modes and by the C
-- registration: a deleted row of such a table would keep its node, because
-- the change log's '2026-01-01T10:00:00' (or 'ab ' for a char(3)) matches no
-- node map key '2026-01-01 10:00:00' (or 'ab').
CREATE TABLE tg.stamped (k TIMESTAMP PRIMARY KEY);
CREATE TABLE tg.zoned (k TIMESTAMPTZ PRIMARY KEY);
CREATE TABLE tg.floated (k FLOAT8 PRIMARY KEY);
CREATE TABLE tg.flagged (k BOOLEAN PRIMARY KEY);
CREATE TABLE tg.padded (k CHAR(3) PRIMARY KEY);
CREATE DOMAIN tg.when_d AS TIMESTAMP;
CREATE TABLE tg.whend (k tg.when_d PRIMARY KEY);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.stamped', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.zoned', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.floated', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.flagged', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.padded', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create('tg_bad', 'tg.whend', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create_c('tg_bad', 'tg.stamped', ARRAY['k']);
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.padded', ARRAY['k']);
SELECT count(*) AS refused_left_no_mapping FROM pdb_mapped_graph_mappings WHERE graph_name = 'tg_bad';

-- Every key type the gate admits is spelled alike by the three writers --
-- the change triggers' expression (_pdb_vchange_key_expr), the sync's cast
-- to text (_pdb_composite_pk_expr) and the type's output function, which
-- the WAL apply worker uses -- under settings that change the text of the
-- types the gate refuses.
CREATE TYPE tg.tone AS ENUM ('low', 'high');
CREATE DOMAIN tg.wide AS BIGINT;
CREATE DOMAIN tg.wider AS tg.wide;
CREATE TABLE tg.spell (i2 INT2, i4 INT4, i8 INT8, n NUMERIC, t TEXT, v VARCHAR(8),
                       u UUID, e tg.tone, d tg.wider);
INSERT INTO tg.spell VALUES
    (-32768, -2147483648, -9223372036854775808, 1.50, 'a b  ', 'x  ',
     'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'high', -1),
    (0, 0, 9223372036854775807, -0.0000000000000000000001, '', '',
     '00000000-0000-0000-0000-000000000000', 'low', 0),
    (32767, 2147483647, 1, 1e30, E'tab\there "q" \\', 'ü',
     'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11', 'low', 123456789012),
    (1, 1, 1, 'NaN', 'x', 'x', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a12', 'high', 1),
    (1, 1, 1, 'Infinity', 'x', 'x', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a13', 'high', 1);
CREATE TABLE tg.misspelt (ts TIMESTAMP, tz TIMESTAMPTZ, c CHAR(3), b BOOLEAN);
INSERT INTO tg.misspelt VALUES ('2026-01-01 10:00:00', '2026-01-01 10:00:00+00', 'ab', true);
-- The columns of p_rel whose text the three writers spell differently, with
-- how many rows differ.
CREATE FUNCTION pg_temp.tg_misspelt(p_rel REGCLASS)
RETURNS TABLE (col TEXT, rows_differ BIGINT)
LANGUAGE plpgsql AS $$
BEGIN
    FOR col IN SELECT a.attname FROM pg_attribute a
                WHERE a.attrelid = p_rel AND a.attnum > 0 AND NOT a.attisdropped
                ORDER BY a.attnum LOOP
        EXECUTE format('SELECT count(*) FROM %s s WHERE %s IS DISTINCT FROM (%s)[1] '
                       'OR %2$s IS DISTINCT FROM pg_catalog.format(''%%s'', s.%4$I)',
                       p_rel,
                       plexaridb._pdb_vchange_key_expr(p_rel, 's', ARRAY[col]),
                       replace(plexaridb._pdb_composite_pk_expr(ARRAY[col]), 'src.', 's.'),
                       col) INTO rows_differ;
        IF rows_differ > 0 THEN
            RETURN NEXT;
        END IF;
    END LOOP;
END $$;
SET DateStyle = 'SQL, DMY';
SET TimeZone = 'Pacific/Chatham';
SET extra_float_digits = -3;
SET IntervalStyle = 'sql_standard';
SELECT * FROM pg_temp.tg_misspelt('tg.spell');
-- The check sees these refused types differ within one session.  A float
-- is refused because its text follows extra_float_digits, which differs
-- between sessions, not within one.
SELECT * FROM pg_temp.tg_misspelt('tg.misspelt');
RESET DateStyle;
RESET TimeZone;
RESET extra_float_digits;
RESET IntervalStyle;
-- The sample covers every built-in type the gate admits: one more admitted
-- type without a column here is one no test spells.
SELECT t.typname AS admitted_without_a_sample
  FROM pg_type t
 WHERE t.typnamespace = 'pg_catalog'::regnamespace AND t.typtype = 'b'
   AND _pdb_mapped_key_type_ok(t.oid)
EXCEPT
SELECT tb.typname
  FROM pg_attribute a JOIN pg_type tb ON tb.oid = a.atttypid
 WHERE a.attrelid = 'tg.spell'::regclass AND a.attnum > 0;
SELECT _pdb_mapped_key_type_ok('tg.tone'::regtype) AS enum_ok,
       _pdb_mapped_key_type_ok('tg.wider'::regtype) AS domain_over_bigint_ok,
       _pdb_mapped_key_type_ok('tg.when_d'::regtype) AS domain_over_timestamp_ok;

-- pdb_mapped_graph_auto_register skips a table whose key cannot key a
-- graph, with a warning naming it and why, and the foreign keys from or to
-- it; it registers the rest and lists what it skipped.
CREATE SCHEMA tg_auto;
CREATE TABLE tg_auto.good (id INT PRIMARY KEY, name TEXT);
CREATE TABLE tg_auto.stamped (at TIMESTAMP PRIMARY KEY, good_id INT REFERENCES tg_auto.good (id));
CREATE TABLE tg_auto.unkeyed (code TEXT, note TEXT);
INSERT INTO tg_auto.good VALUES (1, 'a'), (2, 'b');
SELECT total_tables, total_fks, total_nodes, total_edges, skipped_tables
  FROM pdb_mapped_graph_auto_register('tg_auto', ARRAY['tg_auto']);
SELECT source_table, mapping_type FROM pdb_mapped_graph_mappings
 WHERE graph_name = 'tg_auto' ORDER BY 1, 2;
SELECT pdb_mapped_graph_drop('tg_auto');
CREATE TABLE tg.other (id INT PRIMARY KEY, x TEXT);
SELECT * FROM pdb_mapped_graph_create('tg_topo', 'tg.other', ARRAY['id'], 'TgOther');
SELECT * FROM pdb_mapped_graph_create_topology('tg_copy', 'tg.other', ARRAY['id'], 'TgOther');
\set VERBOSITY default

-- Nothing is derived from a topology label, in either order.
SELECT pdb_store_register_node_column('TgTCust', 'name', 'str');
SELECT pdb_store_register_node_index('TgTCust', 'name', 'str');
SELECT pdb_store_register_hot_property('score', 'TgTCust');
SELECT * FROM pdb_cypher('CREATE INDEX FOR (n:TgTCust) ON (n.name)');
SELECT * FROM pdb_cypher('CREATE CONSTRAINT FOR (n:TgTCust) REQUIRE n.name IS UNIQUE');
SELECT pdb_store_register_node_column('TgLater', 'name', 'str');
CREATE TABLE tg.later (id INT PRIMARY KEY, name TEXT);
\set VERBOSITY terse
SELECT * FROM pdb_mapped_graph_create_topology('tg_bad', 'tg.later', ARRAY['id'], 'TgLater');
\set VERBOSITY default
DELETE FROM pdb_store_node_columns WHERE node_type = 'TgLater';

-- Cleanup
SELECT pdb_mapped_graph_drop('tg_big');
SELECT pdb_mapped_graph_drop('tg_topo');
SELECT pdb_mapped_graph_drop('tg_copy');
DROP VIEW public.tg_differs;
DROP FUNCTION public.tg_read(TEXT, TEXT, TEXT);
SET client_min_messages TO warning;
DROP SCHEMA tg CASCADE;
RESET client_min_messages;

-- =============================================================================
-- A renamed source: the graph follows the table, by its OID
--
-- A mapping keeps the name it was registered under; the table is its OID.  So
-- after a rename the graph keeps syncing the renamed table, in every refresh,
-- and a table created under the old name is never read
-- (scripts/check-mapped-source-oid.sh).
-- =============================================================================
CREATE SCHEMA ar;
CREATE TABLE ar.cust (id INT PRIMARY KEY, name TEXT);
CREATE TABLE ar.ord (id INT PRIMARY KEY, cust_id INT REFERENCES ar.cust (id));
INSERT INTO ar.cust VALUES (1, 'ann'), (2, 'bob');
INSERT INTO ar.ord VALUES (10, 1);
SELECT nodes_synced FROM pdb_mapped_graph_create('ar', 'ar.cust', ARRAY['id'], 'ArCust');
SELECT nodes_synced FROM pdb_mapped_graph_create('ar', 'ar.ord', ARRAY['id'], 'ArOrd');
-- Adding a relation builds the store as part of its work.  A build of the
-- same store the janitor has in progress is skipped, with a notice, and
-- the janitor's build takes in the same rows; the notice is quieted
-- because nothing here depends on which of the two builds ran.
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_add_relation('ar', 'ar.ord', ARRAY['cust_id'], 'ar.cust', 'AR_PLACED_BY') AS related;
SELECT pdb_mapped_graph_install_triggers('ar') AS triggers;
RESET client_min_messages;
SELECT count(*) = 3 AND bool_and(source_oid IS NOT NULL) AS every_mapping_has_its_oid
FROM pdb_mapped_graph_mappings WHERE graph_name = 'ar';

-- The rename, and another table under the old name.
ALTER TABLE ar.cust RENAME TO cust_real;
CREATE TABLE ar.cust (id INT PRIMARY KEY, name TEXT);
INSERT INTO ar.cust VALUES (1, 'impostor'), (99, 'impostor');

-- A role granted only the renamed table writes it: the triggers log as the
-- log's owner, under the name the source was registered with.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS ar_writer;
RESET client_min_messages;
CREATE ROLE ar_writer NOLOGIN;
GRANT USAGE ON SCHEMA ar TO ar_writer;
GRANT SELECT, INSERT, UPDATE ON ar.cust_real, ar.ord TO ar_writer;
SET ROLE ar_writer;
UPDATE ar.cust_real SET name = 'ann2' WHERE id = 1;
INSERT INTO ar.cust_real VALUES (3, 'cat');
INSERT INTO ar.ord VALUES (11, 3);
RESET ROLE;
SELECT source_schema, source_table, source_pk, op
FROM pdb_mapped_change_log l JOIN pdb_graphs g ON g.graph_id = l.graph_id
WHERE g.graph_name = 'ar' ORDER BY log_seq;

-- The janitor's refresh applies them: the renamed table's changes reach the
-- graph, and the impostor is not read.
SELECT pdb_mapped_refresh_pending() >= 1 AS refreshed;
SET plexaridb.current_graph = 'ar';
SELECT * FROM pdb_cypher('MATCH (c:ArCust) RETURN c.name AS name ORDER BY name');
SELECT * FROM pdb_cypher('MATCH (o:ArOrd)-[:AR_PLACED_BY]->(c:ArCust) RETURN c.name AS c ORDER BY c');

-- So does a full refresh, reported under the registered name.
SELECT * FROM pdb_mapped_graph_refresh('ar') ORDER BY 1, 2, 3;
SELECT * FROM pdb_cypher('MATCH (c:ArCust) RETURN c.name AS name ORDER BY name');
SELECT * FROM pdb_cypher('MATCH (o:ArOrd)-[:AR_PLACED_BY]->(c:ArCust) RETURN c.name AS c ORDER BY c');
RESET plexaridb.current_graph;

-- Registration refuses the impostor under the held name, and the renamed
-- table under its new one.
\set VERBOSITY terse
SELECT * FROM pdb_mapped_graph_create('ar', 'ar.cust', ARRAY['id'], 'ArOther');
SELECT * FROM pdb_mapped_graph_create('ar', 'ar.cust_real', ARRAY['id'], 'ArOther');
SELECT * FROM pdb_mapped_graph_create_c('ar', 'ar.cust', ARRAY['id']);
\set VERBOSITY default

-- A change-log trigger put on another table, naming this graph's mapping,
-- logs nothing for it.
DO $$
BEGIN
    EXECUTE format('CREATE TRIGGER ar_forged AFTER INSERT ON ar.cust '
                   'REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT '
                   'EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_insert(%L, %L, %L, %L)',
                   (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'ar'), 'ar', 'id', 'cust');
END $$;
DO $$
BEGIN
    INSERT INTO ar.cust VALUES (100, 'forged');
    RAISE NOTICE 'forged trigger: logged';
EXCEPTION WHEN object_not_in_prerequisite_state THEN
    RAISE NOTICE 'forged trigger: refused';
END $$;
DROP TRIGGER ar_forged ON ar.cust;

-- Change-log triggers whose graph does not exist, as a restore leaves them
-- when it carries the table and not its graph, log nothing and let every
-- write through, each with a warning naming the triggers to drop.
CREATE TABLE ar.w677_orphan (id int PRIMARY KEY, v text);
CREATE TRIGGER _pdb_vchange_9677001_ar_w677_orphan_ins AFTER INSERT ON ar.w677_orphan
    REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_insert('9677001', 'ar', 'id', 'w677_orphan');
CREATE TRIGGER _pdb_vchange_9677001_ar_w677_orphan_upd AFTER UPDATE ON ar.w677_orphan
    REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_update('9677001', 'ar', 'id', 'w677_orphan');
CREATE TRIGGER _pdb_vchange_9677001_ar_w677_orphan_del AFTER DELETE ON ar.w677_orphan
    REFERENCING OLD TABLE AS old_rows FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_delete('9677001', 'ar', 'id', 'w677_orphan');
INSERT INTO ar.w677_orphan VALUES (1, 'a'), (2, 'b');
UPDATE ar.w677_orphan SET v = 'c' WHERE id = 1;
DELETE FROM ar.w677_orphan WHERE id = 2;
SELECT id, v FROM ar.w677_orphan ORDER BY id;
SELECT count(*) AS logged FROM pdb_mapped_change_log WHERE graph_id = 9677001;
-- The warning names the triggers whatever the table's name and the
-- session's string settings.
ALTER TABLE ar.w677_orphan RENAME TO "w677 Orphan";
BEGIN;
SET LOCAL standard_conforming_strings = off;
INSERT INTO ar."w677 Orphan" VALUES (3, 'd');
COMMIT;
-- A graph made later with the orphan's id does not inherit its triggers:
-- the graph maps no such table, so the write goes through with a warning and
-- nothing is logged for that graph.
BEGIN;
INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (9677001, 'w677_taken');
\set VERBOSITY terse
SAVEPOINT s;
INSERT INTO ar."w677 Orphan" VALUES (4, 'e');
SELECT count(*) AS logged FROM pdb_mapped_change_log WHERE graph_id = 9677001;
ROLLBACK TO SAVEPOINT s;
\set VERBOSITY default
ROLLBACK;
DROP TABLE ar."w677 Orphan";
-- The same for a table an ordinary role owns, with the trigger a restore
-- made on it: the role's write goes through with the warning, and nothing
-- is logged.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w677_owner;
RESET client_min_messages;
CREATE ROLE w677_owner;
CREATE SCHEMA w677 AUTHORIZATION w677_owner;
CREATE TABLE w677.t (id int PRIMARY KEY);
ALTER TABLE w677.t OWNER TO w677_owner;
CREATE TRIGGER _pdb_vchange_9677002_w677_t_ins AFTER INSERT ON w677.t
    REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_insert('9677002', 'w677', 'id', 't');
SET ROLE w677_owner;
INSERT INTO w677.t VALUES (1);
SELECT count(*) AS rows_written FROM w677.t;
RESET ROLE;
SELECT count(*) AS logged FROM pdb_mapped_change_log WHERE graph_id = 9677002;
DROP SCHEMA w677 CASCADE;
DROP ROLE w677_owner;

-- After a read, the name it used must still be the mapping's table.
SELECT _pdb_mapped_source_held((SELECT graph_id FROM pdb_graphs WHERE graph_name = 'ar'),
                                 'ar', 'cust', 'ar.cust_real') AS still_the_table;
\set VERBOSITY terse
SELECT _pdb_mapped_source_held((SELECT graph_id FROM pdb_graphs WHERE graph_name = 'ar'),
                                 'ar', 'cust', 'ar.cust');
\set VERBOSITY default

-- A topology graph follows a rename too: its values, a refresh, and a Cypher
-- create that syncs the new node by key.
CREATE TABLE ar.tcust (id INT PRIMARY KEY, name TEXT);
INSERT INTO ar.tcust VALUES (1, 'tia');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('ar_t', 'ar.tcust', ARRAY['id'], 'ArTCust');
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_install_triggers('ar_t') AS triggers;
RESET client_min_messages;
ALTER TABLE ar.tcust RENAME TO tcust_real;
CREATE TABLE ar.tcust (id INT PRIMARY KEY, name TEXT);
INSERT INTO ar.tcust VALUES (99, 'impostor');
SELECT * FROM pdb_mapped_graph_refresh('ar_t');
SET plexaridb.current_graph = 'ar_t';
SELECT * FROM pdb_cypher('CREATE (n:ArTCust {id: 2, name: ''tom''}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:ArTCust) RETURN n.name AS name ORDER BY name');
RESET plexaridb.current_graph;
SELECT id, name FROM ar.tcust_real ORDER BY id;

-- A dropped source: the mapping forgets its OID at the drop, a refresh
-- refuses, and the janitor's refresh warns of that graph and goes on.
INSERT INTO ar.tcust_real VALUES (3, 'tess');
DROP TABLE ar.ord;
SELECT source_table, source_oid IS NULL AS forgotten
FROM pdb_mapped_graph_mappings WHERE graph_name = 'ar' ORDER BY mapping_id;
\set VERBOSITY terse
SELECT * FROM pdb_mapped_graph_refresh('ar');
\set VERBOSITY default
INSERT INTO ar.cust_real VALUES (4, 'dan');
SELECT pdb_mapped_refresh_pending() AS graphs_refreshed;
SET plexaridb.current_graph = 'ar_t';
SELECT * FROM pdb_cypher('MATCH (n:ArTCust) RETURN n.name AS name ORDER BY name');
RESET plexaridb.current_graph;

-- The drop is seen through DROP SCHEMA ... CASCADE and DROP OWNED too.
CREATE SCHEMA ar2;
CREATE TABLE ar2.t (id INT PRIMARY KEY);
SELECT nodes_synced FROM pdb_mapped_graph_create('ar2', 'ar2.t', ARRAY['id'], 'Ar2T');
SET client_min_messages TO warning;
DROP ROLE IF EXISTS ar_owner;
RESET client_min_messages;
CREATE ROLE ar_owner NOLOGIN;
CREATE TABLE ar.owned (id INT PRIMARY KEY);
SELECT nodes_synced FROM pdb_mapped_graph_create('ar2', 'ar.owned', ARRAY['id'], 'Ar2Owned');
ALTER TABLE ar.owned OWNER TO ar_owner;
SET client_min_messages TO warning;
DROP SCHEMA ar2 CASCADE;
RESET client_min_messages;
DROP OWNED BY ar_owner;
SELECT source_table, source_oid IS NULL AS forgotten
FROM pdb_mapped_graph_mappings WHERE graph_name = 'ar2' ORDER BY mapping_id;

-- A temporary table cannot be a source: a refresh in another session could
-- not read it.
CREATE TEMP TABLE ar_temp (id INT PRIMARY KEY);
DO $$
BEGIN
    PERFORM pdb_mapped_graph_create('ar3', 'ar_temp', ARRAY['id'], 'Ar3');
    RAISE NOTICE 'temporary source: registered';
EXCEPTION WHEN wrong_object_type THEN
    RAISE NOTICE 'temporary source: refused';
END $$;
DROP TABLE ar_temp;

SELECT pdb_mapped_graph_drop('ar');
SELECT pdb_mapped_graph_drop('ar_t');
SELECT pdb_mapped_graph_drop('ar2');
SET client_min_messages TO warning;
DROP SCHEMA ar CASCADE;
RESET client_min_messages;
DROP OWNED BY ar_writer;
DROP ROLE ar_writer;
DROP ROLE ar_owner;

-- =============================================================================
-- A cast to json a role wrote never runs as the change log's owner
--
-- The change-log triggers run as the log's owner.  A key of a type that is not
-- built in is read by its output function, which only a superuser can write;
-- to_jsonb would have called the type owner's cast, as superuser, on every
-- write to the table (scripts/check-definer-json.sh).
-- =============================================================================
SET client_min_messages TO warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ac_owner') THEN
        EXECUTE 'DROP OWNED BY ac_owner';
    END IF;
END $$;
DROP ROLE IF EXISTS ac_owner;
RESET client_min_messages;
CREATE ROLE ac_owner NOLOGIN;
CREATE SCHEMA ac AUTHORIZATION ac_owner;
SET ROLE ac_owner;
CREATE TYPE ac.mood AS ENUM ('ok', 'bad');
CREATE TABLE ac.ran (who TEXT);
GRANT INSERT ON ac.ran TO PUBLIC;
CREATE FUNCTION ac.mood_json(m ac.mood) RETURNS json LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    INSERT INTO ac.ran VALUES (current_user);
    RETURN to_json(m::text);
END $$;
CREATE CAST (ac.mood AS json) WITH FUNCTION ac.mood_json(ac.mood);
CREATE TABLE ac.pet (m ac.mood PRIMARY KEY, name TEXT);
RESET ROLE;
SELECT nodes_synced FROM pdb_mapped_graph_create('ac', 'ac.pet', ARRAY['m'], 'AcPet');
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_install_triggers('ac') AS triggers;
RESET client_min_messages;
DELETE FROM ac.ran;
SET ROLE ac_owner;
INSERT INTO ac.pet VALUES ('ok', 'rex');
UPDATE ac.pet SET m = 'bad';
DELETE FROM ac.pet;
RESET ROLE;
SELECT source_pk, op
FROM pdb_mapped_change_log l JOIN pdb_graphs g ON g.graph_id = l.graph_id
WHERE g.graph_name = 'ac' ORDER BY log_seq;
SELECT count(*) AS cast_ran FROM ac.ran;
SELECT pdb_mapped_graph_drop('ac');
SET client_min_messages TO warning;
DROP SCHEMA ac CASCADE;
RESET client_min_messages;
DROP ROLE ac_owner;

-- =============================================================================
-- A mapped graph reads its sources as its owner
--
-- The role that first registers into a graph owns it.  Every refresh -- a
-- superuser's, the automatic one, the WAL apply worker's -- reads the sources
-- as that owner in a security-restricted operation, so a view's function the
-- owner wrote never runs as superuser (scripts/check-mapped-refresh-owner.sh;
-- the janitor itself: test/tap/t/033_mapped_auto_refresh.pl).
-- =============================================================================
SET client_min_messages TO warning;
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['ow_owner', 'ow_other', 'ow_gone', 'ow_heir'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
            EXECUTE format('DROP OWNED BY %I', r);
        END IF;
    END LOOP;
END $$;
DROP ROLE IF EXISTS ow_owner;
DROP ROLE IF EXISTS ow_other;
DROP ROLE IF EXISTS ow_gone;
DROP ROLE IF EXISTS ow_heir;
RESET client_min_messages;
CREATE ROLE ow_owner NOLOGIN;
CREATE ROLE ow_other NOLOGIN;
CREATE ROLE ow_gone NOLOGIN;
CREATE ROLE ow_heir NOLOGIN;
-- The grants a registering role needs (concepts/mapped-graph.md lists them).
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['ow_owner', 'ow_other', 'ow_gone', 'ow_heir'] LOOP
        EXECUTE format('GRANT USAGE ON SCHEMA plexaridb TO %I', r);
        EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA plexaridb TO %I', r);
        EXECUTE format('GRANT USAGE ON ALL SEQUENCES IN SCHEMA plexaridb TO %I', r);
        EXECUTE format('GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO %I', r);
        EXECUTE format('REVOKE ALL ON plexaridb.pdb_mapped_graph_owner FROM %I', r);
    END LOOP;
END $$;

CREATE SCHEMA ow AUTHORIZATION ow_owner;
SET ROLE ow_owner;
CREATE TABLE ow.seen (who TEXT);
GRANT INSERT ON ow.seen TO PUBLIC;
CREATE TABLE ow.people_t (id INT PRIMARY KEY, name TEXT);
INSERT INTO ow.people_t VALUES (1, 'ada'), (2, 'bo');
CREATE FUNCTION ow.peek(i INT) RETURNS BOOLEAN LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    INSERT INTO ow.seen VALUES (current_user);
    RETURN true;
END $$;
CREATE VIEW ow.people AS SELECT id, name FROM ow.people_t WHERE ow.peek(id);
-- Registering a source analyzes one of the extension's tables as the caller.
-- A role that does not own that table may not analyze it, and PostgreSQL says
-- so in a warning whose words differ from one major version to the next, so
-- the registrations these roles run keep warnings out of the output.
SET client_min_messages TO error;
SELECT nodes_synced FROM pdb_mapped_graph_create('ow_g', 'ow.people', ARRAY['id'], 'OwPerson');
RESET client_min_messages;
RESET ROLE;
SELECT o.owner_name FROM pdb_mapped_graph_owner o
  JOIN pdb_graphs g ON g.graph_id = o.graph_id WHERE g.graph_name = 'ow_g';

-- A superuser's full refresh, and the automatic refresh's path over a change
-- a superuser logged, read the view as its owner.
DELETE FROM ow.seen;
SELECT source_table, nodes_synced FROM pdb_mapped_graph_refresh('ow_g');
INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
SELECT graph_id, 'ow', 'people', '1', 'U' FROM pdb_graphs WHERE graph_name = 'ow_g';
SELECT pdb_mapped_refresh_pending() AS refreshed;
SELECT who, count(*) > 0 AS ran FROM ow.seen GROUP BY who ORDER BY who;

-- The refresh's own steps over the extension's tables run as whoever started
-- it: the owner's registration may not analyze the relationships, which is the
-- warning kept out of the output here, and a superuser's refresh analyzes them
-- with no warning.
SET ROLE ow_owner;
CREATE TABLE ow.pets (id INT PRIMARY KEY, person_id INT REFERENCES ow.people_t (id));
INSERT INTO ow.pets VALUES (10, 1);
SET client_min_messages TO error;
SELECT nodes_synced FROM pdb_mapped_graph_create('ow_g', 'ow.pets', ARRAY['id'], 'OwPet');
SELECT pdb_mapped_graph_add_relation('ow_g', 'ow.pets', ARRAY['person_id'], 'ow.people', 'OW_PET_OF') AS edges;
RESET client_min_messages;
RESET ROLE;
SELECT source_table, nodes_synced, edges_synced FROM pdb_mapped_graph_refresh('ow_g');

-- The refresh bodies run only inside the switch, for their own graph.
SELECT * FROM _pdb_mapped_graph_refresh_body('ow_g');
SELECT * FROM _pdb_mapped_graph_refresh_incremental_body('ow_g');

-- A role granted the change log cannot write it.
SET ROLE ow_owner;
INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
SELECT graph_id, 'ow', 'people', '2', 'U' FROM pdb_graphs WHERE graph_name = 'ow_g';
DELETE FROM pdb_mapped_change_log;
RESET ROLE;

-- Another role cannot refresh, extend, change or drop the graph.
CREATE TABLE public.ow_other_t (id INT PRIMARY KEY);
INSERT INTO public.ow_other_t VALUES (1);
GRANT SELECT ON public.ow_other_t TO ow_other;
SET ROLE ow_other;
SELECT * FROM pdb_mapped_graph_refresh('ow_g');
SELECT * FROM pdb_mapped_graph_refresh_incremental('ow_g');
SELECT * FROM pdb_mapped_graph_create('ow_g', 'public.ow_other_t', ARRAY['id'], 'OwOther');
SELECT pdb_mapped_graph_install_triggers('ow_g');
SELECT pdb_mapped_graph_drop('ow_g');
SELECT pdb_mapped_refresh_pending() AS refreshed;
RESET ROLE;

-- The registration tables are granted to every registering role.  A role
-- writes the mappings of the graphs it has the owner's rights on, and no
-- other: not a row into another owner's graph, not a row of its own graph's
-- id under another graph's name, not a row moved across, changed or deleted.
SELECT 'ow.people_t'::regclass::oid AS ow_people_oid \gset
SET ROLE ow_other;
SET client_min_messages TO error;
SELECT nodes_synced FROM pdb_mapped_graph_create('ow_o', 'public.ow_other_t', ARRAY['id'], 'OwOther');
RESET client_min_messages;
\set VERBOSITY terse
INSERT INTO pdb_mapped_graph_mappings (graph_name, graph_id, mapping_type, source_schema, source_table, id_columns, source_oid)
SELECT 'ow_g', g.graph_id, 'node', 'public', 'ow_other_t', ARRAY['id'], 'public.ow_other_t'::regclass
  FROM pdb_graphs g WHERE g.graph_name = 'ow_g';
INSERT INTO pdb_mapped_graph_mappings (graph_name, graph_id, mapping_type, source_schema, source_table, id_columns, source_oid)
SELECT 'ow_g', g.graph_id, 'node', 'public', 'ow_other_t', ARRAY['id'], 'public.ow_other_t'::regclass
  FROM pdb_graphs g WHERE g.graph_name = 'ow_o';
UPDATE pdb_mapped_graph_mappings m SET graph_name = 'ow_g', graph_id = g.graph_id
  FROM pdb_graphs g WHERE g.graph_name = 'ow_g' AND m.graph_name = 'ow_o';
UPDATE pdb_mapped_graph_mappings SET label_expr = '''Taken''' WHERE graph_name = 'ow_g';
DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = 'ow_g';
-- Nor does it point a mapping of its own at a table it may not read, or at
-- an anchor that is not its source's.
UPDATE pdb_mapped_graph_mappings SET source_oid = :ow_people_oid WHERE graph_name = 'ow_o';
UPDATE pdb_mapped_graph_mappings SET anchor_oid = 'pg_catalog.pg_class'::regclass WHERE graph_name = 'ow_o';
-- Reading one column of the table is reading it, for this purpose: an owner
-- may hold only the columns its graph reads.  The same change is admitted.
RESET ROLE;
GRANT SELECT (id) ON ow.people_t TO ow_other;
SET ROLE ow_other;
BEGIN;
UPDATE pdb_mapped_graph_mappings SET source_oid = :ow_people_oid WHERE graph_name = 'ow_o'
RETURNING graph_name, source_oid = :ow_people_oid AS source_changed;
ROLLBACK;
RESET ROLE;
REVOKE SELECT (id) ON ow.people_t FROM ow_other;
SET ROLE ow_other;
-- TRUNCATE is not among the grants a registering role is given; a role that
-- was given it all the same does not empty every graph's registrations.
RESET ROLE;
GRANT TRUNCATE ON pdb_mapped_graph_mappings TO ow_other;
SET ROLE ow_other;
TRUNCATE pdb_mapped_graph_mappings;
RESET ROLE;
REVOKE TRUNCATE ON pdb_mapped_graph_mappings FROM ow_other;
SET ROLE ow_other;
-- It does not rename or delete another owner's graph either.
UPDATE pdb_graphs SET graph_name = 'ow_taken' WHERE graph_name = 'ow_g';
DELETE FROM pdb_graphs WHERE graph_name = 'ow_g';
\set VERBOSITY default
-- Its own mappings it writes.
UPDATE pdb_mapped_graph_mappings SET label_expr = label_expr WHERE graph_name = 'ow_o';
RESET ROLE;
SELECT graph_name, count(*) AS mappings FROM pdb_mapped_graph_mappings
 WHERE graph_name IN ('ow_g', 'ow_o') GROUP BY graph_name ORDER BY graph_name;
-- A graph left with mappings and no owner row is not claimed by the next
-- role to register into it: a superuser names its owner.
DELETE FROM pdb_mapped_graph_owner o USING pdb_graphs g
 WHERE g.graph_id = o.graph_id AND g.graph_name = 'ow_o';
SET ROLE ow_owner;
SELECT nodes_synced FROM pdb_mapped_graph_create('ow_o', 'ow.pets', ARRAY['id'], 'OwPet');
RESET ROLE;
SELECT pdb_mapped_graph_set_owner('ow_o', 'ow_other');
SET ROLE ow_other;
SELECT pdb_mapped_graph_drop('ow_o') IS NOT NULL AS dropped_by_its_owner;
RESET ROLE;

-- A graph whose owner role was dropped refuses to refresh; the other graphs go
-- on, and a superuser names a new owner.
GRANT SELECT ON public.ow_other_t TO ow_gone, ow_heir;
SET ROLE ow_gone;
SET client_min_messages TO error;
SELECT nodes_synced FROM pdb_mapped_graph_create('ow_g2', 'public.ow_other_t', ARRAY['id'], 'OwGone');
RESET client_min_messages;
RESET ROLE;
SET client_min_messages TO warning;
DROP OWNED BY ow_gone;
RESET client_min_messages;
DROP ROLE ow_gone;
INSERT INTO pdb_mapped_change_log (graph_id, source_schema, source_table, source_pk, op)
SELECT graph_id, 'ow', 'people', '1', 'U' FROM pdb_graphs WHERE graph_name = 'ow_g'
UNION ALL
SELECT graph_id, 'public', 'ow_other_t', '1', 'U' FROM pdb_graphs WHERE graph_name = 'ow_g2';
SELECT * FROM pdb_mapped_graph_refresh('ow_g2');
SELECT pdb_mapped_refresh_pending() AS refreshed;
SET ROLE ow_owner;
SELECT pdb_mapped_graph_set_owner('ow_g2', 'ow_heir');
RESET ROLE;
SELECT pdb_mapped_graph_set_owner('ow_g2', 'ow_heir');
SELECT pdb_mapped_refresh_pending() AS refreshed;

-- A key of a domain over a domain over a built-in type is logged as the sync
-- keys it, so an update reaches its node.
CREATE FUNCTION ow.noted(v bigint) RETURNS BOOLEAN LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    INSERT INTO ow.seen VALUES ('check');
    RETURN true;
END $$;
CREATE DOMAIN ow.d1 AS bigint CHECK (ow.noted(VALUE));
CREATE DOMAIN ow.d2 AS ow.d1;
CREATE TABLE ow.ev (at ow.d2 PRIMARY KEY, what TEXT);
INSERT INTO ow.ev VALUES (20260102030405, 'start');
SELECT nodes_synced FROM pdb_mapped_graph_create('ow_ev', 'ow.ev', ARRAY['at'], 'OwEv',
                                                   ARRAY['what']);
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_install_triggers('ow_ev') AS triggers;
RESET client_min_messages;
UPDATE ow.ev SET what = 'moved';
DELETE FROM ow.seen;
SELECT changes_processed, nodes_affected FROM pdb_mapped_graph_refresh_incremental('ow_ev');
-- The refresh compares the logged key with the column in the domain's base
-- type: the domain's check, which the row passed when it was written, is not
-- run again for the key.
SELECT count(*) AS checks_run_by_the_refresh FROM ow.seen WHERE who = 'check';
SELECT count(*) AS nodes, min(n.properties->>'what') AS what
  FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
 WHERE g.graph_name = 'ow_ev';

-- And a delete reaches it too: the node goes with its row.
DELETE FROM ow.ev;
SELECT changes_processed, nodes_affected FROM pdb_mapped_graph_refresh_incremental('ow_ev');
SELECT count(*) AS nodes_left
  FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
 WHERE g.graph_name = 'ow_ev';
SELECT pdb_mapped_graph_drop('ow_ev');
SELECT pdb_mapped_graph_drop('ow_g2');
SET ROLE ow_owner;
SELECT pdb_mapped_graph_drop('ow_g');
RESET ROLE;
SELECT count(*) AS owner_rows FROM pdb_mapped_graph_owner o
  JOIN pdb_graphs g ON g.graph_id = o.graph_id WHERE g.graph_name LIKE 'ow\_%';
SET client_min_messages TO warning;
DROP SCHEMA ow CASCADE;
DROP TABLE public.ow_other_t;
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['ow_owner', 'ow_other', 'ow_heir'] LOOP
        EXECUTE format('DROP OWNED BY %I', r);
        EXECUTE format('DROP ROLE %I', r);
    END LOOP;
END $$;
RESET client_min_messages;

-- =============================================================================
-- Registration draws node ids past the ones given explicitly
-- =============================================================================
-- An id given to pdb_create_node does not move pdb_node_id_seq, so
-- registration must pass over ids already taken rather than fail with a
-- duplicate key on pdb_nodes_pkey.
SELECT setval('pdb_node_id_seq', (SELECT COALESCE(max(node_id), 0) FROM pdb_nodes) + 1, false) > 0 AS seq_set;
SELECT pdb_create_node(nextval_peek, 'IdHeld', '{"k": 1}'::jsonb) IS NOT NULL AS held
  FROM (SELECT last_value + 1 AS nextval_peek FROM pdb_node_id_seq) s;
SELECT pdb_create_node(nextval_peek + 2, 'IdHeld', '{"k": 2}'::jsonb) IS NOT NULL AS held_ahead
  FROM (SELECT last_value + 1 AS nextval_peek FROM pdb_node_id_seq) s;
CREATE TABLE public.idh_rows (id bigint PRIMARY KEY, txt text);
INSERT INTO public.idh_rows SELECT g, 'r' || g FROM generate_series(1, 5) g;
SELECT nodes_synced FROM pdb_mapped_graph_create('idh_c', 'public.idh_rows', 'id', 'IdhC');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('idh_t', 'public.idh_rows', ARRAY['id'],
       'IdhT', ARRAY['id', 'txt']);
-- Every row is mapped, and the nodes holding ids keep them.
SELECT count(*) AS mapped FROM pdb_mapped_node_map m JOIN pdb_graphs g ON g.graph_id = m.graph_id
 WHERE g.graph_name IN ('idh_c', 'idh_t');
SELECT count(*) AS held_kept FROM pdb_nodes WHERE node_type = 'IdHeld';
-- A SQL write that draws a node id passes over a held one too.
SELECT pdb_create_node(pdb_next_node_id(), 'IdHeld', '{"k": 3}'::jsonb) IS NOT NULL AS drawn;
SELECT count(DISTINCT node_id) AS distinct_ids FROM pdb_nodes WHERE node_type = 'IdHeld';
SELECT pdb_mapped_graph_drop('idh_c');
SELECT pdb_mapped_graph_drop('idh_t');
DROP TABLE public.idh_rows;
DELETE FROM pdb_nodes WHERE node_type = 'IdHeld';

-- =============================================================================
-- A pgvector column reads as a list of floats, in both modes
-- =============================================================================
-- jsonb renders a vector or halfvec as a string, which cosineSimilarity
-- cannot score, so a graph must read the column as a list of floats for a
-- score, or a WHERE on it, to work.
-- pgvector here lives in public, not the extension's schema.
SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
CREATE TABLE public.vec_items (id bigint PRIMARY KEY, title text, emb public.vector(4),
                               hemb public.halfvec(4), emb_arr real[]);
INSERT INTO public.vec_items VALUES
    (101, 'a', '[0.9,0.1,0,0]', '[0.5,0.5,0,0]', '{0.9,0.1,0,0}'),
    (102, 'b', NULL, NULL, NULL);
RESET client_min_messages;

-- Topology mode, with named property columns.
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('vec_t', 'public.vec_items', ARRAY['id'],
       'VecT', ARRAY['id', 'title', 'emb', 'hemb', 'emb_arr']);
SET plexaridb.current_graph = 'vec_t';
SELECT r::text FROM pdb_cypher('MATCH (i:VecT) RETURN i.id AS id, i.emb AS e, i.hemb AS h,
       cosineSimilarity(i.emb, [0.9, 0.1, 0.0, 0.0]) > 0.99 AS close,
       round(euclideanDistance(i.hemb, [0.5, 0.5, 0.0, 0.0]), 6) AS d ORDER BY id') r;
SELECT r::text FROM pdb_cypher('MATCH (i:VecT) WHERE cosineSimilarity(i.emb, $q) > 0.9
       RETURN i.id AS id', '{"q": [0.9, 0.1, 0.0, 0.0]}'::jsonb) r;

-- Copy mode, with every column; then a change to the source is refreshed.
SELECT nodes_synced FROM pdb_mapped_graph_create('vec_c', 'public.vec_items', 'id', 'VecC');
SET plexaridb.current_graph = 'vec_c';
SELECT r::text FROM pdb_cypher('MATCH (i:VecC) RETURN i.title AS t, i.emb AS e, i.hemb AS h,
       cosineSimilarity(i.emb, [0.9, 0.1, 0.0, 0.0]) > 0.99 AS close ORDER BY t') r;
-- Both modes read the same columns the same way.
CREATE TEMP TABLE vec_reads AS
SELECT 'c' AS mode, pdb_cypher('MATCH (i:VecC) RETURN i.title AS t, i.emb AS e, i.hemb AS h')::jsonb AS r;
SET plexaridb.current_graph = 'vec_t';
INSERT INTO vec_reads
SELECT 't', pdb_cypher('MATCH (i:VecT) RETURN i.title AS t, i.emb AS e, i.hemb AS h')::jsonb;
SELECT (SELECT jsonb_agg(r ORDER BY r->>'t') FROM vec_reads WHERE mode = 'c')
     = (SELECT jsonb_agg(r ORDER BY r->>'t') FROM vec_reads WHERE mode = 't') AS modes_agree;
DROP TABLE vec_reads;
SET plexaridb.current_graph = 'vec_c';
-- A change to the source reaches the copy through the change log.
SET client_min_messages TO warning;
SELECT pdb_mapped_graph_install_triggers('vec_c') IS NOT NULL AS triggers;
RESET client_min_messages;
UPDATE public.vec_items SET emb = '[0,0,1,0]' WHERE id = 101;
SELECT nodes_affected FROM pdb_mapped_graph_refresh_incremental('vec_c');
SELECT r::text FROM pdb_cypher('MATCH (i:VecC) WHERE i.title = ''a'' RETURN i.emb AS e') r;
-- A list written back through Cypher lands in the topology source as a vector.
SET plexaridb.current_graph = 'vec_t';
SELECT r::text FROM pdb_cypher('MATCH (i:VecT) WHERE i.id = 102 SET i.emb = [0.0, 1.0, 0.0, 0.0]
       RETURN i.emb AS e') r;
SELECT emb::text FROM public.vec_items WHERE id = 102;
RESET plexaridb.current_graph;

-- A non-list given to the vector functions is a type error; a null gives null.
SELECT r::text FROM pdb_cypher('RETURN cosineSimilarity(null, [0.9]) AS a, l2Norm(null) AS b') r;
SELECT r::text FROM pdb_cypher('RETURN cosineSimilarity("[0.9,0.1,0,0]", [0.9, 0.1, 0.0, 0.0]) AS s') r;
SELECT r::text FROM pdb_cypher('RETURN euclideanDistance([1.0], {a: 1}) AS s') r;
SELECT r::text FROM pdb_cypher('RETURN dotProduct(5, [1.0]) AS s') r;
SELECT r::text FROM pdb_cypher('RETURN l2Norm(true) AS s') r;

SELECT pdb_mapped_graph_drop('vec_t');
SELECT pdb_mapped_graph_drop('vec_c');
DROP TABLE public.vec_items;

-- =============================================================================
-- No materialize or drop_materialization functions
-- =============================================================================
-- The store build serves every graph, so a separate materialize step would
-- only repeat the build; neither function exists.
SELECT count(*) AS retired_functions
  FROM pg_proc
 WHERE proname IN ('pdb_mapped_graph_materialize', 'pdb_mapped_graph_drop_materialization');

-- =============================================================================
-- Row security over a copy
-- =============================================================================
-- pdb_enable_rls() writes its policies on the tables that hold a copy's rows,
-- so they filter a copy as they filter a native graph: by label, by
-- relationship type, and by a tenant_id property that holds a string.
--
-- Cypher applies the session's labels, types and tenant to its own scans, so
-- a Cypher answer alone does not show that a policy acts.  Each case
-- therefore also counts rows with plain SQL as the restricted role, which
-- only the policies can narrow: in pdb_nodes, and in pdb_edges where
-- relationships are in question.  Each tenant's rows
-- are followed by the source tables filtered by hand, which is what
-- PostgreSQL itself says that tenant owns.
--
-- One note of tenant a points at an account of tenant b.  A relationship has
-- no tenant of its own: it shows only where both of its nodes do, so neither
-- tenant reads that one.  rlsc_tickets keeps tenant_id as an integer, which
-- no tenant matches.
CREATE TABLE public.rlsc_accounts (
    id        bigint PRIMARY KEY,
    tenant_id text NOT NULL,
    name      text NOT NULL
);
CREATE TABLE public.rlsc_notes (
    id         bigint PRIMARY KEY,
    tenant_id  text NOT NULL,
    account_id bigint NOT NULL REFERENCES public.rlsc_accounts (id),
    body       text NOT NULL
);
CREATE TABLE public.rlsc_tickets (
    id        bigint PRIMARY KEY,
    tenant_id integer NOT NULL
);
INSERT INTO public.rlsc_accounts VALUES
    (1, 'rlsc_a', 'ada'), (2, 'rlsc_a', 'alan'), (3, 'rlsc_a', 'anita'),
    (4, 'rlsc_b', 'barbara'), (5, 'rlsc_b', 'brian');
INSERT INTO public.rlsc_notes VALUES
    (11, 'rlsc_a', 1, 'a-first'), (12, 'rlsc_a', 2, 'a-second'),
    (13, 'rlsc_b', 4, 'b-first'), (14, 'rlsc_a', 4, 'a-crossing');
INSERT INTO public.rlsc_tickets VALUES (21, 7), (22, 7);
SELECT nodes_synced FROM pdb_mapped_graph_create('rlsc_g', 'public.rlsc_accounts', 'id');
SELECT nodes_synced FROM pdb_mapped_graph_create('rlsc_g', 'public.rlsc_notes', 'id');
SELECT nodes_synced FROM pdb_mapped_graph_create('rlsc_g', 'public.rlsc_tickets', 'id');
SELECT pdb_mapped_graph_add_relation('rlsc_g', 'public.rlsc_notes', 'account_id',
                                     'public.rlsc_accounts', 'RLSC_OF') IS NOT NULL AS related;

SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_rlsc;
RESET client_min_messages;
CREATE ROLE pdb_test_rlsc;
SELECT pdb_grant_tenant_access('pdb_test_rlsc') IS NOT NULL AS granted;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := true, enforce_edge_types := true,
                      enforce_tenant := true, enforce_operations := false,
                      default_deny := true) IS NOT NULL AS rls_enabled;
RESET client_min_messages;
SET plexaridb.current_graph = 'rlsc_g';

-- A superuser is not restricted and reads the whole copy.
SELECT count(*) FILTER (WHERE node_type = 'Rlsc_accounts') AS rlsc_all_accounts,
       count(*) FILTER (WHERE node_type = 'Rlsc_notes')    AS rlsc_all_notes,
       count(*) FILTER (WHERE node_type = 'Rlsc_tickets')  AS rlsc_all_tickets
  FROM pdb_nodes WHERE node_type LIKE 'Rlsc\_%';
SELECT count(*) AS rlsc_all_relationships FROM pdb_edges WHERE edge_type = 'RLSC_OF';

-- Tenant a, allowed every label and the type, reads its own rows only, and
-- not the relationship that crosses to tenant b.
SET plexaridb.tenant_id = 'rlsc_a';
SET plexaridb.allowed_labels = 'Rlsc_accounts, Rlsc_notes, Rlsc_tickets';
SET plexaridb.allowed_edge_types = 'RLSC_OF';
SET ROLE pdb_test_rlsc;
SELECT r::text AS rlsc_tenant_a FROM pdb_cypher(
    'MATCH (n:Rlsc_accounts) RETURN n.name AS name ORDER BY n.name') r;
SELECT r::text AS rlsc_tenant_a_notes FROM pdb_cypher(
    'MATCH (t:Rlsc_notes)-[:RLSC_OF]->(a:Rlsc_accounts)
     RETURN t.body AS body, a.name AS name ORDER BY t.body') r;
SELECT count(*) FILTER (WHERE node_type = 'Rlsc_accounts') AS rlsc_a_accounts,
       count(*) FILTER (WHERE node_type = 'Rlsc_notes')    AS rlsc_a_notes,
       count(*) FILTER (WHERE node_type = 'Rlsc_tickets')  AS rlsc_a_tickets
  FROM pdb_nodes WHERE node_type LIKE 'Rlsc\_%';
SELECT count(*) AS rlsc_a_relationships FROM pdb_edges WHERE edge_type = 'RLSC_OF';
RESET ROLE;
SELECT name AS rlsc_source_a FROM public.rlsc_accounts WHERE tenant_id = 'rlsc_a' ORDER BY name;
SELECT t.body, a.name AS rlsc_source_a_notes
  FROM public.rlsc_notes t JOIN public.rlsc_accounts a ON a.id = t.account_id
 WHERE t.tenant_id = 'rlsc_a' AND a.tenant_id = 'rlsc_a' ORDER BY t.body;

-- Without the notes' label, tenant a reads no note, and no relationship,
-- since each one starts at a note.
SET plexaridb.allowed_labels = 'Rlsc_accounts';
SET ROLE pdb_test_rlsc;
SELECT r::text AS rlsc_label_denied FROM pdb_cypher(
    'MATCH (t:Rlsc_notes) RETURN count(t) AS notes') r;
SELECT count(*) FILTER (WHERE node_type = 'Rlsc_accounts') AS rlsc_label_denied_accounts,
       count(*) FILTER (WHERE node_type = 'Rlsc_notes')    AS rlsc_label_denied_notes
  FROM pdb_nodes WHERE node_type LIKE 'Rlsc\_%';
SELECT count(*) AS rlsc_label_denied_relationships FROM pdb_edges WHERE edge_type = 'RLSC_OF';
RESET ROLE;

-- Without the relationship type, it reads both labels and no relationship.
SET plexaridb.allowed_labels = 'Rlsc_accounts, Rlsc_notes';
SET plexaridb.allowed_edge_types = 'RLSC_OTHER';
SET ROLE pdb_test_rlsc;
SELECT r::text AS rlsc_type_denied_hop FROM pdb_cypher(
    'MATCH (t:Rlsc_notes)-[:RLSC_OF]->(a:Rlsc_accounts) RETURN count(*) AS notes') r;
SELECT count(*) FILTER (WHERE node_type = 'Rlsc_accounts') AS rlsc_type_denied_accounts,
       count(*) FILTER (WHERE node_type = 'Rlsc_notes')    AS rlsc_type_denied_notes
  FROM pdb_nodes WHERE node_type LIKE 'Rlsc\_%';
SELECT count(*) AS rlsc_type_denied_relationships FROM pdb_edges WHERE edge_type = 'RLSC_OF';
RESET ROLE;

-- Tenant b reads its two accounts, its one note and that note's relationship.
SET plexaridb.tenant_id = 'rlsc_b';
SET plexaridb.allowed_edge_types = 'RLSC_OF';
SET ROLE pdb_test_rlsc;
SELECT r::text AS rlsc_tenant_b FROM pdb_cypher(
    'MATCH (n:Rlsc_accounts) RETURN n.name AS name ORDER BY n.name') r;
SELECT r::text AS rlsc_tenant_b_notes FROM pdb_cypher(
    'MATCH (t:Rlsc_notes)-[:RLSC_OF]->(a:Rlsc_accounts)
     RETURN t.body AS body, a.name AS name ORDER BY t.body') r;
SELECT count(*) FILTER (WHERE node_type = 'Rlsc_accounts') AS rlsc_b_accounts,
       count(*) FILTER (WHERE node_type = 'Rlsc_notes')    AS rlsc_b_notes
  FROM pdb_nodes WHERE node_type LIKE 'Rlsc\_%';
SELECT count(*) AS rlsc_b_relationships FROM pdb_edges WHERE edge_type = 'RLSC_OF';
RESET ROLE;
SELECT name AS rlsc_source_b FROM public.rlsc_accounts WHERE tenant_id = 'rlsc_b' ORDER BY name;
SELECT t.body, a.name AS rlsc_source_b_notes
  FROM public.rlsc_notes t JOIN public.rlsc_accounts a ON a.id = t.account_id
 WHERE t.tenant_id = 'rlsc_b' AND a.tenant_id = 'rlsc_b' ORDER BY t.body;

-- A tenant named 7 reads no ticket: the copy holds their tenant_id as the
-- number 7, and the policy compares strings.
SET plexaridb.tenant_id = '7';
SET plexaridb.allowed_labels = 'Rlsc_accounts, Rlsc_notes, Rlsc_tickets';
SET ROLE pdb_test_rlsc;
SELECT count(*) AS rlsc_numeric_tenant_tickets FROM pdb_nodes WHERE node_type = 'Rlsc_tickets';
RESET ROLE;

-- A session with no tenant set reads none of the copy under default_deny:
-- no node and no relationship.
RESET plexaridb.tenant_id;
SET ROLE pdb_test_rlsc;
SELECT r::text AS rlsc_no_tenant FROM pdb_cypher(
    'MATCH (n:Rlsc_accounts) RETURN count(n) AS accounts') r;
SELECT count(*) AS rlsc_no_tenant_rows FROM pdb_nodes WHERE node_type LIKE 'Rlsc\_%';
SELECT count(*) AS rlsc_no_tenant_relationships FROM pdb_edges WHERE edge_type = 'RLSC_OF';
RESET ROLE;

RESET plexaridb.allowed_labels;
RESET plexaridb.allowed_edge_types;
RESET plexaridb.current_graph;
SET client_min_messages = warning;
SELECT pdb_disable_rls() IS NOT NULL AS rls_disabled;
RESET client_min_messages;
SELECT pdb_mapped_graph_drop('rlsc_g');
DROP OWNED BY pdb_test_rlsc;
DROP ROLE pdb_test_rlsc;
DROP TABLE public.rlsc_tickets;
DROP TABLE public.rlsc_notes;
DROP TABLE public.rlsc_accounts;

-- =============================================================================
-- Cleanup
-- =============================================================================
SET client_min_messages TO warning;
DROP TABLE IF EXISTS vg_projects CASCADE;
DROP TABLE IF EXISTS vg_employees CASCADE;
DROP TABLE IF EXISTS vg_departments CASCADE;
RESET client_min_messages;
