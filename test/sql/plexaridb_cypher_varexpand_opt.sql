-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- =============================================================================
-- VarExpand Optimization Tests
-- Tests: target-aware BFS early termination, property pushdown to VarExpand,
--        hash-based visited set, _id filtering
-- =============================================================================

-- Helper: strip non-deterministic est-rows from EXPLAIN output.
-- Same definition used by plexaridb_cypher_optional.sql and
-- plexaridb_cypher_subqueries.sql; declared per-test because pg_regress
-- runs tests in fresh sessions when scheduled in parallel groups.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Delete whatever graph the database holds, so the test starts from an
-- empty one.
SELECT pdb_cypher('MATCH (n) DETACH DELETE n');

-- Isolation: this test asserts a._id = 1, b._id = 2, ... so reset
-- both sequences after wiping nodes/edges.  DETACH DELETE removes the
-- rows but doesn't reset nextval, so without this the IDs drift up.
SET client_min_messages = warning;
ALTER SEQUENCE IF EXISTS pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;
RESET client_min_messages;

-- Setup: Create a chain graph: Alice->Bob->Charlie->Diana->Eve
SELECT pdb_cypher('CREATE (a:Person {name: ''Alice'', age: 30}) RETURN a._id') AS alice_id;
SELECT pdb_cypher('CREATE (b:Person {name: ''Bob'', age: 25}) RETURN b._id') AS bob_id;
SELECT pdb_cypher('CREATE (c:Person {name: ''Charlie'', age: 35}) RETURN c._id') AS charlie_id;
SELECT pdb_cypher('CREATE (d:Person {name: ''Diana'', age: 28}) RETURN d._id') AS diana_id;
SELECT pdb_cypher('CREATE (e:Person {name: ''Eve'', age: 40}) RETURN e._id') AS eve_id;

-- Create KNOWS chain
SELECT pdb_cypher('MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (a:Person {name: ''Bob''}), (b:Person {name: ''Charlie''}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (a:Person {name: ''Charlie''}), (b:Person {name: ''Diana''}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (a:Person {name: ''Diana''}), (b:Person {name: ''Eve''}) CREATE (a)-[:KNOWS]->(b)');

-- Add a branch: Bob-[:LIKES]->Eve (shortcut via different edge type)
SELECT pdb_cypher('MATCH (a:Person {name: ''Bob''}), (b:Person {name: ''Eve''}) CREATE (a)-[:LIKES]->(b)');

-- Build the store now, so the variable-length reads below find a base
-- that holds the whole chain and take the same path on every run.  The
-- undirected variable-length read can read neighbors from the store
-- through GAI (graph adjacency index) or run SQL through SPI, and which one
-- it takes depends on what the base holds.
SELECT public.test_store_build();

-- =============================================================================
-- Section 1: Basic VarExpand (no target)
-- =============================================================================

-- All reachable from Alice via KNOWS within 3 hops
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..3]->(b)
  RETURN b.name ORDER BY b.name
');

-- All reachable from Alice (any edge type) within 2 hops
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[*1..2]->(b)
  RETURN b.name ORDER BY b.name
');

-- =============================================================================
-- Section 2: Target-aware early termination (WHERE b._id = const)
-- =============================================================================

-- Find specific target node by _id using Cypher expression
-- Use WITH to capture the target ID dynamically
SELECT pdb_cypher('
  MATCH (d:Person {name: ''Diana''})
  WITH d._id AS target_id
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..4]->(b)
  WHERE b._id = target_id
  RETURN b.name
');

-- Target at hop 1 (immediate neighbor) - uses Cypher only
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..4]->(b)
  MATCH (target:Person {name: ''Bob''})
  WHERE b._id = target._id
  RETURN b.name
');

-- Target not reachable within hop range (Diana is 3 hops, max is 1)
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..1]->(b)
  MATCH (target:Person {name: ''Diana''})
  WHERE b._id = target._id
  RETURN b.name
');

-- Target non-existent (literal _id that doesn't exist)
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..4]->(b)
  WHERE b._id = 99999
  RETURN b.name
');

-- =============================================================================
-- Section 3: Property pushdown to VarExpand
-- =============================================================================

