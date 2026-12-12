-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher parser and executor edge cases
-- Covers: nested OPTIONAL MATCH, variable-length paths with property filters,
--         MERGE with complex patterns, CASE in RETURN, list comprehensions with
--         WHERE, and negative/security tests (malformed, injection, oversized).

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Start the execution tests from an empty graph.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Seed graph
SELECT pdb_create_node(1,  'Person',  '{"name": "Alice",  "age": 30}'::jsonb);
SELECT pdb_create_node(2,  'Person',  '{"name": "Bob",    "age": 25}'::jsonb);
SELECT pdb_create_node(3,  'Person',  '{"name": "Carol",  "age": 35}'::jsonb);
SELECT pdb_create_node(4,  'Person',  '{"name": "Dave",   "age": 28}'::jsonb);
SELECT pdb_create_node(5,  'Company', '{"name": "Acme",   "revenue": 1000000}'::jsonb);
SELECT pdb_create_node(6,  'Company', '{"name": "Globex", "revenue": 500000}'::jsonb);
SELECT pdb_create_node(7,  'City',    '{"name": "London"}'::jsonb);
SELECT pdb_create_node(8,  'City',    '{"name": "Paris"}'::jsonb);
SELECT pdb_create_node(9,  'Project', '{"name": "Alpha",  "active": true}'::jsonb);
SELECT pdb_create_node(10, 'Project', '{"name": "Beta",   "active": false}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS',      '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS',      '{"since": 2019}'::jsonb);
SELECT pdb_create_edge(3, 4, 'KNOWS',      '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(1, 5, 'WORKS_AT',   '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(2, 5, 'WORKS_AT',   '{"role": "manager"}'::jsonb);
SELECT pdb_create_edge(3, 6, 'WORKS_AT',   '{"role": "analyst"}'::jsonb);
SELECT pdb_create_edge(5, 7, 'LOCATED_IN', '{}'::jsonb);
SELECT pdb_create_edge(6, 8, 'LOCATED_IN', '{}'::jsonb);
SELECT pdb_create_edge(1, 9, 'WORKS_ON',   '{"hours": 20}'::jsonb);
SELECT pdb_create_edge(2, 9, 'WORKS_ON',   '{"hours": 15}'::jsonb);
SELECT pdb_create_edge(3, 10,'WORKS_ON',   '{"hours": 30}'::jsonb);

-- ==============================================================================
-- SECTION 1: Nested OPTIONAL MATCH
-- ==============================================================================

SELECT '1.01 OPTIONAL MATCH parse: basic' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a) OPTIONAL MATCH (a)-[r]->(b) RETURN a, b');

SELECT '1.02 OPTIONAL MATCH parse: chained' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS]->(b) OPTIONAL MATCH (b)-[:WORKS_AT]->(c) RETURN a, b, c');

SELECT '1.03 OPTIONAL MATCH parse: with WHERE on optional relationship' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) OPTIONAL MATCH (a)-[r:KNOWS]->(b) WHERE r.since > 2019 RETURN a, b');

SELECT '1.04 OPTIONAL MATCH parse: triple-nested' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a) OPTIONAL MATCH (a)-[]->(b) OPTIONAL MATCH (b)-[]->(c) OPTIONAL MATCH (c)-[]->(d) RETURN a, d');

SELECT '1.05 OPTIONAL MATCH parse: relationship property filter' as test_name;
SELECT pdb_cypher_parse_check('MATCH (p:Person) OPTIONAL MATCH (p)-[r:WORKS_ON {hours: 20}]->(proj) RETURN p, proj');

SELECT '1.06 OPTIONAL MATCH parse: multi-hop optional path' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS]->(b)-[:WORKS_AT]->(c:Company) RETURN a, c');

SELECT '1.07 OPTIONAL MATCH parse: inside WITH pipeline' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) WITH a OPTIONAL MATCH (a)-[:KNOWS]->(b) RETURN a, COUNT(b) AS friends');

SELECT '1.08 OPTIONAL MATCH parse: multiple relationship types' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS|WORKS_AT]->(b) RETURN a, b');

SELECT '1.09 OPTIONAL MATCH parse: IS NULL check on result' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) OPTIONAL MATCH (a)-[:MISSING]->(b) WHERE b IS NULL RETURN a');

SELECT '1.10 OPTIONAL MATCH exec: missing rel type returns all nodes' as test_name;
SELECT COUNT(*) AS person_count
FROM pdb_cypher(
    'MATCH (p:Person) OPTIONAL MATCH (p)-[:MISSING_REL]->(x) RETURN p'
);

