-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Equivalent query patterns
-- Tests that logically equivalent Cypher queries produce identical results.
--
-- Among them: WITH + collect() + OPTIONAL MATCH.  A RETURN item whose
-- automatic alias matches a variable's name must not be written into that
-- variable's slot when the slot is another item's position in the row, or
-- one item's value would overwrite another's.

SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages TO notice;

-- Setup: empty the graph and create test data.  TRUNCATE CASCADE empties
-- the graph tables and the tables that reference them in one statement;
-- pdb_memory_cleanup() and pdb_graph_store_build() then leave the store
-- built over the empty tables, so a variable-length MATCH reads only the
-- edges created below.
SET client_min_messages = warning;
TRUNCATE pdb_edge_scope, pdb_edge_payload, pdb_edges_topology, pdb_node_graphs, pdb_nodes CASCADE;
SELECT pdb_memory_cleanup();
SELECT public.test_store_build();
RESET client_min_messages;
SELECT pdb_cypher('
  CREATE (a:Person {name: ''Alice'', age: 30})-[:KNOWS {since: 2020}]->(b:Person {name: ''Bob'', age: 25}),
         (b)-[:KNOWS {since: 2021}]->(c:Person {name: ''Charlie'', age: 35}),
         (a)-[:WORKS_AT]->(d:Company {name: ''Acme''}),
         (b)-[:WORKS_AT]->(d),
         (c)-[:KNOWS {since: 2022}]->(a),
         (e:Person:Engineer {name: ''Eve'', age: 28})-[:KNOWS]->(f:Person:Manager {name: ''Frank'', age: 40}),
         (e)-[:WORKS_AT]->(t:Company {name: ''TechCo''})
');

-- ============================================================================
-- TEST 1: Equivalent patterns — forward vs reverse direction
-- ============================================================================
SELECT '--- TEST 1: Direction equivalence ---' AS section;
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b:Person) RETURN b.name ORDER BY b.name');
SELECT pdb_cypher('MATCH (b:Person)<-[:KNOWS]-(a:Person {name: ''Alice''}) RETURN b.name ORDER BY b.name');

-- ============================================================================
-- TEST 2: WITH passthrough equivalence (no aggregation)
-- ============================================================================
SELECT '--- TEST 2: WITH passthrough ---' AS section;
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) RETURN p.name, q.name ORDER BY p.name, q.name');
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH p, q RETURN p.name, q.name ORDER BY p.name, q.name');

-- ============================================================================
-- TEST 3: WITH reducing variables
-- ============================================================================
SELECT '--- TEST 3: WITH reducing variables ---' AS section;
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) RETURN p.name ORDER BY p.name');
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH p RETURN p.name ORDER BY p.name');

-- ============================================================================
-- TEST 4: WITH alias renaming
-- ============================================================================
SELECT '--- TEST 4: WITH alias renaming ---' AS section;
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH p AS person, q.name AS friend RETURN person.name, friend ORDER BY person.name, friend');

-- ============================================================================
-- TEST 5: WITH + WHERE filter equivalence
-- ============================================================================
SELECT '--- TEST 5: WITH WHERE filter ---' AS section;
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WHERE q.age > 30 RETURN p.name, q.name ORDER BY p.name');
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH p, q WHERE q.age > 30 RETURN p.name, q.name ORDER BY p.name');

-- ============================================================================
-- TEST 6: WITH + collect() + OPTIONAL MATCH keep separate slots
-- collect() in WITH followed by OPTIONAL MATCH: the collected value is
-- returned as collected, not overwritten by a later RETURN item.
-- ============================================================================
SELECT '--- TEST 6: WITH collect + OPTIONAL MATCH (BUG FIX) ---' AS section;
SELECT pdb_cypher('
  MATCH (p:Person {name: ''Bob''})
  OPTIONAL MATCH (p)-[:KNOWS]->(friend)
  WITH p, collect(friend.name) AS friends
  OPTIONAL MATCH (p)-[:WORKS_AT]->(company)
  RETURN p.name, friends, company.name
');

-- Verify step-by-step: collect works in isolation
SELECT pdb_cypher('MATCH (p:Person {name: ''Bob''}) OPTIONAL MATCH (p)-[:KNOWS]->(friend) WITH p, collect(friend.name) AS friends RETURN p.name, friends');

-- ============================================================================
-- TEST 7: Variable-length path equivalence: *2 vs *2..2
-- ============================================================================
SELECT '--- TEST 7: VarLen path equivalence ---' AS section;
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS*2]->(c) RETURN c.name ORDER BY c.name');
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS*2..2]->(c) RETURN c.name ORDER BY c.name');

-- ============================================================================
-- TEST 8: Self-referential pattern (cycle)
-- ============================================================================
SELECT '--- TEST 8: Self-referential cycle ---' AS section;
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS*3]->(a) RETURN a.name');
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b)-[:KNOWS]->(c)-[:KNOWS]->(a) RETURN a.name, b.name, c.name');

