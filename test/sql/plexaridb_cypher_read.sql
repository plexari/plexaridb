-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Read Query Tests
-- Tests end-to-end execution of Cypher read queries via pdb_cypher()

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ==============================================================================
-- Setup: Create test graph data
-- ==============================================================================

-- Start from an empty graph.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create nodes
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Company', '{"name": "Acme", "founded": 1990}'::jsonb);
SELECT pdb_create_node(5, 'Company', '{"name": "TechCo", "founded": 2010}'::jsonb);

-- Create edges
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019}'::jsonb);
SELECT pdb_create_edge(1, 4, 'WORKS_AT', '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(2, 4, 'WORKS_AT', '{"role": "manager"}'::jsonb);
SELECT pdb_create_edge(3, 5, 'WORKS_AT', '{"role": "cto"}'::jsonb);

-- ==============================================================================
-- Basic MATCH + RETURN
-- ==============================================================================

SELECT 'Test: MATCH all nodes' as test_description;
SELECT count(*) as total FROM pdb_cypher('MATCH (n) RETURN n');

SELECT 'Test: MATCH with label filter' as test_description;
SELECT count(*) as total FROM pdb_cypher('MATCH (n:Person) RETURN n');

SELECT 'Test: MATCH with label Company' as test_description;
SELECT count(*) as total FROM pdb_cypher('MATCH (n:Company) RETURN n');

-- ==============================================================================
-- Property Access
-- ==============================================================================

SELECT 'Test: property access' as test_description;
SELECT r->>'name' as name
FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name') AS r
ORDER BY r->>'name';

SELECT 'Test: multiple properties' as test_description;
SELECT r->>'name' as name, r->>'age' as age
FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name, n.age AS age') AS r
ORDER BY r->>'name';

-- ==============================================================================
-- WHERE Clause
-- ==============================================================================

SELECT 'Test: WHERE with comparison' as test_description;
SELECT r->>'name' as name
FROM pdb_cypher('MATCH (n:Person) WHERE n.age > 28 RETURN n.name AS name') AS r
ORDER BY r->>'name';

SELECT 'Test: WHERE with equality' as test_description;
SELECT r->>'name' as name
FROM pdb_cypher('MATCH (n:Person) WHERE n.name = ''Alice'' RETURN n.name AS name') AS r;

-- ==============================================================================
-- Relationship Traversal
-- ==============================================================================

SELECT 'Test: outgoing relationship' as test_description;
SELECT r->>'a_name' as a_name, r->>'b_name' as b_name
FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.name AS a_name, b.name AS b_name') AS r
ORDER BY r->>'a_name', r->>'b_name';

SELECT 'Test: relationship with variable' as test_description;
SELECT count(*) as total
FROM pdb_cypher('MATCH (a)-[r:KNOWS]->(b) RETURN a, r, b');

SELECT 'Test: multi-hop path' as test_description;
SELECT r->>'a_name' as a_name, r->>'c_name' as c_name
FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b)-[:WORKS_AT]->(c) RETURN a.name AS a_name, c.name AS c_name') AS r
ORDER BY r->>'a_name', r->>'c_name';

-- ==============================================================================
-- Aggregation
-- ==============================================================================

SELECT 'Test: count all' as test_description;
SELECT * FROM pdb_cypher('MATCH (n) RETURN count(n) AS total');

SELECT 'Test: count with label' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN count(n) AS total');

-- ==============================================================================
-- ORDER BY, SKIP, LIMIT
-- ==============================================================================

SELECT 'Test: ORDER BY ASC' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name ORDER BY n.name');

SELECT 'Test: ORDER BY DESC' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name ORDER BY n.name DESC');

SELECT 'Test: ORDER BY numeric' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name, n.age AS age ORDER BY n.age');

SELECT 'Test: LIMIT' as test_description;
SELECT count(*) as total
FROM pdb_cypher('MATCH (n) RETURN n LIMIT 3');

SELECT 'Test: SKIP' as test_description;
SELECT count(*) as total
FROM pdb_cypher('MATCH (n) RETURN n SKIP 2');

SELECT 'Test: SKIP + LIMIT' as test_description;
SELECT count(*) as total
FROM pdb_cypher('MATCH (n) RETURN n SKIP 1 LIMIT 2');

