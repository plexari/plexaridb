-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Write Query Tests
-- Tests CREATE, SET, DELETE, DETACH DELETE, REMOVE, MERGE via pdb_cypher()

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Clean slate
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Isolation: the four TypeCon1774* constraints this test creates, by name
-- (scoped to its labels).
DELETE FROM pdb_declared_constraints WHERE label LIKE 'TypeCon1774%';

-- ==============================================================================
-- CREATE: Single node
-- ==============================================================================
SELECT 'Test: CREATE single node' as test_description;

SELECT * FROM pdb_cypher('CREATE (n:Person {name: ''Alice'', age: 30})');

-- Verify the node was created
SELECT node_id, node_type, properties->>'name' as name
FROM pdb_nodes WHERE node_type = 'Person' ORDER BY node_id;

-- ==============================================================================
-- CREATE: Multiple nodes
-- ==============================================================================
SELECT 'Test: CREATE multiple nodes' as test_description;

SELECT * FROM pdb_cypher('CREATE (b:Person {name: ''Bob'', age: 25})');
SELECT * FROM pdb_cypher('CREATE (c:Person {name: ''Charlie'', age: 35})');

SELECT count(*) as person_count FROM pdb_nodes WHERE node_type = 'Person';

-- ==============================================================================
-- CREATE: Node with relationship
-- ==============================================================================
SELECT 'Test: CREATE node and relationship' as test_description;

SELECT * FROM pdb_cypher('CREATE (d:Company {name: ''Acme''})');

-- Verify we have 4 nodes total
SELECT count(*) as total_nodes FROM pdb_nodes;

-- ==============================================================================
-- CREATE: Relationship between existing nodes (MATCH + CREATE)
-- ==============================================================================
SELECT 'Test: MATCH + CREATE relationship' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) CREATE (a)-[r:KNOWS {since: 2020}]->(b)'
);

-- Verify edge was created
SELECT count(*) as knows_count FROM pdb_edges WHERE edge_type = 'KNOWS';

-- ==============================================================================
-- CREATE with RETURN
-- ==============================================================================
SELECT 'Test: CREATE with RETURN' as test_description;

SELECT * FROM pdb_cypher(
    'CREATE (n:Animal {name: ''Rex'', species: ''Dog''}) RETURN n.name AS name'
);

-- Verify the animal was created
SELECT node_type, properties->>'name' as name
FROM pdb_nodes WHERE node_type = 'Animal';

-- ==============================================================================
-- SET: Update a property
-- ==============================================================================
SELECT 'Test: SET property' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (n:Person {name: ''Alice''}) SET n.age = 31'
);

-- Verify the property was updated
SELECT properties->>'name' as name, properties->>'age' as age
FROM pdb_nodes WHERE node_type = 'Person' AND properties->>'name' = 'Alice';

-- ==============================================================================
-- SET: Add a new property
-- ==============================================================================
SELECT 'Test: SET new property' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (n:Person {name: ''Bob''}) SET n.email = ''bob@example.com'''
);

-- Verify new property was added
SELECT properties->>'name' as name, properties->>'email' as email
FROM pdb_nodes WHERE node_type = 'Person' AND properties->>'name' = 'Bob';

-- ==============================================================================
-- REMOVE: Remove a property
-- ==============================================================================
SELECT 'Test: REMOVE property' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (n:Person {name: ''Bob''}) REMOVE n.email'
);

-- Verify property was removed
SELECT properties->>'name' as name, properties->>'email' as email
FROM pdb_nodes WHERE node_type = 'Person' AND properties->>'name' = 'Bob';

-- ==============================================================================
-- DELETE: Delete a node
-- ==============================================================================
SELECT 'Test: DELETE node' as test_description;

-- First, count before
SELECT count(*) as before_count FROM pdb_nodes WHERE node_type = 'Animal';

SELECT * FROM pdb_cypher('MATCH (n:Animal) DELETE n');

-- Verify node was deleted
SELECT count(*) as after_count FROM pdb_nodes WHERE node_type = 'Animal';

-- ==============================================================================
-- DETACH DELETE: Delete node and its edges
-- ==============================================================================
SELECT 'Test: DETACH DELETE' as test_description;

-- Count before
SELECT count(*) as edges_before FROM pdb_edges;

-- Charlie has no edges, so create one first
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (c:Person {name: ''Charlie''}) CREATE (a)-[:KNOWS {since: 2019}]->(c)'
);

-- Now detach delete Charlie (removes Charlie and the KNOWS edge to Charlie)
SELECT * FROM pdb_cypher('MATCH (n:Person {name: ''Charlie''}) DETACH DELETE n');

-- Verify Charlie is gone
SELECT count(*) as charlie_count
FROM pdb_nodes WHERE properties->>'name' = 'Charlie';

-- Verify edges to Charlie are also gone
SELECT count(*) as edges_after FROM pdb_edges;

-- ==============================================================================
-- MERGE: Create if not exists
-- ==============================================================================
SELECT 'Test: MERGE creates new node' as test_description;

SELECT * FROM pdb_cypher('MERGE (n:City {name: ''London''})');

-- Verify the city was created
SELECT node_type, properties->>'name' as name
FROM pdb_nodes WHERE node_type = 'City';

-- ==============================================================================
-- MERGE: Find existing node (should not create duplicate)
-- ==============================================================================
SELECT 'Test: MERGE finds existing node' as test_description;

-- Count cities before
SELECT count(*) as cities_before FROM pdb_nodes WHERE node_type = 'City';

SELECT * FROM pdb_cypher('MERGE (n:City {name: ''London''})');

-- Should still be 1 city
SELECT count(*) as cities_after FROM pdb_nodes WHERE node_type = 'City';

-- ==============================================================================
-- MERGE: ON CREATE SET (new node gets properties)
-- ==============================================================================
SELECT 'Test: MERGE ON CREATE SET (new node)' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''Gadget''}) ON CREATE SET n.created = true, n.version = 1'
);

-- Verify ON CREATE SET properties were applied
SELECT properties->>'name' as name, properties->>'created' as created, properties->>'version' as version
FROM pdb_nodes WHERE node_type = 'Widget' AND properties->>'name' = 'Gadget';

-- ==============================================================================
-- MERGE: ON MATCH SET (existing node gets updated)
-- ==============================================================================
SELECT 'Test: MERGE ON MATCH SET (existing node)' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''Gadget''}) ON MATCH SET n.updated = true'
);

-- Verify ON MATCH SET was applied and ON CREATE SET properties still there
SELECT properties->>'name' as name, properties->>'created' as created,
       properties->>'updated' as updated, properties->>'version' as version
FROM pdb_nodes WHERE node_type = 'Widget' AND properties->>'name' = 'Gadget';

-- ==============================================================================
-- MERGE: Combined ON CREATE SET + ON MATCH SET (create path)
-- ==============================================================================
SELECT 'Test: MERGE ON CREATE + ON MATCH (create path)' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''NewWidget''}) ON CREATE SET n.path = ''created'' ON MATCH SET n.path = ''matched'''
);