-- ============================================================================
-- TEST 9: Named vs anonymous edges
-- ============================================================================
SELECT '--- TEST 9: Named vs anonymous edges ---' AS section;
SELECT pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.name, b.name ORDER BY a.name, b.name');
SELECT pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.name, b.name ORDER BY a.name, b.name');

-- ============================================================================
-- TEST 10: Multi-label matching (label order shouldn't matter)
-- ============================================================================
SELECT '--- TEST 10: Multi-label equivalence ---' AS section;
SELECT pdb_cypher('MATCH (p:Person:Engineer) RETURN p.name ORDER BY p.name');
SELECT pdb_cypher('MATCH (p:Engineer:Person) RETURN p.name ORDER BY p.name');

-- ============================================================================
-- TEST 11: Multi-MATCH vs single complex pattern
-- ============================================================================
SELECT '--- TEST 11: Multi-MATCH vs single pattern ---' AS section;
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b:Person) MATCH (b)-[:WORKS_AT]->(c:Company) RETURN a.name, b.name, c.name');
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b:Person)-[:WORKS_AT]->(c:Company) RETURN a.name, b.name, c.name');

-- ============================================================================
-- TEST 12: Chained OPTIONAL MATCH scoping (3 OPTIONAL MATCHes)
-- ============================================================================
SELECT '--- TEST 12: Chained OPTIONAL MATCH ---' AS section;
SELECT pdb_cypher('
  MATCH (p:Person {name: ''Alice''})
  OPTIONAL MATCH (p)-[:KNOWS]->(friend:Person)
  OPTIONAL MATCH (p)-[:WORKS_AT]->(company:Company)
  OPTIONAL MATCH (p)-[:LIVES_IN]->(city)
  RETURN p.name, friend.name, company.name, city.name
  ORDER BY friend.name, company.name
');

-- ============================================================================
-- TEST 13: OPTIONAL MATCH with WITH in between
-- ============================================================================
SELECT '--- TEST 13: OPTIONAL MATCH with/without WITH ---' AS section;
SELECT pdb_cypher('
  MATCH (p:Person {name: ''Alice''})
  OPTIONAL MATCH (p)-[:KNOWS]->(friend)
  OPTIONAL MATCH (p)-[:WORKS_AT]->(company)
  RETURN p.name, friend.name, company.name
  ORDER BY friend.name, company.name
');
SELECT pdb_cypher('
  MATCH (p:Person {name: ''Alice''})
  OPTIONAL MATCH (p)-[:KNOWS]->(friend)
  WITH p, friend
  OPTIONAL MATCH (p)-[:WORKS_AT]->(company)
  RETURN p.name, friend.name, company.name
  ORDER BY friend.name, company.name
');

-- ============================================================================
-- TEST 14: UNWIND equivalence
-- ============================================================================
SELECT '--- TEST 14: UNWIND equivalence ---' AS section;
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x ORDER BY x');
SELECT pdb_cypher('WITH [1, 2, 3] AS list UNWIND list AS x RETURN x ORDER BY x');

-- ============================================================================
-- TEST 15: Aggregation with/without WITH
-- ============================================================================
SELECT '--- TEST 15: Aggregation equivalence ---' AS section;
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH p.name AS name, count(q) AS cnt RETURN name, cnt ORDER BY name');
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) RETURN p.name, count(q) AS cnt ORDER BY p.name');

-- ============================================================================
-- TEST 16: RETURN DISTINCT vs WITH DISTINCT
-- ============================================================================
SELECT '--- TEST 16: DISTINCT equivalence ---' AS section;
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) RETURN DISTINCT p.name ORDER BY p.name');
SELECT pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH DISTINCT p RETURN p.name ORDER BY p.name');

-- ============================================================================
-- TEST 17: Variable-length path *1..3 coverage
-- ============================================================================
SELECT '--- TEST 17: VarLen *1..3 coverage ---' AS section;
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..3]->(b) RETURN DISTINCT b.name ORDER BY b.name');

-- WITH + collect() + OPTIONAL MATCH, with aliased RETURN items
SELECT '--- collect() + double OPTIONAL MATCH ---' AS section;
SELECT * FROM pdb_cypher('
  MATCH (p:Person {name: ''Bob''})
  OPTIONAL MATCH (p)-[:KNOWS]->(friend)
  WITH p, collect(friend.name) AS friends
  OPTIONAL MATCH (p)-[:WORKS_AT]->(company)
  RETURN p.name AS pname, friends, company.name AS cname
');

-- multi-label order doesn't matter
SELECT '--- label order ---' AS section;
SELECT * FROM pdb_cypher('MATCH (p:Person:Engineer) RETURN p.name ORDER BY p.name');
SELECT * FROM pdb_cypher('MATCH (p:Engineer:Person) RETURN p.name ORDER BY p.name');

-- RETURN DISTINCT vs WITH DISTINCT
SELECT '--- DISTINCT equivalence ---' AS section;
SELECT * FROM pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) RETURN DISTINCT p.name ORDER BY p.name');
SELECT * FROM pdb_cypher('MATCH (p:Person)-[:KNOWS]->(q:Person) WITH DISTINCT p RETURN p.name ORDER BY p.name');

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
