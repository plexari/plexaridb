-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- GraphView property-filter view
--
-- Tests the JSONB predicate language for filtering nodes and edges.
-- Predicate forms:
--   leaf:     {"property": "<name>", "op": "=|!=|<|<=|>|>=|in", "value": <v>}
--             {"label": "<label>"}
--             {"edge_type": "<type>"}
--   compound: {"and": [...]}, {"or": [...]}, {"not": <pred>}
-- Configuration:
--   {"node": <node-pred>, "edge": <edge-pred>}
--
-- The test helpers operate over graphview_default(); the test seeds
-- distinct labels (PFNode, PFItem) and a small graph, builds the CSR,
-- and asserts node-count / neighbor-count contracts.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

SET client_min_messages TO warning;

-- Scoped cleanup: only our test data
DELETE FROM pdb_edges WHERE edge_id BETWEEN 970000 AND 970099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 970000 AND 970099;

RESET client_min_messages;

-- Seed: 4 nodes with mixed labels and properties
--   970001  PFNode  status=active   score=0.9
--   970002  PFNode  status=active   score=0.5
--   970003  PFNode  status=inactive score=0.7
--   970004  PFItem  status=active   score=0.3
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (970001, 'PFNode', ARRAY['PFNode'], '{"status":"active","score":0.9}'::jsonb),
    (970002, 'PFNode', ARRAY['PFNode'], '{"status":"active","score":0.5}'::jsonb),
    (970003, 'PFNode', ARRAY['PFNode'], '{"status":"inactive","score":0.7}'::jsonb),
    (970004, 'PFItem', ARRAY['PFItem'], '{"status":"active","score":0.3}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (970001, 970001, 970002, 'PF_FOLLOWS'),
    (970002, 970002, 970003, 'PF_FOLLOWS'),
    (970003, 970001, 970004, 'PF_OWNS');

-- Build CSR so the default view is loaded
SELECT public.test_store_build();

-- ----------------------------------------------------------------------------
-- TEST 1: empty config = pass-through to base view's node count
--
-- (Asserts that an empty config means no filter, by comparing against the
-- count of every row in pdb_nodes rather than a fixed number, so the
-- assertion holds whatever else the database holds.)
-- ----------------------------------------------------------------------------

SELECT 'TEST 1: empty config matches base view node count' AS test;
-- The store keeps no separate node-count function, so the comparison is
-- against the raw pdb_nodes count.
SELECT pdb_graphview_filter_node_count('{}'::jsonb) =
       (SELECT count(*) FROM pdb_nodes) AS pass_through;
-- Contract: t

-- ----------------------------------------------------------------------------
-- TEST 2: label predicate
-- ----------------------------------------------------------------------------

SELECT 'TEST 2: label=PFNode' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"label":"PFNode"}}'::jsonb) AS n;
-- Contract: 3

SELECT 'TEST 2: label=PFItem' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"label":"PFItem"}}'::jsonb) AS n;
-- Contract: 1

SELECT 'TEST 2: label=NoSuch returns 0' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"label":"NoSuchLabel"}}'::jsonb) AS n;
-- Contract: 0

-- ----------------------------------------------------------------------------
-- TEST 3: property predicate (string equality)
-- ----------------------------------------------------------------------------

SELECT 'TEST 3: (PFNode OR PFItem) AND status=active' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"property":"status","op":"=","value":"active"}
     ]}}'::jsonb) AS n;
-- Contract: 3

SELECT 'TEST 3: PFNode AND status!=active' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"label":"PFNode"},
        {"property":"status","op":"!=","value":"active"}
     ]}}'::jsonb) AS n;
-- Contract: 1 (970003 — the only inactive PFNode)

-- ----------------------------------------------------------------------------
-- TEST 4: numeric range predicates
-- ----------------------------------------------------------------------------

SELECT 'TEST 4: ours AND score >= 0.5' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"property":"score","op":">=","value":0.5}
     ]}}'::jsonb) AS n;
-- Contract: 3 (0.9, 0.5, 0.7)

SELECT 'TEST 4: ours AND score > 0.5' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"property":"score","op":">","value":0.5}
     ]}}'::jsonb) AS n;
-- Contract: 2 (0.9, 0.7)

SELECT 'TEST 4: ours AND score < 0.5' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"property":"score","op":"<","value":0.5}
     ]}}'::jsonb) AS n;
-- Contract: 1 (0.3)

-- ----------------------------------------------------------------------------
-- TEST 5: IN predicate (array)
-- ----------------------------------------------------------------------------

SELECT 'TEST 5: ours AND status IN (active, banned)' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"property":"status","op":"in","value":["active","banned"]}
     ]}}'::jsonb) AS n;
-- Contract: 3

SELECT 'TEST 5: ours AND status IN (banned)' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"property":"status","op":"in","value":["banned"]}
     ]}}'::jsonb) AS n;
-- Contract: 0

-- ----------------------------------------------------------------------------
-- TEST 6: AND compound
-- ----------------------------------------------------------------------------

SELECT 'TEST 6: PFNode AND active' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"label":"PFNode"},
        {"property":"status","op":"=","value":"active"}
     ]}}'::jsonb) AS n;