SELECT '1.11 OPTIONAL MATCH exec: chained path with known data' as test_name;
SELECT * FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''}) OPTIONAL MATCH (a)-[:KNOWS]->(b) RETURN a.name AS alice, b.name AS friend'
) ORDER BY 1;

-- ==============================================================================
-- SECTION 2: Variable-Length Paths with Property Filters
-- ==============================================================================

SELECT '2.01 var-length path parse: basic *1..3' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[*1..3]->(b) RETURN a, b');

SELECT '2.02 var-length path parse: unbounded *' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[*]->(b) RETURN a, b');

SELECT '2.03 var-length path parse: min-only *2..' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[*2..]->(b) RETURN a, b');

SELECT '2.04 var-length path parse: max-only *..5' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[*..5]->(b) RETURN a, b');

SELECT '2.05 var-length path parse: typed :KNOWS*1..3' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[:KNOWS*1..3]->(b) RETURN a, b');

SELECT '2.06 var-length path parse: ALL() predicate on path nodes' as test_name;
SELECT pdb_cypher_parse_check('MATCH path=(a)-[:KNOWS*1..4]->(b) WHERE ALL(n IN nodes(path) WHERE n.age > 20) RETURN a, b');

SELECT '2.07 var-length path parse: NONE() predicate on path relationships' as test_name;
SELECT pdb_cypher_parse_check('MATCH path=(a)-[*1..3]->(b) WHERE NONE(r IN relationships(path) WHERE r.blocked = true) RETURN a, b');

SELECT '2.08 var-length path parse: exact hop *1' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[*1]->(b) RETURN a, b');

SELECT '2.09 var-length path parse: inside OPTIONAL MATCH' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) OPTIONAL MATCH (a)-[:KNOWS*1..2]->(b:Person) RETURN a, COLLECT(b.name) AS friends');

SELECT '2.10 var-length path parse: ANY() predicate on relationships' as test_name;
SELECT pdb_cypher_parse_check('MATCH p=(a)-[*1..5]->(b) WHERE ANY(r IN relationships(p) WHERE r.weight > 0.5) RETURN a, b');

SELECT '2.11 var-length path exec: 2-hop KNOWS reaches Bob->Carol' as test_name;
SELECT COUNT(*) AS reachable
FROM pdb_cypher(
    'MATCH (a:Person {name: ''Alice''})-[:KNOWS*1..2]->(b:Person) RETURN b.name AS name'
);

-- ==============================================================================
-- SECTION 3: MERGE with Complex Patterns
-- ==============================================================================

SELECT '3.01 MERGE parse: basic node merge' as test_name;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Eve''}) RETURN n');

SELECT '3.02 MERGE parse: ON CREATE SET' as test_name;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Eve''}) ON CREATE SET n.created = 1 RETURN n');

SELECT '3.03 MERGE parse: ON MATCH SET' as test_name;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Eve''}) ON MATCH SET n.updated = 1 RETURN n');

SELECT '3.04 MERGE parse: ON CREATE + ON MATCH SET' as test_name;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Eve''}) ON CREATE SET n.created = 1 ON MATCH SET n.updated = 1 RETURN n');

SELECT '3.05 MERGE parse: relationship pattern' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''}) MERGE (a)-[:FRIENDS_WITH]->(b) RETURN a, b');

SELECT '3.06 MERGE parse: multi-property node pattern' as test_name;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Eve'', age: 22, active: true}) RETURN n');

SELECT '3.07 MERGE parse: inside WITH pipeline' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) WITH a MERGE (a)-[:HAS_TAG]->(t:Tag {name: ''vip''}) RETURN a, t');

SELECT '3.08 MERGE parse: directed path pattern' as test_name;
SELECT pdb_cypher_parse_check('MERGE (a:City {name: ''Berlin''})<-[:LOCATED_IN]-(c:Company {name: ''NewCo''}) RETURN a, c');

SELECT '3.09 MERGE exec: ON CREATE SET fires for new node' as test_name;
SELECT * FROM pdb_cypher(
    'MERGE (n:Bot {name: ''Sentinel''}) ON CREATE SET n.status = ''new'' ON MATCH SET n.status = ''seen'' RETURN n.name, n.status'
);
SELECT * FROM pdb_cypher(
    'MERGE (n:Bot {name: ''Sentinel''}) ON CREATE SET n.status = ''new'' ON MATCH SET n.status = ''seen'' RETURN n.name, n.status'
);

SELECT '3.10 MERGE exec: cleanup' as test_name;
SELECT COUNT(*) AS bots FROM pdb_cypher('MATCH (n:Bot) RETURN n');

-- ==============================================================================
-- SECTION 4: CASE Expressions in RETURN
-- ==============================================================================

