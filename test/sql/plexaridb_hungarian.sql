-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Hungarian algorithm for optimal weighted bipartite matching

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- ============================================================
-- Section 1: Basic 3x3 assignment problem
-- ============================================================
SELECT 'Section 1: basic 3x3 assignment' AS section;

-- Workers (partition A) and Tasks (partition B)
SELECT pdb_create_node(1, 'Worker', '{"name": "W1"}'::jsonb);
SELECT pdb_create_node(2, 'Worker', '{"name": "W2"}'::jsonb);
SELECT pdb_create_node(3, 'Worker', '{"name": "W3"}'::jsonb);
SELECT pdb_create_node(4, 'Task', '{"name": "T1"}'::jsonb);
SELECT pdb_create_node(5, 'Task', '{"name": "T2"}'::jsonb);
SELECT pdb_create_node(6, 'Task', '{"name": "T3"}'::jsonb);

-- Cost matrix: W1=[3,5,7], W2=[8,2,6], W3=[4,9,1]
SELECT pdb_create_edge(1, 4, 'CAN_DO', '{"weight": 3}'::jsonb);
SELECT pdb_create_edge(1, 5, 'CAN_DO', '{"weight": 5}'::jsonb);
SELECT pdb_create_edge(1, 6, 'CAN_DO', '{"weight": 7}'::jsonb);
SELECT pdb_create_edge(2, 4, 'CAN_DO', '{"weight": 8}'::jsonb);
SELECT pdb_create_edge(2, 5, 'CAN_DO', '{"weight": 2}'::jsonb);
SELECT pdb_create_edge(2, 6, 'CAN_DO', '{"weight": 6}'::jsonb);
SELECT pdb_create_edge(3, 4, 'CAN_DO', '{"weight": 4}'::jsonb);
SELECT pdb_create_edge(3, 5, 'CAN_DO', '{"weight": 9}'::jsonb);
SELECT pdb_create_edge(3, 6, 'CAN_DO', '{"weight": 1}'::jsonb);

-- Optimal: W1->T1(3), W2->T2(2), W3->T3(1) = 6
SELECT * FROM pdb_hungarian_matching() ORDER BY from_node;

-- ============================================================
-- Section 2: Total cost
-- ============================================================
SELECT 'Section 2: total cost' AS section;

SELECT pdb_hungarian_cost();

-- ============================================================
-- Section 3: 2x2 simple case
-- ============================================================
SELECT 'Section 3: 2x2 case' AS section;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'A', '{}'::jsonb);
SELECT pdb_create_node(2, 'A', '{}'::jsonb);
SELECT pdb_create_node(3, 'B', '{}'::jsonb);
SELECT pdb_create_node(4, 'B', '{}'::jsonb);

SELECT pdb_create_edge(1, 3, 'E', '{"weight": 10}'::jsonb);
SELECT pdb_create_edge(1, 4, 'E', '{"weight": 1}'::jsonb);
SELECT pdb_create_edge(2, 3, 'E', '{"weight": 2}'::jsonb);
SELECT pdb_create_edge(2, 4, 'E', '{"weight": 10}'::jsonb);

-- Optimal: 1->4(1), 2->3(2) = 3
SELECT pdb_hungarian_cost();

-- ============================================================
-- Section 4: Default weight (no weight property)
-- ============================================================
SELECT 'Section 4: default weights' AS section;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'X', '{}'::jsonb);
SELECT pdb_create_node(2, 'Y', '{}'::jsonb);
SELECT pdb_create_edge(1, 2, 'LINK', '{}'::jsonb);

-- No weight property, defaults to 1.0
SELECT pdb_hungarian_cost();

-- ============================================================
-- Section 5: Non-bipartite graph error
-- ============================================================
SELECT 'Section 5: non-bipartite error' AS section;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Triangle (odd cycle = not bipartite)
SELECT pdb_create_node(1, 'N', '{}'::jsonb);
SELECT pdb_create_node(2, 'N', '{}'::jsonb);
SELECT pdb_create_node(3, 'N', '{}'::jsonb);
SELECT pdb_create_edge(1, 2, 'E', '{"weight": 1}'::jsonb);
SELECT pdb_create_edge(2, 3, 'E', '{"weight": 1}'::jsonb);
SELECT pdb_create_edge(3, 1, 'E', '{"weight": 1}'::jsonb);

DO $$
BEGIN
    PERFORM pdb_hungarian_cost();
    RAISE NOTICE 'ERROR: should have thrown';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught non-bipartite error';
END;
$$;

-- ============================================================
-- Section 6: Empty graph
-- ============================================================
SELECT 'Section 6: empty graph' AS section;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT pdb_hungarian_cost();

-- ============================================================
-- Section 7: Unequal partition sizes
-- ============================================================
SELECT 'Section 7: unequal partitions' AS section;

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- 2 workers, 3 tasks (not all tasks get assigned)
SELECT pdb_create_node(1, 'W', '{}'::jsonb);
SELECT pdb_create_node(2, 'W', '{}'::jsonb);
SELECT pdb_create_node(3, 'T', '{}'::jsonb);
SELECT pdb_create_node(4, 'T', '{}'::jsonb);
SELECT pdb_create_node(5, 'T', '{}'::jsonb);

SELECT pdb_create_edge(1, 3, 'E', '{"weight": 5}'::jsonb);
SELECT pdb_create_edge(1, 4, 'E', '{"weight": 2}'::jsonb);
SELECT pdb_create_edge(1, 5, 'E', '{"weight": 8}'::jsonb);
SELECT pdb_create_edge(2, 3, 'E', '{"weight": 3}'::jsonb);
SELECT pdb_create_edge(2, 4, 'E', '{"weight": 7}'::jsonb);
SELECT pdb_create_edge(2, 5, 'E', '{"weight": 1}'::jsonb);

-- Optimal: W1->T2(2), W2->T3(1) = 3
SELECT * FROM pdb_hungarian_matching() ORDER BY cost;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
