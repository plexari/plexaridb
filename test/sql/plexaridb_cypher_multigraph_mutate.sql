-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Cypher writes in a named graph.
--
-- plexaridb_cypher_multigraph_scope.sql checks reads; this file checks
-- that CREATE, SET, DELETE and MERGE under plexaridb.current_graph set to
-- a named graph:
--   - write the node to pdb_nodes;
--   - add membership to the named graph only, not the default graph;
--   - DELETE removes the node from this graph only and keeps the row and
--     its other memberships.
-- Membership is read from the junction table pdb_node_graphs, not from
-- the pdb_nodes.graph_id column.
--
-- Labels and ids start with V923 and 923, so they are this file's own.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;

-- Remove anything this file's ids or graph left behind.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 923000 AND 923999;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'v923_writes') THEN
        PERFORM pdb_drop_graph('v923_writes'::text, true);
    END IF;
END $$;

-- This test's output shows pdb_create_graph('v923_writes') returning
-- graph_id 2, so every graph but the default one (id 1) is dropped and the
-- graph id sequence reset.  The V923Person nodes and edges are cleared and
-- the node and edge id sequences restarted.
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT graph_name FROM pdb_graphs
              WHERE graph_id > 1 AND graph_name <> 'default'
    LOOP
        PERFORM pdb_drop_graph(r.graph_name::text, true);
    END LOOP;
END $$;
SELECT setval('pdb_graphs_graph_id_seq', 1);
DELETE FROM pdb_edges WHERE from_node IN (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V923Person']::text[])
   OR to_node IN (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V923Person']::text[]);
DELETE FROM pdb_node_graphs WHERE node_id IN (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['V923Person']::text[]);
DELETE FROM pdb_nodes WHERE node_labels @> ARRAY['V923Person']::text[];
ALTER SEQUENCE IF EXISTS pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;

RESET client_min_messages;

-- ----------------------------------------------------------------------------
-- Setup: a named graph holding one node, for the SET and DELETE below
-- ----------------------------------------------------------------------------

SELECT pdb_create_graph('v923_writes') AS graph_id;

-- Insert a node directly into the tables, then move its membership from
-- the default graph to v923_writes, so the setup does not depend on
-- Cypher's own writes.
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
VALUES (923100, 'V923Person', '{"name":"Existing"}'::jsonb, 1, ARRAY['V923Person']);
SELECT pdb_add_node_to_graph(923100, 'v923_writes');
SELECT pdb_remove_node_from_graph(923100, 'default');

-- The node is in v923_writes only, not in the default graph.
SELECT n.node_id, n.properties->>'name' AS name,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_node_graphs_of(n.node_id) g) AS in_graphs
  FROM pdb_nodes n
  WHERE n.node_id = 923100;

-- ----------------------------------------------------------------------------
-- CREATE in a named graph makes a node that is a member of that graph
-- only, not of the default graph.
-- ----------------------------------------------------------------------------

SET plexaridb.current_graph = 'v923_writes';
SELECT * FROM pdb_cypher(
    'CREATE (n:V923Person {name: ''CreatedByCypher'', ext_id: 923200}) '
    'RETURN n.name AS name'
);
-- Contract: returns {"name": "CreatedByCypher"}

-- The new node is in v923_writes.
SELECT n.properties->>'name' AS name,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_node_graphs_of(n.node_id) g) AS in_graphs
  FROM pdb_nodes n
  WHERE n.properties->>'name' = 'CreatedByCypher';
-- Contract: in_graphs = "v923_writes" (only)

-- ----------------------------------------------------------------------------
-- MATCH ... SET in a named graph changes the node that graph holds.
-- ----------------------------------------------------------------------------

SET plexaridb.current_graph = 'v923_writes';
SELECT * FROM pdb_cypher(
    'MATCH (n:V923Person {name: ''Existing''}) '
    'SET n.role = ''Updated'' '
    'RETURN n.role AS role'
);
-- Contract: returns {"role": "Updated"}

-- The node's stored properties carry the SET.
SELECT n.properties->>'name' AS name, n.properties->>'role' AS role
  FROM pdb_nodes n
  WHERE n.node_id = 923100;