-- WHERE predicate on destination name
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..4]->(b)
  WHERE b.name = ''Diana''
  RETURN b.name
');

-- WHERE predicate on destination age (numeric comparison)
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..4]->(b:Person)
  WHERE b.age > 30
  RETURN b.name, b.age ORDER BY b.name
');

-- =============================================================================
-- Section 4: Bidirectional VarExpand
-- =============================================================================

-- BOTH direction without target
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Charlie''})-[:KNOWS*1..2]-(b)
  RETURN b.name ORDER BY b.name
');

-- =============================================================================
-- Section 5: Left direction VarExpand
-- =============================================================================

-- Reverse traversal from Diana
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Diana''})<-[:KNOWS*1..3]-(b)
  RETURN b.name ORDER BY b.name
');

-- =============================================================================
-- Section 6: Multi-type edge VarExpand
-- =============================================================================

-- All edges from Alice within 2 hops (KNOWS and LIKES)
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[*1..2]->(b)
  RETURN b.name ORDER BY b.name
');

-- =============================================================================
-- Section 7: VarExpand with unbounded max hops
-- =============================================================================

-- Unbounded (capped by GUC) without target
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*]->(b)
  RETURN b.name ORDER BY b.name
');

-- Unbounded with literal target (should terminate early)
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*]->(b)
  WHERE b._id = 5
  RETURN b.name
');

-- =============================================================================
-- Section 8: Edge cases
-- =============================================================================

-- A typed variable-length expand with a small upper bound
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..2]->(b)
  RETURN b.name ORDER BY b.name
');

-- The same, with a filter on the destination's property
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..2]->(b)
  WHERE b.name = ''Charlie''
  RETURN b.name
');

-- The same, with the target node's id
SELECT pdb_cypher('
  MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..2]->(b)
  WHERE b._id = 3
  RETURN b.name
');

-- ====================================================================
-- A destination property filter on a VarExpand: only the reachable nodes
-- that pass it are returned, and the plan keeps the VarExpand.
-- ====================================================================

-- Setup: V442 nodes, Alice -> Bob -> Charlie -> Diana and Bob -> Diana
SELECT pdb_cypher('CREATE (:V442 {name: "Alice", active: true})');
SELECT pdb_cypher('CREATE (:V442 {name: "Bob", active: true})');
SELECT pdb_cypher('CREATE (:V442 {name: "Charlie", active: false})');
SELECT pdb_cypher('CREATE (:V442 {name: "Diana", active: true})');
SELECT pdb_cypher('MATCH (a:V442 {name: "Alice"}), (b:V442 {name: "Bob"}) CREATE (a)-[:V442K]->(b)');
SELECT pdb_cypher('MATCH (a:V442 {name: "Bob"}), (b:V442 {name: "Charlie"}) CREATE (a)-[:V442K]->(b)');
SELECT pdb_cypher('MATCH (a:V442 {name: "Charlie"}), (b:V442 {name: "Diana"}) CREATE (a)-[:V442K]->(b)');
SELECT pdb_cypher('MATCH (a:V442 {name: "Bob"}), (b:V442 {name: "Diana"}) CREATE (a)-[:V442K]->(b)');

-- VarExpand with destination property filter
SELECT pdb_cypher('MATCH (a:V442 {name: "Alice"})-[:V442K*1..3]->(b) WHERE b.active = true RETURN b.name ORDER BY b.name');

-- VarExpand without filter (for comparison)
SELECT pdb_cypher('MATCH (a:V442 {name: "Alice"})-[:V442K*1..3]->(b) RETURN b.name ORDER BY b.name');

-- EXPLAIN shows VarExpand
SELECT _test_explain('MATCH (a:V442 {name: "Alice"})-[:V442K*1..3]->(b) WHERE b.active = true RETURN b.name')
    LIKE '%VarExpand%' AS has_varexpand;

-- Cleanup: the V442 nodes
SELECT pdb_cypher('MATCH (n:V442) DETACH DELETE n');

-- ====================================================================
-- Variable-length INBOUND traversal index usage
-- VarExpand with [1..1] and reverse (<-) patterns work correctly.
-- ====================================================================

