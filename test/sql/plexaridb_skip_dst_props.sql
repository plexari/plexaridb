-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Skip destination vertex properties for intermediate Expand hops
-- When a multi-hop traversal only references the final destination's properties,
-- intermediate Expand nodes skip fetching n.properties (uses NULL::jsonb).
-- This avoids transferring large JSONB blobs through SPI.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip est-rows from Cypher EXPLAIN output for deterministic tests
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- Setup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create nodes
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Company', '{"name": "Acme", "size": 100}'::jsonb);
SELECT pdb_create_node(4, 'City', '{"name": "NYC", "pop": 8000000}'::jsonb);
SELECT pdb_create_node(5, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);

-- Create edges: Alice -KNOWS-> Bob -WORKS_AT-> Acme -LOCATED_IN-> NYC
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'WORKS_AT', '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(3, 4, 'LOCATED_IN', '{}'::jsonb);
SELECT pdb_create_edge(1, 5, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(5, 3, 'WORKS_AT', '{"role": "manager"}'::jsonb);

-- ============================================================
-- Section 1: Basic 2-hop optimization
-- RETURN only final hop properties -> inner Expand skips props
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN c.name') AS result;

-- Verify correct results
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c)
    RETURN c.name
') AS result;

-- ============================================================
-- Section 2: No skip when intermediate props are referenced
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN b.name, c.name') AS result;

-- ============================================================
-- Section 3: 3-hop chain — first two Expand hops skip props
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c)-[:LOCATED_IN]->(d) RETURN d.name') AS result;

-- Verify correct 3-hop result
SELECT * FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c)-[:LOCATED_IN]->(d)
    RETURN d.name
') AS result;

-- ============================================================
-- Section 4: No skip when intermediate var used in WHERE
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c) WHERE b.age > 20 RETURN c.name') AS result;

-- ============================================================
-- Section 5: No skip when returning bare variable (full node)
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN b') AS result;

-- ============================================================
-- Section 6: Single-hop query — no skip (no chain)
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b) RETURN b.name') AS result;

-- ============================================================
-- Section 7: Skip combined with LIMIT pushdown
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN c.name LIMIT 1') AS result;

-- Verify LIMIT + skip returns correct result
SELECT * FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c)
    RETURN c.name LIMIT 1
') AS result;

-- ============================================================
-- Section 8: Mixed referenced — only first hop skips
-- In a-[:K]->b-[:W]->c-[:L]->d, RETURN b.name, d.name
-- b is referenced, so a->b skip is blocked.
-- c is NOT referenced, so b->c skip is applied.
-- ============================================================

SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)-[:WORKS_AT]->(c)-[:LOCATED_IN]->(d) RETURN b.name, d.name') AS result;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