-- ==============================================================================
-- DISTINCT
-- ==============================================================================

SELECT 'Test: DISTINCT' as test_description;
SELECT count(*) as total
FROM pdb_cypher('MATCH (a)-[:KNOWS]->(b) RETURN DISTINCT b.name AS name');

-- ==============================================================================
-- UNWIND
-- ==============================================================================

SELECT 'Test: UNWIND list' as test_description;
SELECT * FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x');

SELECT 'Test: UNWIND with expression' as test_description;
SELECT * FROM pdb_cypher('UNWIND [10, 20, 30] AS x RETURN x * 2 AS result');

-- ==============================================================================
-- OPTIONAL MATCH
-- ==============================================================================

SELECT 'Test: OPTIONAL MATCH with matches' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) OPTIONAL MATCH (n)-[:WORKS_AT]->(c:Company) RETURN n.name AS person, c.name AS company ORDER BY n.name');

-- ==============================================================================
-- Edge Property Access
-- ==============================================================================

SELECT 'Test: edge property access' as test_description;
SELECT * FROM pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.name AS src, b.name AS dst, r.since AS since ORDER BY r.since');

SELECT 'Test: type() on relationship' as test_description;
SELECT r->>'src' as src, r->>'rel' as rel, r->>'dst' as dst
FROM pdb_cypher('MATCH (a:Person)-[r]->(b) RETURN a.name AS src, type(r) AS rel, b.name AS dst') AS r
-- dst is in the ORDER BY because without it two rows tie: both have
-- (src, rel) = (Alice, KNOWS), so their relative order would be the
-- plan's, not the query's, and could change with the plan.
ORDER BY r->>'src', r->>'rel', r->>'dst';

-- ==============================================================================
-- WITH Clause
-- ==============================================================================

SELECT 'Test: WITH pipeline' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) WITH n.name AS name RETURN name ORDER BY name');

-- ==============================================================================
-- LET Clause (Cypher 25)
-- ==============================================================================

-- Basic LET: bind expression to variable
SELECT 'Test: LET basic binding' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET x = n.age RETURN n.name AS name, x AS age ORDER BY name');

-- LET with computed expression
SELECT 'Test: LET computed expression' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET older = n.age + 10 RETURN n.name AS name, older AS age_plus_10 ORDER BY name');

-- LET preserves existing scope (n still accessible after LET)
SELECT 'Test: LET preserves scope' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET x = n.age * 2 RETURN n.name AS name, n.age AS original, x AS doubled ORDER BY name');

-- Multiple bindings in single LET
SELECT 'Test: LET multiple bindings' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET a = n.age + 1, b = n.age * 2 RETURN n.name AS name, a AS plus1, b AS times2 ORDER BY name');

-- LET with string functions
SELECT 'Test: LET with string function' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET lower_name = toLower(n.name) RETURN lower_name AS lname ORDER BY lname');

-- LET chained: multiple LET clauses
SELECT 'Test: LET chained' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET x = n.age + 5 LET y = x * 2 RETURN n.name AS name, y AS result ORDER BY name');

-- LET with relationship traversal
SELECT 'Test: LET with relationships' as test_description;
SELECT * FROM pdb_cypher('MATCH (a:Person)-[r:KNOWS]->(b:Person) LET pair = a.name + '' -> '' + b.name RETURN pair AS connection ORDER BY pair');

-- LET followed by WHERE (via WITH)
SELECT 'Test: LET then filter' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) LET x = n.age WITH n, x WHERE x > 28 RETURN n.name AS name, x AS age ORDER BY name');

-- ==============================================================================
-- Built-in Functions
-- ==============================================================================

SELECT 'Test: id() function' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN id(n) AS node_id ORDER BY id(n)');

SELECT 'Test: labels() function' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN labels(n) AS lbl LIMIT 1');

SELECT 'Test: toLower() function' as test_description;
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN toLower(n.name) AS lower_name ORDER BY toLower(n.name)');

-- ==============================================================================
-- Parameters
-- ==============================================================================

SELECT 'Test: parameter lookup' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = $name RETURN n.name AS name',
    '{"name": "Bob"}'::jsonb
);

