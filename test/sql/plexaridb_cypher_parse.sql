-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The Cypher parser: openCypher query strings parsed into an abstract
-- syntax tree (AST), and the parse errors it reports.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Parse Check: Valid Queries (should all return 'OK')
-- ==============================================================================

SELECT 'Simple MATCH RETURN' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n');

SELECT 'MATCH with label' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n:Person) RETURN n');

SELECT 'MATCH with multiple labels' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n:Person:Employee) RETURN n');  -- label-absent: parsed, never run

SELECT 'MATCH with properties' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n:Person {name: ''Alice''}) RETURN n');

SELECT 'Relationship pattern right' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)-[r:KNOWS]->(b) RETURN a, b');

SELECT 'Relationship pattern left' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)<-[r:KNOWS]-(b) RETURN a, b');

SELECT 'Relationship pattern undirected' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)-[r:KNOWS]-(b) RETURN a, b');

SELECT 'Variable-length path' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)-[*1..3]->(b) RETURN a, b');

SELECT 'Variable-length path unbounded' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)-[*]->(b) RETURN a, b');

SELECT 'WHERE clause' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.age > 30 RETURN n');

SELECT 'OPTIONAL MATCH' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) OPTIONAL MATCH (n)-[:KNOWS]->(m) RETURN n, m');

SELECT 'RETURN with alias' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n.name AS name');

SELECT 'RETURN DISTINCT' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN DISTINCT n.type');

SELECT 'RETURN *' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN *');

SELECT 'ORDER BY' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n ORDER BY n.name');

SELECT 'ORDER BY DESC' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n ORDER BY n.age DESC');

SELECT 'SKIP and LIMIT' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n SKIP 5 LIMIT 10');

SELECT 'WITH clause' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WITH n.name AS name RETURN name');

SELECT 'WITH WHERE' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WITH n, count(*) AS cnt WHERE cnt > 1 RETURN n');

SELECT 'CREATE node' as test_description;
SELECT pdb_cypher_parse_check('CREATE (n:Person {name: ''Alice'', age: 30})');

SELECT 'CREATE relationship' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a:Person), (b:Person) CREATE (a)-[:KNOWS]->(b)');

SELECT 'MERGE' as test_description;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Alice''})');

SELECT 'DELETE' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) DELETE n');

SELECT 'DETACH DELETE' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) DETACH DELETE n');

