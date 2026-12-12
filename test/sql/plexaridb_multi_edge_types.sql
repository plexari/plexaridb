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

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Test: Multiple edge type support (pipe-OR syntax)
-- A relationship pattern may name several types, and a match returns
-- relationships of any of them.
--
-- Sections:
--   1. Basic multi-type edge matching: (a)-[:T1|T2]->(b)
--   2. The colon variant [:T1|:T2] answers as [:T1|T2]
--   3. Three-type pipe-OR: [:T1|T2|T3]
--   4. Reverse (<-) and undirected (--) multi-type patterns
--   5. Variable-length paths with multi-type: [:T1|T2*1..2]
--   6. WHERE clause filtering combined with multi-type edges
--   7. count() / collect() aggregation over multi-type edges
--   8. EXPLAIN plan output shows multi-type edge filters
--   9. A single type, and no type, still match
--  10. Named edge variable + property access across types
--  11. Path variable with multi-type VarExpand
--  12. Non-existent types mixed with real types
--  13. Multi-label start node + multi-type edge combination
--  14. Multi-type edges under OPTIONAL MATCH

-- ============================================================================
-- Setup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- Create nodes
SELECT pdb_cypher('CREATE (a:Person {name: "Alice", dept: "Eng"}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:Person {name: "Bob", dept: "Sales"}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:Person {name: "Charlie", dept: "Eng"}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:Person:Manager {name: "Diana", dept: "Eng"}) RETURN d.name');
SELECT pdb_cypher('CREATE (e:Person {name: "Eve", dept: "HR"}) RETURN e.name');

-- Create edges of different types
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"}) CREATE (a)-[:KNOWS {since: 2020}]->(b) RETURN a.name');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (c:Person {name: "Charlie"}) CREATE (a)-[:WORKS_WITH {project: "Alpha"}]->(c) RETURN a.name');
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (c:Person {name: "Charlie"}) CREATE (b)-[:LIKES {reason: "humor"}]->(c) RETURN b.name');
SELECT pdb_cypher('MATCH (c:Person {name: "Charlie"}), (d:Person {name: "Diana"}) CREATE (c)-[:REPORTS_TO {since: 2021}]->(d) RETURN c.name');
SELECT pdb_cypher('MATCH (d:Person {name: "Diana"}), (e:Person {name: "Eve"}) CREATE (d)-[:KNOWS {since: 2019}]->(e) RETURN d.name');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (d:Person {name: "Diana"}) CREATE (a)-[:REPORTS_TO {since: 2022}]->(d) RETURN a.name');
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (d:Person {name: "Diana"}) CREATE (b)-[:WORKS_WITH {project: "Beta"}]->(d) RETURN b.name');
SELECT pdb_cypher('MATCH (e:Person {name: "Eve"}), (a:Person {name: "Alice"}) CREATE (e)-[:MENTORS {topic: "leadership"}]->(a) RETURN e.name');

-- ============================================================================
-- Section 1: Basic multi-type edge matching
-- ============================================================================

-- Two-type pipe-OR: matches KNOWS and WORKS_WITH edges
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|WORKS_WITH]->(b:Person) RETURN a.name, b.name, type(r) ORDER BY a.name, b.name');

-- ============================================================================
-- Section 2: Alternative colon syntax [:KNOWS|:WORKS_WITH]
-- ============================================================================

-- Both :T1|:T2 and :T1|T2 should produce same result
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|:WORKS_WITH]->(b:Person) RETURN a.name, b.name, type(r) ORDER BY a.name, b.name');

-- ============================================================================
-- Section 3: Three-type pipe-OR
-- ============================================================================

-- Three types: KNOWS|WORKS_WITH|LIKES
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|WORKS_WITH|LIKES]->(b:Person) RETURN a.name, b.name, type(r) ORDER BY a.name, b.name, type(r)');

-- ============================================================================
-- Section 4: Direction variants
-- ============================================================================

-- Reverse direction (<-): who has KNOWS or REPORTS_TO edges pointing AT Diana?
-- Diana receives: Charlie->Diana (REPORTS_TO), Alice->Diana (REPORTS_TO)
SELECT pdb_cypher('MATCH (d:Person {name: "Diana"})<-[r:KNOWS|REPORTS_TO]-(b:Person) RETURN b.name, type(r) ORDER BY b.name');

-- Undirected (--): any KNOWS or MENTORS connection involving Alice
-- Alice->Bob (KNOWS out), Eve->Alice (MENTORS in)
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS|MENTORS]-(b:Person) RETURN b.name, type(r) ORDER BY b.name');

-- ============================================================================
-- Section 5: Variable-length paths with multi-type edges
-- ============================================================================