SELECT '4.01 CASE parse: simple CASE/WHEN/ELSE' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN CASE n.age WHEN 30 THEN ''thirty'' ELSE ''other'' END AS age_label');

SELECT '4.02 CASE parse: searched CASE multiple WHEN' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN CASE WHEN n.age < 30 THEN ''young'' WHEN n.age < 40 THEN ''middle'' ELSE ''senior'' END AS bracket');

SELECT '4.03 CASE parse: in WHERE clause' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) WHERE CASE WHEN n.age > 25 THEN true ELSE false END RETURN n');

SELECT '4.04 CASE parse: nested CASE expressions' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN CASE WHEN n.age > 25 THEN CASE WHEN n.age > 35 THEN ''senior'' ELSE ''mid'' END ELSE ''junior'' END AS level');

SELECT '4.05 CASE parse: arithmetic in branches' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN n.name, CASE WHEN n.age >= 30 THEN n.age * 2 ELSE n.age END AS doubled_if_old');

SELECT '4.06 CASE parse: inside COLLECT aggregation' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN COLLECT(CASE WHEN n.age > 27 THEN n.name ELSE NULL END) AS seniors');

SELECT '4.07 CASE parse: IS NULL check in WHEN' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN CASE WHEN n.email IS NULL THEN ''no-email'' ELSE n.email END AS contact');

SELECT '4.08 CASE parse: no ELSE clause' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN CASE WHEN n.age = 30 THEN ''thirty'' END AS label');

SELECT '4.09 CASE exec: age bracket classification' as test_name;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n.name AS name, CASE WHEN n.age < 28 THEN ''young'' ELSE ''not-young'' END AS bracket ORDER BY name'
);

SELECT '4.10 CASE exec: simple CASE on age value' as test_name;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n.name AS name, CASE n.age WHEN 30 THEN ''thirty'' WHEN 25 THEN ''twenty-five'' ELSE ''other'' END AS label ORDER BY name'
);

-- ==============================================================================
-- SECTION 5: List Comprehensions with WHERE
-- ==============================================================================

SELECT '5.01 list comp parse: basic [x IN list WHERE pred | expr]' as test_name;
SELECT pdb_cypher_parse_check('RETURN [x IN range(1, 10) WHERE x % 2 = 0 | x * x] AS even_squares');

SELECT '5.02 list comp parse: on nodes(path) with WHERE' as test_name;
SELECT pdb_cypher_parse_check('MATCH path=(a:Person)-[:KNOWS*1..3]->(b) RETURN [n IN nodes(path) WHERE n.age > 25 | n.name] AS names');

SELECT '5.03 list comp parse: without WHERE filter' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person)-[:KNOWS]->(b) RETURN [x IN COLLECT(b) | x.name] AS names');

SELECT '5.04 list comp parse: nested list comprehensions' as test_name;
SELECT pdb_cypher_parse_check('RETURN [[y IN range(1,3) | y * x] | x IN range(1,3)] AS matrix');

SELECT '5.05 list comp parse: complex WHERE with AND + STARTS WITH' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) WITH COLLECT(a) AS people RETURN [p IN people WHERE p.age > 25 AND p.name STARTS WITH ''A'' | p.name] AS matches');

SELECT '5.06 list comp parse: wrapped in SIZE()' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) RETURN SIZE([x IN COLLECT(a) WHERE x.age > 25 | x]) AS count_old');

SELECT '5.07 pattern comp parse: relationship-based comprehension' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a:Person) RETURN [(a)-[:KNOWS]->(b) WHERE b.age < 35 | b.name] AS young_friends');

SELECT '5.08 list comp exec: even squares from range' as test_name;
SELECT * FROM pdb_cypher(
    'RETURN [x IN range(1, 6) WHERE x % 2 = 0 | x * x] AS even_squares'
);

SELECT '5.09 list comp exec: filter persons by age' as test_name;
SELECT * FROM pdb_cypher(
    -- ORDER BY before COLLECT: a label scan returns nodes in no defined
    -- order (the store and the heap differ), so the people are sorted
    -- before they are collected and the list's order is the query's.
    'MATCH (a:Person) WITH a ORDER BY a.name WITH COLLECT(a) AS people RETURN [p IN people WHERE p.age >= 30 | p.name] AS senior_names'
);

-- ==============================================================================
-- SECTION 6: Negative Tests — Malformed Queries
-- ==============================================================================

SELECT '6.01 negative: empty query' as test_name;
SELECT pdb_cypher_parse_check('');

SELECT '6.02 negative: MATCH without RETURN' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person)');

SELECT '6.03 negative: unclosed node parenthesis' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person RETURN n');

SELECT '6.04 negative: RETURN with no items' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN');