-- Contract: role = "Updated"

-- ----------------------------------------------------------------------------
-- MATCH ... DELETE in a named graph removes the node from that graph
-- only.  The node's row and its memberships in other graphs remain.
-- ----------------------------------------------------------------------------

-- Add 923100 to the default graph too, so the DELETE in the named graph
-- can be seen to keep that membership.
SELECT pdb_add_node_to_graph(923100, 'default');

-- DELETE in v923_writes.
SET plexaridb.current_graph = 'v923_writes';
SELECT * FROM pdb_cypher(
    'MATCH (n:V923Person {name: ''Existing''}) DELETE n'
);

-- Contract: 923100 still in default, gone from v923_writes
SELECT n.node_id, n.properties->>'name' AS name,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_node_graphs_of(n.node_id) g) AS in_graphs
  FROM pdb_nodes n
  WHERE n.node_id = 923100;
-- Contract: in_graphs = "default" (only — removed from v923_writes)

-- ----------------------------------------------------------------------------
-- MERGE in a named graph matches a node that is a member of the graph
-- through the junction table, and does not create a duplicate.
--
-- Setup: 923400 is a member of v923_writes through pdb_node_graphs, while
-- its pdb_nodes.graph_id column still says 1 (the default graph).  A MERGE
-- that filtered on `pdb_nodes.graph_id = current graph` would miss it and
-- create a duplicate.
-- ----------------------------------------------------------------------------

-- Add a new node for MERGE to match.
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
VALUES (923400, 'V923Person', '{"name":"MergeTarget"}'::jsonb, 1, ARRAY['V923Person']);
SELECT pdb_add_node_to_graph(923400, 'v923_writes');
SELECT pdb_remove_node_from_graph(923400, 'default');

-- 923400 is in v923_writes only, though its graph_id column is 1.
SELECT n.node_id, n.graph_id AS legacy_gid,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_node_graphs_of(n.node_id) g) AS in_graphs
  FROM pdb_nodes n
  WHERE n.node_id = 923400;
-- Contract: legacy_gid=1, in_graphs="v923_writes"

-- MERGE in v923_writes matches 923400 and creates nothing.
SET plexaridb.current_graph = 'v923_writes';
SELECT * FROM pdb_cypher(
    'MERGE (n:V923Person {name: ''MergeTarget''}) RETURN n.name AS name'
);
-- Contract: returns {"name": "MergeTarget"}

-- After the MERGE there is still exactly one MergeTarget in v923_writes.
SELECT count(*) AS merge_target_count_in_v923
  FROM pdb_nodes n
  WHERE n.properties->>'name' = 'MergeTarget'
    AND pdb_node_is_in_graph(n.node_id, 'v923_writes');
-- Contract: 1 (MERGE matched by junction; did NOT duplicate)

-- ----------------------------------------------------------------------------
-- When nothing in the current graph matches, MERGE creates the node and
-- makes it a member of the current graph only.
-- ----------------------------------------------------------------------------

SET plexaridb.current_graph = 'v923_writes';
SELECT * FROM pdb_cypher(
    'MERGE (n:V923Person {name: ''MergedNew'', ext_id: 923500}) '
    'RETURN n.name AS name'
);
-- Contract: returns {"name": "MergedNew"}

-- The new node is in v923_writes only.
-- node_id is NOT selected: this row is created through Cypher MERGE, so
-- its id comes from the sequence and shifts with whatever ran before.
-- The contract here is the graph membership, not the id.
SELECT n.properties->>'name' AS name,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_node_graphs_of(n.node_id) g) AS in_graphs
  FROM pdb_nodes n
  WHERE n.properties->>'name' = 'MergedNew';
-- Contract: in_graphs = "v923_writes" (only)

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SET client_min_messages TO warning;

-- Clean up by id range and by label: the nodes that Cypher CREATE and
-- MERGE made take their node_id from the sequence, outside 923000-923999,
-- so deleting by id range alone would leave them behind.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 923000 AND 923999;
DELETE FROM pdb_nodes WHERE node_labels @> ARRAY['V923Person']::text[];
SELECT pdb_drop_graph('v923_writes'::text, true);

RESET client_min_messages;
