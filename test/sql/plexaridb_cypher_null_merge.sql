-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- MERGE NULL Variable Handling & Null Property Validation
-- ==============================================================================
-- Null property values in CREATE and MERGE, plus null semantics:
-- 1. CREATE (n {prop: null}) succeeds and stores no prop, so n.prop reads null
-- 2. MERGE (n:Label {prop: null}) is an error: a null cannot be matched
-- 3. CREATE of a relationship with a null property succeeds the same way
-- Also: OPTIONAL MATCH + MERGE, LIMIT 0 + writes, IS NULL, = null, SET on NULL
-- ==============================================================================

SET client_min_messages TO warning;

-- Start from an empty graph.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create test data
SELECT pdb_create_node(500, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(501, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_edge(500, 501, 'KNOWS', '{"since": 2020}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: CREATE node with null property → the property is not stored
-- ==============================================================================
-- As in Neo4j, setting a property to null in CREATE leaves it unset.
SELECT pdb_cypher('
  CREATE (n:Test {prop: null})
  RETURN n.prop AS prop
');

-- ==============================================================================
-- Test 2: MERGE node with null property → ERROR
-- ==============================================================================
-- Neo4j: "Cannot merge the following node because of null property value"
SELECT pdb_cypher('
  MERGE (n:Test {prop: null})
  RETURN n.prop AS prop
');

-- ==============================================================================
-- Test 3: CREATE relationship with null property → the property is not stored
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"})
  CREATE (a)-[r:LIKES {weight: null}]->(b)
  RETURN type(r) AS t
');

-- ==============================================================================
-- Test 4: OPTIONAL MATCH + MERGE with NULL variable → creates new node
-- ==============================================================================
-- When OPTIONAL MATCH produces NULL for x, MERGE should still create Marker
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})
  OPTIONAL MATCH (a)-[:WORKS_AT]->(x:Company) // -- label-absent: an OPTIONAL MATCH that finds nothing
  MERGE (m:Marker {tag: "created"})
  RETURN m.tag AS tag
');

-- Verify the Marker node was created
SELECT pdb_cypher('
  MATCH (m:Marker {tag: "created"})
  RETURN m.tag AS tag
');

-- ==============================================================================
-- Test 5: LIMIT 0 + MERGE — LIMIT bounds the rows returned, never the writes
-- ==============================================================================
-- openCypher: the MERGE runs, and LIMIT 0 returns none of its rows.
SELECT pdb_cypher('
  MERGE (n:LimitTest {val: "written"})
  RETURN n.val AS val
  LIMIT 0
');

-- Verify the node was created
SELECT pdb_cypher('
  MATCH (n:LimitTest {val: "written"})
  RETURN n.val AS val
');

-- ==============================================================================
-- Test 6: WHERE n.prop IS NULL → correct filtering
-- ==============================================================================
-- Bob has no "age" property, Alice does
SELECT pdb_cypher('
  MATCH (p:Person)
  WHERE p.age IS NULL
  RETURN p.name AS name
');

-- ==============================================================================
-- Test 7: WHERE n.prop = null → returns nothing (null=null → null → filtered)
-- ==============================================================================
-- Cypher 3-valued logic: null = null evaluates to null, not true
SELECT pdb_cypher('
  MATCH (p:Person)
  WHERE p.age = null
  RETURN p.name AS name
');

-- ==============================================================================
-- Test 8: OPTIONAL MATCH + SET on NULL entity → silently skipped
-- ==============================================================================
-- SET on a NULL entity is a valid no-op per Cypher spec
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})
  OPTIONAL MATCH (a)-[:WORKS_AT]->(c:Company) // -- label-absent: an OPTIONAL MATCH that finds nothing
  SET c.name = "Updated"
  RETURN a.name AS name
');

-- ==============================================================================
-- Test 9: Data integrity check — original nodes unchanged
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (p:Person)
  RETURN p.name AS name
  ORDER BY p.name
');

-- Cleanup
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;

-- A path MERGE of more rows than one write of created paths holds (10,000),
-- a key in eight repeating one far behind it: with
-- plexaridb.merge_path_batch on and off, on labels of their own, the rows
-- returned and the nodes and relationships left are the same, and the first
-- wrote its rows together.
SELECT (pdb_expand_cache_stats() ->> 'merge_path_batch_rows')::bigint AS w699_before \gset
SELECT count(*) AS returned, sum((r ->> 'k')::bigint) AS keys FROM pdb_cypher($q$
    UNWIND range(1, 12000) AS i WITH CASE WHEN i > 6000 AND i % 8 = 0 THEN i - 5001 ELSE i END AS k
    MERGE (a:W699BigAN {k: k})-[:W699BigN]->(b:W699BigBN {k: k}) RETURN a.k AS k$q$) r;
SELECT (pdb_expand_cache_stats() ->> 'merge_path_batch_rows')::bigint - :w699_before > 10000 AS written_together;
SET plexaridb.merge_path_batch = off;
SELECT count(*) AS returned, sum((r ->> 'k')::bigint) AS keys FROM pdb_cypher($q$
    UNWIND range(1, 12000) AS i WITH CASE WHEN i > 6000 AND i % 8 = 0 THEN i - 5001 ELSE i END AS k
    MERGE (a:W699BigAF {k: k})-[:W699BigF]->(b:W699BigBF {k: k}) RETURN a.k AS k$q$) r;
RESET plexaridb.merge_path_batch;
SELECT node_type, count(*), count(DISTINCT properties) AS distinct_keys FROM pdb_nodes
 WHERE node_type LIKE 'W699Big%' GROUP BY 1 ORDER BY 1;
SELECT edge_type, count(*) FROM pdb_edges WHERE edge_type LIKE 'W699Big%' GROUP BY 1 ORDER BY 1;