-- Contract: 2

SELECT 'TEST 6: PFNode AND score > 0.5' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"label":"PFNode"},
        {"property":"score","op":">","value":0.5}
     ]}}'::jsonb) AS n;
-- Contract: 2  (970001=0.9, 970003=0.7)

-- ----------------------------------------------------------------------------
-- TEST 7: OR compound
-- ----------------------------------------------------------------------------

SELECT 'TEST 7: ours AND (PFItem OR score >= 0.7)' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"or":[
            {"label":"PFItem"},
            {"property":"score","op":">=","value":0.7}
        ]}
     ]}}'::jsonb) AS n;
-- Contract: 3 (970004 PFItem, 970001=0.9, 970003=0.7)

-- ----------------------------------------------------------------------------
-- TEST 8: NOT compound
-- ----------------------------------------------------------------------------

SELECT 'TEST 8: PFNode AND NOT(active)' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"or":[{"label":"PFNode"},{"label":"PFItem"}]},
        {"not":{"property":"status","op":"=","value":"active"}}
     ]}}'::jsonb) AS n;
-- Contract: 1 (970003)

-- ----------------------------------------------------------------------------
-- TEST 9: nested compound (AND of OR + NOT)
-- ----------------------------------------------------------------------------

SELECT 'TEST 9: (PFNode AND (active OR score>=0.7))' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"and":[
        {"label":"PFNode"},
        {"or":[
            {"property":"status","op":"=","value":"active"},
            {"property":"score","op":">=","value":0.7}
        ]}
     ]}}'::jsonb) AS n;
-- Contract: 3 (all 3 PFNodes — all are either active or score>=0.7)

-- ----------------------------------------------------------------------------
-- TEST 10: edge_type filter (pushdown)
-- ----------------------------------------------------------------------------

SELECT 'TEST 10: 970001 has 2 neighbors total' AS test;
SELECT pdb_graphview_filter_neighbor_count('{}'::jsonb, 970001) AS n;
-- Contract: 2

SELECT 'TEST 10: 970001 has 1 PF_FOLLOWS neighbor' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"edge":{"edge_type":"PF_FOLLOWS"}}'::jsonb, 970001) AS n;
-- Contract: 1 (970002)

SELECT 'TEST 10: 970001 has 1 PF_OWNS neighbor' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"edge":{"edge_type":"PF_OWNS"}}'::jsonb, 970001) AS n;
-- Contract: 1 (970004)

-- ----------------------------------------------------------------------------
-- TEST 11: combined node + edge filter
-- ----------------------------------------------------------------------------

SELECT 'TEST 11: PFNode + PF_FOLLOWS from 970001' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"node":{"label":"PFNode"},"edge":{"edge_type":"PF_FOLLOWS"}}'::jsonb,
    970001) AS n;
-- Contract: 1 (970002 — is PFNode + edge type matches)

SELECT 'TEST 11: PFItem + PF_FOLLOWS from 970001' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"node":{"label":"PFItem"},"edge":{"edge_type":"PF_FOLLOWS"}}'::jsonb,
    970001) AS n;
-- Contract: 0 (no Item reachable via FOLLOWS)

-- ----------------------------------------------------------------------------
-- TEST 11b: an edge predicate the base view cannot push down reads both ends
-- ----------------------------------------------------------------------------
-- The base view's neighbors are undirected, so the edges a predicate is
-- checked on must be too: 970002 follows 970003 and is followed by 970001.

SELECT 'TEST 11b: either PF type from 970002, both directions' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"edge":{"or":[{"edge_type":"PF_FOLLOWS"},{"edge_type":"PF_OWNS"}]}}'::jsonb,
    970002) AS n;
-- Contract: 2 (970001 by its incoming edge, 970003 by its outgoing one)

SELECT 'TEST 11b: not PF_FOLLOWS from 970004, whose only edge is incoming' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"edge":{"not":{"edge_type":"PF_FOLLOWS"}}}'::jsonb, 970004) AS n;
-- Contract: 1 (970001, through the incoming PF_OWNS edge)

-- ----------------------------------------------------------------------------
-- TEST 12: source-node not in allowlist returns 0 neighbors
-- ----------------------------------------------------------------------------

SELECT 'TEST 12: filter excludes source 970004 (PFItem with PFNode filter)' AS test;
SELECT pdb_graphview_filter_neighbor_count(
    '{"node":{"label":"PFNode"}}'::jsonb, 970004) AS n;
-- Contract: 0 (970004 is PFItem, not in allowlist, so no neighbors returned)

-- ----------------------------------------------------------------------------
-- TEST 13: parse errors surface clearly
-- ----------------------------------------------------------------------------

SELECT 'TEST 13: missing op rejected' AS test;
SELECT pdb_graphview_filter_node_count(
    '{"node":{"property":"status","value":"active"}}'::jsonb) AS n;
-- Contract: ERROR

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------

SET client_min_messages TO warning;

DELETE FROM pdb_edges WHERE edge_id BETWEEN 970000 AND 970099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 970000 AND 970099;
