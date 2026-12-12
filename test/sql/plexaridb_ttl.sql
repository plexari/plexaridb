-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- TTL (time-to-live) for nodes and edges

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup
DELETE FROM pdb_ttl_policies;
DELETE FROM pdb_edges;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'FOLLOWS', '{}'::jsonb);

-- ============================================================
-- Section 1: Set and get TTL on nodes
-- ============================================================
SELECT 'Section 1: node TTL' AS section;

SELECT pdb_set_node_ttl(1, 3600);
-- pdb_get_node_ttl returns a TIMESTAMP (expiry time), so "has_ttl" is
-- "expiry is in the future"; "no_ttl" is "no expiry set".
SELECT pdb_get_node_ttl(1) > now() AS has_ttl;
SELECT pdb_get_node_ttl(2) IS NULL AS no_ttl;

-- ============================================================
-- Section 2: Set and get TTL on edges
-- ============================================================
SELECT 'Section 2: edge TTL' AS section;

SELECT pdb_set_edge_ttl(1, 1800);
SELECT pdb_get_edge_ttl(1) > now() AS has_ttl;
SELECT pdb_get_edge_ttl(2) IS NULL AS no_ttl;

-- ============================================================
-- Section 3: List TTL entries
-- ============================================================
SELECT 'Section 3: list TTL' AS section;

SELECT entity_type, entity_id, ttl_expires > now() AS active
FROM pdb_list_ttl()
ORDER BY entity_type, entity_id;

-- ============================================================
-- Section 4: Update TTL (overwrite)
-- ============================================================
SELECT 'Section 4: update TTL' AS section;

SELECT pdb_set_node_ttl(1, 7200);
-- After the update to 7200 seconds, the expiry is 7200 seconds from the
-- transaction's start.  The window excludes the earlier 3600, so the check
-- fails if the update kept the old expiry.
SELECT EXTRACT(EPOCH FROM (pdb_get_node_ttl(1) - now())) BETWEEN 7100 AND 7200 AS updated;

-- ============================================================
-- Section 5: Clear TTL
-- ============================================================
SELECT 'Section 5: clear TTL' AS section;

SELECT pdb_clear_node_ttl(1);
SELECT pdb_get_node_ttl(1) IS NULL AS cleared;

-- ============================================================
-- Section 6: Expire edge by TTL
-- ============================================================
SELECT 'Section 6: expire edge' AS section;

SELECT pdb_set_edge_ttl(1, 0);
SELECT * FROM pdb_expire_ttl();
SELECT count(*) AS remaining_edges FROM pdb_edges;

-- ============================================================
-- Section 7: Expire node with cascade
-- ============================================================
SELECT 'Section 7: expire node cascade' AS section;

-- Node 2 has edge to node 3; expiring node 2 should cascade delete the edge
SELECT pdb_set_node_ttl(2, 0);
SELECT * FROM pdb_expire_ttl();
SELECT count(*) AS remaining_nodes FROM pdb_nodes;
SELECT count(*) AS remaining_edges FROM pdb_edges;

-- ============================================================
-- Section 8: Error on non-existent node/edge
-- ============================================================
SELECT 'Section 8: error handling' AS section;

DO $$
BEGIN
    PERFORM pdb_set_node_ttl(999, 100);
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught error for non-existent node';
END;
$$;

DO $$
BEGIN
    PERFORM pdb_set_edge_ttl(999, 100);
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught error for non-existent edge';
END;
$$;

-- ============================================================
-- Section 9: TTL policies
-- ============================================================
SELECT 'Section 9: TTL policies' AS section;

-- Nodes 1 and 3 remain with edge 3 between them.  Node 3 and a new edge
-- from node 1 to a new node 4 were created two hours ago; node 1 and
-- node 4 now.  A one-hour policy on Person nodes expires node 3 (and its
-- edge), a one-hour policy on FOLLOWS edges expires the new edge.
SELECT pdb_create_node(4, 'Person', '{"name": "Dana"}'::jsonb);
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('created_at', now()::text)
WHERE node_id IN (1, 4);
UPDATE pdb_nodes SET properties = properties || jsonb_build_object('created_at', (now() - interval '2 hours')::text)
WHERE node_id = 3;
SELECT pdb_create_edge(1, 4, 'FOLLOWS', jsonb_build_object('created_at', (now() - interval '2 hours')::text));
UPDATE pdb_edges SET properties = properties || jsonb_build_object('created_at', now()::text)
WHERE edge_id = 3;
INSERT INTO pdb_ttl_policies (entity_type, label_filter, ttl_seconds, timestamp_property)
VALUES ('node', 'Person', 3600, 'created_at'), ('edge', 'FOLLOWS', 3600, 'created_at');

SELECT entity_type, label_filter, ttl_seconds, timestamp_property, cascade_edges, enabled
FROM pdb_list_ttl_policies();

-- The preview and a dry run count one of each and delete nothing
SELECT entity_type, label_filter, would_expire FROM pdb_ttl_preview() ORDER BY policy_id;
SELECT entity_type, label_filter, expired_count FROM pdb_run_ttl_cleanup(true) ORDER BY policy_id;
SELECT count(*) AS nodes_after_dry_run FROM pdb_nodes;
SELECT count(*) AS edges_after_dry_run FROM pdb_edges;

-- The status lists each policy with its table, column and interval, and
-- counts what it would expire as the preview does: node 3 among the
-- Person nodes, the old FOLLOWS edge among the edges.  A third policy, on
-- Robot nodes, expires nothing: no node has that label, though node 3 is
-- as old.
INSERT INTO pdb_ttl_policies (entity_type, label_filter, ttl_seconds, timestamp_property, enabled)
VALUES ('node', 'Robot', 3600, 'created_at', false);
SELECT policy_name, target_table, ttl_column, ttl_interval, enabled, estimated_expired
FROM pdb_ttl_status() ORDER BY policy_name, enabled DESC;
DELETE FROM pdb_ttl_policies WHERE label_filter = 'Robot';

-- The cleanup deletes node 3, its edge with it, and the old FOLLOWS edge
SELECT entity_type, label_filter, expired_count FROM pdb_run_ttl_cleanup() ORDER BY policy_id;
SELECT node_id FROM pdb_nodes ORDER BY node_id;
SELECT count(*) AS edges_after_cleanup FROM pdb_edges;

-- Cleanup
DELETE FROM pdb_ttl_policies;
DELETE FROM pdb_edges;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
