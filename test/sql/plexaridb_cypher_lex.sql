-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The Cypher lexer: pdb_cypher_lex() returns the tokens of an openCypher
-- query string, with each token's type, text, line and column.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Basic Keyword Recognition
-- ==============================================================================

SELECT 'Basic MATCH RETURN' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH (n) RETURN n');

SELECT 'Case insensitive keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('match (n) return n');

SELECT 'Mixed case keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('Match (n) Return n');

-- ==============================================================================
-- All Clause Keywords
-- ==============================================================================

SELECT 'All clause keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex(
    'MATCH WHERE RETURN WITH CREATE MERGE DELETE DETACH SET REMOVE UNWIND UNION OPTIONAL ORDER BY'
);

-- ==============================================================================
-- Boolean and Predicate Keywords
-- ==============================================================================

SELECT 'Boolean keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('AND OR NOT XOR IN IS');

SELECT 'String predicate keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('STARTS ENDS CONTAINS');

-- ==============================================================================
-- Modifier Keywords
-- ==============================================================================

SELECT 'Modifier keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('DISTINCT AS ASC DESC SKIP LIMIT ALL ON');

-- ==============================================================================
-- CASE Keywords
-- ==============================================================================

SELECT 'CASE keywords' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('CASE WHEN THEN ELSE END');

-- ==============================================================================
-- Literals
-- ==============================================================================

SELECT 'Integer literal' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('42');

SELECT 'Float literal' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('3.14');

SELECT 'Scientific notation' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('1e10');

SELECT 'Hex literal' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('0xFF');

SELECT 'Boolean literals' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('true false');

SELECT 'Null literal' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('null');

-- ==============================================================================
-- String Literals
-- ==============================================================================

SELECT 'Single-quoted string' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex($$'hello world'$$);

SELECT 'Double-quoted string' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('"hello world"');

SELECT 'String with escape' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex($$'it\'s fine'$$);

SELECT 'Empty string' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex($$''$$);

-- ==============================================================================
-- Identifiers
-- ==============================================================================

SELECT 'Simple identifier' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('myVar');

SELECT 'Identifier with underscore' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('my_var_123');

SELECT 'Backtick identifier' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('`my special var`');

-- ==============================================================================
-- Parameters
-- ==============================================================================

SELECT 'Parameter' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('$name');

SELECT 'Parameter in context' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('WHERE n.name = $name');

-- ==============================================================================
-- Comparison Operators
-- ==============================================================================

SELECT 'Comparison operators' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('= <> < > <= >=');

SELECT 'Regex match operator' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('=~');

-- ==============================================================================
-- Arithmetic Operators
-- ==============================================================================

SELECT 'Arithmetic operators' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('+ - * / % ^');

-- ==============================================================================
-- Punctuation
-- ==============================================================================

SELECT 'Punctuation' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('. , : ; |');

SELECT 'Range dots' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('..');

-- ==============================================================================
-- Delimiters
-- ==============================================================================

SELECT 'Delimiters' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('( ) [ ] { }');

-- ==============================================================================
-- Relationship Arrows
-- ==============================================================================

SELECT 'Right arrow' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('->');

SELECT 'Left arrow' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('<-');

SELECT 'Dash (undirected)' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('-');

-- ==============================================================================
-- Full Query Tokenization
-- ==============================================================================

SELECT 'Simple MATCH query' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH (n:Person) RETURN n.name');

SELECT 'Relationship pattern' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH (a)-[r:KNOWS]->(b) RETURN a, b');

SELECT 'Variable-length path' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH (a)-[*1..3]->(b)');

SELECT 'WHERE with comparison' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('WHERE n.age > 30 AND n.name = ''Alice''');

SELECT 'CREATE with properties' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('CREATE (n:Person {name: ''Alice'', age: 30})');

SELECT 'CASE expression' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex(
    'CASE WHEN n.age > 30 THEN ''senior'' ELSE ''junior'' END'
);

SELECT 'Function call' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('count(DISTINCT n)');

SELECT 'Left arrow relationship' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH (a)<-[r:KNOWS]-(b)');

SELECT 'ORDER BY with LIMIT' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('ORDER BY n.age DESC LIMIT 10 SKIP 5');

SELECT 'MERGE with ON CREATE' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MERGE (n:Person) ON CREATE SET n.created = true');

SELECT 'UNWIND' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('UNWIND [1, 2, 3] AS x RETURN x');

-- ==============================================================================
-- Line and Column Tracking
-- ==============================================================================