-- VarExpand 1..2 hops over KNOWS|WORKS_WITH from Alice
-- Syntax: type BEFORE star [:TYPE1|TYPE2*min..max]
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[:KNOWS|WORKS_WITH*1..2]->(b:Person) RETURN DISTINCT b.name ORDER BY b.name');

-- VarExpand exactly 2 hops over KNOWS|REPORTS_TO from Alice
-- Alice->Bob (KNOWS 1-hop), Alice->Diana (REPORTS_TO 1-hop)
-- Alice->Bob->? (nothing via KNOWS|REPORTS_TO from Bob)
-- Alice->Diana->Eve (KNOWS 2-hop)
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"})-[:KNOWS|REPORTS_TO*2..2]->(b:Person) RETURN DISTINCT b.name ORDER BY b.name');

-- ============================================================================
-- Section 6: WHERE clause combined with multi-type edges
-- ============================================================================

-- Multi-type edge + WHERE on edge property
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|REPORTS_TO]->(b:Person) WHERE r.since >= 2021 RETURN a.name, b.name, r.since ORDER BY a.name, b.name');

-- Multi-type edge + WHERE on node property
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|WORKS_WITH]->(b:Person) WHERE b.dept = "Eng" RETURN a.name, b.name ORDER BY a.name, b.name');

-- ============================================================================
-- Section 7: Aggregation over multi-type edges
-- ============================================================================

-- Count edges per person across KNOWS|WORKS_WITH
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|WORKS_WITH]->(b:Person) RETURN a.name, count(r) AS edge_count ORDER BY a.name');

-- Collect target names for KNOWS|LIKES
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|LIKES]->(b:Person) RETURN a.name, collect(b.name) AS targets ORDER BY a.name');

-- ============================================================================
-- Section 8: EXPLAIN plan shows multi-type edge types
-- ============================================================================

-- EXPLAIN fixed-length: should show Expand with :KNOWS|WORKS_WITH
SELECT _test_explain('MATCH (a:Person)-[r:KNOWS|WORKS_WITH]->(b:Person) RETURN a.name, b.name');

-- EXPLAIN variable-length: should show VarExpand with :KNOWS|REPORTS_TO
SELECT _test_explain('MATCH (a:Person {name: "Alice"})-[:KNOWS|REPORTS_TO*1..3]->(b:Person) RETURN b.name');

-- ============================================================================
-- Section 9: A single type, and no type
-- ============================================================================

-- Single type should still work
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.name, b.name ORDER BY a.name, b.name');

-- No type filter should return all edges
SELECT pdb_cypher('MATCH (a:Person)-[r]->(b:Person) RETURN a.name, b.name, type(r) ORDER BY a.name, b.name, type(r)');

-- ============================================================================
-- Section 10: Named edge variable + property access across types
-- ============================================================================

-- Named edge with KNOWS|REPORTS_TO + since property
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|REPORTS_TO]->(b:Person) RETURN a.name, b.name, type(r), r.since ORDER BY a.name, b.name');

-- ============================================================================
-- Section 11: Path variable with multi-type VarExpand
-- ============================================================================

-- Path variable with multi-type VarExpand (length(p) is the number of
-- relationships in the path)
SELECT pdb_cypher('MATCH p=(a:Person {name: "Alice"})-[:KNOWS|WORKS_WITH*1..2]->(b:Person) RETURN length(p) AS path_len, b.name ORDER BY path_len, b.name');

-- ============================================================================
-- Section 12: Non-existent types
-- ============================================================================

-- One real type + one non-existent: should return only results for the real type
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS|NONEXISTENT]->(b:Person) RETURN a.name, b.name ORDER BY a.name, b.name');

-- Both types non-existent: should return 0 rows
SELECT pdb_cypher('MATCH (a:Person)-[r:FAKE1|FAKE2]->(b:Person) RETURN a.name, b.name');

-- ============================================================================
-- Section 13: Multi-label node + multi-type edge
-- ============================================================================

-- Diana is Person:Manager — match multi-type edges FROM a multi-label node
SELECT pdb_cypher('MATCH (d:Manager)-[r:KNOWS|REPORTS_TO]->(b:Person) RETURN d.name, b.name, type(r) ORDER BY b.name');

-- ============================================================================
-- Section 14: Multi-type edge with OPTIONAL MATCH
-- ============================================================================

-- OPTIONAL MATCH with multi-type edges
SELECT pdb_cypher('MATCH (a:Person {name: "Eve"}) OPTIONAL MATCH (a)-[r:KNOWS|LIKES]->(b:Person) RETURN a.name, b.name, type(r)');