-- ==============================================================================
-- CASE Expression
-- ==============================================================================

SELECT 'Test: CASE expression' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n.name AS name, CASE WHEN n.age > 30 THEN ''senior'' ELSE ''junior'' END AS category ORDER BY n.name'
);

-- ==============================================================================
-- RETURN *
-- ==============================================================================

SELECT 'Test: RETURN *' as test_description;
SELECT count(*) as total FROM pdb_cypher('MATCH (n:Person) RETURN *');

-- ==============================================================================
-- Expression text as column name (RETURN alias behavior)
-- ==============================================================================
SELECT pdb_cypher('MATCH (n:Person) RETURN n.name LIMIT 1');
SELECT pdb_cypher('MATCH (n:Person) RETURN n.name AS person_name LIMIT 1');
SELECT pdb_cypher('MATCH (n:Person) RETURN count(n)');
SELECT pdb_cypher('RETURN 42');
SELECT pdb_cypher('RETURN true');
SELECT pdb_cypher('RETURN [1, 2, 3]');

-- ==============================================================================
-- Mandatory match
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (103001, 'MandTest', '{"name": "Alice"}', ARRAY['MandTest']),
    (103002, 'MandTest', '{"name": "Bob"}', ARRAY['MandTest']);
SELECT pdb_mandatory_match_count('MandTest');
SELECT count(*) FROM pdb_mandatory_match_nodes('MandTest');
SELECT count(*) FROM pdb_mandatory_match_nodes('MandTest', '{"name": "Alice"}'::jsonb);
DELETE FROM pdb_nodes WHERE node_type = 'MandTest';

-- multi-label MATCH and REMOVE
SELECT * FROM pdb_cypher('CREATE (n:ML185:Dog {name: "Rex"}) RETURN labels(n) AS l');
SELECT count(*) AS multi_match FROM pdb_cypher('MATCH (n:ML185:Dog) RETURN n');
SELECT * FROM pdb_cypher('MATCH (n:ML185) DETACH DELETE n RETURN count(*) AS d');

-- MATCH with LIMIT/ORDER BY
SELECT * FROM pdb_cypher('CREATE (:Hub404 {name: "h1"})-[:LINK]->(:Leaf404 {v: 1})');
SELECT * FROM pdb_cypher('MATCH (h:Hub404 {name: "h1"})-[:LINK]->(n) RETURN n.v AS v');
SELECT count(*) AS limited FROM pdb_cypher('MATCH (m:Hub404)-[:LINK]->(n) RETURN m.name LIMIT 1');
SELECT * FROM pdb_cypher('MATCH (n:Hub404) DETACH DELETE n RETURN count(*) AS d');
SELECT * FROM pdb_cypher('MATCH (n:Leaf404) DETACH DELETE n RETURN count(*) AS d');

-- ==============================================================================
-- FILTER clause (Cypher 25 standalone post-match filtering)
-- ==============================================================================