SELECT 'Line/column positions' as test_description;
SELECT token_type, token_value, line, col FROM pdb_cypher_lex('MATCH (n)
RETURN n');

-- ==============================================================================
-- Comments
-- ==============================================================================

SELECT 'Line comment' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH // this is a comment
(n) RETURN n');

SELECT 'Block comment' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('MATCH /* comment */ (n) RETURN n');

-- ==============================================================================
-- Error Cases
-- ==============================================================================

SELECT 'Unterminated string' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex($$'unterminated$$);

SELECT 'Invalid parameter (no name)' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('$ ');

-- ==============================================================================
-- Edge Cases
-- ==============================================================================

SELECT 'Empty query' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('');

SELECT 'Whitespace only' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('   ');

SELECT 'Multiple consecutive operators' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('>=<=<>');

SELECT 'Dot vs dotdot disambiguation' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('n.name 1..3');

SELECT 'Negative number (unary minus)' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('-42');

SELECT 'EXISTS keyword' as test_description;
SELECT token_type, token_value FROM pdb_cypher_lex('EXISTS { MATCH (n) }');

-- ==============================================================================
-- String escapes, and statements that must run without an error
-- ==============================================================================

-- A null character in a Cypher string literal, written as \0 or \x00, is
-- refused with an error that names it.
SELECT pdb_cypher('RETURN "null\0here" AS s');
SELECT pdb_cypher('RETURN "null\x00here" AS s');

-- A label expression with the | operator matches a node with either label.
SELECT pdb_cypher('CREATE (:LexPerson {name: "Alice"}), (:LexEmployee {name: "Alice"}), (:LexPerson {name: "Bob"}), (:LexOther {name: "Alice"})');
SELECT pdb_cypher('MATCH (n:LexPerson|LexEmployee) WHERE n.name = "Alice" RETURN labels(n)[0] AS l ORDER BY l');

-- ORDER BY reads a RETURN or WITH alias inside a subscript, a slice, a
-- CASE and a list literal as the alias's value.  Each order below differs
-- from the order the nodes were created in (Alice the person, Alice the
-- employee, Bob), which is what a key that ignored the alias gave.
SELECT pdb_cypher('MATCH (n:LexPerson|LexEmployee) WHERE n.name = "Alice" RETURN labels(n) AS l ORDER BY l[0]');
SELECT pdb_cypher('MATCH (n:LexPerson|LexEmployee) WHERE n.name = "Alice" WITH labels(n) AS l ORDER BY l[0] RETURN l[0] AS first');
SELECT pdb_cypher('MATCH (n:LexPerson|LexEmployee) RETURN [n.name, labels(n)[0]] AS p ORDER BY p[1..2], p[0] DESC');
SELECT pdb_cypher('MATCH (n:LexPerson|LexEmployee) RETURN n.name AS name, labels(n) AS l ORDER BY CASE WHEN l[0] = "LexEmployee" THEN 0 ELSE 1 END, name DESC');
SELECT pdb_cypher('MATCH (n:LexPerson|LexEmployee) RETURN n.name AS name ORDER BY [name][0] DESC');

-- isNaN() of an integer is false.
SELECT pdb_cypher('RETURN isNaN(42)');

-- A variable-length match counts every path: node 1 reaches 2, 3 and 4 in
-- one hop, and each of them reaches 5 and 6, so 5 and 6 are each reached
-- three times.  From a node that does not exist the list is empty.
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:DenseTest {idx: i})');
SELECT pdb_cypher('MATCH (a:DenseTest {idx: 1}), (b:DenseTest) WHERE b.idx IN [2, 3, 4] CREATE (a)-[:DENSE]->(b)');
SELECT pdb_cypher('MATCH (a:DenseTest), (b:DenseTest) WHERE a.idx IN [2, 3, 4] AND b.idx IN [5, 6] CREATE (a)-[:DENSE]->(b)');
SELECT pdb_cypher('MATCH (a:DenseTest {idx: 1})-[*1..2]->(b:DenseTest) RETURN b.idx AS idx, count(*) AS paths ORDER BY idx');
SELECT pdb_cypher('MATCH (a:DenseTest {idx: 99})-[*1..2]->(b:DenseTest) RETURN collect(b.idx) AS idxs');

-- A label scan with a filter counts the nodes that pass it.
SELECT pdb_cypher('UNWIND range(1, 30) AS i CREATE (:V396 {idx: i})');
SELECT pdb_cypher('MATCH (n:V396) WHERE n.idx <= 20 RETURN COUNT(*)');

-- The same filtered Expand runs with and without LIMIT: a hub with ten
-- spokes, five of them even.
SELECT pdb_cypher('CREATE (:Hub401 {name: "hub"})');
SELECT pdb_cypher('MATCH (h:Hub401) UNWIND range(1, 10) AS i CREATE (h)-[:CONN]->(:Spoke401 {idx: i, parity: CASE WHEN i % 2 = 0 THEN "EVEN" ELSE "ODD" END})');
SELECT pdb_cypher('MATCH (:Hub401)-[:CONN]->(s:Spoke401) WHERE s.parity = ''EVEN'' RETURN s.idx ORDER BY s.idx');
SELECT pdb_cypher('MATCH (:Hub401)-[:CONN]->(s:Spoke401) WHERE s.parity = ''EVEN'' RETURN s.idx ORDER BY s.idx LIMIT 3');

SELECT 'plexaridb_cypher_lex tests completed' as status;