-- Verify the create path was taken (node is new)
SELECT properties->>'name' as name, properties->>'path' as path
FROM pdb_nodes WHERE node_type = 'Widget' AND properties->>'name' = 'NewWidget';

-- ==============================================================================
-- MERGE: Combined ON CREATE SET + ON MATCH SET (match path)
-- ==============================================================================
SELECT 'Test: MERGE ON CREATE + ON MATCH (match path)' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''NewWidget''}) ON CREATE SET n.path = ''created'' ON MATCH SET n.path = ''matched'''
);

-- Verify the match path was taken (node already exists)
SELECT properties->>'name' as name, properties->>'path' as path
FROM pdb_nodes WHERE node_type = 'Widget' AND properties->>'name' = 'NewWidget';

-- ==============================================================================
-- MERGE: Relationship with ON CREATE SET
-- ==============================================================================
SELECT 'Test: MERGE relationship ON CREATE SET' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) MERGE (a)-[r:WORKS_WITH]->(b) ON CREATE SET r.since = 2026'
);

-- Verify edge was created with ON CREATE SET property
SELECT edge_type, properties->>'since' as since
FROM pdb_edges WHERE edge_type = 'WORKS_WITH';

-- ==============================================================================
-- MERGE: Relationship with ON MATCH SET
-- ==============================================================================
SELECT 'Test: MERGE relationship ON MATCH SET' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) MERGE (a)-[r:WORKS_WITH]->(b) ON MATCH SET r.team = ''engineering'''
);

-- Verify ON MATCH SET was applied (edge already exists)
SELECT edge_type, properties->>'since' as since, properties->>'team' as team
FROM pdb_edges WHERE edge_type = 'WORKS_WITH';

-- ==============================================================================
-- MERGE: Verify no side effects (ON CREATE SET not applied on match)
-- ==============================================================================
SELECT 'Test: MERGE no side effects' as test_description;

-- Count widgets before
SELECT count(*) as widgets_before FROM pdb_nodes WHERE node_type = 'Widget';

-- MERGE existing Gadget with ON CREATE SET only - should NOT add the property
SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''Gadget''}) ON CREATE SET n.should_not_exist = true'
);

-- Verify should_not_exist was NOT added (because node already existed)
SELECT properties->>'name' as name, properties->>'should_not_exist' as should_not_exist
FROM pdb_nodes WHERE node_type = 'Widget' AND properties->>'name' = 'Gadget';

-- Count should be unchanged
SELECT count(*) as widgets_after FROM pdb_nodes WHERE node_type = 'Widget';

-- ==============================================================================
-- MERGE: ON MATCH SET with multiple items
-- ==============================================================================
SELECT 'Test: MERGE ON MATCH SET multiple items' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''Gadget''}) ON MATCH SET n.x = 10, n.y = 20, n.label = ''point'''
);

-- Verify all three properties were set
SELECT properties->>'name' as name, properties->>'x' as x,
       properties->>'y' as y, properties->>'label' as label
FROM pdb_nodes WHERE node_type = 'Widget' AND properties->>'name' = 'Gadget';

-- ==============================================================================
-- MERGE: ON CREATE SET with RETURN
-- ==============================================================================
SELECT 'Test: MERGE ON CREATE SET with RETURN' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''ReturnTest''}) ON CREATE SET n.status = ''new'' RETURN n.name AS name, n.status AS status'
);

-- ==============================================================================
-- MERGE: ON MATCH SET with RETURN
-- ==============================================================================
SELECT 'Test: MERGE ON MATCH SET with RETURN' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Widget {name: ''ReturnTest''}) ON MATCH SET n.status = ''updated'' RETURN n.name AS name, n.status AS status'
);

-- Cleanup MERGE test artifacts
DELETE FROM pdb_edges WHERE edge_type = 'WORKS_WITH';
DELETE FROM pdb_nodes WHERE node_type = 'Widget';

-- ==============================================================================
-- Combined: MATCH + SET + RETURN
-- ==============================================================================
SELECT 'Test: MATCH + SET + RETURN' as test_description;

SELECT * FROM pdb_cypher(
    'MATCH (n:Person {name: ''Alice''}) SET n.status = ''active'' RETURN n.name AS name, n.status AS status'
);

-- ==============================================================================
-- Verify final state
-- ==============================================================================
SELECT 'Test: Final state verification' as test_description;

-- List all remaining nodes
SELECT node_id, node_type, properties->>'name' as name
FROM pdb_nodes ORDER BY node_id;

-- List all remaining edges
SELECT edge_id, from_node, to_node, edge_type
FROM pdb_edges ORDER BY edge_id;

-- ==============================================================================
-- Cypher dump/export functions
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (96001, 'DumpTest', '{"name": "A"}', ARRAY['DumpTest']);
SELECT length(pdb_dump_nodes_cypher('DumpTest')) > 0 AS dump_nodes_ok;
SELECT length(pdb_cypher_escape('hello ''world''')) > 0 AS cypher_escape_ok;
DELETE FROM pdb_nodes WHERE node_type = 'DumpTest';

-- ==============================================================================
-- A range predicate on _id finds nodes inserted together by SQL
INSERT INTO pdb_nodes(node_id, node_type, node_labels, properties) VALUES
    (46701, 'Write467', ARRAY['Write467'], '{"v": 1}'),
    (46702, 'Write467', ARRAY['Write467'], '{"v": 2}');
SELECT count(*) AS by_id FROM pdb_cypher('MATCH (n) WHERE n._id >= 46701 AND n._id <= 46702 RETURN n');
DELETE FROM pdb_nodes WHERE node_type = 'Write467';

-- ==============================================================================
-- FINISH clause (Cypher 25 / GQL): execute side effects, return no result rows
-- ==============================================================================

-- FINISH with CREATE: node is created, no result rows returned
SELECT pdb_cypher('CREATE (n:FinishTest1757 {name: ''alice''}) FINISH') AS finish_create;

-- Verify the node exists
SELECT pdb_cypher('MATCH (n:FinishTest1757) RETURN n.name AS name') AS finish_verify_create;

-- FINISH with SET: property is updated, no result rows returned
SELECT pdb_cypher('MATCH (n:FinishTest1757) SET n.age = 30 FINISH') AS finish_set;

-- Verify SET worked
SELECT pdb_cypher('MATCH (n:FinishTest1757) RETURN n.name AS name, n.age AS age') AS finish_verify_set;

-- FINISH with CREATE relationship
SELECT pdb_cypher('CREATE (a:FinishTest1757 {name: ''bob''}), (a)-[:KNOWS]->(b:FinishTest1757 {name: ''carol''}) FINISH') AS finish_create_rel;