-- Setup: V529 nodes, Alice -> Bob -> Charlie
SELECT pdb_cypher('CREATE (:V529 {name: "Alice"})');
SELECT pdb_cypher('CREATE (:V529 {name: "Bob"})');
SELECT pdb_cypher('CREATE (:V529 {name: "Charlie"})');
SELECT pdb_cypher('MATCH (a:V529 {name: "Alice"}), (b:V529 {name: "Bob"}) CREATE (a)-[:V529K]->(b)');
SELECT pdb_cypher('MATCH (b:V529 {name: "Bob"}), (c:V529 {name: "Charlie"}) CREATE (b)-[:V529K]->(c)');

-- Inbound VarExpand [1..1] (equivalent to single hop)
SELECT pdb_cypher('MATCH (a:V529 {name: "Bob"})<-[:V529K*1..1]-(b) RETURN b.name');

-- Inbound VarExpand [1..2]
SELECT pdb_cypher('MATCH (a:V529 {name: "Charlie"})<-[:V529K*1..2]-(b) RETURN b.name ORDER BY b.name');

-- Outbound VarExpand for comparison
SELECT pdb_cypher('MATCH (a:V529 {name: "Alice"})-[:V529K*1..2]->(b) RETURN b.name ORDER BY b.name');

-- Cleanup: the V529 nodes
SELECT pdb_cypher('MATCH (n:V529) DETACH DELETE n');

-- ====================================================================
-- Pre-bound dst variable in chained MATCH must constrain VarExpand
--
--   MATCH (friend:L {id: K})
--   MATCH (p:L {id: J})-[:T*1..N]-(friend)
--
-- When the input row already binds the VarExpand's destination, that node
-- is the breadth-first search's target, so the search ends at exactly
-- that node.  Re-binding `friend` to any N-hop neighbor of `p` would
-- ignore the earlier binding and return the wrong set of friends.
-- ====================================================================

-- Setup: V530 nodes in a chain of 5, 1->2->3->4->5
SELECT pdb_cypher('CREATE (p:V530 {id: 1})');
SELECT pdb_cypher('CREATE (p:V530 {id: 2})');
SELECT pdb_cypher('CREATE (p:V530 {id: 3})');
SELECT pdb_cypher('CREATE (p:V530 {id: 4})');
SELECT pdb_cypher('CREATE (p:V530 {id: 5})');
SELECT pdb_cypher('MATCH (a:V530 {id:1}), (b:V530 {id:2}) CREATE (a)-[:V530K]->(b)');
SELECT pdb_cypher('MATCH (a:V530 {id:2}), (b:V530 {id:3}) CREATE (a)-[:V530K]->(b)');
SELECT pdb_cypher('MATCH (a:V530 {id:3}), (b:V530 {id:4}) CREATE (a)-[:V530K]->(b)');
SELECT pdb_cypher('MATCH (a:V530 {id:4}), (b:V530 {id:5}) CREATE (a)-[:V530K]->(b)');

-- T1: bind friend=3, constrain to be 1..2 hops from 1 — id=3 IS 2 hops away → 1 row
SELECT pdb_cypher('MATCH (friend:V530 {id: 3}) MATCH (p:V530 {id: 1})-[:V530K*1..2]-(friend) RETURN friend.id');

-- T2: bind friend=4, constrain to be 1..2 hops from 1 — id=4 needs 3 hops → 0 rows
SELECT pdb_cypher('MATCH (friend:V530 {id: 4}) MATCH (p:V530 {id: 1})-[:V530K*1..2]-(friend) RETURN friend.id');

-- T3: same shape with WITH between MATCH clauses
SELECT pdb_cypher('MATCH (friend:V530 {id: 4}) WITH friend MATCH (p:V530 {id: 1})-[:V530K*1..2]-(friend) RETURN friend.id');

-- T4: bind friend=5, constrain to be 1..4 hops from 1 — id=5 IS 4 hops away → 1 row
SELECT pdb_cypher('MATCH (friend:V530 {id: 5}) MATCH (p:V530 {id: 1})-[:V530K*1..4]-(friend) RETURN friend.id');

-- Cleanup: the V530 nodes
SELECT pdb_cypher('MATCH (n:V530) DETACH DELETE n');

-- Cleanup
SELECT pdb_cypher('MATCH (n) DETACH DELETE n');
