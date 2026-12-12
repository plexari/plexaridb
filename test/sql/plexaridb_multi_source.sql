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

-- A multi-source import merges sources whose edges depend on nodes they
-- share, in one batch.

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

---------------------------------------------------
-- Section 1: Basic multi-source import with shared nodes
---------------------------------------------------

-- Two sources share Person nodes (Alice=1, Bob=2)
-- Source "hr" provides employee data with WORKS_AT edges
-- Source "social" provides friendship data with KNOWS edges
SELECT pdb_multi_source_import('
{
    "sources": [
        {
            "name": "hr",
            "nodes": [
                {"id": 1, "label": "Person", "properties": {"name": "Alice", "dept": "Engineering"}},
                {"id": 2, "label": "Person", "properties": {"name": "Bob", "dept": "Marketing"}},
                {"id": 10, "label": "Company", "properties": {"name": "TechCorp"}}
            ],
            "edges": [
                {"from": 1, "to": 10, "label": "WORKS_AT", "properties": {"since": 2020}},
                {"from": 2, "to": 10, "label": "WORKS_AT", "properties": {"since": 2021}}
            ]
        },
        {
            "name": "social",
            "nodes": [
                {"id": 1, "label": "Person", "properties": {"name": "Alice", "hobby": "chess"}},
                {"id": 2, "label": "Person", "properties": {"name": "Bob", "hobby": "hiking"}},
                {"id": 3, "label": "Person", "properties": {"name": "Charlie", "hobby": "gaming"}}
            ],
            "edges": [
                {"from": 1, "to": 2, "label": "KNOWS"},
                {"from": 2, "to": 3, "label": "KNOWS"},
                {"from": 1, "to": 3, "label": "KNOWS"}
            ]
        }
    ]
}
'::jsonb);

-- Verify node count (4 unique: Alice, Bob, Charlie, TechCorp)
SELECT count(*) AS node_count FROM pdb_nodes;

-- Verify shared nodes got last-write-wins (social source is later)
-- Alice should have "hobby" from social source
SELECT node_id, node_type, properties->>'name' AS name, properties->>'hobby' AS hobby
FROM pdb_nodes WHERE node_id IN (1,2) ORDER BY node_id;

-- Verify all edges from both sources
SELECT count(*) AS edge_count FROM pdb_edges;

-- Verify edge types
SELECT from_node, to_node, edge_type FROM pdb_edges ORDER BY edge_type, from_node, to_node;

---------------------------------------------------
-- Section 2: Auto-create missing nodes from edges
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Source only provides edges, no explicit nodes
-- Auto-create should create placeholder nodes for referenced IDs
SELECT pdb_multi_source_import('
{
    "sources": [
        {
            "name": "edges_only",
            "nodes": [],
            "edges": [
                {"from": 100, "to": 200, "label": "CONNECTS"},
                {"from": 200, "to": 300, "label": "CONNECTS"}
            ]
        }
    ]
}
'::jsonb);

-- Should have 3 auto-created nodes
SELECT count(*) AS auto_node_count FROM pdb_nodes;

-- Auto-created nodes have type 'node' and empty properties
SELECT node_id, node_type, properties FROM pdb_nodes ORDER BY node_id;

-- Both edges should exist
SELECT count(*) AS edge_count FROM pdb_edges;

---------------------------------------------------
-- Section 3: Mixed - some nodes provided, some auto-created
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_multi_source_import('
{
    "sources": [
        {
            "name": "partial",
            "nodes": [
                {"id": 50, "label": "Server", "properties": {"hostname": "web01"}}
            ],
            "edges": [
                {"from": 50, "to": 51, "label": "CONNECTS_TO"},
                {"from": 51, "to": 52, "label": "CONNECTS_TO"}
            ]
        }
    ]
}
'::jsonb);

-- Node 50 should be Server type, 51 and 52 should be auto-created 'node' type
SELECT node_id, node_type, properties->>'hostname' AS hostname
FROM pdb_nodes ORDER BY node_id;

---------------------------------------------------
-- Section 4: Three sources with heavy overlap
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_multi_source_import('
{
    "sources": [
        {
            "name": "source_a",
            "nodes": [
                {"id": 1, "label": "X", "properties": {"from": "a"}},
                {"id": 2, "label": "X", "properties": {"from": "a"}}
            ],
            "edges": [{"from": 1, "to": 2, "label": "R"}]
        },
        {
            "name": "source_b",
            "nodes": [
                {"id": 2, "label": "Y", "properties": {"from": "b"}},
                {"id": 3, "label": "Y", "properties": {"from": "b"}}
            ],
            "edges": [{"from": 2, "to": 3, "label": "R"}]
        },
        {
            "name": "source_c",
            "nodes": [
                {"id": 1, "label": "Z", "properties": {"from": "c"}},
                {"id": 3, "label": "Z", "properties": {"from": "c"}}
            ],
            "edges": [{"from": 1, "to": 3, "label": "R"}]
        }
    ]
}
'::jsonb);

-- 3 unique nodes, last-write-wins
SELECT count(*) AS node_count FROM pdb_nodes;

-- Node 1: label Z (from source_c, last writer)
-- Node 2: label Y (from source_b, last writer)
-- Node 3: label Z (from source_c, last writer)
SELECT node_id, node_type, properties->>'from' AS source
FROM pdb_nodes ORDER BY node_id;

-- 3 edges total
SELECT count(*) AS edge_count FROM pdb_edges;

---------------------------------------------------
-- Section 5: Empty sources array
---------------------------------------------------

SELECT pdb_multi_source_import('{"sources": []}'::jsonb);

---------------------------------------------------
-- Section 6: Edge "type" key (alternative to "label")
---------------------------------------------------

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_multi_source_import('
{
    "sources": [
        {
            "name": "alt_format",
            "nodes": [
                {"id": 1, "label": "A"},
                {"id": 2, "label": "B"}
            ],
            "edges": [
                {"from": 1, "to": 2, "type": "LINK"}
            ]
        }
    ]
}
'::jsonb);

SELECT from_node, to_node, edge_type FROM pdb_edges;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