-- Verify relationships exist
SELECT pdb_cypher('MATCH (n:FinishTest1757) RETURN count(*) AS cnt') AS finish_node_count;

-- FINISH with DELETE
SELECT pdb_cypher('MATCH (n:FinishTest1757) DETACH DELETE n FINISH') AS finish_delete;

-- Verify all cleaned up
SELECT pdb_cypher('MATCH (n:FinishTest1757) RETURN count(*) AS cnt') AS finish_verify_delete;

-- ==============================================================================
-- TERMINATE TRANSACTIONS: by the transactionId SHOW TRANSACTIONS prints (a
-- client backend's process id), written as a string or an integer or held
-- by a parameter; Neo4j's answer per id.  Any other id is refused by name,
-- and a process that is no client backend is not found, nor signalled.
-- ==============================================================================
-- TERMINATE TRANSACTIONS with a non-existent PID
SELECT pdb_cypher('TERMINATE TRANSACTIONS 999999') AS terminate_single;

-- TERMINATE TRANSACTIONS with several, as strings and integers
SELECT pdb_cypher('TERMINATE TRANSACTIONS 999997, ''999998'', 999999') AS terminate_multiple;

-- TERMINATE TRANSACTION (singular form)
SELECT pdb_cypher('TERMINATE TRANSACTION 999996') AS terminate_singular;

-- a parameter: one id, or a list of them
SELECT pdb_cypher('TERMINATE TRANSACTIONS $id', '{"id": "999995"}') AS terminate_param;
SELECT pdb_cypher('TERMINATE TRANSACTIONS $ids', '{"ids": ["999994", 999993]}') AS terminate_param_list;
SELECT pdb_cypher('TERMINATE TRANSACTIONS $ids', '{"ids": []}') AS terminate_param_empty;

-- refused: an id that is no process id, before anything is signalled
SELECT pdb_cypher('TERMINATE TRANSACTIONS ''neo4j-transaction-1''');
SELECT pdb_cypher('TERMINATE TRANSACTIONS 0');
SELECT pdb_cypher('TERMINATE TRANSACTIONS ''99999999999''');
SELECT pdb_cypher('TERMINATE TRANSACTIONS $ids', '{"ids": ["999992", "x"]}');
SELECT pdb_cypher('TERMINATE TRANSACTIONS $ids', '{"ids": [[999991]]}');
SELECT pdb_cypher('TERMINATE TRANSACTIONS $ids', '{"ids": null}');

-- the checkpointer is no transaction: not found, and still running
SELECT (r::jsonb)->0->>'message' AS checkpointer_answer
  FROM pg_stat_activity a,
       LATERAL pdb_cypher(format('TERMINATE TRANSACTIONS %L', a.pid::text)) r
 WHERE a.backend_type = 'checkpointer';
SELECT count(*) AS checkpointer_running
  FROM pg_stat_activity WHERE backend_type = 'checkpointer';

-- Verify SHOW TRANSACTIONS still works (consistency check)
SELECT jsonb_array_length(pdb_cypher('SHOW TRANSACTIONS')::jsonb) > 0 AS has_transactions;

-- ==============================================================================
-- Dynamic Property Access in SET: SET n[key] = value
-- ==============================================================================

-- SET with string literal key
SELECT 'Dynamic SET: string literal key' AS test_description;
SELECT pdb_cypher('CREATE (n:DynPropTest1771a {name: ''alice''}) WITH n SET n[''age''] = 25 RETURN n.name AS name, n.age AS age');

-- SET with variable key
SELECT 'Dynamic SET: variable key' AS test_description;
SELECT pdb_cypher('CREATE (n:DynPropTest1771b {name: ''bob''}) WITH n, ''score'' AS key SET n[key] = 99 RETURN n.name AS name, n.score AS score');

-- SET with expression key (string concatenation)
SELECT 'Dynamic SET: expression key' AS test_description;
SELECT pdb_cypher('CREATE (n:DynPropTest1771c {name: ''carol''}) WITH n, ''total'' AS suffix SET n[''score_'' + suffix] = 100 RETURN n.score_total AS total');

-- SET with UNWIND for multiple dynamic keys
SELECT 'Dynamic SET: UNWIND dynamic keys' AS test_description;
SELECT pdb_cypher('CREATE (n:DynPropTest1771d {name: ''dave''}) WITH n UNWIND [''x'', ''y''] AS key SET n[key] = 1 RETURN n.x AS x, n.y AS y');

-- ==============================================================================
-- Property Type Constraints: REQUIRE prop IS :: TYPE
-- ==============================================================================

-- Create type constraints for different types
SELECT 'Type constraint: INTEGER' AS test_description;
SELECT pdb_cypher('CREATE CONSTRAINT typecon1774_age FOR (n:TypeCon1774) REQUIRE n.age IS :: INTEGER');

SELECT 'Type constraint: STRING' AS test_description;
SELECT pdb_cypher('CREATE CONSTRAINT typecon1774s_name FOR (n:TypeCon1774s) REQUIRE n.name IS :: STRING');

SELECT 'Type constraint: BOOLEAN' AS test_description;
SELECT pdb_cypher('CREATE CONSTRAINT typecon1774b_active FOR (n:TypeCon1774b) REQUIRE n.active IS :: BOOLEAN');

SELECT 'Type constraint: FLOAT' AS test_description;
SELECT pdb_cypher('CREATE CONSTRAINT typecon1774f_score FOR (n:TypeCon1774f) REQUIRE n.score IS :: FLOAT');

-- Valid CREATE (should succeed)
SELECT 'Valid CREATE with INTEGER constraint' AS test_description;
SELECT pdb_cypher('CREATE (n:TypeCon1774 {name: ''Alice'', age: 30})');

-- Invalid CREATE (should fail — age is STRING not INTEGER)
SELECT 'Invalid CREATE: age is STRING not INTEGER' AS test_description;
SELECT pdb_cypher('CREATE (n:TypeCon1774 {name: ''Bob'', age: ''thirty''})');

-- Valid SET (should succeed)
SELECT 'Valid SET with INTEGER constraint' AS test_description;
SELECT pdb_cypher('MATCH (n:TypeCon1774 {name: ''Alice''}) SET n.age = 25 RETURN n.age AS age');

-- Invalid SET (should fail — age is STRING)
SELECT 'Invalid SET: age is STRING not INTEGER' AS test_description;
SELECT pdb_cypher('MATCH (n:TypeCon1774 {name: ''Alice''}) SET n.age = ''old'' RETURN n.name AS name');

-- DROP CONSTRAINT removes enforcement
SELECT 'DROP CONSTRAINT' AS test_description;
SELECT pdb_cypher('DROP CONSTRAINT typecon1774_age');

-- After drop, string age should work
SELECT 'After DROP: string age succeeds' AS test_description;
SELECT pdb_cypher('MATCH (n:TypeCon1774 {name: ''Alice''}) SET n.age = ''old'' RETURN n.age AS age');

-- Cleanup type constraint test data
DELETE FROM pdb_nodes WHERE node_type IN ('TypeCon1774', 'TypeCon1774s', 'TypeCon1774b', 'TypeCon1774f');
DELETE FROM pdb_declared_constraints WHERE label LIKE 'TypeCon1774%';

-- ==============================================================================
-- A CREATE after a chain of MATCH hops reads the properties of the nodes
-- in the middle of the chain.  The planner skips fetching an Expand's
-- destination properties when nothing above it reads them
-- (optimize_skip_dst_props); the property expressions of a CREATE, MERGE,
-- DELETE or REMOVE count as reads, so in
--   MATCH (a)-[]->(b)-[]->(c)-[]->(d)-[]->(e)
--   CREATE (s:Snap {bn: b.name, cn: c.name, dn: d.name})
-- the new node holds b, c and d's names, not nulls.
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes WHERE node_type IN ('DstProp', 'DstSnap');
SELECT 'Test: CREATE props expr keeps inner Expand dst props' AS test_description;
SELECT pdb_cypher($q$
  CREATE (a:DstProp {name: 'a'})-[:R]->(b:DstProp {name: 'b'})-[:R]->(c:DstProp {name: 'c'})-[:R]->(d:DstProp {name: 'd'})-[:R]->(e:DstProp {name: 'e'})
$q$);
SELECT pdb_cypher($q$
  MATCH (a:DstProp {name: 'a'})-[]->(b)-[]->(c)-[]->(d)-[]->(e:DstProp {name: 'e'})
  CREATE (s:DstSnap {bn: b.name, cn: c.name, dn: d.name})
  RETURN s.bn AS bn, s.cn AS cn, s.dn AS dn
$q$);

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes WHERE node_type IN ('DstProp', 'DstSnap');

-- ==============================================================================
-- LIMIT bounds the rows a query returns, never its side effects: a write
-- followed by LIMIT 0, or by WITH ... LIMIT 0, runs and returns no row, and
-- so does one followed by a WHERE the planner knows is false.  A part that
-- only reads is still not run: its division by zero never happens.
-- ==============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W393R', 'W393S');
DELETE FROM pdb_nodes WHERE node_type IN ('W393', 'W393X');
RESET client_min_messages;
CREATE TABLE w393_cases (n int, name text, q text, check_sql text);
INSERT INTO w393_cases VALUES
    (1, 'DELETE', 'MATCH (c:W393 {i: 1}) DELETE c RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 0 FROM pdb_nodes WHERE node_type = 'W393' AND properties->>'i' = '1'$$),
    (2, 'DETACH DELETE', 'MATCH (c:W393 {i: 2}) DETACH DELETE c RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 0 FROM pdb_nodes WHERE node_type = 'W393' AND properties->>'i' = '2'$$),
    (3, 'relationship DELETE', 'MATCH (:W393)-[r:W393R]->() DELETE r RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 0 FROM pdb_edges WHERE edge_type = 'W393R'$$),
    (4, 'SET a property', 'MATCH (c:W393 {i: 3}) SET c.z = 9 RETURN 42 AS x LIMIT 0',
        $$SELECT properties->>'z' = '9' FROM pdb_nodes WHERE node_type = 'W393' AND properties->>'i' = '3'$$),
    (5, 'SET a label', 'MATCH (c:W393 {i: 3}) SET c:W393L RETURN 42 AS x LIMIT 0',
        $$SELECT node_labels @> ARRAY['W393L'] FROM pdb_nodes WHERE node_type = 'W393' AND properties->>'i' = '3'$$),
    (6, 'REMOVE a property', 'MATCH (c:W393 {i: 4}) REMOVE c.k RETURN 42 AS x LIMIT 0',
        $$SELECT NOT (properties ? 'k') FROM pdb_nodes WHERE node_type = 'W393' AND properties->>'i' = '4'$$),
    (7, 'CREATE', 'CREATE (:W393X {i: 7}) RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '7'$$),
    (8, 'MERGE', 'MERGE (:W393X {i: 8}) RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '8'$$),
    (9, 'FOREACH', 'FOREACH (i IN [9] | CREATE (:W393X {i: i})) RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '9'$$),
    (10, 'SET under WITH ... LIMIT 0', 'MATCH (c:W393 {i: 5}) SET c.z = 10 WITH 42 AS x LIMIT 0 RETURN x',
        $$SELECT properties->>'z' = '10' FROM pdb_nodes WHERE node_type = 'W393' AND properties->>'i' = '5'$$),
    (11, 'CREATE under WITH ... LIMIT 0', 'CREATE (n:W393X {i: 11}) WITH n LIMIT 0 RETURN n',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '11'$$),
    (12, 'CREATE in a CALL subquery', 'CALL { CREATE (:W393X {i: 12}) } RETURN 42 AS x LIMIT 0',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '12'$$),
    (13, 'CREATE, then WITH ... WHERE false', 'CREATE (n:W393X {i: 13}) WITH n WHERE false RETURN n',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '13'$$),
    (14, 'CREATE, then MATCH ... WHERE false', 'CREATE (n:W393X {i: 14}) WITH n MATCH (m:W393) WHERE false RETURN m',
        $$SELECT count(*) = 1 FROM pdb_nodes WHERE node_type = 'W393X' AND properties->>'i' = '14'$$);
SELECT count(*) AS seeded FROM pdb_cypher('UNWIND range(1, 6) AS i CREATE (:W393 {i: i, k: i})');
SELECT count(*) AS seeded_rels FROM pdb_cypher('MATCH (a:W393 {i: 5}), (b:W393 {i: 6}) CREATE (a)-[:W393R]->(b)');
CREATE FUNCTION w393_run(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    SELECT count(*) INTO n FROM pdb_cypher(q);
    RETURN 'rows ' || n;
EXCEPTION WHEN OTHERS THEN
    RETURN SQLERRM;
END $$;
CREATE FUNCTION w393_check(c text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE r boolean;
BEGIN
    EXECUTE c INTO r;
    RETURN r;
END $$;
SELECT c.n, c.name, w393_run(c.q) AS returned, w393_check(c.check_sql) AS written
  FROM w393_cases c ORDER BY c.n;
-- A part that only reads is not run under LIMIT 0 or a false WHERE.
SELECT w393_run('UNWIND [1] AS x RETURN 1 / (x - 1) AS y LIMIT 0') AS read_only_limit_0,
       w393_run('UNWIND [1] AS x WITH 1 / (x - 1) AS y WHERE false RETURN y') AS read_only_where_false;
-- What a LIMIT above a write returns: no row, each write done.
SELECT w393_run('MATCH (c:W393) SET c.done = true RETURN c.i AS i LIMIT 0') AS returned;
SELECT count(*) AS all_written FROM pdb_nodes WHERE node_type = 'W393' AND properties ? 'done';
DROP FUNCTION w393_run(text);
DROP FUNCTION w393_check(text);
DROP TABLE w393_cases;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W393R', 'W393S');
DELETE FROM pdb_nodes WHERE node_type IN ('W393', 'W393X');
RESET client_min_messages;

-- ==============================================================================
-- Nothing above a write moves below it: a WHERE, an ORDER BY, a DISTINCT or a
-- count after a SET, a FOREACH or a CALL body reads what was written, and a
-- predicate after a write never narrows the rows the write runs on.  Each
-- answer beside the one the statement must give.
-- ==============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W396S', 'W396T');
DELETE FROM pdb_nodes WHERE node_type IN ('W396P', 'W396Q', 'W396Y');
RESET client_min_messages;
SELECT count(*) AS seeded FROM pdb_cypher('UNWIND range(1, 4) AS i CREATE (:W396P {i: i})');
CREATE TABLE w396_reads (n int, name text, q text, want text);
INSERT INTO w396_reads VALUES
    (1, 'SET, WITH ... WHERE', 'MATCH (b:W396P {i: 1}) SET b.wh = 1 WITH b WHERE b.wh = 1 RETURN count(b) AS n', '{"n": 1}'),
    (2, 'FOREACH, WITH ... WHERE', 'MATCH (b:W396P {i: 2}) FOREACH (x IN [1] | SET b.wh = 1) WITH b WHERE b.wh = 1 RETURN count(b) AS n', '{"n": 1}'),
    (3, 'CALL, WITH ... WHERE', 'MATCH (b:W396P {i: 3}) CALL { WITH b SET b.wh = 1 } WITH b WHERE b.wh = 1 RETURN count(b) AS n', '{"n": 1}'),
    (4, 'SET, a later MATCH ... WHERE', 'MATCH (b:W396P {i: 1}) SET b.lw = 1 WITH b MATCH (c:W396P) WHERE c.lw = 1 RETURN count(c) AS n', '{"n": 1}'),
    (5, 'SET, MATCH the same node ... WHERE', 'MATCH (b:W396P {i: 1}) SET b.lw2 = 1 WITH b MATCH (b) WHERE b.lw2 = 1 RETURN count(b) AS n', '{"n": 1}'),
    (6, 'SET, ORDER BY the written value', 'MATCH (b:W396P) SET b.o2 = 10 - b.i WITH b ORDER BY b.o2 RETURN collect(b.i) AS l', '{"l": [4, 3, 2, 1]}'),
    (7, 'FOREACH, ORDER BY the written value', 'MATCH (b:W396P) FOREACH (x IN [1] | SET b.o3 = 10 - b.i) WITH b ORDER BY b.o3 RETURN collect(b.i) AS l', '{"l": [4, 3, 2, 1]}'),
    (8, 'CALL, ORDER BY the written value', 'MATCH (b:W396P) CALL { WITH b SET b.o4 = 10 - b.i } WITH b ORDER BY b.o4 RETURN collect(b.i) AS l', '{"l": [4, 3, 2, 1]}'),
    (9, 'SET, RETURN ... ORDER BY ... LIMIT', 'MATCH (b:W396P) SET b.o5 = 10 - b.i RETURN b.i AS i ORDER BY b.o5 LIMIT 1', '{"i": 4}'),
    (10, 'SET, RETURN DISTINCT the written value', 'MATCH (b:W396P) SET b.d = 7 RETURN DISTINCT b.d AS d', '{"d": 7}'),
    (11, 'SET, a count over a filtered WITH', 'MATCH (b:W396P) SET b.ct = b.i % 2 WITH b WHERE b.ct = 1 RETURN count(*) AS n', '{"n": 2}');
SELECT r.n, r.name, (SELECT string_agg(x::text, ', ') FROM pdb_cypher(r.q) x) = r.want AS right_answer
  FROM w396_reads r ORDER BY r.n;
DROP TABLE w396_reads;
-- A predicate after a write narrows the rows returned, not the rows written.
SELECT * FROM pdb_cypher('MATCH (n:W396P) SET n.every = 1 WITH n WHERE n.i = 2 RETURN count(n) AS n');
SELECT count(*) AS written_every_node FROM pdb_nodes WHERE node_type = 'W396P' AND properties ? 'every';
-- A write between a walk and DISTINCT runs once a path, not once a distinct
-- end: three paths from node 1 reach two ends.
SELECT count(*) AS seeded_walk FROM pdb_cypher('CREATE (a:W396Q {i: 1})-[:W396S]->(b:W396Q {i: 2})-[:W396S]->(c:W396Q {i: 3}), (a)-[:W396S]->(c)');
SELECT * FROM pdb_cypher('MATCH (a:W396Q {i: 1})-[:W396S*1..2]->(b) CREATE (b)-[:W396T]->(:W396Y) RETURN DISTINCT b.i AS i ORDER BY i');
SELECT count(*) AS created_once_a_path FROM pdb_nodes WHERE node_type = 'W396Y';
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('W396S', 'W396T');
DELETE FROM pdb_nodes WHERE node_type IN ('W396P', 'W396Q', 'W396Y');
RESET client_min_messages;

-- ==============================================================================
-- A write is seen by every later read of what it wrote: a SET over one entity
-- in several rows reads what the earlier rows left (no update lost), and an
-- entity held in a path, a list or a map, written by a procedure CALL, or
-- written by a CALL body that did not import it, reads the write.  Each
-- answer beside the one the statement must give.
-- ==============================================================================
SELECT count(*) AS seeded FROM pdb_cypher('CREATE (a:W406 {i: 1})-[:W406R {k: 1}]->(b:W406 {i: 2}), (a)-[:W406R {k: 2}]->(b), (:W406 {i: 3})');
CREATE TABLE w406_reads (n int, name text, q text, want text);
INSERT INTO w406_reads VALUES
    (1, 'UNWIND rows SET one node', 'UNWIND [1, 2, 3] AS x MATCH (a:W406 {i: 1}) SET a.cnt = coalesce(a.cnt, 0) + x WITH DISTINCT a RETURN a.cnt AS c', '{"c": 6}'),
    (2, 'UNWIND rows SET +=', 'UNWIND [1, 2, 3] AS x MATCH (a:W406 {i: 1}) SET a += {c2: coalesce(a.c2, 0) + x} WITH DISTINCT a RETURN a.c2 AS c', '{"c": 6}'),
    (3, 'two relationships to one node', 'MATCH (:W406 {i: 1})-[r:W406R]->(b) SET b.hits = coalesce(b.hits, 0) + 1 WITH DISTINCT b RETURN b.hits AS h', '{"h": 2}'),
    (4, 'MERGE ON MATCH over rows', 'UNWIND [1, 2] AS x MERGE (m:W406 {i: 3}) ON MATCH SET m.mc = coalesce(m.mc, 0) + x WITH DISTINCT m RETURN m.mc AS c', '{"c": 3}'),
    (5, 'FOREACH accumulation', 'MATCH (b:W406 {i: 3}) FOREACH (x IN [1, 2, 3] | SET b.f = coalesce(b.f, 0) + x) RETURN b.f AS f', '{"f": 6}'),
    (6, 'a node in a path', 'MATCH p = (a:W406 {i: 1})-[:W406R {k: 1}]->() SET a.x = 1 RETURN nodes(p)[0].x AS x', '{"x": 1}'),
    (7, 'a relationship in a path', 'MATCH p = (:W406 {i: 1})-[r:W406R {k: 1}]->() SET r.w = 4 RETURN relationships(p)[0].w AS w', '{"w": 4}'),
    (8, 'a node in a collected list', 'MATCH (a:W406 {i: 1}) WITH collect(a) AS l UNWIND l AS a2 SET a2.y = 2 RETURN l[0].y AS y', '{"y": 2}'),
    (9, 'a node in a map', 'MATCH (a:W406 {i: 1}) WITH a, {n: a} AS m SET a.z = 3 RETURN m.n.z AS z', '{"z": 3}'),
    (10, 'REMOVE seen through a list', 'MATCH (a:W406 {i: 1}) WITH a, [a] AS l REMOVE a.z RETURN l[0].z AS z', '{"z": null}'),
    (11, 'a label seen through a path', 'MATCH p = (a:W406 {i: 3}) SET a:W406L RETURN labels(nodes(p)[0]) AS l', '{"l": ["W406", "W406L"]}'),
    (12, 'a procedure CALL', 'MATCH (b:W406 {i: 2}) CALL apoc.create.setProperty(b, ''ap'', 5) YIELD node RETURN b.ap AS b, node.ap AS n', '{"b": 5, "n": 5}'),
    (13, 'a procedure CALL after a SET', 'MATCH (b:W406 {i: 2}) SET b.px = 1 WITH b CALL apoc.create.setProperty(b, ''px'', 2) YIELD node RETURN b.px AS p', '{"p": 2}'),
    (14, 'a procedure writes a node no row holds', 'MATCH (a:W406 {i: 1}) SET a.pn = 1 WITH count(*) AS c MATCH (z:W406 {i: 1}) CALL apoc.create.setProperty(z, ''pn'', 2) YIELD node WITH count(*) AS c2 MATCH (a2:W406 {i: 1}) RETURN a2.pn AS p', '{"p": 2}'),
    (15, 'a CALL body that does not import', 'MATCH (b:W406 {i: 2}) CALL { MATCH (c:W406 {i: 2}) SET c.ni = 1 } RETURN b.ni AS n', '{"n": 1}'),
    (16, 'a CALL body in transactions', 'MATCH (b:W406 {i: 2}) CALL { MATCH (c:W406 {i: 2}) SET c.t = coalesce(c.t, 0) + 1 } IN TRANSACTIONS OF 1 ROWS RETURN b.t AS t', '{"t": 1}');
SELECT r.n, r.name, a.answer, a.answer = r.want AS right_answer
  FROM w406_reads r,
       LATERAL (SELECT string_agg(x::text, ', ') AS answer FROM pdb_cypher(r.q) x) a
  ORDER BY r.n;
DROP TABLE w406_reads;
-- What the statements stored: every row's update kept.
SELECT * FROM pdb_cypher('MATCH (n:W406) RETURN n.i AS i, n.cnt AS cnt, n.c2 AS c2, n.hits AS hits, n.mc AS mc, n.f AS f ORDER BY i');
-- A batch rolled back leaves nothing it wrote visible to the rows after it.
SELECT * FROM pdb_cypher('MATCH (n:W406 {i: 3}) WITH collect(n) AS l CALL { MATCH (m:W406 {i: 3}) SET m.rb = 5 WITH m SET m.v = 10 / (m.i - 3) } IN TRANSACTIONS ON ERROR CONTINUE RETURN l[0].rb AS rb');
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'W406R';
DELETE FROM pdb_nodes WHERE node_type = 'W406';
RESET client_min_messages;

-- ==============================================================================
-- Per-row writes keep no statement's answer past its row
--
-- A write that runs one SQL statement a row reads that statement's answer
-- and frees it.  Kept, each answer would live until the Cypher statement
-- ends, at least 8 kB a row, so memory would grow with the rows.  Each
-- shape below writes 400 rows, then counts the answers still alive in the
-- same statement (pg_backend_memory_contexts, read through a scan of
-- marker nodes numbered 0 to 1,000: the marker that matches is the count).
-- A handful belong to the statement itself; one kept a row is hundreds.
--
-- Label prefix W459M is reserved for this section.
-- ==============================================================================
SELECT count(*) FROM pdb_cypher('UNWIND range(0, 1000) AS k CREATE (:W459MK {k: k})');
SELECT count(*) FROM pdb_cypher('UNWIND range(1, 400) AS i CREATE (:W459M:W459M_K {i: i})');
SELECT count(*) FROM pdb_cypher('MATCH (a:W459M) CREATE (a)-[:W459M_B {i: a.i}]->(a)');
-- The rows a write produced, and whether its answers were freed.
CREATE FUNCTION pg_temp.w459m_kept(q text, OUT n bigint, OUT freed boolean)
LANGUAGE plpgsql AS $$
DECLARE
    r jsonb;
BEGIN
    SELECT x::jsonb INTO r FROM pdb_cypher(q || $p$ WITH count(*) AS n
        MATCH (z:W459MK)
        WHERE z.k IN pdb_sql("SELECT count(*) FROM pg_backend_memory_contexts WHERE name = 'SPI TupTable'")
        RETURN n, z.k AS kept$p$) x;
    n := (r->>'n')::bigint;
    freed := (r->>'kept')::int < 10;
END $$;

SELECT v.shape, k.n, k.freed FROM (VALUES
    (1, 'CREATE of a relationship, one statement', 'MATCH (a:W459M) CREATE (a)-[:W459M_X]->(a)'),
    (2, 'SET merging a map into a node', 'MATCH (a:W459M) SET a += {q: a.i}'),
    (3, 'SET merging a map into a relationship', 'MATCH ()-[e:W459M_B]->() SET e += {q: e.i}'),
    (4, 'SET replacing a node''s map', 'MATCH (a:W459M) SET a = {i: a.i, r: 1}'),
    (5, 'SET of a node''s property', 'MATCH (a:W459M) SET a.p = a.i + 1'),
    (6, 'SET of a relationship''s property', 'MATCH ()-[e:W459M_B]->() SET e.p = e.i + 1'),
    (7, 'SET of a label', 'MATCH (a:W459M) SET a:W459M_L'),
    (8, 'REMOVE of a label', 'MATCH (a:W459M) REMOVE a:W459M_K'),
    (9, 'REMOVE of a property', 'MATCH (a:W459M) REMOVE a.r'),
    (10, 'MERGE of a relationship, created, ON CREATE SET', 'MATCH (a:W459M) MERGE (a)-[e:W459M_M]->(a) ON CREATE SET e.c = 1'),
    (11, 'MERGE of a relationship, matched', 'MATCH (a:W459M) MERGE (a)-[:W459M_M]->(a)'),
    (12, 'CREATE of a node', 'UNWIND range(1, 400) AS i CREATE (:W459M_C {i: i})'),
    (13, 'MERGE of a node, created', 'UNWIND range(1, 400) AS i MERGE (:W459M_N {i: i})'),
    (14, 'MERGE of a node, created, ON CREATE SET', 'UNWIND range(401, 800) AS i MERGE (n:W459M_N {i: i}) ON CREATE SET n.c = 1, n:W459M_O'),
    (15, 'MERGE of a node, matched, ON MATCH SET', 'UNWIND range(1, 400) AS i MERGE (n:W459M {i: i}) ON MATCH SET n.m = 1'),
    (16, 'DELETE of a relationship', 'MATCH ()-[e:W459M_X]->() DELETE e'),
    (17, 'DETACH DELETE of a node without relationships', 'MATCH (a:W459M_C) DETACH DELETE a')
) v(n, shape, q), LATERAL pg_temp.w459m_kept(v.q) k ORDER BY v.n;
-- one statement a row: the relationship CREATE's other path
SET plexaridb.create_edge_batch = off;
SELECT * FROM pg_temp.w459m_kept('MATCH (a:W459M) CREATE (a)-[:W459M_P {i: a.i}]->(a)');
RESET plexaridb.create_edge_batch;

-- What the shapes wrote
SELECT * FROM pdb_cypher('MATCH (a:W459M) RETURN count(a) AS nodes, count(a.p) AS p, count(a.q) AS q, count(a.r) AS r, count(a.m) AS m, sum(CASE WHEN a:W459M_L THEN 1 ELSE 0 END) AS labelled, sum(CASE WHEN a:W459M_K THEN 1 ELSE 0 END) AS still_k');
SELECT * FROM pdb_cypher('MATCH ()-[e]->() WHERE type(e) STARTS WITH ''W459M'' RETURN type(e) AS t, count(*) AS n, count(e.p) AS p, count(e.q) AS q, count(e.c) AS c ORDER BY t');
SELECT * FROM pdb_cypher('MATCH (n) WHERE n:W459M_C OR n:W459M_N RETURN labels(n)[0] AS l, count(*) AS n, count(n.c) AS c, sum(CASE WHEN n:W459M_O THEN 1 ELSE 0 END) AS o ORDER BY l');

-- A node CREATE or MERGE draws its id without reading the node table.  A
-- guard that scanned the table on each insert (for example a NOT EXISTS in a
-- kept plan, planned as a sequential scan while the table was small) would
-- make a load into a new graph take time in the square of its rows.  Thirty
-- nodes, each its own statement, then thirty in one batch: no node table
-- scan either way.
SET plexaridb.create_node_batch = off;
SELECT pdb_tam_node_scans() AS w489c_s0 \gset
DO $$
DECLARE i int;
BEGIN
  FOR i IN 1..30 LOOP
    PERFORM * FROM pdb_cypher(format('CREATE (n:W489C {i: %s}) RETURN n.i AS i', i));
  END LOOP;
END $$;
RESET plexaridb.create_node_batch;
SELECT count(*) AS w489c_batch FROM pdb_cypher('UNWIND range(31, 60) AS i CREATE (n:W489C {i: i}) RETURN n.i AS i');
SELECT pdb_tam_node_scans() - :w489c_s0 AS w489c_node_scans;
SELECT * FROM pdb_cypher('MATCH (n:W489C) RETURN count(n) AS nodes, count(DISTINCT n.i) AS distinct_i, count(DISTINCT id(n)) AS ids');

-- properties_set for SET e.k = v, as Neo4j counts it: one for each row
-- that writes a value, even an unchanged one or a node another row wrote;
-- one for a null only when it removes the key (set before the statement or
-- by an earlier row); nothing for a null entity.  REMOVE counts the same
-- way.  The neo4j column is Neo4j 5.26's answer to each statement, run
-- against the same graph.  Each statement starts from that graph, and runs
-- with the defaults and with each write path's switch off.
CREATE FUNCTION pg_temp.w545_count(q text) RETURNS int LANGUAGE plpgsql AS $$
BEGIN
  PERFORM * FROM pdb_cypher('MATCH (n:W545) DETACH DELETE n');
  PERFORM * FROM pdb_cypher('CREATE (a:W545 {k: 82, m: 5}), (b:W545 {k: 83}), (a)-[:W545R {m: 5}]->(b)');
  RETURN coalesce((SELECT (r ->> 'properties_set')::int FROM pdb_cypher(q) r
                    WHERE r ? '_mutation_stats'), 0);
END $$;
CREATE TEMP TABLE w545_cases (n int, neo4j int, q text);
INSERT INTO w545_cases VALUES
  (1, 2, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 82}) SET p.m = 2'),
  (2, 2, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 82}) SET p.m = x'),
  (3, 4, 'UNWIND [1, 2] AS x MATCH (p:W545) WHERE p.k IN [82, 83] SET p.w = 1'),
  (4, 3, 'UNWIND [{k: 90}, {k: 90}] AS r MERGE (p:W545 {k: r.k}) SET p.m = 1'),
  (5, 1, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 82}) SET p.m = null'),
  (6, 1, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 82}) SET p.m = CASE WHEN x > 0 THEN null END'),
  (7, 0, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 83}) SET p.z = null'),
  (8, 0, 'UNWIND [1, 1] AS x OPTIONAL MATCH (p:W545 {k: 99}) SET p.m = 1'),
  (9, 2, 'UNWIND [1, 2] AS x MATCH (p:W545 {k: 82}) SET p.m = CASE WHEN x = 1 THEN null ELSE 3 END'),
  (10, 2, 'UNWIND [1, 2] AS x MATCH (p:W545 {k: 83}) SET p.m = CASE WHEN x = 1 THEN 3 ELSE null END'),
  (11, 2, 'UNWIND [1, 1] AS x MATCH ()-[e:W545R]->() SET e.m = 2'),
  (12, 1, 'UNWIND [1, 1] AS x MATCH ()-[e:W545R]->() SET e.m = null'),
  (13, 0, 'UNWIND [1, 1] AS x MATCH ()-[e:W545R]->() SET e.z = null'),
  (14, 1, 'UNWIND [1, 1] AS x MATCH ()-[e:W545R]->() SET e.m = CASE WHEN x > 0 THEN null END'),
  (15, 1, 'MATCH (p:W545 {k: 83}) SET p.a = 1, p.z = null'),
  (16, 0, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 83}) REMOVE p.z'),
  (17, 1, 'UNWIND [1, 1] AS x MATCH (p:W545 {k: 82}) REMOVE p.m'),
  (18, 1, 'MATCH (p:W545 {k: 83}) SET p += {z: null, a: 1}'),
  (19, 1, 'UNWIND [82, 82] AS k MERGE (p:W545 {k: k}) SET p.m = null'),
  (20, 2, 'UNWIND [{k: 82, v: null}, {k: 82, v: 4}] AS r MERGE (p:W545 {k: r.k}) SET p.m = r.v'),
  (21, 0, 'UNWIND [{k: 83, v: null}, {k: 83, v: null}] AS r MERGE (p:W545 {k: r.k}) SET p.m = r.v'),
  (22, 1, 'UNWIND [91, 91] AS k MERGE (p:W545 {k: k}) SET p.m = null'),
  (23, 1, 'MERGE (p:W545 {k: 92}) SET p.m = null'),
  (24, 2, 'MERGE (p:W545 {k: 92}) SET p.m = 1'),
  (25, 2, 'UNWIND [93, 94] AS k MERGE (p:W545 {k: k}) SET p.m = null'),
  (26, 5, 'UNWIND [93, 94, 82] AS k MERGE (p:W545 {k: k}) SET p.m = 6');
SELECT n, neo4j, pg_temp.w545_count(q) AS got, q FROM w545_cases ORDER BY n;
-- the same counts with each write path's switch off (no rows: all agree)
CREATE TEMP TABLE w545_off (n int, switch text, got int);
DO $$
DECLARE sw text; c record;
BEGIN
  FOREACH sw IN ARRAY ARRAY['merge_set_on_create', 'set_row_batch', 'merge_node_batch',
                            'set_row_version', 'merge_batch_operator', 'merge_key_pairs',
                            'merge_match_native', 'merge_lock_read_row'] LOOP
    PERFORM set_config('plexaridb.' || sw, 'off', true);
    FOR c IN SELECT * FROM w545_cases ORDER BY n LOOP
      INSERT INTO w545_off VALUES (c.n, sw, pg_temp.w545_count(c.q));
    END LOOP;
    PERFORM set_config('plexaridb.' || sw, 'on', true);
  END LOOP;
END $$;
SELECT o.switch, o.n, c.neo4j, o.got FROM w545_off o JOIN w545_cases c USING (n)
 WHERE o.got <> c.neo4j ORDER BY 1, 2;
-- A node the statement may not write counts nothing: a role whose update
-- policy hides k: 83, which holds m too.  Only k: 82's rows count.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w545_tenant;
RESET client_min_messages;
CREATE ROLE w545_tenant;
SELECT pdb_grant_tenant_access('w545_tenant') IS NOT NULL AS w545_granted;
SET client_min_messages = warning;
SELECT pdb_enable_rls(enforce_labels := false, enforce_edge_types := false,
                      enforce_tenant := false, enforce_operations := false,
                      default_deny := false) IS NOT NULL AS w545_rls_on;
RESET client_min_messages;
CREATE POLICY w545_hide ON plexaridb.pdb_nodes AS RESTRICTIVE FOR UPDATE TO w545_tenant
    USING (properties->>'k' IS DISTINCT FROM '83');
SELECT count(*) AS w545_setup FROM pdb_cypher('MATCH (n:W545) DETACH DELETE n');
SELECT count(*) AS w545_setup FROM pdb_cypher('CREATE (:W545 {k: 82, m: 5}), (:W545 {k: 83, m: 5})');
SET ROLE w545_tenant;
SELECT (r ->> 'properties_set')::int AS w545_role_set
  FROM pdb_cypher('UNWIND [1, 1] AS x MATCH (p:W545) WHERE p.k IN [82, 83] SET p.w = 1') r
 WHERE r ? '_mutation_stats';
SELECT (r ->> 'properties_set')::int AS w545_role_null
  FROM pdb_cypher('UNWIND [1, 1] AS x MATCH (p:W545) WHERE p.k IN [82, 83] SET p.m = null') r
 WHERE r ? '_mutation_stats';
RESET ROLE;
SELECT (properties->>'k')::int AS k, properties->>'m' AS m, properties->>'w' AS w
  FROM pdb_nodes WHERE node_type = 'W545' ORDER BY 1;
DROP POLICY w545_hide ON plexaridb.pdb_nodes;
SET client_min_messages = warning;
SELECT plexaridb.pdb_disable_rls() IS NOT NULL AS w545_rls_off;
SELECT count(*) AS w545_gone FROM pdb_cypher('MATCH (n:W545) DETACH DELETE n');
DROP OWNED BY w545_tenant;
DROP ROLE w545_tenant;
RESET client_min_messages;
-- A SET reads the properties it writes (its new value is built from them,
-- and the written row is read back), so a role that may update pdb_nodes
-- but not read its properties is refused, for a value and for a null alike.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w545_noprops;
RESET client_min_messages;
CREATE ROLE w545_noprops;
SELECT pdb_grant_tenant_access('w545_noprops') IS NOT NULL AS w545_noprops_granted;
REVOKE SELECT ON plexaridb.pdb_nodes FROM w545_noprops;
GRANT SELECT (node_id, node_type, node_labels) ON plexaridb.pdb_nodes TO w545_noprops;
GRANT UPDATE ON plexaridb.pdb_nodes TO w545_noprops;
SELECT count(*) AS w545_setup FROM pdb_cypher('CREATE (:W545 {k: 82, m: 5})');
SET ROLE w545_noprops;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher('MATCH (p:W545) WHERE id(p) > 0 SET p.m = 2');
SELECT count(*) FROM pdb_cypher('MATCH (p:W545) WHERE id(p) > 0 SET p.m = null');
SELECT count(*) FROM pdb_cypher('UNWIND [1, 1] AS x MATCH (p:W545) WHERE id(p) > 0 SET p.m = null');
\set VERBOSITY default
RESET ROLE;
SELECT properties->>'m' AS w545_m_unchanged FROM pdb_nodes WHERE node_type = 'W545';
SELECT count(*) AS w545_gone FROM pdb_cypher('MATCH (n:W545) DETACH DELETE n');
SET client_min_messages = warning;
DROP OWNED BY w545_noprops;
DROP ROLE w545_noprops;
RESET client_min_messages;

-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_write tests completed' as status;