SELECT 'SET property' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) SET n.name = ''Bob''');

SELECT 'REMOVE property' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) REMOVE n.temp');

SELECT 'UNWIND' as test_description;
SELECT pdb_cypher_parse_check('UNWIND [1, 2, 3] AS x RETURN x');

SELECT 'UNION' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n:A) RETURN n UNION MATCH (n:B) RETURN n');  -- label-absent: parsed, never run

SELECT 'UNION ALL' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n:A) RETURN n UNION ALL MATCH (n:B) RETURN n');  -- label-absent: parsed, never run

-- ==============================================================================
-- Parse Check: Expressions
-- ==============================================================================

SELECT 'Boolean expression' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.a AND n.b OR n.c RETURN n');

SELECT 'NOT expression' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE NOT n.active RETURN n');

SELECT 'XOR expression' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.a XOR n.b RETURN n');

SELECT 'Comparison operators' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.age >= 18 AND n.age < 65 RETURN n');

SELECT 'IN expression' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name IN [''Alice'', ''Bob''] RETURN n');

SELECT 'IS NULL' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.email IS NULL RETURN n');

SELECT 'IS NOT NULL' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.email IS NOT NULL RETURN n');

SELECT 'STARTS WITH' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name STARTS WITH ''A'' RETURN n');

SELECT 'ENDS WITH' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name ENDS WITH ''son'' RETURN n');

SELECT 'CONTAINS' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name CONTAINS ''li'' RETURN n');

SELECT 'Arithmetic' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n.price * n.quantity + 10');

SELECT 'Unary minus' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN -n.balance');

SELECT 'Power operator' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n.x ^ 2');

SELECT 'Regex match' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name =~ ''.*Alice.*'' RETURN n');

SELECT 'Property access chain' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n.address.city');

SELECT 'Function call' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN count(n)');

SELECT 'Function with DISTINCT' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN count(DISTINCT n.type)');

SELECT 'Nested function calls' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN toLower(trim(n.name))');

SELECT 'CASE expression' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN CASE WHEN n.age > 30 THEN ''senior'' ELSE ''junior'' END');

SELECT 'Simple CASE' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN CASE n.status WHEN ''A'' THEN ''active'' WHEN ''I'' THEN ''inactive'' END');

SELECT 'List literal' as test_description;
SELECT pdb_cypher_parse_check('RETURN [1, 2, 3]');

SELECT 'Map literal' as test_description;
SELECT pdb_cypher_parse_check('RETURN {name: ''Alice'', age: 30}');

SELECT 'Parenthesized expression' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE (n.a OR n.b) AND n.c RETURN n');

SELECT 'Parameter' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.name = $name RETURN n');

SELECT 'Subscript' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN n.tags[0]');

SELECT 'EXISTS subquery' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE EXISTS { MATCH (n)-[:KNOWS]->() } RETURN n');

-- ==============================================================================
-- Parse Check: Complex Queries
-- ==============================================================================

SELECT 'Multi-hop path' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a:Person)-[:KNOWS]->(b)-[:WORKS_AT]->(c:Company) RETURN a.name, c.name');  -- label-absent: parsed, never run

SELECT 'Multiple patterns' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a:Person), (b:Company) WHERE a.company = b.name RETURN a, b');  -- label-absent: parsed, never run

SELECT 'Complex WHERE' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) WHERE n.age > 18 AND (n.role = ''admin'' OR n.role = ''manager'') AND NOT n.suspended RETURN n');

SELECT 'Multiple relationship types' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)-[r:KNOWS|FRIENDS_WITH]->(b) RETURN a, b');

SELECT 'MERGE with ON CREATE SET' as test_description;
SELECT pdb_cypher_parse_check('MERGE (n:Person {name: ''Alice''}) ON CREATE SET n.created = true');

SELECT 'Full pipeline' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n:Person) WHERE n.age > 25 WITH n ORDER BY n.age DESC LIMIT 10 RETURN n.name, n.age');

-- ==============================================================================
-- Parse Check: Error Cases
-- ==============================================================================

SELECT 'Missing closing paren' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n RETURN n');

SELECT 'Missing RETURN clause variable' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) RETURN');

SELECT 'Invalid clause keyword' as test_description;
SELECT pdb_cypher_parse_check('MATCH (n) INVALID n');

SELECT 'Unterminated relationship bracket' as test_description;
SELECT pdb_cypher_parse_check('MATCH (a)-[r:KNOWS(b) RETURN a');

SELECT 'Empty query' as test_description;
SELECT pdb_cypher_parse_check('');

-- ==============================================================================
-- Parse Tree Output: Verify AST Structure
-- ==============================================================================

SELECT 'Parse tree: simple MATCH RETURN' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('MATCH (n) RETURN n');

SELECT 'Parse tree: MATCH with label and WHERE' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('MATCH (n:Person) WHERE n.age > 30 RETURN n.name');

SELECT 'Parse tree: relationship' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('MATCH (a)-[r:KNOWS]->(b) RETURN a, r, b');

SELECT 'Parse tree: CREATE' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('CREATE (n:Person {name: ''Alice''})');

SELECT 'Parse tree: UNWIND' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('UNWIND [1, 2, 3] AS x RETURN x');

SELECT 'Parse tree: CASE' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('MATCH (n) RETURN CASE WHEN n.age > 30 THEN ''old'' ELSE ''young'' END');

SELECT 'Parse tree: error' as test_description;
SELECT node_type, detail, depth FROM pdb_cypher_parse('MATCH (n RETURN n');

-- ==============================================================================
-- Keywords as names
--
-- Every word the lexer reserves is a name where Neo4j reads one: an alias
-- (RETURN, WITH, UNWIND), a node or relationship variable, a label, a
-- relationship type, a map key, a property and a parameter -- and the
-- variable reads back.  The list is the lexer's whole keyword table:
-- scripts/check-cypher-keyword-names.sh fails when a keyword is missing
-- from it, so a newly reserved word must pass every position here.
-- ==============================================================================

CREATE TEMP TABLE kw_names (kw text);
-- keyword names: begin
INSERT INTO kw_names VALUES
    ('acyclic'), ('all'), ('and'), ('as'), ('asc'), ('ascending'), ('by'),
    ('call'), ('case'), ('contains'), ('create'), ('delete'), ('desc'),
    ('descending'), ('detach'), ('distinct'), ('drop'), ('else'), ('end'),
    ('ends'), ('except'), ('exists'), ('explain'), ('false'), ('filter'),
    ('finish'), ('for'), ('foreach'), ('in'), ('intersect'), ('is'), ('let'),
    ('limit'), ('load'), ('match'), ('merge'), ('next'), ('not'), ('null'),
    ('offset'), ('on'), ('optional'), ('or'), ('order'), ('profile'),
    ('remove'), ('return'), ('set'), ('shortest'), ('show'), ('simple'),
    ('skip'), ('starts'), ('then'), ('trail'), ('true'), ('union'),
    ('unwind'), ('use'), ('walk'), ('when'), ('where'), ('with'), ('xor'),
    ('yield');
-- keyword names: end

-- Each one is a keyword to the lexer (a word that stopped being one would
-- leave the list testing nothing).
SELECT count(*) AS listed,
       count(*) FILTER (WHERE (SELECT token_type FROM pdb_cypher_lex(kw) LIMIT 1) = 'IDENT') AS not_keywords
FROM kw_names;

CREATE TEMP TABLE kw_positions (pos text, q text);
INSERT INTO kw_positions VALUES
    ('alias',   'RETURN 7 AS %1$s'),
    ('with',    'WITH 7 AS %1$s RETURN %1$s AS v'),
    ('unwind',  'UNWIND [7] AS %1$s RETURN %1$s AS v'),
    ('nodevar', 'MATCH (%1$s) RETURN %1$s LIMIT 0'),
    ('relvar',  'MATCH ()-[%1$s]->() RETURN %1$s LIMIT 0'),
    ('label',   'MATCH (n:%1$s) RETURN n LIMIT 0'),
    ('reltype', 'MATCH ()-[r:%1$s]->() RETURN r LIMIT 0'),
    ('mapkey',  'RETURN {%1$s: 7} AS m'),
    ('prop',    'WITH {a: 7} AS m RETURN m.%1$s AS v'),
    ('param',   'RETURN $%1$s AS v');

-- No keyword is refused in any position (expected: no rows).
CREATE FUNCTION kw_refusals() RETURNS TABLE (kw text, pos text, err text)
LANGUAGE plpgsql AS $f$
DECLARE
    k record;
    q text;
BEGIN
    FOR k IN SELECT n.kw, p.pos, p.q FROM kw_names n CROSS JOIN kw_positions p ORDER BY 1, 2 LOOP
        q := format(k.q, k.kw);
        BEGIN
            PERFORM count(*) FROM pdb_cypher(q, jsonb_build_object(k.kw, 7));
        EXCEPTION WHEN OTHERS THEN
            kw := k.kw; pos := k.pos; err := SQLERRM;
            RETURN NEXT;
        END;
    END LOOP;
END $f$;
SELECT * FROM kw_refusals();

-- A variable named by a keyword reads back its value, every keyword but
-- the three literals (expected: no rows).
SELECT n.kw, r->>'v' AS v
FROM kw_names n, LATERAL pdb_cypher(format('WITH 7 AS %1$s RETURN %1$s AS v', n.kw)) r
WHERE n.kw NOT IN ('true', 'false', 'null') AND r->>'v' IS DISTINCT FROM '7';

-- TRUE, FALSE and NULL stay literals as operands, as in Neo4j.
SELECT pdb_cypher('WITH 1 AS true RETURN true AS t, false AS f, null AS n') AS literals_win;

-- The string operators still parse, around variables named by them.
SELECT pdb_cypher('WITH ''abc'' AS starts RETURN starts STARTS WITH ''a'' AS s') AS starts_op;
SELECT pdb_cypher('WITH ''abc'' AS ends RETURN ends ENDS WITH ''c'' AS e') AS ends_op;
SELECT pdb_cypher('WITH ''abc'' AS contains RETURN contains CONTAINS ''b'' AS c') AS contains_op;
SELECT pdb_cypher('WITH ''abc'' AS contains WHERE contains CONTAINS ''b'' RETURN contains AS c') AS contains_where;
SELECT pdb_cypher('WITH ''abc'' AS s RETURN s STARTS WITH ''a'' AND s ENDS WITH ''c'' AND s CONTAINS ''b'' AS all3') AS ops_unchanged;

-- CASE, NOT and DISTINCT keep their meaning before an operand and are
-- names where the next token ends one.
SELECT pdb_cypher('WITH 1 AS case RETURN case AS v') AS case_name;
SELECT pdb_cypher('RETURN CASE WHEN true THEN 1 ELSE 2 END AS v') AS case_expr;
-- A simple CASE whose subject starts with the word CASE: a nested CASE
-- where the outer WHEN follows it, else the variable `case`.
SELECT pdb_cypher('WITH 1 AS case RETURN CASE case WHEN 1 THEN ''a'' ELSE ''b'' END AS v') AS case_subject;
SELECT pdb_cypher('WITH 1 AS case RETURN CASE case + 1 WHEN 2 THEN ''two'' END AS v') AS case_subject_expr;
SELECT pdb_cypher('WITH true AS t RETURN CASE CASE WHEN t THEN 1 ELSE 0 END WHEN 1 THEN ''one'' END AS v') AS nested_searched;
SELECT pdb_cypher('WITH 3 AS x RETURN CASE CASE x WHEN 3 THEN 1 END WHEN 1 THEN ''one'' END AS v') AS nested_simple;
-- Each CASE word's reading is decided once and looked up by hash after, so
-- a chain of 100 nested CASE words (2^100 readings if each were retried)
-- and a flat list of 20,000 parse in time linear in their length.
SELECT pdb_cypher('WITH 1 AS case RETURN ' || repeat('CASE case WHEN 1 THEN ', 40) || '7' || repeat(' END', 40) || ' AS v') AS deep_chain;
SELECT pdb_cypher('WITH 1 AS case RETURN ' || repeat('CASE case WHEN 1 THEN ', 100) || '7' || repeat(' END', 100) || ' AS v') AS deeper_chain;
SELECT pdb_cypher('WITH 1 AS case RETURN [' || repeat('CASE case WHEN 1 THEN 1 END, ', 20000) || '0] [0] AS v') AS flat_run;
SELECT pdb_cypher('WITH true AS not RETURN NOT not AS v') AS not_both;
SELECT pdb_cypher('WITH 1 AS distinct RETURN distinct AS v') AS distinct_name;
SELECT pdb_cypher('WITH 1 AS distinct RETURN DISTINCT distinct AS v') AS distinct_both;
SELECT count(*) AS distinct_rows FROM pdb_cypher('UNWIND [1, 1, 2] AS x RETURN DISTINCT x');
SELECT pdb_cypher('WITH 1 AS exists RETURN exists AS v') AS exists_name;
SELECT pdb_cypher('RETURN EXISTS { MATCH (n) } AS v') AS exists_subquery;

-- Clause words serve as names, and the clause after them still parses as
-- a clause.
SELECT pdb_cypher('WITH 2 AS limit RETURN limit AS v ORDER BY limit LIMIT 1') AS limit_name;
SELECT pdb_cypher('WITH 1 AS order MATCH (n) WHERE order = 1 RETURN count(*) AS v') AS order_where;
SELECT pdb_cypher('RETURN [ends IN [1, 2] | ends * 10] AS v') AS comprehension_var;
SELECT pdb_cypher('RETURN reduce(ends = 0, starts IN [1, 2, 3] | ends + starts) AS v') AS reduce_vars;
SELECT pdb_cypher('RETURN all(ends IN [1, 2] WHERE ends > 0) AS v') AS quantifier_var;
SELECT pdb_cypher('CALL db.labels() YIELD label AS ends RETURN count(ends) AS v') AS yield_alias;
SELECT pdb_cypher('MATCH ends = ()-[]->() RETURN count(ends) AS v') AS path_var;

-- Writes through keyword-named variables.
SELECT pdb_cypher('CREATE (order:KwNameT {k: 1})-[limit:KW_NAME_R]->(return:KwNameT {k: 2}) RETURN order.k AS a, type(limit) AS t, return.k AS b') AS create_vars;
SELECT pdb_cypher('MATCH (order:KwNameT)-[limit:KW_NAME_R]->(return) SET return.seen = true RETURN return.seen AS v') AS set_var;
SELECT count(*) AS foreach_rows FROM pdb_cypher('FOREACH (ends IN [1, 2] | CREATE (:KwNameT {v: ends}))');
SELECT pdb_cypher('MATCH (where:KwNameT) DETACH DELETE where RETURN count(*) AS v') AS delete_var;

DROP FUNCTION kw_refusals();
DROP TABLE kw_positions;
DROP TABLE kw_names;

-- ============================================================================
-- Projection item forms: every WITH / RETURN item form parses and projects.
-- `*` may be followed by items: the star's names in scope, sorted by name
-- as Neo4j projects them, then the items; an item answering under a star
-- name takes its place.  pdb_cypher_bolt's result holds the column order
-- under the empty key "".
-- ============================================================================
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:V322P {x: 1, n: ''a''})-[:V322R]->(b:V322P {x: 2, n: ''b''})');

-- RETURN: items, DISTINCT items, *, *-and-items, DISTINCT *-and-items.
SELECT pdb_cypher_bolt('WITH 1 AS b, 2 AS a RETURN a, b', '{}') AS return_items;
SELECT pdb_cypher_bolt('UNWIND [1, 1] AS a RETURN DISTINCT a', '{}') AS return_distinct;
SELECT pdb_cypher('WITH 1 AS b, 2 AS a RETURN *') AS return_star;
SELECT pdb_cypher_bolt('WITH 1 AS b, 2 AS a RETURN *, a + b AS c', '{}') AS star_items;
SELECT pdb_cypher_bolt('UNWIND [1, 1] AS a RETURN DISTINCT *, a + 1 AS z', '{}') AS star_distinct;
-- An item under a star name takes its place; the item order is kept.
SELECT pdb_cypher_bolt('WITH 1 AS a, 2 AS b RETURN *, 7 AS c, 5 AS a', '{}') AS star_realias;
SELECT pdb_cypher_bolt('WITH 1 AS a RETURN *, a', '{}') AS star_and_name;
-- ORDER BY after DISTINCT * may name any variable the star projects; one
-- the star does not project is still out of scope.
SELECT * FROM pdb_cypher('UNWIND [2, 1, 2] AS x RETURN DISTINCT * ORDER BY x DESC');
SELECT * FROM pdb_cypher('UNWIND [2, 1, 2] AS x WITH x, 1 AS y WITH DISTINCT * ORDER BY y, x RETURN collect(x) AS c');
SELECT * FROM pdb_cypher('UNWIND [2, 1] AS x WITH x, 5 AS z WITH x RETURN DISTINCT * ORDER BY z');
-- Two items under one name are refused, as Neo4j refuses them.
SELECT pdb_cypher('WITH 1 AS a, 2 AS b RETURN *, 5 AS a, 6 AS a');
-- WITH: *, *-and-items, with a WHERE, with an aggregate, with ORDER BY.
SELECT pdb_cypher('MATCH (a:V322P) WITH * RETURN a.x AS x ORDER BY x') AS with_star;
SELECT pdb_cypher('MATCH (a:V322P) WITH *, a.x AS y RETURN y ORDER BY y') AS with_star_items;
SELECT pdb_cypher_bolt('UNWIND [1, 2, 3] AS a WITH *, a * 2 AS d WHERE d > 2 RETURN * ORDER BY a', '{}') AS with_star_where;
SELECT pdb_cypher_bolt('UNWIND [1, 1, 2] AS a WITH *, count(*) AS n RETURN * ORDER BY a', '{}') AS with_star_count;
SELECT j -> '' AS cols, j -> 'y' AS y
FROM pdb_cypher_bolt('MATCH (a:V322P) RETURN *, a.x AS y ORDER BY y DESC LIMIT 1', '{}') j;
-- A star over hidden names: a dropped by the WITH, the anonymous end node,
-- a comprehension's local.
SELECT pdb_cypher_bolt('MATCH (a:V322P)-->() WITH a.n AS n, a WITH n RETURN *, 1 AS one', '{}') AS star_hidden;
SELECT j -> '' AS cols, j -> 'l' AS l
FROM pdb_cypher_bolt('MATCH (a:V322P)-->() RETURN *, [k IN [1, 2] | k] AS l', '{}') j;
-- Relationships, paths, OPTIONAL MATCH and a subquery's names.
SELECT pdb_cypher_bolt('MATCH p = (a:V322P)-[r]->(b) RETURN *, type(r) AS t, length(p) AS len', '{}') ->'' AS star_kinds;
SELECT pdb_cypher_bolt('MATCH (a:V322P) OPTIONAL MATCH (a)-->(b) RETURN *, b IS NULL AS nob ORDER BY a.x', '{}') ->'' AS star_optional;
SELECT pdb_cypher_bolt('UNWIND [1, 2] AS a CALL { WITH a RETURN a * 10 AS t } RETURN *, t + 1 AS u ORDER BY a', '{}') AS star_subquery;
-- Two statements of one shape and other names, in one session: each
-- answers under its own names (the plan carries the star's names).
SELECT pdb_cypher_bolt('MATCH (a:V322P {x: 1}) RETURN *, a.x AS y', '{}') ->'' AS shape_a;
SELECT pdb_cypher_bolt('MATCH (q:V322P {x: 1}) RETURN *, q.x AS y', '{}') ->'' AS shape_q;
SELECT count(*) AS cleaned FROM pdb_cypher('MATCH (n:V322P) DETACH DELETE n');

-- A statement may not end with WITH, as Neo4j refuses it at compile time:
-- alone, with a WHERE, or as either part of a UNION.  Nothing runs, so the
-- SET before the WITH writes nothing.
SELECT pdb_cypher('CREATE (:V523W {k: 1})') IS NOT NULL AS created;
SELECT * FROM pdb_cypher('MATCH (n:V523W) WITH n');
SELECT * FROM pdb_cypher('MATCH (n:V523W) WITH n WHERE n.k = 1');
SELECT * FROM pdb_cypher('MATCH (n:V523W) SET n.k = 2 WITH n');
SELECT * FROM pdb_cypher('MATCH (n:V523W) RETURN n.k AS k UNION MATCH (n:V523W) WITH n.k AS k');
SELECT * FROM pdb_cypher('MATCH (n:V523W) WITH n.k AS k UNION MATCH (n:V523W) RETURN n.k AS k');
SELECT * FROM pdb_cypher('MATCH (n:V523W) RETURN n.k AS k');
-- A WITH before a RETURN, a FINISH or an update clause is unchanged.
SELECT * FROM pdb_cypher('MATCH (n:V523W) WITH n RETURN n.k AS k');
-- FINISH returns no row, even after a WITH or an aggregate whose rows it
-- runs; a write before it reports its stats row and nothing else.
SELECT count(*) AS finish_rows FROM pdb_cypher('MATCH (n:V523W) WITH n FINISH');
SELECT count(*) AS finish_agg_rows FROM pdb_cypher('MATCH (n:V523W) WITH count(n) AS c FINISH');
SELECT count(*) AS finish_union_rows
  FROM pdb_cypher('MATCH (n:V523W) WITH n FINISH UNION MATCH (n:V523W) WITH n FINISH');
SELECT r::jsonb ? '_mutation_stats' AS stats_row, r::jsonb ->> 'properties_set' AS set_before_finish
  FROM pdb_cypher('MATCH (n:V523W) WITH n SET n.f = 1 WITH n FINISH') r;
SELECT r::jsonb ->> 'properties_set' AS set_after_with
  FROM pdb_cypher('MATCH (n:V523W) WITH n SET n.k = 3') r;
SELECT count(*) AS cleaned FROM pdb_cypher('MATCH (n:V523W) DETACH DELETE n');

SELECT 'plexaridb_cypher_parse tests completed' as status;