SELECT '6.05 negative: unknown keyword METCH' as test_name;
SELECT pdb_cypher_parse_check('METCH (n) RETURN n');

SELECT '6.06 negative: unclosed list literal' as test_name;
SELECT pdb_cypher_parse_check('RETURN [1, 2, 3');

SELECT '6.07 negative: dangling AND in WHERE' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.age > 10 AND RETURN n');

SELECT '6.08 negative: MERGE without pattern' as test_name;
SELECT pdb_cypher_parse_check('MERGE RETURN n');

SELECT '6.09 negative: malformed relationship triple-dash' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)---(b) RETURN a');

SELECT '6.10 negative: unterminated relationship bracket' as test_name;
SELECT pdb_cypher_parse_check('MATCH (a)-[r:KNOWS(b) RETURN a');

-- ==============================================================================
-- SECTION 7: Security / Injection Resistance
-- ==============================================================================

SELECT '7.01 injection: SQL-like content in string literal' as test_name;
SELECT pdb_cypher_parse_check($cq$MATCH (n) WHERE n.name = "'; DROP TABLE pdb_nodes; --" RETURN n$cq$);

SELECT '7.02 injection: comment-like content in string' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.cmd = ''-- injected comment'' RETURN n');

SELECT '7.03 injection: unicode escapes in string' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name = ''\u0041lice'' RETURN n');

SELECT '7.04 injection: backslash sequences in string' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.path = ''C:\\Users\\admin'' RETURN n');

-- ==============================================================================
-- SECTION 8: Oversized Input Robustness
-- ==============================================================================

SELECT '8.01 oversized: 1000-char property key' as test_name;
SELECT length(pdb_cypher_parse_check(
    'MATCH (n) WHERE n.' || repeat('a', 1000) || ' = 1 RETURN n'
)) > 0 AS has_response;

SELECT '8.02 oversized: 50 RETURN aliases' as test_name;
SELECT pdb_cypher_parse_check(
    'MATCH (n) RETURN ' ||
    array_to_string(ARRAY(SELECT 'n.p' || i || ' AS x' || i FROM generate_series(1, 50) AS i), ', ')
) = 'OK' AS parsed_ok;

SELECT '8.03 oversized: 15-node chain pattern' as test_name;
SELECT pdb_cypher_parse_check(
    'MATCH ' ||
    array_to_string(ARRAY(SELECT '(n' || i || ')' FROM generate_series(1, 15) AS i), '-[]->') ||
    ' RETURN n1'
) = 'OK' AS parsed_ok;

SELECT '8.04 oversized: 200-element list literal' as test_name;
SELECT pdb_cypher_parse_check(
    'RETURN [' ||
    array_to_string(ARRAY(SELECT i::text FROM generate_series(1, 200) AS i), ', ') ||
    '] AS nums'
) = 'OK' AS parsed_ok;

-- ==============================================================================
-- SECTION 9: Additional Parse Correctness
-- ==============================================================================

SELECT '9.01 parse: UNION ALL' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN n.name AS name UNION ALL MATCH (n:Company) RETURN n.name AS name');

SELECT '9.02 parse: WITH aggregation + ORDER BY DESC' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person)-[:KNOWS]->(m) WITH n, COUNT(m) AS c ORDER BY c DESC RETURN n.name, c');

SELECT '9.03 parse: UNWIND with expression' as test_name;
SELECT pdb_cypher_parse_check('UNWIND range(1, 5) AS i RETURN i * i AS square');

SELECT '9.04 parse: SKIP and LIMIT with ORDER BY' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN n ORDER BY n.age SKIP 2 LIMIT 5');

SELECT '9.05 parse: RETURN DISTINCT' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person)-[:WORKS_AT]->(c:Company) RETURN DISTINCT c.name');

SELECT '9.06 parse: multi-label node :Person:Manager' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person:Manager) RETURN n');  -- label-absent: parsed, never run

SELECT '9.07 parse: $param references in WHERE' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) WHERE n.name = $name AND n.age > $minAge RETURN n');

SELECT '9.08 parse: EXISTS subquery in WHERE' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) WHERE EXISTS { (n)-[:KNOWS]->(:Person) } RETURN n');

SELECT '9.09 parse: FOREACH clause' as test_name;
SELECT pdb_cypher_parse_check('MATCH (n:Person) WITH COLLECT(n) AS people FOREACH (p IN people | SET p.visited = true)');

SELECT '9.10 parse: CALL subquery' as test_name;
SELECT pdb_cypher_parse_check('CALL { MATCH (n:Person) RETURN n } RETURN n.name');

SELECT 'plexaridb_cypher_regression tests complete' AS status;
