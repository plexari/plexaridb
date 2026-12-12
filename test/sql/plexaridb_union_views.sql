-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- plexaridb_union_views: Multi-source UNION materialized views
-- ============================================================================

-- Setup
DELETE FROM pdb_nodes WHERE node_id BETWEEN 35301 AND 35310;

SELECT pdb_create_node(35301, 'UV353', '{"name": "Alice", "dept": "eng"}'::jsonb);
SELECT pdb_create_node(35302, 'UV353', '{"name": "Bob", "dept": "eng"}'::jsonb);
SELECT pdb_create_node(35303, 'UV353Mgr', '{"name": "Carol", "dept": "mgmt"}'::jsonb);
SELECT pdb_create_node(35304, 'UV353Des', '{"name": "Dave", "dept": "design"}'::jsonb);

-- Clean previous
DROP TABLE IF EXISTS pdb_matview_uv353_reg CASCADE;
DELETE FROM pdb_materialized_views WHERE view_name = 'uv353_reg';

-- Section 1: a union view's catalogue row and table, written by hand
INSERT INTO pdb_materialized_views (view_name, cypher_query, graph_id)
VALUES ('uv353_reg', E'q1\n---UNION---\nq2', 1);
CREATE TABLE pdb_matview_uv353_reg AS
SELECT node_id, node_type, properties->>'name' AS name FROM pdb_nodes WHERE node_id IN (35301, 35302)
UNION ALL
SELECT node_id, node_type, properties->>'name' AS name FROM pdb_nodes WHERE node_id IN (35303, 35304);
UPDATE pdb_materialized_views SET refreshed_at = NOW() WHERE view_name = 'uv353_reg';

-- Section 2: Query the view
SELECT name FROM pdb_matview_uv353_reg ORDER BY name;

-- Section 3: View metadata
SELECT view_name, query_count FROM pdb_list_materialized_views() WHERE view_name = 'uv353_reg';

-- Section 4: Drop
SELECT pdb_drop_materialized_view('uv353_reg');
SELECT COUNT(*) FROM pdb_list_materialized_views() WHERE view_name = 'uv353_reg';

-- Section 5: Error handling
SELECT pdb_create_union_view('bad name!', ARRAY['q']);
SELECT pdb_create_union_view('test', ARRAY[]::text[]);

-- Section 6: a union view built from Cypher, read, and refreshed
DROP TABLE IF EXISTS pdb_matview_uv353_live CASCADE;
DELETE FROM pdb_materialized_views WHERE view_name = 'uv353_live';
SELECT pdb_create_union_view('uv353_live', ARRAY[
    'MATCH (n:UV353) RETURN n.name AS name',
    'MATCH (n:UV353Mgr) RETURN n.name AS name']);
SELECT r->>'name' AS name FROM pdb_query_view('uv353_live') AS t(r jsonb) ORDER BY 1;
-- a node added after the build is in the view once it is refreshed
SELECT pdb_create_node(35305, 'UV353Mgr', '{"name": "Erin", "dept": "mgmt"}'::jsonb);
SELECT count(*) AS before_refresh FROM pdb_query_view('uv353_live') AS t(r jsonb);
SELECT pdb_refresh_union_view('uv353_live');
SELECT r->>'name' AS name FROM pdb_query_view('uv353_live') AS t(r jsonb) ORDER BY 1;
SELECT refreshed_at IS NOT NULL AS refreshed FROM pdb_materialized_views WHERE view_name = 'uv353_live';
SELECT pdb_refresh_union_view('uv353_missing');
SELECT pdb_query_view('bad name!');
SELECT pdb_drop_materialized_view('uv353_live');

-- Cleanup
DELETE FROM pdb_nodes WHERE node_id BETWEEN 35301 AND 35310;