-- Setup: create test data with distinct labels
SELECT * FROM pdb_cypher('
  CREATE (a:FltPerson {name: ''Alice'', age: 30}),
         (b:FltPerson {name: ''Bob'', age: 25}),
         (c:FltPerson {name: ''Carol'', age: 35}),
         (d:FltPerson {name: ''Dave'', age: 20})
');

-- Basic FILTER: equivalent to WITH * WHERE
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.age > 28 RETURN n.name AS name ORDER BY name
');

-- FILTER with AND predicate
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.age >= 25 AND n.age <= 35 RETURN n.name AS name ORDER BY name
');

-- FILTER preserves all variables in scope
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.age > 20 RETURN n.name AS name, n.age AS age ORDER BY age
');

-- Multiple FILTER clauses chained
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.age > 20 FILTER n.age < 35 RETURN n.name AS name ORDER BY name
');

-- FILTER with string predicate
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.name STARTS WITH ''A'' RETURN n.name AS name
');

-- FILTER with OR predicate
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.name = ''Alice'' OR n.name = ''Carol'' RETURN n.name AS name ORDER BY name
');

-- FILTER between MATCH and WITH
SELECT * FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.age > 25 WITH n.name AS person RETURN person ORDER BY person
');

-- FILTER that eliminates all rows
SELECT count(*) AS cnt FROM pdb_cypher('
  MATCH (n:FltPerson) FILTER n.age > 100 RETURN n.name AS name
');

-- Cleanup FILTER test data
SELECT * FROM pdb_cypher('MATCH (n:FltPerson) DETACH DELETE n RETURN count(*) AS deleted');

-- ==============================================================================
-- Label expressions with OR (|) in patterns
-- ==============================================================================

-- Setup: create nodes with various labels
SELECT * FROM pdb_cypher('
  CREATE (a:LblOrDev {name: ''Alice''}),
         (b:LblOrMgr {name: ''Bob''}),
         (c:LblOrQA {name: ''Carol''}),
         (a)-[:LOR_KNOWS]->(b),
         (a)-[:LOR_LIKES]->(c),
         (b)-[:LOR_WORKS_WITH]->(c)
');

-- Node label OR: match either label
SELECT * FROM pdb_cypher('
  MATCH (n:LblOrDev|LblOrMgr) RETURN n.name AS name ORDER BY name
');

-- Node label OR with three labels
SELECT * FROM pdb_cypher('
  MATCH (n:LblOrDev|LblOrMgr|LblOrQA) RETURN n.name AS name ORDER BY name
');

-- Relationship type OR
SELECT * FROM pdb_cypher('
  MATCH (:LblOrDev {name: ''Alice''})-[:LOR_KNOWS|LOR_LIKES]->(b) RETURN b.name AS name ORDER BY name
');

-- Relationship type OR with three types
SELECT * FROM pdb_cypher('
  MATCH (a)-[:LOR_KNOWS|LOR_LIKES|LOR_WORKS_WITH]->(b) RETURN a.name AS src, b.name AS dst ORDER BY src, dst
');

-- Label OR with WHERE clause
SELECT * FROM pdb_cypher('
  MATCH (n:LblOrDev|LblOrQA) WHERE n.name > ''B'' RETURN n.name AS name
');

-- Label OR with property filter
SELECT * FROM pdb_cypher('
  MATCH (n:LblOrDev|LblOrMgr {name: ''Alice''}) RETURN n.name AS name
');

-- Relationship type OR in pattern with filter
SELECT * FROM pdb_cypher('
  MATCH (a:LblOrDev)-[:LOR_KNOWS|LOR_WORKS_WITH]->(b) RETURN b.name AS name ORDER BY name
');

-- Label OR produces no matches
SELECT count(*) AS cnt FROM pdb_cypher('
  MATCH (n:LblOrDev|LblOrMgr {name: ''Zoe''}) RETURN n
');

-- Cleanup label OR test data
SELECT * FROM pdb_cypher('MATCH (n:LblOrDev) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:LblOrMgr) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:LblOrQA) DETACH DELETE n RETURN count(*) AS deleted');

-- ==============================================================================
-- OFFSET as alias for SKIP (Cypher 25 / GQL standard)
-- ==============================================================================

-- Setup
SELECT * FROM pdb_cypher('
  CREATE (:OffItem {n: 1}), (:OffItem {n: 2}), (:OffItem {n: 3}),
         (:OffItem {n: 4}), (:OffItem {n: 5})
');

-- OFFSET in RETURN clause
SELECT * FROM pdb_cypher('
  MATCH (x:OffItem) RETURN x.n AS n ORDER BY n OFFSET 2
');

-- OFFSET with LIMIT
SELECT * FROM pdb_cypher('
  MATCH (x:OffItem) RETURN x.n AS n ORDER BY n OFFSET 3 LIMIT 2
');

-- OFFSET in WITH clause
SELECT * FROM pdb_cypher('
  MATCH (x:OffItem) WITH x ORDER BY x.n OFFSET 2 RETURN x.n AS n
');

-- OFFSET 0 (same as no skip)
SELECT count(*) AS cnt FROM pdb_cypher('
  MATCH (x:OffItem) RETURN x.n AS n OFFSET 0
');

-- OFFSET skipping all rows
SELECT count(*) AS cnt FROM pdb_cypher('
  MATCH (x:OffItem) RETURN x.n AS n OFFSET 100
');

-- Cleanup OFFSET test data
SELECT * FROM pdb_cypher('MATCH (n:OffItem) DETACH DELETE n RETURN count(*) AS deleted');

-- ==============================================================================
-- USING INDEX / USING SCAN hints
-- ==============================================================================

-- Setup test data for index hints
SELECT * FROM pdb_cypher('CREATE (a:HintPerson {name: "Alice", age: 30}) RETURN a.name AS created');
SELECT * FROM pdb_cypher('CREATE (b:HintPerson {name: "Bob", age: 25}) RETURN b.name AS created');
SELECT * FROM pdb_cypher('CREATE (c:HintPerson {name: "Carol", age: 35}) RETURN c.name AS created');
SELECT * FROM pdb_cypher('
  MATCH (a:HintPerson {name: "Alice"}), (b:HintPerson {name: "Bob"})
  CREATE (a)-[:HINT_KNOWS]->(b) RETURN "ok" AS status
');

-- USING INDEX hint: basic property index hint
SELECT * FROM pdb_cypher('
  MATCH (n:HintPerson) USING INDEX n:HintPerson(name)
  WHERE n.name = "Alice"
  RETURN n.name AS name
');

-- USING INDEX hint: EXPLAIN shows [index-hint]
SELECT _test_explain('
  MATCH (n:HintPerson) USING INDEX n:HintPerson(name)
  WHERE n.name = "Alice"
  RETURN n.name AS name
');

-- USING SCAN hint: force label scan
SELECT count(*) AS cnt FROM pdb_cypher('
  MATCH (n:HintPerson) USING SCAN n:HintPerson
  RETURN n.name AS name
');

-- USING SCAN hint: EXPLAIN shows [scan-hint]
SELECT _test_explain('
  MATCH (n:HintPerson) USING SCAN n:HintPerson
  RETURN n.name AS name
');

-- USING INDEX hint is advisory — works even if property doesn't exist on nodes
SELECT count(*) AS cnt FROM pdb_cypher('
  MATCH (n:HintPerson) USING INDEX n:HintPerson(nonexistent)
  WHERE n.name = "Bob"
  RETURN n.name AS name
');

-- A labelled node by id: the kept point lookup takes the one label as a
-- parameter, and answers as the scan's SQL does -- the node under its own
-- label, none under a label it does not carry; with a USING INDEX hint
-- the scan's SQL also asks for the hinted property, so a node without it
-- is not returned
SELECT (r ->> 'i')::bigint AS hint_bob FROM pdb_cypher('MATCH (n:HintPerson {name: "Bob"}) RETURN id(n) AS i') r \gset
SELECT count(*) AS own_label FROM pdb_cypher('MATCH (n:HintPerson) WHERE id(n) = ' || :hint_bob || ' RETURN n.name AS name');
SELECT count(*) AS other_label FROM pdb_cypher('MATCH (n:HintKnows) WHERE id(n) = ' || :hint_bob || ' RETURN n.name AS name');  -- label-absent: a label the node does not carry finds nothing
SELECT count(*) AS hint_without_property FROM pdb_cypher('MATCH (n:HintPerson) USING INDEX n:HintPerson(nonexistent) WHERE id(n) = ' || :hint_bob || ' RETURN n.name AS name');
SELECT count(*) AS hint_with_property FROM pdb_cypher('MATCH (n:HintPerson) USING INDEX n:HintPerson(name) WHERE id(n) = ' || :hint_bob || ' RETURN n.name AS name');

-- Multiple USING hints on same MATCH
SELECT _test_explain('
  MATCH (a:HintPerson)-[:HINT_KNOWS]->(b:HintPerson)
  USING INDEX a:HintPerson(name) USING INDEX b:HintPerson(age)
  WHERE a.name = "Alice"
  RETURN a.name AS a_name, b.name AS b_name
');

-- USING INDEX with pattern that also has inline properties
SELECT * FROM pdb_cypher('
  MATCH (n:HintPerson {age: 30}) USING INDEX n:HintPerson(name)
  RETURN n.name AS name
');

-- Cleanup hint test data
SELECT * FROM pdb_cypher('MATCH (n:HintPerson) DETACH DELETE n RETURN count(*) AS deleted');

-- ==============================================================================
-- Cleanup
-- ==============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_cypher_read tests completed' as status;
