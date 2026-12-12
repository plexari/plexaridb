-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- GQL syntax in Cypher
-- The ISO/IEC 39075:2024 (GQL) forms the Cypher engine accepts, and the
-- Neo4j 5 path syntax: selectors, quantifiers and path modes.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE graph_id = 1;
DELETE FROM pdb_nodes WHERE graph_id = 1;
RESET client_min_messages;

-- Setup: Alice -> Bob -> Carol -> Alice (a KNOWS cycle) and Alice -> Acme
-- (WORKS_AT).
SELECT pdb_cypher('CREATE (:GQLTest:Person {name: "Alice", age: 30})');
SELECT pdb_cypher('CREATE (:GQLTest:Person {name: "Bob", age: 25})');
SELECT pdb_cypher('CREATE (:GQLTest:Person {name: "Carol", age: 35})');
SELECT pdb_cypher('CREATE (:GQLTest:Company {name: "Acme", founded: 2020})');
SELECT pdb_cypher('MATCH (a:GQLTest {name: "Alice"}), (b:GQLTest {name: "Bob"}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (b:GQLTest {name: "Bob"}), (c:GQLTest {name: "Carol"}) CREATE (b)-[:KNOWS]->(c)');
SELECT pdb_cypher('MATCH (c:GQLTest {name: "Carol"}), (a:GQLTest {name: "Alice"}) CREATE (c)-[:KNOWS]->(a)');
SELECT pdb_cypher('MATCH (a:GQLTest {name: "Alice"}), (co:GQLTest {name: "Acme"}) CREATE (a)-[:WORKS_AT]->(co)');

-- ==============================================================================
-- Section 1: LET clause (alias for WITH)
-- ==============================================================================
SELECT 'LET scalar' AS test;
SELECT * FROM pdb_cypher('LET 42 AS x RETURN x');

SELECT 'LET expression' AS test;
SELECT * FROM pdb_cypher('LET 2 + 3 AS sum RETURN sum');

SELECT 'LET multiple items' AS test;
SELECT * FROM pdb_cypher('LET "hello" AS greeting, 99 AS num RETURN greeting, num');

-- ==============================================================================
-- Section 2: FOR clause (alias for UNWIND)
-- ==============================================================================
SELECT 'FOR list' AS test;
SELECT * FROM pdb_cypher('FOR [1,2,3] AS x RETURN x');

SELECT 'FOR range' AS test;
SELECT * FROM pdb_cypher('FOR range(1,3) AS x RETURN x');

-- ==============================================================================
-- Section 3: FILTER clause (alias for WHERE)
-- ==============================================================================
SELECT 'FILTER after MATCH' AS test;
SELECT * FROM pdb_cypher('MATCH (n:GQLTest:Person) FILTER n.age > 28 RETURN n.name ORDER BY n.name');

-- ==============================================================================
-- Section 4: Path Semantics (TRAIL, WALK, ACYCLIC, SIMPLE)
-- ==============================================================================
SELECT 'TRAIL default' AS test;
SELECT count(*) AS trail_count FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*1..6]->(b) RETURN b');

SELECT 'TRAIL explicit' AS test;
SELECT count(*) AS trail_explicit FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*TRAIL 1..6]->(b) RETURN b');

SELECT 'WALK allows cycle traversal' AS test;
SELECT count(*) AS walk_count FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*WALK 1..6]->(b) RETURN b');

SELECT 'WALK > TRAIL on cycle' AS test;
SELECT
    (SELECT count(*) FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*WALK 1..6]->(b) RETURN b')) >
    (SELECT count(*) FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*TRAIL 1..6]->(b) RETURN b'))
    AS walk_more_than_trail;

SELECT 'ACYCLIC' AS test;
SELECT count(*) AS acyclic_count FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*ACYCLIC 1..6]->(b) RETURN b');

SELECT 'SIMPLE = ACYCLIC' AS test;
SELECT
    (SELECT count(*) FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*SIMPLE 1..6]->(b) RETURN b')) =
    (SELECT count(*) FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[*ACYCLIC 1..6]->(b) RETURN b'))
    AS simple_eq_acyclic;

-- A typed variable-length match follows only KNOWS relationships (the
-- three-node cycle) and not WORKS_AT; the type filter holds on every hop.
-- Under TRAIL, the walk from Alice reaches Bob, Carol and Alice again
-- (A->B->C->A): 3 rows.
SELECT 'TRAIL typed KNOWS' AS test;
SELECT count(*) AS trail_typed FROM pdb_cypher('MATCH (a:GQLTest {name: "Alice"})-[:KNOWS*1..6]->(b) RETURN b');

-- ==============================================================================
-- Section 5: Path Quantifiers (ANY SHORTEST, ALL SHORTEST, SHORTEST k)
-- ==============================================================================
SELECT 'ANY SHORTEST parses' AS test;
-- ANY SHORTEST returns one shortest path; when several are equally short
-- the choice is up to the implementation, so the test checks that one row
-- comes back rather than naming the neighbor.
SELECT count(*) AS any_shortest_rows FROM pdb_cypher('MATCH ANY SHORTEST (a:GQLTest {name: "Alice"})-[*1..5]->(b) RETURN b.name LIMIT 1');

SELECT 'ALL SHORTEST parses' AS test;
-- ORDER BY: equally short paths tie, and their order depends on how the
-- relationships are read (from the graph store or from the table), so the
-- query orders the names.  Alice is an end too: the shortest trail back
-- to her is Alice -> Bob -> Carol -> Alice.
SELECT * FROM pdb_cypher('MATCH ALL SHORTEST (a:GQLTest {name: "Alice"})-[*1..5]->(b) RETURN b.name ORDER BY b.name LIMIT 3');

SELECT 'SHORTEST k parses' AS test;
-- Up to two paths per end node: Acme twice (directly, and round the
-- Alice-Bob-Carol cycle), every other end once.
SELECT * FROM pdb_cypher('MATCH SHORTEST 2 (a:GQLTest {name: "Alice"})-[*1..5]->(b) RETURN b.name ORDER BY b.name');

-- ==============================================================================
-- Section 6: Label Expressions (OR, AND, NOT, wildcard)
-- ==============================================================================
SELECT 'Label OR' AS test;
SELECT count(*) AS or_count FROM pdb_cypher('MATCH (n:GQLTest:Person|Company) RETURN n');

SELECT 'Label AND (legacy colon)' AS test;
SELECT * FROM pdb_cypher('MATCH (n:GQLTest:Person) RETURN count(n) AS person_count');

SELECT 'Label NOT' AS test;
SELECT * FROM pdb_cypher('MATCH (n:!Company) WHERE n.name IN ["Alice", "Bob", "Acme"] RETURN n.name ORDER BY n.name');

SELECT 'Label wildcard' AS test;
SELECT count(*) AS wildcard_count FROM pdb_cypher('MATCH (n:%GQL) RETURN n');

-- ==============================================================================
-- Section 7: Inline WHERE in Patterns
-- ==============================================================================
SELECT 'Inline WHERE basic' AS test;
SELECT * FROM pdb_cypher('MATCH (n:GQLTest:Person WHERE n.age > 28) RETURN n.name ORDER BY n.name');

SELECT 'Inline WHERE + outer WHERE' AS test;
SELECT * FROM pdb_cypher('MATCH (n:GQLTest:Person WHERE n.age > 20) WHERE n.age < 32 RETURN n.name');

SELECT 'Inline WHERE + properties' AS test;
SELECT * FROM pdb_cypher('MATCH (n:GQLTest:Person {name: "Alice"} WHERE n.age > 20) RETURN n.age');

-- ==============================================================================
-- Section 8: Quantifier functions (any, all, none, single)
-- ==============================================================================
SELECT 'any() function' AS test;
SELECT * FROM pdb_cypher('RETURN any(x IN [1,2,3] WHERE x > 2) AS result');

SELECT 'all() function' AS test;
SELECT * FROM pdb_cypher('RETURN all(x IN [2,4,6] WHERE x % 2 = 0) AS result');

SELECT 'none() function' AS test;
SELECT * FROM pdb_cypher('RETURN none(x IN [1,3,5] WHERE x % 2 = 0) AS result');

SELECT 'single() function' AS test;
SELECT * FROM pdb_cypher('RETURN single(x IN [1,2,3] WHERE x = 2) AS result');

-- ==============================================================================
-- Section 9: GQL Token Lexing
-- ==============================================================================
SELECT 'GQL tokens lex correctly' AS test;
SELECT token_type FROM pdb_cypher_lex('LET FOR FILTER TRAIL WALK ACYCLIC SIMPLE SHORTEST')
WHERE token_type NOT IN ('EOF')
ORDER BY token_type;

-- ==============================================================================
-- Neo4j's shortestPath() and allShortestPaths()
--
-- shortestPath((a)-[*]-(b)) and allShortestPaths((a)-[*]-(b)) parse to the
-- same shape as `MATCH ANY SHORTEST` and `MATCH ALL SHORTEST`.
-- ==============================================================================
SELECT pdb_cypher('CREATE (:SP {n: "a"}), (:SP {n: "b"}), (:SP {n: "c"}), (:SP {n: "d"})');
SELECT pdb_cypher('MATCH (a:SP {n:"a"}), (b:SP {n:"b"}), (c:SP {n:"c"}), (d:SP {n:"d"}) CREATE (a)-[:E]->(b)-[:E]->(c)-[:E]->(d), (a)-[:E]->(d)');

SELECT pdb_cypher('MATCH p = shortestPath((a:SP {n:"a"})-[*]-(d:SP {n:"d"})) RETURN length(p) AS len, [n IN nodes(p) | n.n] AS path');
SELECT pdb_cypher('MATCH p = allShortestPaths((a:SP {n:"a"})-[*]-(d:SP {n:"d"})) RETURN length(p) AS len');
-- The GQL form gives the same answer.
SELECT pdb_cypher('MATCH ANY SHORTEST p = (a:SP {n:"a"})-[*]-(d:SP {n:"d"}) RETURN length(p) AS len');

SELECT pdb_cypher('MATCH (n:SP) DETACH DELETE n');

-- ==============================================================================
-- Neo4j 5 path syntax: a selector after `p =`, quantified relationships
-- (-[:T]->+, {m,n}), quantified path patterns ((()-[:T]->())+), and
-- SHORTEST k GROUPS.
--
-- 1. Neo4j's answers.  The chain copies one from the LDBC social network
--    data set: Comment 65970697666580 -REPLY_OF-> 65970697666572
--    -REPLY_OF-> 65970697666569 -REPLY_OF-> Post 65970697666564 (each
--    message replies once, so every path from the first comment is a
--    prefix of the chain).  `neo4j` is what Neo4j 5.26 answered for the
--    same query over that data.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v313_chain FROM pdb_cypher($q$
    CREATE (:V313C {id: 65970697666580})-[:V313R]->(:V313C {id: 65970697666572})
           -[:V313R]->(:V313C {id: 65970697666569})-[:V313R]->(:V313P {id: 65970697666564})$q$);
SELECT count(*) AS v313_diamond FROM pdb_cypher($q$
    CREATE (a:V313D {id: 10})-[:V313K]->(:V313D {id: 11})-[:V313K]->(d:V313D {id: 13}),
           (a)-[:V313K]->(:V313D {id: 12})-[:V313K]->(d)$q$);
RESET client_min_messages;

-- an answer as text; a refusal as its message up to the position
CREATE FUNCTION v313_ans(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    a text;
BEGIN
    SELECT coalesce(string_agg(r::text, ',' ORDER BY r::text), 'no rows')
      INTO a FROM pdb_cypher(q) r;
    RETURN a;
EXCEPTION WHEN others THEN
    RETURN 'error: ' || split_part(replace(SQLERRM, 'Cypher parse error: ', ''),
                                   ' at line', 1);
END
$$;
-- the plan, without the cache's hit-or-miss header
CREATE FUNCTION v313_plan(q text) RETURNS text
LANGUAGE sql AS $$
    SELECT regexp_replace(string_agg(r::text, ''),
                          'Cypher Query Plan \(cache: [a-z]+\)', '')
      FROM pdb_cypher('EXPLAIN ' || q) r
$$;

SELECT n, q, v313_ans(q) AS answer, v313_ans(q) = neo4j AS as_neo4j
FROM (VALUES
    (1,  $q$MATCH (c:V313C {id: 65970697666580})-[:V313R]->+(m) RETURN count(*) AS c$q$, '{"c": 3}'),
    (2,  $q$MATCH (c:V313C {id: 65970697666580})-[:V313R]->*(m) RETURN count(*) AS c$q$, '{"c": 4}'),
    (3,  $q$MATCH (c:V313C {id: 65970697666580})-[:V313R]->{2}(m) RETURN count(*) AS c$q$, '{"c": 1}'),
    (4,  $q$MATCH (c:V313C {id: 65970697666580})-[:V313R]->{1,2}(m) RETURN count(*) AS c$q$, '{"c": 2}'),
    (5,  $q$MATCH (c:V313C {id: 65970697666580})-[:V313R]->{,2}(m) RETURN count(*) AS c$q$, '{"c": 3}'),
    (6,  $q$MATCH (c:V313C {id: 65970697666580})-[:V313R]->{2,}(m) RETURN count(*) AS c$q$, '{"c": 2}'),
    (7,  $q$MATCH (c:V313C {id: 65970697666580})(()-[:V313R]->())+(m) RETURN count(*) AS c$q$, '{"c": 3}'),
    (8,  $q$MATCH (c:V313C {id: 65970697666580})(()-[:V313R]->()){1,2}(()-[:V313R]->())+(m) RETURN count(*) AS c$q$, '{"c": 3}'),
    (9,  $q$MATCH (m:V313P)<-[:V313R]-+(c:V313C {id: 65970697666580}) RETURN count(*) AS c$q$, '{"c": 1}'),
    (10, $q$MATCH p = SHORTEST 2 (c:V313C {id: 65970697666580})-[:V313R]->+(m:V313P) WITH length(p) AS l ORDER BY l RETURN collect(l) AS l$q$, '{"l": [3]}'),
    (11, $q$MATCH p = ANY SHORTEST (c:V313C {id: 65970697666580})-[:V313R]->+(m:V313P) WITH length(p) AS l ORDER BY l RETURN collect(l) AS l$q$, '{"l": [3]}'),
    (12, $q$MATCH p = ALL SHORTEST (c:V313C {id: 65970697666580})-[:V313R]->+(m:V313P) WITH length(p) AS l ORDER BY l RETURN collect(l) AS l$q$, '{"l": [3]}'),
    (13, $q$MATCH p = SHORTEST 1 GROUPS (c:V313C {id: 65970697666580})-[:V313R]->+(m:V313P) WITH length(p) AS l ORDER BY l RETURN collect(l) AS l$q$, '{"l": [3]}'),
    (14, $q$MATCH p = ANY (c:V313C {id: 65970697666580})-[:V313R]->+(m:V313P) WITH length(p) AS l ORDER BY l RETURN collect(l) AS l$q$, '{"l": [3]}'),
    (15, $q$MATCH p = ALL (c:V313C {id: 65970697666580})-[:V313R]->+(m) WITH length(p) AS l ORDER BY l RETURN collect(l) AS l$q$, '{"l": [1, 2, 3]}')
    ) AS t(n, q, neo4j)
ORDER BY n;

-- 2. Each form against its equivalent in the older syntax: the same answer and
--    the same plan.  On the diamond 10 -> 11|12 -> 13, two paths are
--    shortest: ANY gives one, ALL SHORTEST and SHORTEST GROUPS both, ALL
--    every path.
SELECT n, v313_ans(q) AS answer, v313_ans(q) = v313_ans(eq) AS same_answer,
       v313_plan(q) = v313_plan(eq) AS same_plan
FROM (VALUES
    (1, $q$MATCH (a:V313D {id: 10})-[:V313K]->{1,2}(b) RETURN count(*) AS c$q$,
        $q$MATCH (a:V313D {id: 10})-[:V313K*1..2]->(b) RETURN count(*) AS c$q$),
    (2, $q$MATCH (a:V313D {id: 10})-->+(b) RETURN count(*) AS c$q$,
        $q$MATCH (a:V313D {id: 10})-[*1..]->(b) RETURN count(*) AS c$q$),
    (3, $q$MATCH (a:V313D {id: 13})<-[:V313K]-{2}(b) RETURN count(*) AS c$q$,
        $q$MATCH (a:V313D {id: 13})<-[:V313K*2]-(b) RETURN count(*) AS c$q$),
    (4, $q$MATCH (a:V313D {id: 11})-[r:V313K]-+(b) RETURN size(r) AS s ORDER BY s$q$,
        $q$MATCH (a:V313D {id: 11})-[r:V313K*1..]-(b) RETURN size(r) AS s ORDER BY s$q$),
    (5, $q$MATCH (()-[:V313K]->()){2} RETURN count(*) AS c$q$,
        $q$MATCH ()-[:V313K*2]->() RETURN count(*) AS c$q$),
    (6, $q$MATCH p = ANY SHORTEST (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN length(p) AS l$q$,
        $q$MATCH ANY SHORTEST p = (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN length(p) AS l$q$),
    (7, $q$MATCH p = ALL SHORTEST PATHS (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN length(p) AS l$q$,
        $q$MATCH ALL SHORTEST p = (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN length(p) AS l$q$),
    (8, $q$MATCH p = SHORTEST GROUPS (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN length(p) AS l$q$,
        $q$MATCH ALL SHORTEST p = (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN length(p) AS l$q$),
    (9, $q$MATCH p = SHORTEST 2 (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN length(p) AS l$q$,
        $q$MATCH SHORTEST 2 p = (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN length(p) AS l$q$),
    (10, $q$MATCH p = ANY (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN length(p) AS l$q$,
         $q$MATCH ANY SHORTEST p = (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN length(p) AS l$q$),
    (11, $q$MATCH ANY 2 (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN a.id AS a$q$,
         $q$MATCH SHORTEST 2 (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN a.id AS a$q$),
    (12, $q$MATCH p = ALL (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN length(p) AS l$q$,
         $q$MATCH p = (a:V313D {id: 10})-[:V313K*]->(b:V313D {id: 13}) RETURN length(p) AS l$q$)
    ) AS t(n, q, eq)
ORDER BY n;

-- 3. Refused, by name: what Neo4j refuses, and what no plan here can do
--    (SHORTEST k GROUPS for k > 1, quantified path patterns that bind or
--    filter the nodes inside a repetition).
SELECT n, v313_ans(q) AS answer
FROM (VALUES
    (1, $q$MATCH p = SHORTEST 2 GROUPS (a:V313D {id: 10})-[:V313K]->+(b:V313D {id: 13}) RETURN 1 AS x$q$),
    (2, $q$MATCH (a:V313D {id: 10})((x)-[:V313K]->(y))+(b) RETURN count(*) AS c$q$),
    (3, $q$MATCH (a:V313D {id: 10})((:V313D)-[:V313K]->(:V313D))+(b) RETURN count(*) AS c$q$),
    (4, $q$MATCH (a:V313D {id: 10})(()-[:V313K]->()-[:V313K]->())+(b) RETURN count(*) AS c$q$),
    (5, $q$MATCH (a:V313D {id: 10})(()-[:V313K]->())(b) RETURN count(*) AS c$q$),
    (6, $q$MATCH (a:V313D {id: 10})-[:V313K]->{0}(b) RETURN count(*) AS c$q$),
    (7, $q$MATCH (a:V313D {id: 10})-[:V313K]->{3,1}(b) RETURN count(*) AS c$q$),
    (8, $q$MATCH (a:V313D {id: 10})-[:V313K*]->+(b) RETURN count(*) AS c$q$),
    (9, $q$MATCH p = SHORTEST 2 (a:V313D {id: 10})-[:V313K]->+(b), (c:V313D) RETURN 1 AS x$q$),
    (10, $q$MATCH ANY SHORTEST p = SHORTEST 2 (a:V313D {id: 10})-[:V313K]->+(b) RETURN 1 AS x$q$),
    (11, $q$CREATE p = SHORTEST 1 (a:V313Z)-[:V313K]->(b:V313Z) RETURN 1 AS x$q$),
    (12, $q$MATCH p = SHORTEST 1 shortestPath((a:V313D {id: 10})-[:V313K*]->(b)) RETURN 1 AS x$q$)
    ) AS t(n, q)
ORDER BY n;

DROP FUNCTION v313_plan(text);
DROP FUNCTION v313_ans(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:V313C OR n:V313P OR n:V313D DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- A path selector selects over every path pattern: per pair of end nodes,
-- for fixed-length relationships and for paths of several relationships
-- too, not only over a single variable-length one.  SHORTEST 1 over two
-- parallel edges answers one of them, and a selective selector beside
-- another path pattern is refused, as Neo4j refuses it.
--
-- 1. Neo4j's answers.  The LDBC social network persons 32985349296547 and
--    13194139547254 have three common friends and no edge between them;
--    the KNOWS edges are copied with their directions.  `neo4j` is what
--    Neo4j 5.26 answered over that data.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v323_knows FROM pdb_cypher($q$
    CREATE (a:V323P {id: 32985349296547}), (b:V323P {id: 13194139547254}),
           (m1:V323P {id: 4398046589864}), (m2:V323P {id: 4398046634345}),
           (m3:V323P {id: 26388279484332}),
           (m1)-[:V323K]->(a), (m1)-[:V323K]->(b), (m2)-[:V323K]->(a),
           (m2)-[:V323K]->(b), (m3)-[:V323K]->(a), (b)-[:V323K]->(m3)$q$);
RESET client_min_messages;

SELECT n, r->>'c' AS answer, r->>'c' = neo4j AS as_neo4j
FROM (VALUES
    (1, 'MATCH SHORTEST 1 (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (2, 'MATCH ANY SHORTEST (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (3, 'MATCH ALL SHORTEST (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '3'),
    (4, 'MATCH SHORTEST 2 (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '2'),
    (5, 'MATCH (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '3'),
    (6, 'MATCH p = SHORTEST 2 (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '2'),
    (7, 'MATCH p = ANY 2 (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '2'),
    (8, 'MATCH p = SHORTEST 1 GROUPS (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '3'),
    (9, 'UNWIND [1, 2] AS x MATCH SHORTEST 1 (a:V323P {id: 32985349296547})-[:V323K]-(m)-[:V323K]-(b:V323P {id: 13194139547254}) RETURN count(*) AS c', '2')
    ) AS t(n, q, neo4j)
CROSS JOIN LATERAL pdb_cypher(t.q) r
ORDER BY n;

-- 2. Every selector over every shape, before the pattern and after
--    `p =`, against an oracle with no selector: the same pattern's paths,
--    their lengths sorted per pair of ends, cut as the selector cuts (the
--    k shortest; every shortest; all).  Answers compare as the multiset of
--    (start, end, length).  Shapes: one fixed relationship (two of them
--    parallel), two fixed, fixed then variable-length, two
--    variable-length -- selected after the pattern -- and a single
--    variable-length relationship, which its own walk selects: to any end,
--    to an end pattern and to a node an earlier MATCH bound, with lower
--    bounds 0, 1, 2 and 3.  The MATCH's WHERE
--    filters the selected paths (GQL places it after the selector, and
--    Neo4j 5.26 answers so: see "A selector over one variable-length
--    relationship" below), so the oracle applies it to the cut; the
--    conditions read only lengths and ends, which every tied path shares.
--    ANY and ALL before the pattern take no path variable, so they are
--    swept after `p =`.
--    Graph: V323N 1..5, 1->2 twice, 1->3, 2->3, 2->4, 3->4, 3->5, 4->5.
SET client_min_messages TO warning;
SELECT count(*) AS v323_graph FROM pdb_cypher($q$
    CREATE (n1:V323N {i: 1}), (n2:V323N {i: 2}), (n3:V323N {i: 3}),
           (n4:V323N {i: 4}), (n5:V323N {i: 5}),
           (n1)-[:V323E]->(n2), (n1)-[:V323E]->(n2), (n1)-[:V323E]->(n3),
           (n2)-[:V323E]->(n3), (n2)-[:V323E]->(n4), (n3)-[:V323E]->(n4),
           (n3)-[:V323E]->(n5), (n4)-[:V323E]->(n5)$q$);
RESET client_min_messages;

CREATE FUNCTION v323_bag(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    a text;
BEGIN
    SELECT coalesce(string_agg(r->>'r', ',' ORDER BY r->>'r'), 'none')
      INTO a FROM pdb_cypher(q) r;
    RETURN a;
EXCEPTION WHEN others THEN
    RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END
$$;

CREATE TEMP TABLE v323_sweep AS
SELECT s.shape, x.sel, w.pos,
       v323_bag(s.pre || CASE w.pos
           WHEN 'before' THEN 'MATCH ' || x.sel || ' p = ' || s.pat
           ELSE 'MATCH p = ' || x.sel || ' ' || s.pat END
         || CASE WHEN s.cond <> '' THEN ' WHERE ' || s.cond ELSE '' END
         || ' RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + toString(length(p)) AS r') AS answer,
       v323_bag(s.pre || 'MATCH p = ' || s.pat
         || ' WITH a, b, length(p) AS l ORDER BY l WITH a, b, collect(l) AS ls UNWIND '
         || CASE x.cut WHEN 'k' THEN 'ls[0..' || x.k || ']'
                       WHEN 'min' THEN '[v IN ls WHERE v = ls[0]]'
                       ELSE 'ls' END
         || ' AS l'
         || CASE WHEN s.cut_cond <> '' THEN ' WITH a, b, l WHERE ' || s.cut_cond ELSE '' END
         || ' RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + toString(l) AS r') AS oracle
FROM (VALUES
        ('fixed 1', '', '(a:V323N {i: 1})-[:V323E]->(b:V323N)', '', ''),
        ('fixed 2', '', '(a:V323N {i: 1})-[:V323E]->(:V323N)-[:V323E]->(b:V323N)', '', ''),
        ('mixed',   '', '(a:V323N {i: 1})-[:V323E]->(m)-[:V323E*1..3]->(b:V323N)', '', ''),
        ('two walks', '', '(a:V323N {i: 1})-[:V323E*1..2]->(m)-[:V323E]->{1,2}(b:V323N)', '', ''),
        ('walk 0..',    '', '(a:V323N {i: 1})-[r:V323E*0..]->(b:V323N)', '', ''),
        ('walk 1..',    '', '(a:V323N {i: 1})-[r:V323E*]->(b:V323N)', '', ''),
        ('walk 2..',    '', '(a:V323N {i: 1})-[r:V323E*2..]->(b:V323N)', '', ''),
        ('walk 3..',    '', '(a:V323N {i: 1})-[r:V323E]->{3,}(b:V323N)', '', ''),
        ('walk 0.. 5',  '', '(a:V323N {i: 1})-[r:V323E*0..]->(b:V323N {i: 5})', '', ''),
        ('walk 1.. 5',  '', '(a:V323N {i: 1})-[r:V323E]->+(b:V323N {i: 5})', '', ''),
        ('walk 2.. 5',  '', '(a:V323N {i: 1})-[r:V323E*2..]->(b:V323N {i: 5})', '', ''),
        ('walk 3.. 5',  '', '(a:V323N {i: 1})-[r:V323E*3..]->(b:V323N {i: 5})', '', ''),
        ('walk 0.. bound 5', 'MATCH (b:V323N {i: 5}) ', '(a:V323N {i: 1})-[r:V323E*0..]->(b)', '', ''),
        ('walk 2.. bound 4', 'MATCH (b:V323N {i: 4}) ', '(a:V323N {i: 1})-[r:V323E*2..]->(b)', '', ''),
        ('walk 1.. end in WHERE', '', '(a:V323N {i: 1})-[r:V323E*]->(b:V323N)', 'b.i = 4', 'b.i = 4'),
        ('walk 1.. WHERE size',   '', '(a:V323N {i: 1})-[r:V323E*]->(b:V323N)', 'size(r) <> 2', 'l <> 2'),
        ('walk 0.. 5 WHERE size', '', '(a:V323N {i: 1})-[r:V323E*0..]->(b:V323N {i: 5})', 'size(r) > 2', 'l > 2'),
        ('walk 2.. WHERE length', '', '(a:V323N {i: 1})-[r:V323E*2..]->(b:V323N)', 'length(p) < 3', 'l < 3')
     ) AS s(shape, pre, pat, cond, cut_cond)
CROSS JOIN (VALUES
        ('SHORTEST 1', 'k', 1), ('SHORTEST 2', 'k', 2), ('ANY SHORTEST', 'k', 1),
        ('ALL SHORTEST', 'min', 0), ('ANY', 'k', 1), ('ANY 2', 'k', 2),
        ('SHORTEST GROUPS', 'min', 0), ('ALL', 'all', 0)
     ) AS x(sel, cut, k)
CROSS JOIN (VALUES ('before'), ('after')) AS w(pos)
WHERE NOT (w.pos = 'before' AND x.sel IN ('ANY', 'ALL'));

SELECT count(*) AS combinations,
       count(*) FILTER (WHERE answer = oracle) AS as_oracle
FROM v323_sweep;
-- any combination that does not (none)
SELECT shape, sel, pos, answer, oracle FROM v323_sweep
WHERE answer IS DISTINCT FROM oracle ORDER BY shape, sel, pos;

-- 3. A selective selector selects over one path pattern: beside another
--    it is refused, before the pattern and after `p =`, as Neo4j refuses
--    it; ALL selects nothing and stays allowed.
SELECT v323_bag('MATCH SHORTEST 1 (a:V323N {i: 1})-[:V323E]->(b:V323N {i: 2}), (c:V323N) RETURN 1 AS r') AS before_pattern,
       v323_bag('MATCH p = SHORTEST 1 (a:V323N {i: 1})-[:V323E]->(b:V323N {i: 2}), (c:V323N) RETURN 1 AS r') AS after_p,
       v323_bag('MATCH ALL (a:V323N {i: 1})-[:V323E]->(b:V323N {i: 2}), (c:V323N {i: 5}) RETURN toString(b.i) AS r') AS all_beside;

DROP TABLE v323_sweep;
DROP FUNCTION v323_bag(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:V323P OR n:V323N DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- A relationship pattern's inline WHERE, -[r:T WHERE pred]->: on a single
-- relationship it is a conjunct of the WHERE of the MATCH (subquery,
-- comprehension) that owns the pattern; on a quantified one it holds for
-- each relationship of the walk, as all(x IN r WHERE pred) does, and a
-- selector on that walk chooses among the paths it leaves.  A node
-- pattern's, (n WHERE pred), is a conjunct of that WHERE in every position
-- of the path, not only on the node a scan starts from; CREATE refuses it.
--
-- 1. Neo4j's answers.  The persons of the path-selector section above and
--    their KNOWS edges, with the edges' creationDate as Neo4j holds them;
--    `neo4j` is what Neo4j 5.26 answered over that data.  Every length-2
--    path between the two runs through these three friends and none is
--    shorter, so the selections are Neo4j's too.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v324_knows FROM pdb_cypher($q$
    CREATE (a:V324P {id: 32985349296547}), (b:V324P {id: 13194139547254}),
           (m1:V324P {id: 4398046589864}), (m2:V324P {id: 4398046634345}),
           (m3:V324P {id: 26388279484332}),
           (m1)-[:V324K {creationDate: 1345240175650}]->(a),
           (m1)-[:V324K {creationDate: 1297267758262}]->(b),
           (m2)-[:V324K {creationDate: 1346569856434}]->(a),
           (m2)-[:V324K {creationDate: 1297553387996}]->(b),
           (m3)-[:V324K {creationDate: 1346801513311}]->(a),
           (b)-[:V324K {creationDate: 1331439122655}]->(m3)$q$);
RESET client_min_messages;

SELECT n, r->>'c' AS answer, r->>'c' = neo4j AS as_neo4j
FROM (VALUES
    (1, 'MATCH (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1300000000000]-(m)-[s:V324K WHERE s.creationDate > 1300000000000]-(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (2, 'MATCH (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > s.creationDate]-(m)-[s:V324K]-(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '3'),
    (3, 'MATCH (a:V324P {id: 32985349296547})-[:V324K WHERE m.id > 5000000000000]-(m)-[:V324K]-(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (4, 'MATCH p = ANY SHORTEST (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1300000000000]-+(b:V324P {id: 13194139547254}) RETURN [n IN nodes(p) | n.id][1] AS c', '26388279484332'),
    (5, 'MATCH ANY SHORTEST (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1300000000000]-+(b:V324P {id: 13194139547254}) RETURN size(r) AS c', '2'),
    (6, 'MATCH p = ALL SHORTEST (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1297400000000]-+(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '2'),
    (7, 'MATCH p = SHORTEST 1 (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1297400000000]-+(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (8, 'MATCH (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1300000000000]-{2}(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (9, 'MATCH (a:V324P {id: 32985349296547}) (()-[r:V324K WHERE r.creationDate > 1297400000000]-()){2} (b:V324P {id: 13194139547254}) RETURN count(*) AS c', '2'),
    (10, 'MATCH (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate > 1300000000000]-{1,2}(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (11, 'MATCH (a:V324P {id: 32985349296547}), (m:V324P {id: 26388279484332}) OPTIONAL MATCH (a)-[r:V324K WHERE r.creationDate > 1346801513311]-(m) RETURN count(r) AS c', '0'),
    (12, 'MATCH (m:V324P) WHERE m.id IN [4398046589864, 4398046634345, 26388279484332] AND EXISTS { (m)-[r:V324K WHERE r.creationDate > 1300000000000]-(b:V324P {id: 13194139547254}) } RETURN count(*) AS c', '1'),
    (13, 'MATCH (m:V324P) WHERE m.id IN [4398046589864, 4398046634345, 26388279484332] RETURN sum(COUNT { (m)-[r:V324K WHERE r.creationDate > 1300000000000]-(:V324P {id: 32985349296547}) }) AS c', '3'),
    (14, 'MATCH (b:V324P {id: 13194139547254}) RETURN size([(b)-[r:V324K WHERE r.creationDate > 1297400000000]-(m) WHERE m.id IN [4398046589864, 4398046634345, 26388279484332] | m.id]) AS c', '2'),
    (15, 'MATCH ANY SHORTEST (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate < 1346700000000]-+(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (16, 'MATCH p = SHORTEST 1 (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate < 1346700000000]-+(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (17, 'MATCH p = ANY SHORTEST (a:V324P {id: 32985349296547})-[r:V324K WHERE r.creationDate IN [1346569856434, 1297553387996]]-+(b:V324P {id: 13194139547254}) RETURN [n IN nodes(p) | n.id][1] AS c', '4398046634345'),
    (18, 'MATCH (a:V324P {id: 32985349296547})-[:V324K]-(m WHERE m.id > 5000000000000)-[:V324K]-(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '1'),
    (19, 'MATCH (m:V324P WHERE m.id IN [4398046589864, 4398046634345, 26388279484332])-[:V324K]-(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '3'),
    (20, 'MATCH (a:V324P {id: 32985349296547}) OPTIONAL MATCH (a)-[:V324K]-(m WHERE m.id = 26388279484332) RETURN count(m) AS c', '1'),
    (21, 'MATCH p = shortestPath((a:V324P {id: 32985349296547})-[:V324K*]-(b:V324P WHERE b.id = 13194139547254)) RETURN length(p) AS c', '2'),
    (22, 'MATCH ANY SHORTEST (a:V324P {id: 32985349296547})-[:V324K]-+(b:V324P WHERE b.id = 13194139547254) RETURN count(*) AS c', '1'),
    (23, 'MATCH (a:V324P {id: 32985349296547}) RETURN COUNT { (a)-[:V324K]-(m WHERE m.id IN [4398046589864, 4398046634345]) } AS c', '2'),
    (24, 'MATCH (a:V324P {id: 32985349296547})-[r:V324K]-(m WHERE r.creationDate > 1346000000000)-[:V324K]-(b:V324P {id: 13194139547254}) RETURN count(*) AS c', '2'),
    (25, 'MATCH (m:V324P WHERE m.id % 2 = 0 AND m.id IN [4398046589864, 4398046634345, 26388279484332])-[:V324K]-(a:V324P {id: 32985349296547}) RETURN count(*) AS c', '2')
    ) AS t(n, q, neo4j)
CROSS JOIN LATERAL pdb_cypher(t.q) r
ORDER BY n;

-- 2. Every inline form against its equivalent (the rule): the same
--    pattern with the predicate as a trailing WHERE (a single
--    relationship) or as all(x IN r WHERE pred) (a quantified one).
--    Answers compare as the multiset of rows.  `@` in a predicate is the
--    relationship.  Graph: V324N 1..5, weights w on 1->2 (1 and -1),
--    1->3 (2), 2->3 (3), 2->4 (-2), 3->4 (4), 3->5 (0), 4->5 (5), and a
--    2->5 relationship with no w.
SET client_min_messages TO warning;
SELECT count(*) AS v324_graph FROM pdb_cypher($q$
    CREATE (n1:V324N {i: 1}), (n2:V324N {i: 2}), (n3:V324N {i: 3}),
           (n4:V324N {i: 4}), (n5:V324N {i: 5}),
           (n1)-[:V324T {w: 1}]->(n2), (n1)-[:V324T {w: -1}]->(n2),
           (n1)-[:V324T {w: 2}]->(n3), (n2)-[:V324T {w: 3}]->(n3),
           (n2)-[:V324T {w: -2}]->(n4), (n3)-[:V324T {w: 4}]->(n4),
           (n3)-[:V324T {w: 0}]->(n5), (n4)-[:V324T {w: 5}]->(n5),
           (n2)-[:V324T]->(n5)$q$);
RESET client_min_messages;

CREATE FUNCTION v324_bag(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    a text;
BEGIN
    SELECT coalesce(string_agg(r->>'r', ',' ORDER BY r->>'r'), 'none')
      INTO a FROM pdb_cypher(q) r;
    RETURN a;
EXCEPTION WHEN others THEN
    RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END
$$;

CREATE TEMP TABLE v324_preds(pname, pred, rendered) AS VALUES
    ('w > 0',        '@.w > 0',               true),
    ('w in list',    '@.w IN [1, 2, 3, 4]',   true),
    ('w in range',   '@.w >= 0 AND @.w < 4',  true),
    ('missing',      '@.missing > 0',         true),
    ('reads a',      '@.w > a.i - 1',         false),
    ('reads b',      '@.w < b.i',             false),
    ('expression',   '@.w % 2 = 0',           false),
    ('not',          'NOT (@.w = 1)',         false),
    ('w is null',    '@.w IS NULL',           false);

-- single relationships: inline against the trailing WHERE
CREATE TEMP TABLE v324_single AS
SELECT s.shape, x.pname,
       v324_bag(replace(s.pat, '{W}', ' WHERE ' || replace(x.pred, '@', 'r'))
                || ' RETURN toString(a.i) + '':'' + coalesce(toString(b.i), ''-'') + '':'' + coalesce(toString(r.w), ''-'') AS r') AS inline,
       v324_bag(replace(s.pat, '{W}', '') || ' WHERE ' || replace(x.pred, '@', 'r')
                || ' RETURN toString(a.i) + '':'' + coalesce(toString(b.i), ''-'') + '':'' + coalesce(toString(r.w), ''-'') AS r') AS equivalent
FROM (VALUES
        ('outgoing',     'MATCH (a:V324N)-[r:V324T{W}]->(b:V324N)'),
        ('incoming',     'MATCH (a:V324N)<-[r:V324T{W}]-(b:V324N)'),
        ('undirected',   'MATCH (a:V324N {i: 2})-[r:V324T{W}]-(b:V324N)'),
        ('first of two', 'MATCH (a:V324N)-[r:V324T{W}]->(m:V324N)-[s:V324T]->(b:V324N)'),
        ('optional',     'MATCH (a:V324N) OPTIONAL MATCH (a)-[r:V324T{W}]->(b:V324N)')
     ) AS s(shape, pat)
CROSS JOIN v324_preds x;

-- quantified relationships: inline against all(x IN r WHERE pred)
CREATE TEMP TABLE v324_walk AS
SELECT s.shape, x.pname,
       v324_bag(replace(s.pat, '{W}', ' WHERE ' || replace(x.pred, '@', 'r'))
                || ' RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + reduce(t = '''', e IN r | t + coalesce(toString(e.w), ''n'') + '';'') AS r') AS inline,
       v324_bag(replace(s.pat, '{W}', '') || ' WHERE all(x IN r WHERE ' || replace(x.pred, '@', 'x') || ')'
                || ' RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + reduce(t = '''', e IN r | t + coalesce(toString(e.w), ''n'') + '';'') AS r') AS equivalent
FROM (VALUES
        ('one or more',  'MATCH (a:V324N {i: 1})-[r:V324T{W}]->+(b:V324N)'),
        ('one or two',   'MATCH (a:V324N {i: 1})-[r:V324T{W}]->{1,2}(b:V324N)'),
        ('zero or more', 'MATCH (a:V324N {i: 1})-[r:V324T{W}]->*(b:V324N)'),
        ('exactly two',  'MATCH (a:V324N {i: 1})-[r:V324T{W}]->{2}(b:V324N)'),
        ('undirected',   'MATCH (a:V324N {i: 3})-[r:V324T{W}]-{1,2}(b:V324N)'),
        ('path pattern', 'MATCH (a:V324N {i: 1}) (()-[r:V324T{W}]->()){1,2} (b:V324N)'),
        ('after p =',    'MATCH p = (a:V324N {i: 1})-[r:V324T{W}]->{1,3}(b:V324N)')
     ) AS s(shape, pat)
CROSS JOIN v324_preds x;

SELECT 'single' AS kind, count(*) AS combinations,
       count(*) FILTER (WHERE inline = equivalent) AS as_equivalent,
       count(*) FILTER (WHERE inline LIKE 'error%') AS errors,
       count(DISTINCT inline) AS distinct_answers
FROM v324_single
UNION ALL
SELECT 'quantified', count(*), count(*) FILTER (WHERE inline = equivalent),
       count(*) FILTER (WHERE inline LIKE 'error%'), count(DISTINCT inline)
FROM v324_walk;
-- any combination that is not (none)
SELECT 'single' AS kind, shape, pname, inline, equivalent FROM v324_single
WHERE inline IS DISTINCT FROM equivalent
UNION ALL
SELECT 'quantified', shape, pname, inline, equivalent FROM v324_walk
WHERE inline IS DISTINCT FROM equivalent
ORDER BY 1, 2, 3;

-- node patterns, in every position: inline against the trailing WHERE.
-- `@` is the node; `rel` says what r is in the shape (one relationship,
-- a walk's list, or none), and a predicate reading r.w runs only where r
-- is one relationship.
CREATE TEMP TABLE v324_node_preds(pname, pred, reads_r) AS VALUES
    ('i > 2',        '@.i > 2',                  false),
    ('i in list',    '@.i IN [1, 3, 5]',         false),
    ('expression',   '@.i % 2 = 0',              false),
    ('reads ends',   '@.i * 2 > a.i + b.i',      false),
    ('reads r',      '@.i > r.w',                true),
    ('missing',      '@.missing = 1',            false),
    ('not',          'NOT (@.i = 2)',            false),
    ('label',        '@:V324N AND @.i <> 4',     false);

CREATE TEMP TABLE v324_node AS
SELECT s.shape, x.pname,
       v324_bag(replace(s.pat, '{N}', ' WHERE ' || replace(x.pred, '@', s.nvar))
                || ' RETURN toString(a.i) + '':'' + coalesce(toString(b.i), ''-'') AS r') AS inline,
       v324_bag(replace(s.pat, '{N}', '') || ' WHERE ' || replace(x.pred, '@', s.nvar)
                || ' RETURN toString(a.i) + '':'' + coalesce(toString(b.i), ''-'') AS r') AS equivalent
FROM (VALUES
        ('start',            'MATCH (a:V324N{N})-[r:V324T]->(b:V324N)',                         'a', 'one'),
        ('end',              'MATCH (a:V324N)-[r:V324T]->(b:V324N{N})',                         'b', 'one'),
        ('end, no label',    'MATCH (a:V324N {i: 1})-[r:V324T]->(b{N})',                        'b', 'one'),
        ('middle',           'MATCH (a:V324N)-[r:V324T]->(m:V324N{N})-[s:V324T]->(b:V324N)',    'm', 'one'),
        ('lone node',        'MATCH (a:V324N {i: 2}), (b:V324N{N})',                            'b', 'none'),
        ('bound earlier',    'MATCH (b:V324N) MATCH (a:V324N)-[r:V324T]->(b{N})',               'b', 'one'),
        ('optional end',     'MATCH (a:V324N) OPTIONAL MATCH (a)-[r:V324T]->(b:V324N{N})',      'b', 'one'),
        ('optional start',   'MATCH (a:V324N) OPTIONAL MATCH (a{N})-[r:V324T]->(b:V324N)',      'a', 'one'),
        ('walk end',         'MATCH (a:V324N {i: 1})-[r:V324T*]->(b:V324N{N})',                 'b', 'walk'),
        ('shortestPath end', 'MATCH p = shortestPath((a:V324N {i: 1})-[r:V324T*]->(b:V324N{N}))', 'b', 'walk'),
        ('selector end',     'MATCH ANY SHORTEST (a:V324N {i: 1})-[r:V324T]->+(b:V324N{N})',    'b', 'walk')
     ) AS s(shape, pat, nvar, rel)
CROSS JOIN v324_node_preds x
WHERE NOT (x.reads_r AND s.rel <> 'one');

-- and where a pattern sits in a subquery, a comprehension or beside
-- another, or names no node
CREATE TEMP TABLE v324_node_forms AS
SELECT f.form, v324_bag(f.inline) AS inline, v324_bag(f.equivalent) AS equivalent
FROM (VALUES
    ('EXISTS pattern',
     $c$MATCH (a:V324N) WHERE EXISTS { (a)-[:V324T]->(b WHERE b.i > 3) } RETURN toString(a.i) AS r$c$,
     $c$MATCH (a:V324N) WHERE EXISTS { (a)-[:V324T]->(b) WHERE b.i > 3 } RETURN toString(a.i) AS r$c$),
    ('EXISTS MATCH',
     $c$MATCH (a:V324N) WHERE EXISTS { MATCH (a)-[:V324T]->(b WHERE b.i > 3) } RETURN toString(a.i) AS r$c$,
     $c$MATCH (a:V324N) WHERE EXISTS { MATCH (a)-[:V324T]->(b) WHERE b.i > 3 } RETURN toString(a.i) AS r$c$),
    ('COUNT',
     $c$MATCH (a:V324N) RETURN toString(a.i) + ':' + toString(COUNT { (a)-[:V324T]->(b WHERE b.i % 2 = 1) }) AS r$c$,
     $c$MATCH (a:V324N) RETURN toString(a.i) + ':' + toString(COUNT { (a)-[:V324T]->(b) WHERE b.i % 2 = 1 }) AS r$c$),
    ('comprehension',
     $c$MATCH (a:V324N) RETURN toString(a.i) + ':' + toString(size([(a)-[:V324T]->(b WHERE b.i > 2) | b.i])) AS r$c$,
     $c$MATCH (a:V324N) RETURN toString(a.i) + ':' + toString(size([(a)-[:V324T]->(b) WHERE b.i > 2 | b.i])) AS r$c$),
    ('CALL subquery',
     $c$MATCH (a:V324N) CALL { WITH a MATCH (a)-[:V324T]->(b WHERE b.i > 3) RETURN count(b) AS n } RETURN toString(a.i) + ':' + toString(n) AS r$c$,
     $c$MATCH (a:V324N) CALL { WITH a MATCH (a)-[:V324T]->(b) WHERE b.i > 3 RETURN count(b) AS n } RETURN toString(a.i) + ':' + toString(n) AS r$c$),
    ('anonymous node',
     $c$MATCH (a:V324N)-[:V324T]->(WHERE a.i < 2)-[:V324T]->(b:V324N) RETURN toString(a.i) + ':' + toString(b.i) AS r$c$,
     $c$MATCH (a:V324N)-[:V324T]->()-[:V324T]->(b:V324N) WHERE a.i < 2 RETURN toString(a.i) + ':' + toString(b.i) AS r$c$),
    ('FILTER keyword',
     $c$MATCH (a:V324N FILTER a.i > 3) RETURN toString(a.i) AS r$c$,
     $c$MATCH (a:V324N) WHERE a.i > 3 RETURN toString(a.i) AS r$c$),
    ('two paths',
     $c$MATCH (a:V324N WHERE a.i = 1)-[:V324T]->(b:V324N), (c:V324N WHERE c.i > b.i) RETURN toString(b.i) + ':' + toString(c.i) AS r$c$,
     $c$MATCH (a:V324N)-[:V324T]->(b:V324N), (c:V324N) WHERE a.i = 1 AND c.i > b.i RETURN toString(b.i) + ':' + toString(c.i) AS r$c$),
    ('node and relationship',
     $c$MATCH (a:V324N WHERE a.i < 3)-[r:V324T WHERE r.w > 0]->(b WHERE b.i > a.i + 1) RETURN toString(a.i) + ':' + toString(b.i) AS r$c$,
     $c$MATCH (a:V324N)-[r:V324T]->(b) WHERE a.i < 3 AND r.w > 0 AND b.i > a.i + 1 RETURN toString(a.i) + ':' + toString(b.i) AS r$c$)
    ) AS f(form, inline, equivalent);

SELECT 'node position' AS kind, count(*) AS combinations,
       count(*) FILTER (WHERE inline = equivalent) AS as_equivalent,
       count(*) FILTER (WHERE inline LIKE 'error%') AS errors,
       count(DISTINCT inline) AS distinct_answers
FROM v324_node
UNION ALL
SELECT 'node form', count(*), count(*) FILTER (WHERE inline = equivalent),
       count(*) FILTER (WHERE inline LIKE 'error%'), count(DISTINCT inline)
FROM v324_node_forms;
-- any combination that is not (none)
SELECT shape, pname, inline, equivalent FROM v324_node
WHERE inline IS DISTINCT FROM equivalent
UNION ALL
SELECT form, '', inline, equivalent FROM v324_node_forms
WHERE inline IS DISTINCT FROM equivalent
ORDER BY 1, 2;

-- A selector on the walk chooses among the paths the predicate leaves:
-- against the paths all(x IN r WHERE pred) keeps, their lengths sorted
-- per pair of ends and cut as the selector cuts.  A predicate the walk
-- renders per edge (`rendered`) goes into the walk; one it does not render
-- is applied to each path before the selection counts it, the walk then
-- selecting by length.
CREATE TEMP TABLE v324_select AS
SELECT x.pname, c.sel, c.pos, c.ends,
       v324_bag(CASE c.pos WHEN 'before' THEN 'MATCH ' || c.sel || ' '
                           ELSE 'MATCH p = ' || c.sel || ' ' END
         || '(a:V324N {i: 1})-[r:V324T WHERE ' || replace(x.pred, '@', 'r')
         || ']->+(b:V324N' || c.ends || ')'
         || ' RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + toString(size(r)) AS r') AS answer,
       v324_bag('MATCH p = (a:V324N {i: 1})-[r:V324T]->+(b:V324N' || c.ends || ')'
         || ' WHERE all(x IN r WHERE ' || replace(x.pred, '@', 'x') || ')'
         || ' WITH a, b, length(p) AS l ORDER BY l WITH a, b, collect(l) AS ls UNWIND '
         || CASE c.cut WHEN 'one' THEN 'ls[0..1]' ELSE '[v IN ls WHERE v = ls[0]]' END
         || ' AS l RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + toString(l) AS r') AS oracle
FROM v324_preds x
CROSS JOIN (VALUES
        ('ANY SHORTEST',    'before', '',         'one'),
        ('ANY SHORTEST',    'after',  '',         'one'),
        ('ANY',             'after',  '',         'one'),
        ('ALL SHORTEST',    'before', '',         'min'),
        ('ALL SHORTEST',    'after',  '',         'min'),
        ('SHORTEST GROUPS', 'after',  '',         'min'),
        ('SHORTEST 1',      'before', ' {i: 4}',  'one'),
        ('SHORTEST 1',      'after',  ' {i: 5}',  'one')
     ) AS c(sel, pos, ends, cut);

SELECT count(*) AS combinations,
       count(*) FILTER (WHERE answer = oracle) AS as_oracle,
       count(*) FILTER (WHERE answer <> 'none') AS with_paths
FROM v324_select;
-- any combination that does not (none)
SELECT pname, sel, pos, answer, oracle FROM v324_select
WHERE answer IS DISTINCT FROM oracle ORDER BY 1, 2, 3;

-- 3. Where Neo4j refuses it: on a legacy variable-length relationship
--    (shortestPath() walks one), in CREATE and MERGE, and in a pattern
--    used as an expression -- a relationship's and a node's alike; and a
--    predicate naming an anonymous relationship reads no variable.  The
--    CREATEs made nothing.
SELECT q, v324_bag(q) AS answer
FROM (VALUES
    ('MATCH (a:V324N {i: 1})-[r:V324T*1..2 WHERE r.w > 0]->(b) RETURN 1 AS r'),
    ('MATCH (a:V324N {i: 1})-[r:V324T* WHERE r.w > 0]->(b) RETURN 1 AS r'),
    ('MATCH p = shortestPath((a:V324N {i: 1})-[r:V324T WHERE r.w > 0]-(b:V324N {i: 4})) RETURN 1 AS r'),
    ('CREATE (a:V324X)-[r:V324T WHERE r.w > 0]->(b:V324X) RETURN 1 AS r'),
    ('MERGE (a:V324X {i: 1})-[r:V324T WHERE r.w > 0]->(b:V324X {i: 2}) RETURN 1 AS r'),
    ('MATCH (a:V324N) WHERE (a)-[:V324T WHERE a.i > 0]->() RETURN 1 AS r'),
    ('MATCH (a:V324N {i: 1})-[:V324T WHERE r.w > 0]->+(b) RETURN 1 AS r'),
    ('MATCH (a:V324N)-[r:V324T WHERE]->(b) RETURN 1 AS r'),
    ('CREATE (n:V324X {i: 0} WHERE n.i > 5) RETURN 1 AS r'),
    ('CREATE (a:V324X)-[:V324T]->(n:V324X WHERE n.i > 0) RETURN 1 AS r'),
    ('MERGE (n:V324X {i: 1} WHERE n.i > 0) RETURN 1 AS r'),
    ('MATCH (a:V324N {i: 1}) MERGE (a)-[:V324T]->(n:V324X WHERE n.i > 0) RETURN 1 AS r'),
    ('MATCH (a:V324N) WHERE (a)-[:V324T]->(:V324N WHERE a.i > 0) RETURN 1 AS r'),
    ('MATCH (n:V324N WHERE) RETURN 1 AS r')
    ) AS t(q);
SELECT v324_bag('MATCH (x:V324X) RETURN toString(count(x)) AS r') AS created;

-- 4. A quantified relationship with no variable is named for its
--    predicate; the name stays out of RETURN *.
SELECT v324_bag('MATCH (a:V324N {i: 1})-[:V324T WHERE a.i = 1]->+(b:V324N {i: 3}) RETURN toString(count(*)) AS r') AS paths,
       (SELECT string_agg(k, ',' ORDER BY k)
          FROM (SELECT DISTINCT jsonb_object_keys(r) AS k
                  FROM pdb_cypher('MATCH (a:V324N {i: 1})-[:V324T WHERE a.i = 1]->+(b:V324N {i: 3}) RETURN *') r) ks) AS star_keys;

DROP TABLE v324_select;
DROP TABLE v324_node_forms;
DROP TABLE v324_node;
DROP TABLE v324_node_preds;
DROP TABLE v324_walk;
DROP TABLE v324_single;
DROP TABLE v324_preds;
DROP FUNCTION v324_bag(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:V324P OR n:V324N OR n:V324X DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- SHORTEST k: up to k trails per (start, end) pair, in increasing length
--
-- The tie group at the least length first, then the next length; ties at
-- the k-th length are cut in no promised order, so every case compares
-- the multiset of lengths per pair against the k least lengths of the
-- pair's trails enumerated by SQL (no relationship twice; nodes may
-- repeat).  The fixture has four length-2 paths from 1 to 6, two of
-- length 3, and an edge 6 -> 1 that closes longer trails through the
-- start; nodes 3, 6 and 8 share {g: 1}, an end pattern with several
-- members.
-- ==============================================================================
SELECT pdb_cypher('CREATE (p1:V287P {id: 1}), (p2:V287P {id: 2}), (p3:V287P {id: 3, g: 1}), (p4:V287P {id: 4}),
 (p5:V287P {id: 5}), (p6:V287P {id: 6, g: 1}), (p7:V287P {id: 7}), (p8:V287P {id: 8, g: 1}),
 (p1)-[:V287K]->(p2), (p1)-[:V287K]->(p3), (p1)-[:V287K]->(p4), (p1)-[:V287K]->(p5),
 (p2)-[:V287K]->(p6), (p3)-[:V287K]->(p6), (p4)-[:V287K]->(p6), (p5)-[:V287K]->(p6),
 (p1)-[:V287K]->(p7), (p7)-[:V287K]->(p8), (p8)-[:V287K]->(p6), (p2)-[:V287K]->(p3),
 (p6)-[:V287K]->(p1)') IS NOT NULL AS v287_fixture;

-- every trail (a, b, length), and the empty path at each node
CREATE TEMP TABLE v287_trail AS
WITH RECURSIVE t(src, cur, edges, len) AS (
    SELECT e.from_node, e.to_node, ARRAY[e.edge_id], 1
    FROM pdb_edges e WHERE e.edge_type = 'V287K'
    UNION ALL
    SELECT t.src, e.to_node, t.edges || e.edge_id, t.len + 1
    FROM t JOIN pdb_edges e ON e.from_node = t.cur AND e.edge_type = 'V287K'
    WHERE e.edge_id <> ALL (t.edges))
SELECT (s.properties->>'id')::int AS a, (d.properties->>'id')::int AS b, t.len
FROM t JOIN pdb_nodes s ON s.node_id = t.src JOIN pdb_nodes d ON d.node_id = t.cur
UNION ALL
SELECT (properties->>'id')::int, (properties->>'id')::int, 0
FROM pdb_nodes WHERE node_type = 'V287P';
SELECT count(*) FILTER (WHERE a = 1 AND b = 6) AS v287_trails_1_6,
       string_agg(DISTINCT len::text, ',') FILTER (WHERE a = 1 AND b = 6) AS v287_lengths_1_6
FROM v287_trail;

-- cypher: a query returning a, b, l with {k}; pairs: which (a, b) the
-- query's partitions are; lens: the trail lengths it admits
CREATE TEMP TABLE v287_case (name text, cypher text, pairs text, lens text);
INSERT INTO v287_case VALUES
 ('pattern_end', 'MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*]->(b:V287P {id: 6}) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a = 1 AND b = 6', 'len >= 1'),
 ('bound_end', 'MATCH (b:V287P {id: 6}) MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*]->(b) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a = 1 AND b = 6', 'len >= 1'),
 ('unbound_end', 'MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*]->(b) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a = 1', 'len >= 1'),
 ('every_source', 'MATCH SHORTEST {k} p = (a:V287P)-[:V287K*]->(b:V287P {id: 6}) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'b = 6', 'len >= 1'),
 ('cycle', 'MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*]->(a) RETURN a.id AS a, a.id AS b, length(p) AS l',
  'a = 1 AND b = 1', 'len >= 1'),
 ('up_to_3', 'MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*..3]->(b:V287P {id: 6}) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a = 1 AND b = 6', 'len BETWEEN 1 AND 3'),
 ('from_zero', 'MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*0..]->(b:V287P {id: 1}) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a = 1 AND b = 1', 'len >= 0'),
 ('relationship_list', 'MATCH SHORTEST {k} (a:V287P {id: 1})-[r:V287K*]->(b:V287P {id: 6}) RETURN a.id AS a, b.id AS b, size(r) AS l',
  'a = 1 AND b = 6', 'len >= 1'),
 ('several_ends', 'MATCH SHORTEST {k} p = (a:V287P {id: 1})-[:V287K*]->(b:V287P {g: 1}) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a = 1 AND b IN (3, 6, 8)', 'len >= 1'),
 ('two_sources', 'MATCH (a:V287P) WHERE a.id IN [1, 2] MATCH SHORTEST {k} p = (a)-[:V287K*]->(b) RETURN a.id AS a, b.id AS b, length(p) AS l',
  'a IN (1, 2)', 'len >= 1');

-- per pair, the lengths as "a>b:l,l,..", pairs in order
CREATE FUNCTION pg_temp.v287_got(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(a || '>' || b || ':' || ls, ' ' ORDER BY a, b), '')
   FROM (SELECT (r->>'a')::int AS a, (r->>'b')::int AS b,
                string_agg(r->>'l', ',' ORDER BY (r->>'l')::int) AS ls
         FROM pdb_cypher(q) r GROUP BY 1, 2) x $$;
CREATE FUNCTION pg_temp.v287_expected(k int, pairs text, lens text) RETURNS text LANGUAGE plpgsql AS
$$ DECLARE res text;
BEGIN
  EXECUTE format(
    'SELECT coalesce(string_agg(a || ''>'' || b || '':'' || ls, '' '' ORDER BY a, b), '''') FROM (
       SELECT a, b, string_agg(len::text, '','' ORDER BY len) AS ls
       FROM (SELECT a, b, len, row_number() OVER (PARTITION BY a, b ORDER BY len) AS rn
             FROM v287_trail WHERE (%s) AND (%s)) t
       WHERE rn <= $1 GROUP BY a, b) x', pairs, lens)
    INTO res USING k;
  RETURN res;
END $$;

CREATE TEMP TABLE v287_run AS
SELECT c.name, k.k, replace(c.cypher, '{k}', k.k::text) AS q,
       pg_temp.v287_expected(k.k, c.pairs, c.lens) AS expected
FROM v287_case c CROSS JOIN generate_series(1, 7) k(k);
ALTER TABLE v287_run ADD COLUMN got text;
UPDATE v287_run SET got = pg_temp.v287_got(q);
SELECT name, count(*) AS ks, count(*) FILTER (WHERE got IS DISTINCT FROM expected) AS v287_wrong
FROM v287_run GROUP BY name ORDER BY name;
SELECT name, k, expected, got FROM v287_run WHERE got IS DISTINCT FROM expected ORDER BY name, k;
-- the cases reach past the shortest tie group: the pattern_end case's pair
-- at k = 3 and 5, then how many answers include a longer path
SELECT k, got AS v287_pattern_end FROM v287_run WHERE name = 'pattern_end' AND k IN (3, 5) ORDER BY k;
SELECT count(*) FILTER (WHERE expected ~ ':[0-9,]*,[0-9]') AS v287_several_paths,
       count(DISTINCT expected) AS v287_distinct_answers
FROM v287_run;

-- an anonymous end, or one named and never read, is still one partition
-- per end node
SELECT k, (SELECT (r->>'c')::int FROM pdb_cypher(format('MATCH SHORTEST %s (a:V287P {id: 1})-[:V287K*]->() RETURN count(*) AS c', k)) r) AS v287_anonymous_end,
       (SELECT (r->>'c')::int FROM pdb_cypher(format('MATCH SHORTEST %s (a:V287P {id: 1})-[:V287K*]->(b) RETURN count(*) AS c', k)) r) AS v287_unread_end,
       (SELECT sum(least(n, k)) FROM (SELECT count(*) AS n FROM v287_trail WHERE a = 1 AND len >= 1 GROUP BY b) x) AS expected
FROM generate_series(1, 4) k ORDER BY k;
-- OPTIONAL: a start with no path keeps its row, with a null path
SELECT r->>'a' AS a, r->>'l' AS v287_optional_len
FROM pdb_cypher('MATCH (a:V287P) WHERE a.id IN [6, 7] OPTIONAL MATCH SHORTEST 2 p = (a)-[:V287K*..1]->(b:V287P {id: 8}) RETURN a.id AS a, length(p) AS l ORDER BY a') r;
-- a relationship list bound by an earlier clause is the one path it
-- spells
SELECT r->>'c' AS v287_bound_list_end
FROM pdb_cypher('MATCH (a:V287P {id: 1})-[r:V287K*2]->(b:V287P {id: 6}) WITH a, r LIMIT 1 MATCH SHORTEST 2 (a)-[r:V287K*]->(c) RETURN c.id AS c') r;
-- the paths are distinct trails
SELECT count(*) AS v287_paths, count(DISTINCT r->'ids') AS v287_distinct
FROM pdb_cypher('MATCH SHORTEST 7 p = (a:V287P {id: 1})-[:V287K*]->(b:V287P {id: 6}) RETURN [x IN nodes(p) | x.id] AS ids') r;
-- SHORTEST 0 asks for no path, and is refused
SELECT * FROM pdb_cypher('MATCH SHORTEST 0 p = (a:V287P {id: 1})-[:V287K*]->(b:V287P {id: 6}) RETURN count(*) AS c');

DROP TABLE v287_trail, v287_case, v287_run;
SELECT pdb_cypher('MATCH (n:V287P) DETACH DELETE n') IS NOT NULL AS v287_cleanup;

-- ==============================================================================
-- A selector over one variable-length relationship: ties per end, a lower
-- bound, and where a WHERE applies
--
-- The walk selects per input row and end node.  ALL SHORTEST (and
-- SHORTEST 1 GROUPS) keeps every path of the least length to each end,
-- the end bound or not; a GQL selector takes a lower bound (only legacy
-- shortestPath() refuses one above 1); a relationship's inline WHERE
-- applies before the selection, and under shortestPath() the whole WHERE
-- does, while a GQL selector's MATCH WHERE filters the paths it selected.
--
-- 1. Neo4j's answers.  Two closed pieces of the LDBC social network data:
--    Comment 65970697666580 -REPLY_OF-> 65970697666572 -REPLY_OF->
--    65970697666569 -REPLY_OF-> Post 65970697666564 (each message replies
--    once, so every path from the first comment is a prefix of the
--    chain), and the inline-WHERE section's persons with their KNOWS edges
--    and creationDates (every path of length 2 or less between a and b
--    runs through the three friends).  `neo4j` is what Neo4j 5.26 answered
--    for the same query over that data; a WHERE after the selection is
--    asked only where every tied path agrees on it, so the answer does not
--    depend on which tie a selection keeps.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v331_chain FROM pdb_cypher($q$
    CREATE (:V331M {id: 65970697666580})-[:V331R]->(:V331M {id: 65970697666572})
           -[:V331R]->(:V331M {id: 65970697666569})-[:V331R]->(:V331M {id: 65970697666564})$q$);
SELECT count(*) AS v331_knows FROM pdb_cypher($q$
    CREATE (a:V331P {id: 32985349296547, creationDate: 1344666192896}),
           (b:V331P {id: 13194139547254, creationDate: 1296275626669}),
           (m1:V331P {id: 4398046589864}), (m2:V331P {id: 4398046634345}),
           (m3:V331P {id: 26388279484332}),
           (m1)-[:V331K {creationDate: 1345240175650}]->(a),
           (m1)-[:V331K {creationDate: 1297267758262}]->(b),
           (m2)-[:V331K {creationDate: 1346569856434}]->(a),
           (m2)-[:V331K {creationDate: 1297553387996}]->(b),
           (m3)-[:V331K {creationDate: 1346801513311}]->(a),
           (b)-[:V331K {creationDate: 1331439122655}]->(m3)$q$);
RESET client_min_messages;

CREATE FUNCTION v331_bag(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    a text;
BEGIN
    SELECT coalesce(string_agg(r->>'r', ',' ORDER BY r->>'r'), 'none')
      INTO a FROM pdb_cypher(q) r;
    RETURN a;
EXCEPTION WHEN others THEN
    RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END
$$;

SELECT n, v331_bag(q) AS answer, v331_bag(q) = neo4j AS as_neo4j
FROM (VALUES
    (1, 'MATCH ANY SHORTEST (c:V331M {id: 65970697666580})-[r:V331R*0..]->(m) RETURN toString(m.id) + '':'' + toString(size(r)) AS r',
        '65970697666564:3,65970697666569:2,65970697666572:1,65970697666580:0'),
    (2, 'MATCH ALL SHORTEST (c:V331M {id: 65970697666580})-[r:V331R*2..]->(m) RETURN toString(m.id) + '':'' + toString(size(r)) AS r',
        '65970697666564:3,65970697666569:2'),
    (3, 'MATCH ALL SHORTEST (c:V331M {id: 65970697666580})-[r:V331R*3..]->(m) RETURN toString(m.id) + '':'' + toString(size(r)) AS r',
        '65970697666564:3'),
    (4, 'MATCH ANY SHORTEST (c:V331M {id: 65970697666580})-[r:V331R]->{2}(m) RETURN toString(m.id) + '':'' + toString(size(r)) AS r',
        '65970697666569:2'),
    (5, 'MATCH ALL SHORTEST (a:V331P {id: 32985349296547})-[r:V331K*1..2]-(b) WITH b, size(r) AS len WHERE b.id IN [13194139547254, 4398046589864, 4398046634345, 26388279484332] WITH b.id AS id, len, count(*) AS c RETURN toString(id) + '':'' + toString(len) + '':'' + toString(c) AS r',
        '13194139547254:2:3,26388279484332:1:1,4398046589864:1:1,4398046634345:1:1'),
    (6, 'MATCH ALL SHORTEST (a:V331P {id: 32985349296547})-[r:V331K*2..]-(b:V331P {id: 13194139547254}) WITH size(r) AS len, count(*) AS c RETURN toString(len) + '':'' + toString(c) AS r',
        '2:3'),
    (7, 'MATCH ANY SHORTEST (a:V331P {id: 32985349296547})-[r:V331K*2..2]-(b:V331P {id: 13194139547254}) RETURN toString(size(r)) AS r',
        '2'),
    (8, 'MATCH ALL SHORTEST (a:V331P {id: 32985349296547})-[r:V331K]-{2}(b:V331P {id: 13194139547254}) WITH size(r) AS len, count(*) AS c RETURN toString(len) + '':'' + toString(c) AS r',
        '2:3'),
    (9, 'MATCH ANY SHORTEST (a:V331P {id: 32985349296547})-[r:V331K*]-(b:V331P {id: 13194139547254}) WHERE size(r) > 2 RETURN toString(size(r)) AS r',
        'none'),
    (10, 'MATCH SHORTEST 3 (a:V331P {id: 32985349296547})-[r:V331K*]-(b:V331P {id: 13194139547254}) WHERE r[0].creationDate > 1346000000000 WITH size(r) AS len, count(*) AS c RETURN toString(len) + '':'' + toString(c) AS r',
        '2:2'),
    (11, 'MATCH ALL SHORTEST (a:V331P {id: 32985349296547})-[r:V331K*]-(b:V331P {id: 13194139547254}) WHERE r[0].creationDate > 1346000000000 WITH size(r) AS len, count(*) AS c RETURN toString(len) + '':'' + toString(c) AS r',
        '2:2'),
    (12, 'MATCH ANY SHORTEST (a:V331P {id: 32985349296547})-[r:V331K WHERE r.creationDate > b.creationDate + 30000000000]-+(b:V331P {id: 13194139547254}) RETURN toString(size(r)) + '':'' + toString(r[0].creationDate) AS r',
        '2:1346801513311'),
    (13, 'MATCH p = shortestPath((a:V331P {id: 32985349296547})-[r:V331K*]-(b:V331P {id: 13194139547254})) WHERE r[0].creationDate > 1346700000000 RETURN toString(length(p)) + '':'' + toString(r[0].creationDate) AS r',
        '2:1346801513311'),
    (14, 'MATCH p = shortestPath((c:V331M {id: 65970697666580})-[r:V331R*2..]->(m:V331M {id: 65970697666564})) RETURN toString(length(p)) AS r',
        'error: shortest-path patterns do not support a minimal length different from 0 or 1')
    ) AS t(n, q, neo4j)
ORDER BY n;

-- 2. A graph a -> b (w 0) and a -> m -> b (w 5, 5).  Without a selector
--    the WHERE keeps the length-2 path; with one, the inline predicate and
--    shortestPath()'s WHERE choose it, and a GQL selector's MATCH WHERE
--    drops the length-1 path it selected.  The plan says which selections
--    pass their paths through the predicate first.
SET client_min_messages TO warning;
SELECT count(*) AS v331_findings FROM pdb_cypher($q$
    CREATE (a:V331T {i: 1}), (b:V331T {i: 4}), (m:V331T {i: 2}),
           (a)-[:V331W {w: 0}]->(b), (a)-[:V331W {w: 5}]->(m)-[:V331W {w: 5}]->(b)$q$);
RESET client_min_messages;
SELECT q, v331_bag(q) AS answer,
       (SELECT r->>'plan' FROM pdb_cypher('EXPLAIN ' || q) r) LIKE '%select-after-where%' AS selects_after_predicate
FROM (VALUES
    ('MATCH (a:V331T {i: 1})-[r:V331W*]->(b:V331T {i: 4}) WHERE all(x IN r WHERE x.w > b.i - 4) RETURN toString(size(r)) AS r'),
    ('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W WHERE r.w > b.i - 4]->+(b:V331T {i: 4}) RETURN toString(size(r)) AS r'),
    ('MATCH ALL SHORTEST (a:V331T {i: 1})-[r:V331W WHERE r.w > b.i - 4]->+(b:V331T {i: 4}) RETURN toString(size(r)) AS r'),
    ('MATCH SHORTEST 2 (a:V331T {i: 1})-[r:V331W WHERE r.w > b.i - 4]->+(b:V331T {i: 4}) RETURN toString(size(r)) AS r'),
    ('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W WHERE r.w > 1]->+(b:V331T {i: 4}) RETURN toString(size(r)) AS r'),
    ('MATCH p = shortestPath((a:V331T {i: 1})-[r:V331W*]->(b:V331T {i: 4})) WHERE r[0].w > 1 RETURN toString(length(p)) AS r'),
    ('MATCH p = shortestPath((a:V331T {i: 1})-[r:V331W*]->(b:V331T {i: 4})) WHERE all(x IN r WHERE x.w > b.i - 4) RETURN toString(length(p)) AS r'),
    ('MATCH p = allShortestPaths((a:V331T {i: 1})-[r:V331W*]->(b:V331T {i: 4})) WHERE size(r) > 1 RETURN toString(length(p)) AS r'),
    ('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W*]->(b:V331T {i: 4}) WHERE all(x IN r WHERE x.w > b.i - 4) RETURN toString(size(r)) AS r'),
    ('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W*]->(b:V331T) WHERE b.i + 0 = 4 AND r[0].w > 1 RETURN toString(size(r)) AS r'),
    ('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W*]->(b:V331T {i: 4}) WHERE all(x IN r WHERE x.w > 1) RETURN toString(size(r)) AS r')
    ) AS t(q);

-- 3. The inline predicate and the same all() in the WHERE are planned
--    separately in one session, in either order: the second does not
--    reuse the first's plan.
SELECT v331_bag('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W WHERE r.w > 1]->+(b:V331T {i: 4}) RETURN toString(size(r)) AS r') AS inline_first,
       v331_bag('MATCH ANY SHORTEST (a:V331T {i: 1})-[r:V331W]->+(b:V331T {i: 4}) WHERE all(r IN r WHERE r.w > 1) RETURN toString(size(r)) AS r') AS where_second,
       v331_bag('MATCH ANY SHORTEST (a:V331T {i: 1})-[s:V331W]->+(b:V331T {i: 4}) WHERE all(s IN s WHERE s.w > 1) RETURN toString(size(s)) AS r') AS where_first,
       v331_bag('MATCH ANY SHORTEST (a:V331T {i: 1})-[s:V331W WHERE s.w > 1]->+(b:V331T {i: 4}) RETURN toString(size(s)) AS r') AS inline_second;

-- 4. A predicate over nodes(p) the same way: a -> x -> b (the one
--    shortest path) and a -> m -> n -> b, x excluded.  A GQL selector's
--    WHERE drops the path through x it selected; shortestPath()'s finds
--    the longer one, as without a selector.  Neo4j 5.26 answers the same
--    (all(x IN nodes(p) WHERE x.id <> m2): ANY SHORTEST no row,
--    shortestPath() the path through m1).
SET client_min_messages TO warning;
SELECT count(*) AS v331_nodes FROM pdb_cypher($q$
    CREATE (a:V331U {i: 1}), (x:V331U {i: 2}), (m:V331U {i: 3}), (n:V331U {i: 4}),
           (b:V331U {i: 9}),
           (a)-[:V331V]->(x)-[:V331V]->(b), (a)-[:V331V]->(m)-[:V331V]->(n)-[:V331V]->(b)$q$);
RESET client_min_messages;
SELECT q, v331_bag(q) AS answer
FROM (VALUES
    ('MATCH p = (a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9}) WHERE all(x IN nodes(p) WHERE x.i <> 2) RETURN toString(length(p)) AS r'),
    ('MATCH p = ANY SHORTEST (a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9}) WHERE all(x IN nodes(p) WHERE x.i <> 2) RETURN toString(length(p)) AS r'),
    ('MATCH p = ANY SHORTEST (a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9}) WHERE none(x IN nodes(p) WHERE x.i = 2) RETURN toString(length(p)) AS r'),
    ('MATCH p = ALL SHORTEST (a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9}) WHERE all(x IN nodes(p) WHERE x.i <> 2) RETURN toString(length(p)) AS r'),
    ('MATCH p = shortestPath((a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9})) WHERE all(x IN nodes(p) WHERE x.i <> 2) RETURN toString(length(p)) AS r'),
    ('MATCH p = shortestPath((a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9})) WHERE none(x IN nodes(p) WHERE x.i = 2) RETURN toString(length(p)) AS r'),
    ('MATCH p = allShortestPaths((a:V331U {i: 1})-[:V331V*]->(b:V331U {i: 9})) WHERE all(x IN nodes(p) WHERE x.i <> 2) RETURN toString(length(p)) AS r')
    ) AS t(q);

-- 5. A path back to the start is the start's own partition: every
--    selector over a single walk, every start, against the oracle with
--    no selector (every trail, its lengths sorted per pair of ends, cut
--    as the selector cuts).  The graph has cycles through every node but
--    4's out-neighbour 3 ... and a loop at 5: 1->2, 2->3, 3->1, 1->4,
--    4->3, 3->5, 5->5.  Walks directed and undirected, lower bounds 0, 1
--    and 2.  ANY and ALL before the pattern take no path variable, so
--    they are swept after `p =`.
SET client_min_messages TO warning;
SELECT count(*) AS v331_cycles FROM pdb_cypher($q$
    CREATE (n1:V331Y {i: 1}), (n2:V331Y {i: 2}), (n3:V331Y {i: 3}),
           (n4:V331Y {i: 4}), (n5:V331Y {i: 5}),
           (n1)-[:V331Z]->(n2), (n2)-[:V331Z]->(n3), (n3)-[:V331Z]->(n1),
           (n1)-[:V331Z]->(n4), (n4)-[:V331Z]->(n3), (n3)-[:V331Z]->(n5),
           (n5)-[:V331Z]->(n5)$q$);
RESET client_min_messages;
CREATE TEMP TABLE v331_cycle_sweep AS
SELECT s.shape, x.sel, w.pos,
       v331_bag(CASE w.pos
           WHEN 'before' THEN 'MATCH ' || x.sel || ' p = ' || s.pat
           ELSE 'MATCH p = ' || x.sel || ' ' || s.pat END
         || ' RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + toString(length(p)) AS r') AS answer,
       v331_bag('MATCH p = ' || s.pat
         || ' WITH a, b, length(p) AS l ORDER BY l WITH a, b, collect(l) AS ls UNWIND '
         || CASE x.cut WHEN 'k' THEN 'ls[0..' || x.k || ']'
                       WHEN 'min' THEN '[v IN ls WHERE v = ls[0]]'
                       ELSE 'ls' END
         || ' AS l RETURN toString(a.i) + '':'' + toString(b.i) + '':'' + toString(l) AS r') AS oracle
FROM (VALUES
        ('directed 1..',   '(a:V331Y)-[:V331Z*]->(b)'),
        ('directed 0..',   '(a:V331Y)-[:V331Z*0..]->(b)'),
        ('directed 2..',   '(a:V331Y)-[:V331Z*2..]->(b)'),
        ('undirected 1..', '(a:V331Y)-[:V331Z*]-(b)'),
        ('undirected 2..', '(a:V331Y)-[:V331Z]-{2,}(b)')
     ) AS s(shape, pat)
CROSS JOIN (VALUES
        ('SHORTEST 1', 'k', 1), ('SHORTEST 2', 'k', 2), ('ANY SHORTEST', 'k', 1),
        ('ALL SHORTEST', 'min', 0), ('ANY', 'k', 1), ('ANY 2', 'k', 2),
        ('SHORTEST GROUPS', 'min', 0), ('ALL', 'all', 0)
     ) AS x(sel, cut, k)
CROSS JOIN (VALUES ('before'), ('after')) AS w(pos)
WHERE NOT (w.pos = 'before' AND x.sel IN ('ANY', 'ALL'));

SELECT count(*) AS combinations,
       count(*) FILTER (WHERE answer = oracle) AS as_oracle,
       count(*) FILTER (WHERE answer ~ '(^|,)([0-9]):\2:[1-9]') AS with_a_cycle
FROM v331_cycle_sweep;
-- any combination that does not (none)
SELECT shape, sel, pos, answer, oracle FROM v331_cycle_sweep
WHERE answer IS DISTINCT FROM oracle ORDER BY shape, sel, pos;
DROP TABLE v331_cycle_sweep;

-- 6. PathSelect the same way: the pattern's inline WHEREs before its
--    selection, the MATCH's own WHERE on the path after it, nothing
--    pushed down through it.  a -> x -> b and a -> m -> n -> b (x.i 2,
--    m.i 3; the relationships from a w 1 and 5), the pattern
--    (a)-[r]->(c)-[*1..3]->(b): one path of length 2 and one of 3, so
--    every selection is one path set.  Each condition is swept inline
--    (against the paths it keeps, cut) and in the WHERE (against the
--    cut, filtered).
SET client_min_messages TO warning;
SELECT count(*) AS v331_select_where FROM pdb_cypher($q$
    CREATE (a:V331Q {i: 1}), (x:V331Q {i: 2}), (m:V331Q {i: 3}), (n:V331Q {i: 4}),
           (b:V331Q {i: 9}),
           (a)-[:V331S {w: 1}]->(x)-[:V331S {w: 1}]->(b),
           (a)-[:V331S {w: 5}]->(m)-[:V331S {w: 5}]->(n)-[:V331S {w: 5}]->(b)$q$);
RESET client_min_messages;
CREATE TEMP TABLE v331_ps_sweep AS
SELECT c.cname, c.form, x.sel,
       v331_bag('MATCH p = ' || x.sel || ' ' || c.pat
         || ' RETURN toString(length(p)) AS r') AS answer,
       v331_bag('MATCH p = (a:V331Q {i: 1})-[r:V331S]->(c)-[:V331S*1..3]->(b:V331Q {i: 9})'
         || CASE c.form WHEN 'inline' THEN ' WHERE ' || c.cond ELSE '' END
         || ' WITH length(p) AS l, c.i AS ci, r.w AS rw ORDER BY l'
         || ' WITH collect({l: l, ci: ci, rw: rw}) AS ps UNWIND '
         || CASE x.cut WHEN 'k' THEN 'ps[0..' || x.k || ']'
                       WHEN 'min' THEN '[q IN ps WHERE q.l = ps[0].l]'
                       ELSE 'ps' END
         || ' AS q WITH q'
         || CASE c.form WHEN 'where' THEN ' WHERE ' || c.qcond ELSE '' END
         || ' RETURN toString(q.l) AS r') AS oracle
FROM (VALUES
        ('inner node', 'inline', '(a:V331Q {i: 1})-[r:V331S]->(c WHERE c.i <> 2)-[:V331S*1..3]->(b:V331Q {i: 9})', 'c.i <> 2', 'q.ci <> 2'),
        ('inner node', 'where',  '(a:V331Q {i: 1})-[r:V331S]->(c)-[:V331S*1..3]->(b:V331Q {i: 9}) WHERE c.i <> 2', 'c.i <> 2', 'q.ci <> 2'),
        ('pushable',   'inline', '(a:V331Q {i: 1})-[r:V331S]->(c {i: 3})-[:V331S*1..3]->(b:V331Q {i: 9})', 'c.i = 3', 'q.ci = 3'),
        ('pushable',   'where',  '(a:V331Q {i: 1})-[r:V331S]->(c)-[:V331S*1..3]->(b:V331Q {i: 9}) WHERE c.i = 3', 'c.i = 3', 'q.ci = 3'),
        ('relationship', 'inline', '(a:V331Q {i: 1})-[r:V331S WHERE r.w > 1]->(c)-[:V331S*1..3]->(b:V331Q {i: 9})', 'r.w > 1', 'q.rw > 1'),
        ('relationship', 'where',  '(a:V331Q {i: 1})-[r:V331S]->(c)-[:V331S*1..3]->(b:V331Q {i: 9}) WHERE r.w > 1', 'r.w > 1', 'q.rw > 1')
     ) AS c(cname, form, pat, cond, qcond)
CROSS JOIN (VALUES
        ('SHORTEST 1', 'k', 1), ('SHORTEST 2', 'k', 2), ('ANY SHORTEST', 'k', 1),
        ('ALL SHORTEST', 'min', 0), ('ANY', 'k', 1), ('SHORTEST GROUPS', 'min', 0),
        ('ALL', 'all', 0)
     ) AS x(sel, cut, k);

SELECT count(*) AS combinations,
       count(*) FILTER (WHERE answer = oracle) AS as_oracle,
       count(*) FILTER (WHERE form = 'where' AND answer = 'none') AS where_drops_the_selected
FROM v331_ps_sweep;
-- any combination that does not (none)
SELECT cname, form, sel, answer, oracle FROM v331_ps_sweep
WHERE answer IS DISTINCT FROM oracle ORDER BY 1, 2, 3;
-- the plan: the WHERE above PathSelect, nothing pushed below it; under
-- OPTIONAL MATCH the row stays, its path null
SELECT (SELECT r->>'plan' ~ 'Filter[^\n]*\n *PathSelect' AND r->>'plan' !~ 'pushdown'
        FROM pdb_cypher('EXPLAIN MATCH p = ANY SHORTEST (a:V331Q {i: 1})-[r:V331S]->(c)-[:V331S*1..3]->(b:V331Q {i: 9}) WHERE c.i = 3 RETURN length(p) AS l') r) AS where_above_select,
       v331_bag('MATCH (a:V331Q {i: 1}) OPTIONAL MATCH p = ANY SHORTEST (a)-[:V331S]->(c)-[:V331S*1..3]->(b:V331Q {i: 9}) WHERE c.i <> 2 RETURN toString(a.i) + '':'' + coalesce(toString(length(p)), ''null'') AS r') AS optional_row;
DROP TABLE v331_ps_sweep;

DROP FUNCTION v331_bag(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:V331M OR n:V331P OR n:V331T OR n:V331U OR n:V331Y OR n:V331Q DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- A variable-length walk keeps its end's constraints
--
-- Every end a walk emits satisfies the end pattern.  An end an earlier
-- clause bound, or both ends bound, answers what the same walk answers
-- with the start bound instead.  A zero-length row ends at the start only
-- when the start passes the end pattern: its labels (all of them; a
-- negated one absent; a wildcard on the node's type, its first label),
-- its property map and its WHERE.  The diamond 1 -> 2|3 -> 4 -> 5 and
-- 1 -> 5 holds three paths from 1 to 5; 4 -> 6, and 6 is M357, not
-- N357.  On 1 -w2- 3 -w2- 4 and 1 -w1- 2, a walk over w 2 alone reaches 3
-- and 4.  On 1->2, 1->3, 2->4, 3->4, 2->3, 4->1 every trail between two
-- nodes is a row, against the trails a recursive query over the table
-- enumerates.  Each form runs four ways: on edges the store has not built and
-- on a built store, each at the defaults and with every fast path at its
-- fallback (the fast-path differential's profile).
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v357_graph FROM pdb_cypher($q$
    CREATE (n1:N357 {i: 1}), (n2:N357 {i: 2}), (n3:N357 {i: 3}), (n4:N357 {i: 4}),
           (n5:N357 {i: 5}), (n6:M357 {i: 6}),
           (n1)-[:R357]->(n2), (n1)-[:R357]->(n3), (n2)-[:R357]->(n4),
           (n3)-[:R357]->(n4), (n4)-[:R357]->(n5), (n1)-[:R357]->(n5),
           (n4)-[:R357]->(n6)$q$);
SELECT count(*) AS v357_weights FROM pdb_cypher($q$
    CREATE (q1:Q357 {i: 1}), (q2:Q357 {i: 2}), (q3:Q357 {i: 3}), (q4:Q357 {i: 4}),
           (q1)-[:F357 {w: 2}]->(q3), (q4)-[:F357 {w: 2}]->(q3), (q1)-[:F357 {w: 1}]->(q2)$q$);
SELECT count(*) AS v311_graph FROM pdb_cypher($q$
    CREATE (k1:V311Q {i: 1}), (k2:V311Q {i: 2}), (k3:V311Q {i: 3}), (k4:V311Q {i: 4}),
           (k1)-[:K311]->(k2), (k1)-[:K311]->(k3), (k2)-[:K311]->(k4),
           (k3)-[:K311]->(k4), (k2)-[:K311]->(k3), (k4)-[:K311]->(k1)$q$);
RESET client_min_messages;

-- every trail of the cycle graph (no relationship twice; nodes may
-- repeat), from the table: the oracle for its forms
CREATE TEMP TABLE v311_trail AS
WITH RECURSIVE t(src, cur, edges, len) AS (
    SELECT e.from_node, e.to_node, ARRAY[e.edge_id], 1
    FROM pdb_edges e WHERE e.edge_type = 'K311'
    UNION ALL
    SELECT t.src, e.to_node, t.edges || e.edge_id, t.len + 1
    FROM t JOIN pdb_edges e ON e.from_node = t.cur AND e.edge_type = 'K311'
    WHERE e.edge_id <> ALL (t.edges))
SELECT (s.properties->>'i')::int AS a, (d.properties->>'i')::int AS b, t.len
FROM t JOIN pdb_nodes s ON s.node_id = t.src JOIN pdb_nodes d ON d.node_id = t.cur;

-- each form, its answer as text, and what it answers
CREATE TEMP TABLE v357_form (n int, form text, q text, expected text);
INSERT INTO v357_form VALUES
 (1,  'start bound',             $q$MATCH (a:N357 {i: 1}) MATCH (a)-[:R357*]->(b:N357 {i: 5}) RETURN count(*) AS r$q$, '3'),
 (2,  'end bound',               $q$MATCH (b:N357 {i: 5}) MATCH p = (a:N357 {i: 1})-[:R357*]->(b) RETURN count(*) AS r$q$, '3'),
 (3,  'end bound, anonymous',    $q$MATCH (b:N357 {i: 5}) MATCH (a:N357 {i: 1})-[:R357*]->(b) RETURN count(*) AS r$q$, '3'),
 (4,  'end bound, named',        $q$MATCH (b:N357 {i: 5}) MATCH (a:N357 {i: 1})-[r:R357*]->(b) RETURN count(r) AS r$q$, '3'),
 (5,  'end bound, path lengths', $q$MATCH (b:N357 {i: 5}) MATCH p = (a:N357 {i: 1})-[:R357*]->(b) RETURN toString(length(p)) AS r$q$, '1,3,3'),
 (6,  'end bound, comma',        $q$MATCH (b:N357 {i: 5}), (a:N357 {i: 1}) MATCH (a)-[:R357*]->(b) RETURN count(*) AS r$q$, '3'),
 (7,  'end bound, WITH between', $q$MATCH (b:N357 {i: 5}) WITH b MATCH (a:N357 {i: 1})-[:R357*]->(b) RETURN count(*) AS r$q$, '3'),
 (8,  'both bound',              $q$MATCH (a:N357 {i: 1}), (b:N357 {i: 5}) MATCH (a)-[:R357*]->(b) RETURN count(*) AS r$q$, '3'),
 (9,  'undirected, start bound', $q$MATCH (a:N357 {i: 5}) MATCH (a)-[:R357*]-(b:N357 {i: 1}) RETURN count(*) AS r$q$, '5'),
 (10, 'undirected, end bound',   $q$MATCH (b:N357 {i: 1}) MATCH (a:N357 {i: 5})-[:R357*]-(b) RETURN count(*) AS r$q$, '5'),
 (11, 'zero, map',               $q$MATCH (a:N357 {i: 1})-[:R357*0..]->(b:N357 {i: 2}) RETURN toString(b.i) AS r$q$, '2'),
 (12, 'zero, map, path',         $q$MATCH p = (a:N357 {i: 1})-[:R357*0..]->(b:N357 {i: 2}) RETURN toString(b.i) AS r$q$, '2'),
 (13, 'zero, label',             $q$MATCH (a:N357 {i: 1})-[:R357*0..]->(b:N357) RETURN toString(b.i) AS r$q$, '1,2,3,4,4,5,5,5'),
 (14, 'zero, no end pattern',    $q$MATCH (a:N357 {i: 1})-[:R357*0..1]->(b) RETURN toString(b.i) AS r$q$, '1,2,3,5'),
 (15, 'zero, two labels',        $q$MATCH (a:N357 {i: 1})-[:R357*0..]->(b:N357:M357) RETURN toString(b.i) AS r$q$, 'none'),
 (16, 'two labels',              $q$MATCH (a:N357 {i: 1})-[:R357*]->(b:N357:M357) RETURN toString(b.i) AS r$q$, 'none'),
 (17, 'zero, negated label',     $q$MATCH (a:N357 {i: 1})-[:R357*0..]->(b:!N357) RETURN toString(b.i) AS r$q$, '6,6'),
 (18, 'zero, wildcard label',    $q$MATCH (a:N357 {i: 1})-[:R357*0..]->(b:%M) RETURN toString(b.i) AS r$q$, '6,6'),
 (19, 'zero, WHERE',             $q$MATCH (a:N357 {i: 1})-[:R357*0..]->(b) WHERE b.i = 1 RETURN toString(b.i) AS r$q$, '1'),
 (20, 'zero, end bound',         $q$MATCH (b:N357 {i: 1}) MATCH (a:N357 {i: 1})-[:R357*0..]->(b) RETURN toString(b.i) AS r$q$, '1'),
 (21, 'zero, end bound, map',    $q$MATCH (b:N357 {i: 1}) MATCH (a:N357 {i: 1})-[:R357*0..]->(b {i: 2}) RETURN toString(b.i) AS r$q$, 'none'),
 (22, 'allShortestPaths to the start, *0..', $q$MATCH (a:N357 {i: 1}), (b:N357 {i: 1}) MATCH p = allShortestPaths((a)-[:R357*0..]->(b)) RETURN length(p) AS r$q$, '0'),
 (23, 'ALL SHORTEST to the start, *0..',     $q$MATCH (a:N357 {i: 1}), (b:N357 {i: 1}) MATCH ALL SHORTEST p = (a)-[:R357*0..]->(b) RETURN length(p) AS r$q$, '0'),
 (24, 'relationship map, one end each',      $q$MATCH (a:Q357 {i: 1})-[:F357*1..2 {w: 2}]-(b:Q357) WHERE b.i > 0 RETURN DISTINCT b.i AS r$q$, '3,4');
-- the cycle graph: each pair's path lengths, the end bound by a MATCH
-- before, written inline, read in a WHERE, and both ends bound, against
-- the trails the table enumerates
INSERT INTO v357_form
SELECT 100 + row_number() OVER (ORDER BY p.x, p.y, f.k), f.k || ', ' || p.x || ' -> ' || p.y,
       replace(replace(f.q, '{x}', p.x::text), '{y}', p.y::text),
       (SELECT coalesce(string_agg(len::text, ',' ORDER BY len::text), 'none')
        FROM v311_trail WHERE a = p.x AND b = p.y)
FROM (VALUES (1, 4), (1, 1), (2, 1), (3, 3)) AS p(x, y)
CROSS JOIN (VALUES
    ('end bound', 'MATCH (b:V311Q {i: {y}}) MATCH p = (a:V311Q {i: {x}})-[:K311*]->(b) RETURN length(p) AS r'),
    ('inline',    'MATCH p = (a:V311Q {i: {x}})-[:K311*]->(b:V311Q {i: {y}}) RETURN length(p) AS r'),
    ('WHERE',     'MATCH p = (a:V311Q {i: {x}})-[:K311*]->(b:V311Q) WHERE b.i = {y} RETURN length(p) AS r'),
    ('both bound', 'MATCH (a:V311Q {i: {x}}), (b:V311Q {i: {y}}) MATCH p = (a)-[:K311*]->(b) RETURN length(p) AS r')
  ) AS f(k, q);
SELECT count(*) AS v311_forms, count(DISTINCT expected) AS v311_answers,
       max(length(expected)) > 3 AS v311_several_trails
FROM v357_form WHERE n > 100;

CREATE FUNCTION v357_bag(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    a text;
BEGIN
    SELECT coalesce(string_agg(r->>'r', ',' ORDER BY r->>'r'), 'none')
      INTO a FROM pdb_cypher(q) r;
    RETURN a;
EXCEPTION WHEN others THEN
    RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END
$$;

-- the fast-path manifest's fallbacks (test/fastpath/switches.txt, class
-- fallback), set and reset by v357_fallbacks
CREATE TEMP TABLE v357_switch (name text, fallback text);
INSERT INTO v357_switch VALUES
    ('plexaridb.expand_csr_topology', 'off'),
    ('plexaridb.exec_native_chain', 'off'),
    ('plexaridb.native_chain_key_prune', 'off'),
    ('plexaridb.native_chain_latest_prune', 'off'),
    ('plexaridb.native_edge_verdicts', 'off'),
    ('plexaridb.count_store_paths', 'off'),
    ('plexaridb.count_match_pushdown', 'off'),
    ('plexaridb.aggregate_pushdown', 'off'),
    ('plexaridb.sort_limit_pushdown', 'off'),
    ('plexaridb.count_scan_sql', 'off'),
    ('plexaridb.dst_grouped_pushdown', 'off'),
    ('plexaridb.topn_degree_pushdown', 'off'),
    ('plexaridb.gai_hub_aggregate', 'off'),
    ('plexaridb.aggregate_tree_pushdown', 'off'),
    ('plexaridb.scan_expand_fusion', 'off'),
    ('plexaridb.anchored_expand_sql', 'off'),
    ('plexaridb.expand_gai', 'off'),
    ('plexaridb.shortest_csr', 'off'),
    ('plexaridb.varexpand_store_neighbors', 'off'),
    ('plexaridb.subq_pair_probe', 'off'),
    ('plexaridb.count_distinct_dst_in_emitter', 'off'),
    ('plexaridb.varexpand_csr_friends', 'off'),
    ('plexaridb.trail_fetch_by_tid', 'off'),
    ('plexaridb.csr_typed_runs', 'off'),
    ('plexaridb.csr_ntype_runs', 'off'),
    ('plexaridb.gai_dst_label', 'off'),
    ('plexaridb.subq_meet_probe', 'off'),
    ('plexaridb.subq_degree_probe', 'off'),
    ('plexaridb.scan_hot_id_probe', 'off'),
    ('plexaridb.scan_probe', 'off'),
    ('plexaridb.scan_topk_index', 'off'),
    ('plexaridb.node_key_rewrite', 'off'),
    ('plexaridb.push_edge_quantifier', 'off'),
    ('plexaridb.expand_force_path', 'dynamic'),
    ('plexaridb.edge_jsonb_direct', 'off'),
    ('plexaridb.node_jsonb_direct', 'off'),
    ('plexaridb.row_jsonb_direct', 'off'),
    ('plexaridb.cypher_lit_normalize', 'off'),
    ('plexaridb.in_list_memo', 'off'),
    ('plexaridb.optimizer_predicate_pushdown', 'off'),
    ('plexaridb.optimizer_limit_pushdown', 'off'),
    ('plexaridb.optimizer_sort_pushdown', 'off'),
    ('plexaridb.opt_sort_predicate_preservation', 'off'),
    ('plexaridb.optimizer_distinct_pushdown', 'off'),
    ('plexaridb.optimizer_skip_dst_props', 'off'),
    ('plexaridb.optimizer_late_materialization', 'off'),
    ('plexaridb.optimizer_filter_through_project', 'off'),
    ('plexaridb.optimizer_column_pruning', 'off'),
    ('plexaridb.optimizer_index_aware', 'off'),
    ('plexaridb.optimizer_selectivity_aware', 'off'),
    ('plexaridb.optimizer_index_filter_pushdown', 'off'),
    ('plexaridb.opt_count_store_estimates', 'off'),
    ('plexaridb.opt_dead_variable_elim', 'off'),
    ('plexaridb.opt_path_inversion', 'off'),
    ('plexaridb.opt_cartesian_reorder', 'off'),
    ('plexaridb.opt_cross_project_pruning', 'off'),
    ('plexaridb.opt_predicate_simplification', 'off'),
    ('plexaridb.opt_lazy_or_filter', 'off'),
    ('plexaridb.opt_multihop_cost_hints', 'off'),
    ('plexaridb.opt_closure_split', 'off'),
    ('plexaridb.opt_partial_collapse', 'off'),
    ('plexaridb.opt_sortlimit_distinct', 'off'),
    ('plexaridb.opt_reverse_collapse', 'off'),
    ('plexaridb.opt_literal_structural_lookups', 'off'),
    ('plexaridb.opt_or_index_utilization', 'off'),
    ('plexaridb.plan_correlated_anchor', 'off'),
    ('plexaridb.plan_semi_expand', 'off'),
    ('plexaridb.scan_bound_where', 'off');
CREATE FUNCTION v357_fallbacks(on_ boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    s record;
BEGIN
    FOR s IN SELECT * FROM v357_switch LOOP
        IF on_ THEN
            PERFORM set_config(s.name, s.fallback, false);
        ELSE
            EXECUTE format('RESET %s', s.name);
        END IF;
    END LOOP;
END
$$;

CREATE TEMP TABLE v357_run (way text, n int, answer text);
INSERT INTO v357_run SELECT 'unbuilt, defaults', n, v357_bag(q) FROM v357_form;
SELECT v357_fallbacks(true);
INSERT INTO v357_run SELECT 'unbuilt, fallbacks', n, v357_bag(q) FROM v357_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v357_built;
INSERT INTO v357_run SELECT 'built, defaults', n, v357_bag(q) FROM v357_form;
SELECT v357_fallbacks(true);
INSERT INTO v357_run SELECT 'built, fallbacks', n, v357_bag(q) FROM v357_form;
SELECT v357_fallbacks(false);

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v357_run JOIN v357_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected FROM v357_run JOIN v357_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

DROP TABLE v357_form, v357_run, v311_trail;
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:N357 OR n:M357 OR n:Q357 OR n:V311Q DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- Shortest paths back to the start
--
-- A GQL selector (ANY SHORTEST, ALL SHORTEST, SHORTEST k, SHORTEST 1
-- GROUPS) from a node to itself answers the start's shortest cycle under
-- * and *2.., and the zero-length path under *0..; with the end unbound,
-- the start's row is that cycle.  shortestPath() and allShortestPaths()
-- refuse one variable at both ends whatever the rows, and a row whose
-- start is one of its ends -- the bound end, or an unbound end whose
-- pattern and WHERE (read without the path) admit the start -- unless
-- *0.. admits the zero-length path, which is then the row's answer.  A
-- lower bound past 1 is refused there first.
-- The 2-cycle and the triangle copy two shapes of the LDBC social network
-- data (a comment its creator likes; a person in one KNOWS triangle, with
-- friends outside it), where Neo4j 5.26 answered each selector under *,
-- ANY and ALL SHORTEST under *0.. and *2.. as well, each refusal, and the
-- forms numbered from 201 around one; the self-loop, which that data does
-- not hold, follows the same rules.  Each form runs four ways, as above.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v312_graph FROM pdb_cypher($q$
    CREATE (l1:L312 {i: 1}), (l2:L312 {i: 2}),
           (l1)-[:K312]->(l1), (l1)-[:K312]->(l2),
           (c1:C312 {i: 1}), (c2:C312 {i: 2}), (p1:P312 {i: 1}), (p2:P312 {i: 2}),
           (c1)-[:CR312]->(p1), (p1)-[:LK312]->(c1), (p1)-[:LK312]->(c2),
           (c2)-[:CR312]->(p2),
           (t1:T312 {i: 1}), (t2:T312 {i: 2}), (t3:T312 {i: 3}), (t4:T312 {i: 4}),
           (t1)-[:KN312]->(t2), (t2)-[:KN312]->(t3), (t3)-[:KN312]->(t1),
           (t1)-[:KN312]->(t4)$q$);
RESET client_min_messages;

-- each graph's start, relationship and direction; each form; and each
-- form's answer per graph under *, *0.. and *2.. (E: the refusal of a
-- search from a node to itself, M: of a lower bound past 1)
CREATE TEMP TABLE v312_graph (g text, n text, t text, d text);
INSERT INTO v312_graph VALUES
    ('self-loop', 'L312 {i: 1}', 'K312', '->'),
    ('2-cycle',   'C312 {i: 1}', 'CR312|LK312', '->'),
    ('triangle',  'T312 {i: 1}', 'KN312', '-');
CREATE TEMP TABLE v312_shape (f int, form text, q text);
INSERT INTO v312_shape VALUES
 (1,  'ANY SHORTEST',      'MATCH p = ANY SHORTEST (a:{n})-[:{t}{b}]{d}(a) RETURN length(p) AS r'),
 (2,  'ALL SHORTEST',      'MATCH p = ALL SHORTEST (a:{n})-[:{t}{b}]{d}(a) RETURN length(p) AS r'),
 (3,  'SHORTEST 1',        'MATCH p = SHORTEST 1 (a:{n})-[:{t}{b}]{d}(a) RETURN length(p) AS r'),
 (4,  'SHORTEST 2',        'MATCH p = SHORTEST 2 (a:{n})-[:{t}{b}]{d}(a) RETURN length(p) AS r'),
 (5,  'SHORTEST 1 GROUPS', 'MATCH p = SHORTEST 1 GROUPS (a:{n})-[:{t}{b}]{d}(a) RETURN length(p) AS r'),
 (6,  'ANY SHORTEST, end bound',   'MATCH (b:{n}) MATCH p = ANY SHORTEST (a:{n})-[:{t}{b}]{d}(b) RETURN length(p) AS r'),
 (7,  'ALL SHORTEST, end unbound', 'MATCH p = ALL SHORTEST (a:{n})-[:{t}{b}]{d}(b) WITH a, b, p WHERE a = b RETURN length(p) AS r'),
 (8,  'shortestPath',      'MATCH p = shortestPath((a:{n})-[:{t}{b}]{d}(a)) RETURN length(p) AS r'),
 (9,  'allShortestPaths',  'MATCH p = allShortestPaths((a:{n})-[:{t}{b}]{d}(a)) RETURN length(p) AS r'),
 (10, 'shortestPath, both bound',     'MATCH (a:{n}), (b:{n}) MATCH p = shortestPath((a)-[:{t}{b}]{d}(b)) RETURN length(p) AS r'),
 (11, 'allShortestPaths, both bound', 'MATCH (a:{n}), (b:{n}) MATCH p = allShortestPaths((a)-[:{t}{b}]{d}(b)) RETURN length(p) AS r'),
 (12, 'shortestPath, end unbound',    'MATCH p = shortestPath((a:{n})-[:{t}{b}]{d}(b)) WITH a, b, p WHERE a = b RETURN length(p) AS r'),
 (13, 'shortestPath, both bound, a <> b',  'MATCH (a:{n}), (b:{n}) MATCH p = shortestPath((a)-[:{t}{b}]{d}(b)) WHERE a <> b RETURN length(p) AS r'),
 (14, 'shortestPath, end unbound, a <> b', 'MATCH p = shortestPath((a:{n})-[:{t}{b}]{d}(b)) WHERE a <> b RETURN count(*) AS r');
CREATE TEMP TABLE v312_answer (g text, f int, star text, zero text, two text);
INSERT INTO v312_answer VALUES
 ('self-loop', 1, '1', '0', 'none'), ('self-loop', 2, '1', '0', 'none'),
 ('self-loop', 3, '1', '0', 'none'), ('self-loop', 4, '1', '0,1', 'none'),
 ('self-loop', 5, '1', '0', 'none'), ('self-loop', 6, '1', '0', 'none'),
 ('self-loop', 7, '1', '0', 'none'), ('self-loop', 8, 'E', 'E', 'M'),
 ('self-loop', 9, 'E', 'E', 'M'), ('self-loop', 10, 'E', '0', 'M'),
 ('self-loop', 11, 'E', '0', 'M'), ('self-loop', 12, 'E', '0', 'M'),
 ('self-loop', 13, 'none', 'none', 'M'), ('self-loop', 14, '1', '1', 'M'),
 ('2-cycle', 1, '2', '0', '2'), ('2-cycle', 2, '2', '0', '2'),
 ('2-cycle', 3, '2', '0', '2'), ('2-cycle', 4, '2', '0,2', '2'),
 ('2-cycle', 5, '2', '0', '2'), ('2-cycle', 6, '2', '0', '2'),
 ('2-cycle', 7, '2', '0', '2'), ('2-cycle', 8, 'E', 'E', 'M'),
 ('2-cycle', 9, 'E', 'E', 'M'), ('2-cycle', 10, 'E', '0', 'M'),
 ('2-cycle', 11, 'E', '0', 'M'), ('2-cycle', 12, 'E', '0', 'M'),
 ('2-cycle', 13, 'none', 'none', 'M'), ('2-cycle', 14, '3', '3', 'M'),
 ('triangle', 1, '3', '0', '3'), ('triangle', 2, '3,3', '0', '3,3'),
 ('triangle', 3, '3', '0', '3'), ('triangle', 4, '3,3', '0,3', '3,3'),
 ('triangle', 5, '3,3', '0', '3,3'), ('triangle', 6, '3', '0', '3'),
 ('triangle', 7, '3,3', '0', '3,3'), ('triangle', 8, 'E', 'E', 'M'),
 ('triangle', 9, 'E', 'E', 'M'), ('triangle', 10, 'E', '0', 'M'),
 ('triangle', 11, 'E', '0', 'M'), ('triangle', 12, 'E', '0', 'M'),
 ('triangle', 13, 'none', 'none', 'M'), ('triangle', 14, '3', '3', 'M');

CREATE TEMP TABLE v312_form (n int, form text, q text, expected text);
INSERT INTO v312_form
SELECT row_number() OVER (ORDER BY g.g, s.f, b.k), g.g || ', ' || s.form || ', ' || b.bnd,
       replace(replace(replace(replace(s.q, '{n}', g.n), '{t}', g.t), '{d}', g.d), '{b}', b.bnd),
       CASE b.a WHEN 'E' THEN 'error: shortestPath() and allShortestPaths() do not search from a node to itself'
                WHEN 'M' THEN 'error: shortest-path patterns do not support a minimal length different from 0 or 1'
                ELSE b.a END
FROM v312_graph g
JOIN v312_answer a USING (g)
JOIN v312_shape s USING (f)
CROSS JOIN LATERAL (VALUES (1, '*', a.star), (2, '*0..', a.zero), (3, '*2..', a.two)) AS b(k, bnd, a);
-- the answers around a refusal, on the triangle
INSERT INTO v312_form VALUES
 (201, 'a WHERE on the end keeps the start out',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b:T312)) WHERE b.i <> 1 RETURN count(*) AS r$q$, '3'),
 (202, 'an OR with the path does not',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b:T312)) WHERE b.i <> 1 OR length(p) > 1 RETURN count(*) AS r$q$, 'E'),
 (203, 'nor a WHERE on the relationships alone',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[r:KN312*]-(b:T312)) WHERE size(r) > 0 RETURN count(*) AS r$q$, 'E'),
 (204, 'the relationships and a <> b',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[r:KN312*]-(b:T312)) WHERE a <> b AND size(r) > 0 RETURN count(*) AS r$q$, '3'),
 (205, 'a.i <> b.i',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b:T312)) WHERE a.i <> b.i RETURN count(*) AS r$q$, '3'),
 (206, 'a WHERE on the start alone, false',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b:T312)) WHERE a.i < 0 RETURN count(*) AS r$q$, '0'),
 (207, 'an end label the start lacks',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b:P312)) RETURN count(*) AS r$q$, '0'),
 (208, 'an end map the start fails',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b:T312 {i: 3})) RETURN length(p) AS r$q$, '1'),
 (209, 'the end unbound, *0..: the start at length 0 among the rest',
  $q$MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*0..]-(b:T312)) RETURN count(*) AS r$q$, '4'),
 (210, 'the end ranging over the start in a product',
  $q$MATCH (a:T312 {i: 1}), (b:T312) MATCH p = shortestPath((a)-[:KN312*]-(b)) RETURN count(*) AS r$q$, 'E'),
 (211, 'the product, a <> b',
  $q$MATCH (a:T312 {i: 1}), (b:T312) MATCH p = shortestPath((a)-[:KN312*]-(b)) WHERE a <> b RETURN count(*) AS r$q$, '3'),
 (212, 'one input row of several',
  $q$UNWIND [2, 1] AS x MATCH (a:T312 {i: x}) MATCH p = shortestPath((a)-[:KN312*]-(b:T312 {i: 1})) RETURN count(*) AS r$q$, 'E'),
 (213, 'the end an alias of the start',
  $q$MATCH (a:T312 {i: 1}) WITH a, a AS b MATCH p = shortestPath((a)-[:KN312*]-(b)) RETURN count(*) AS r$q$, 'E'),
 (214, 'the end by its id',
  $q$MATCH (s:T312 {i: 1}) WITH id(s) AS sid MATCH p = shortestPath((a:T312 {i: 1})-[:KN312*]-(b)) WHERE id(b) = sid RETURN count(*) AS r$q$, 'E'),
 (215, 'one variable at both ends, no row',
  $q$MATCH p = shortestPath((a:T312 {i: 99})-[:KN312*]-(a)) RETURN count(*) AS r$q$, 'E'),
 (216, 'one variable at both ends, OPTIONAL MATCH',
  $q$MATCH (a:T312 {i: 1}) OPTIONAL MATCH p = shortestPath((a)-[:KN312*]-(a)) RETURN count(p) AS r$q$, 'E'),
 (217, 'OPTIONAL MATCH, a <> b',
  $q$MATCH (a:T312 {i: 1}) OPTIONAL MATCH p = shortestPath((a)-[:KN312*]-(b)) WHERE a <> b RETURN count(p) AS r$q$, '3'),
 (218, 'ANY SHORTEST, end unbound: the start among the ends',
  $q$MATCH p = ANY SHORTEST (a:T312 {i: 1})-[:KN312*]-(b) RETURN count(*) AS r$q$, '4');
UPDATE v312_form SET expected = 'error: shortestPath() and allShortestPaths() do not search from a node to itself'
WHERE expected = 'E';
SELECT count(*) AS v312_forms,
       count(*) FILTER (WHERE expected LIKE 'error: shortestPath()%') AS v312_refused,
       count(*) FILTER (WHERE expected LIKE 'error: shortest-path%') AS v312_lower_bound
FROM v312_form;

CREATE TEMP TABLE v312_run (way text, n int, answer text);
INSERT INTO v312_run SELECT 'unbuilt, defaults', n, v357_bag(q) FROM v312_form;
SELECT v357_fallbacks(true);
INSERT INTO v312_run SELECT 'unbuilt, fallbacks', n, v357_bag(q) FROM v312_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v312_built;
INSERT INTO v312_run SELECT 'built, defaults', n, v357_bag(q) FROM v312_form;
SELECT v357_fallbacks(true);
INSERT INTO v312_run SELECT 'built, fallbacks', n, v357_bag(q) FROM v312_form;
SELECT v357_fallbacks(false);

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v312_run JOIN v312_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected FROM v312_run JOIN v312_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

DROP TABLE v312_graph, v312_shape, v312_answer, v312_form, v312_run;
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:L312 OR n:C312 OR n:P312 OR n:T312 DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- shortestPath() and allShortestPaths() over one fixed relationship
--
-- The form reads as -[*1..1]-, as Neo4j reads it: shortestPath() keeps
-- one path per pair over parallel relationships and allShortestPaths()
-- every one, a named relationship is a list of one, and a search from a
-- node to itself is refused.  Planned as a plain Expand instead, it would
-- keep every parallel relationship and answer a self-loop.  A pattern of
-- no relationship, or of several, is refused, as Neo4j refuses it.
-- Neo4j 5.26 answered each over the LDBC social network data (a comment
-- its creator both created and likes: one shortest path, two
-- all-shortest); each single-hop form also answers what its -[*1..1]-
-- twin answers.  Each runs four ways, as above.
-- 1 -K-> 2 twice, 2 -K-> 3, 5 -K-> 5, 2 -J-> 1.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) AS v366_graph FROM pdb_cypher($q$
    CREATE (a:S366 {i: 1}), (b:S366 {i: 2}), (c:S366 {i: 3}), (s:S366 {i: 5}),
           (a)-[:K366]->(b), (a)-[:K366]->(b), (b)-[:K366]->(c), (s)-[:K366]->(s),
           (b)-[:J366]->(a)$q$);
RESET client_min_messages;

CREATE TEMP TABLE v366_form (n int, form text, q text, expected text);
INSERT INTO v366_form VALUES
 (1,  'shortestPath, parallel', 'MATCH p = shortestPath((a:S366 {i: 1})-[:K366]->(b:S366 {i: 2})) RETURN length(p) AS r', '1'),
 (2,  'allShortestPaths, parallel', 'MATCH p = allShortestPaths((a:S366 {i: 1})-[:K366]->(b:S366 {i: 2})) RETURN length(p) AS r', '1,1'),
 (3,  'shortestPath, the relationship a list of one', 'MATCH p = shortestPath((a:S366 {i: 1})-[r:K366]->(b:S366 {i: 2})) RETURN size(r) AS r', '1'),
 (4,  'allShortestPaths, the relationships', 'MATCH p = allShortestPaths((a:S366 {i: 1})-[r:K366]->(b:S366 {i: 2})) RETURN type(r[0]) AS r', 'K366,K366'),
 (5,  'shortestPath, incoming', 'MATCH p = shortestPath((b:S366 {i: 2})<-[:K366]-(a:S366 {i: 1})) RETURN length(p) AS r', '1'),
 (6,  'allShortestPaths, incoming', 'MATCH p = allShortestPaths((b:S366 {i: 2})<-[:K366]-(a:S366 {i: 1})) RETURN length(p) AS r', '1,1'),
 (7,  'shortestPath, undirected', 'MATCH p = shortestPath((b:S366 {i: 2})-[:K366]-(a:S366 {i: 1})) RETURN length(p) AS r', '1'),
 (8,  'allShortestPaths, undirected, any type', 'MATCH p = allShortestPaths((b:S366 {i: 2})-[]-(a:S366 {i: 1})) RETURN length(p) AS r', '1,1,1'),
 (9,  'shortestPath, the end bound', 'MATCH (b:S366 {i: 2}) MATCH p = shortestPath((a:S366 {i: 1})-[:K366]->(b)) RETURN length(p) AS r', '1'),
 (10, 'allShortestPaths, both ends bound', 'MATCH (a:S366 {i: 1}), (b:S366 {i: 2}) MATCH p = allShortestPaths((a)-[:K366]->(b)) RETURN length(p) AS r', '1,1'),
 (11, 'shortestPath, no hop to the end', 'MATCH p = shortestPath((a:S366 {i: 1})-[:K366]->(c:S366 {i: 3})) RETURN length(p) AS r', 'none'),
 (12, 'shortestPath, a self-loop', 'MATCH p = shortestPath((s:S366 {i: 5})-[:K366]->(s)) RETURN length(p) AS r', 'E'),
 (13, 'shortestPath, a self-loop, both ends bound', 'MATCH (s:S366 {i: 5}), (t:S366 {i: 5}) MATCH p = shortestPath((s)-[:K366]->(t)) RETURN length(p) AS r', 'E'),
 (14, 'allShortestPaths, a self-loop', 'MATCH p = allShortestPaths((s:S366 {i: 5})-[:K366]->(s)) RETURN length(p) AS r', 'E'),
 (15, 'shortestPath, the end unbound', 'MATCH p = shortestPath((a:S366 {i: 1})-[:K366]->(x)) RETURN x.i AS r', 'E'),
 (16, 'shortestPath, the end unbound, a <> x', 'MATCH p = shortestPath((a:S366 {i: 1})-[:K366]->(x)) WHERE a <> x RETURN x.i AS r', '2'),
 (17, 'OPTIONAL MATCH, no hop', 'MATCH (c:S366 {i: 3}) OPTIONAL MATCH p = shortestPath((c)-[:K366]->(a:S366 {i: 1})) RETURN length(p) AS r', 'none'),
 (18, 'shortestPath, no path variable', 'MATCH (a:S366 {i: 1}) MATCH shortestPath((a)-[:K366]->(b:S366 {i: 2})) RETURN b.i AS r', '2'),
 (101, 'shortestPath, two relationships', 'MATCH p = shortestPath((a:S366 {i: 1})-[:K366]->(b)-[:K366]->(c:S366 {i: 3})) RETURN length(p) AS r', 'S'),
 (102, 'allShortestPaths, two relationships', 'MATCH p = allShortestPaths((a:S366 {i: 1})-[:K366]->(b)-[:K366]->(c:S366 {i: 3})) RETURN length(p) AS r', 'SA'),
 (103, 'shortestPath, two variable-length relationships', 'MATCH p = shortestPath((a:S366 {i: 1})-[:K366*]->(b)-[:K366*]->(c:S366 {i: 3})) RETURN length(p) AS r', 'S'),
 (104, 'shortestPath, no relationship', 'MATCH p = shortestPath((a:S366 {i: 1})) RETURN length(p) AS r', 'S');
UPDATE v366_form SET expected = CASE expected
    WHEN 'E' THEN 'error: shortestPath() and allShortestPaths() do not search from a node to itself'
    WHEN 'S' THEN 'error: Cypher plan error: SyntaxError: shortestPath(...) requires a pattern containing a single relationship'
    WHEN 'SA' THEN 'error: Cypher plan error: SyntaxError: allShortestPaths(...) requires a pattern containing a single relationship'
    ELSE expected END;
-- each single-hop form's -[*1..1]- twin
ALTER TABLE v366_form ADD COLUMN twin text;
UPDATE v366_form SET twin = regexp_replace(q, '-\[([^]*]*)\]-', '-[\1*1..1]-') WHERE n < 100;
SELECT count(*) AS v366_forms, count(twin) AS v366_twins,
       count(*) FILTER (WHERE twin LIKE '%*1..1]%') AS v366_twins_rewritten
FROM v366_form;

CREATE TEMP TABLE v366_run (way text, n int, answer text, twin_answer text);
INSERT INTO v366_run SELECT 'unbuilt, defaults', n, v357_bag(q),
       CASE WHEN twin IS NOT NULL THEN v357_bag(twin) END FROM v366_form;
SELECT v357_fallbacks(true);
INSERT INTO v366_run SELECT 'unbuilt, fallbacks', n, v357_bag(q),
       CASE WHEN twin IS NOT NULL THEN v357_bag(twin) END FROM v366_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v366_built;
INSERT INTO v366_run SELECT 'built, defaults', n, v357_bag(q),
       CASE WHEN twin IS NOT NULL THEN v357_bag(twin) END FROM v366_form;
SELECT v357_fallbacks(true);
INSERT INTO v366_run SELECT 'built, fallbacks', n, v357_bag(q),
       CASE WHEN twin IS NOT NULL THEN v357_bag(twin) END FROM v366_form;
SELECT v357_fallbacks(false);

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected,
       count(*) FILTER (WHERE twin_answer IS NOT NULL AND answer = twin_answer) AS as_twin
FROM v366_run JOIN v366_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected, twin_answer FROM v366_run JOIN v366_form USING (n)
WHERE answer IS DISTINCT FROM expected
   OR (twin IS NOT NULL AND answer IS DISTINCT FROM twin_answer)
ORDER BY way, n;

DROP TABLE v366_form, v366_run;
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n:S366) DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- Every path, on every tier
--
-- A variable-length match without a shortest selector returns every path:
-- under TRAIL (the default) every walk with no relationship twice, under
-- ACYCLIC every walk with no node twice, under WALK every walk.  This
-- holds on every tier (strategy) that serves the walk, including one that
-- keeps one path per node and must decline the walks it cannot answer
-- that way: a WHERE over nodes(p), or a relationship map or WHERE the
-- store cannot serve.  A relationship map holds on every relationship of
-- the walk, named path or not, and an empty relationship list an earlier
-- clause bound matches the zero-length path under a lower bound of 0.
-- Graph: 1->2, 1->3, 2->4 (twice, w 1 and w 2), 3->4 (w 2), 4->5, 1->5,
-- 2->3, 4->1, 5->6, all K363 (w 1 unless said), and 3->6 X363; 2 and 4 are
-- also M363.  Each form, named and unnamed, from 1 and from 4, in every
-- direction, under 1..3, 0..2 and 2..4, is checked against the walks a
-- recursive query over the table enumerates: plain, a WHERE over nodes(p)
-- that keeps every node and one that drops node 3, the map {w: 1}, the
-- same as all() over the relationships, an end label, and DISTINCT ends.
-- Each runs on edges written in the statement's own transaction, on edges
-- the store has not built, and on a built store, at the defaults and with
-- every fast path at its fallback.
-- ==============================================================================
CREATE FUNCTION v363_paths(s int, dir text, lo int, hi int, w int, excl int, mode text DEFAULT 'trail')
RETURNS TABLE (b int, len int) LANGUAGE sql AS $f$
WITH RECURSIVE e AS (
  SELECT x.edge_id, (f.properties->>'i')::int AS fi, (t.properties->>'i')::int AS ti,
         (x.properties->>'w')::int AS ew
  FROM pdb_edges x JOIN pdb_nodes f ON f.node_id = x.from_node JOIN pdb_nodes t ON t.node_id = x.to_node
  WHERE x.edge_type = 'K363' AND f.node_labels @> ARRAY['V363']),
st AS (
  SELECT e.edge_id, e.fi AS a, e.ti AS b, e.ew FROM e WHERE dir IN ('->', '-')
  UNION ALL
  SELECT e.edge_id, e.ti, e.fi, e.ew FROM e WHERE dir IN ('<-', '-') AND NOT (dir = '-' AND e.fi = e.ti)),
t(cur, edges, nodes, len) AS (
  SELECT s, ARRAY[]::bigint[], ARRAY[s], 0
  UNION ALL
  SELECT st.b, t.edges || st.edge_id, t.nodes || st.b, t.len + 1
  FROM t JOIN st ON st.a = t.cur
  WHERE t.len < hi AND (w IS NULL OR st.ew = w)
    AND (mode = 'walk' OR (mode = 'trail' AND st.edge_id <> ALL (t.edges))
         OR (mode = 'acyclic' AND st.b <> ALL (t.nodes))))
SELECT cur, len FROM t
WHERE len >= lo AND (excl IS NULL OR excl <> ALL (nodes))
$f$;

CREATE TEMP TABLE v363_form (n int, form text, q text, s int, dir text, lo int, hi int,
                              w int, excl int, mode text, kind text, named boolean,
                              expected text);
INSERT INTO v363_form
SELECT row_number() OVER (), f.k || CASE WHEN pm.named THEN '' ELSE ', unnamed' END
         || ', ' || d.dir || ', ' || b.lo || '..' || b.hi || ', from ' || s.s,
  format('MATCH %s(a:V363 {i: %s})%s(b%s) %s RETURN %s',
         CASE WHEN pm.named THEN 'p = ' ELSE '' END, s.s,
         CASE d.dir WHEN '->' THEN '-[' || f.rv || ':K363*' || b.lo || '..' || b.hi || f.map || ']->'
                    WHEN '<-' THEN '<-[' || f.rv || ':K363*' || b.lo || '..' || b.hi || f.map || ']-'
                    ELSE '-[' || f.rv || ':K363*' || b.lo || '..' || b.hi || f.map || ']-' END,
         f.endlab, f.wh,
         CASE WHEN f.k = 'distinct' THEN 'DISTINCT toString(b.i) AS r'
              WHEN pm.named THEN 'toString(b.i) + '':'' + toString(length(p)) AS r'
              ELSE 'toString(b.i) AS r' END),
  s.s, d.dir, b.lo, b.hi, f.w, f.excl, 'trail', f.k, pm.named, NULL
FROM (VALUES ('->'), ('<-'), ('-')) d(dir)
CROSS JOIN (VALUES (1, 3), (0, 2), (2, 4)) b(lo, hi)
CROSS JOIN (VALUES (1), (4)) s(s)
CROSS JOIN (VALUES
  ('plain', '', '', '', '', NULL::int, NULL::int),
  ('nodes(p), every node', '', '', '', 'WHERE all(x IN nodes(p) WHERE x.i > 0)', NULL, NULL),
  ('nodes(p), not 3', '', '', '', 'WHERE all(x IN nodes(p) WHERE x.i <> 3)', NULL, 3),
  ('map', '', ' {w: 1}', '', '', 1, NULL),
  ('all() over the relationships', 'r', '', '', 'WHERE all(x IN r WHERE x.w = 1)', 1, NULL),
  ('end label', '', '', ':M363', '', NULL, NULL),
  ('distinct', '', '', '', '', NULL, NULL)
) f(k, rv, map, endlab, wh, w, excl)
CROSS JOIN (VALUES (true), (false)) pm(named)
WHERE pm.named OR f.k NOT IN ('distinct', 'nodes(p), every node', 'nodes(p), not 3');
-- the path modes, and an empty relationship list an earlier clause bound
-- (Neo4j: under *0.. the zero-length path, which ends at the start)
INSERT INTO v363_form VALUES
 (1001, 'ACYCLIC, named', 'MATCH p = (a:V363 {i: 1})-[:K363*ACYCLIC 1..3]->(b) RETURN toString(b.i) + '':'' + toString(length(p)) AS r',
  1, '->', 1, 3, NULL, NULL, 'acyclic', 'plain', true, NULL),
 (1002, 'ACYCLIC, unnamed', 'MATCH (a:V363 {i: 1})-[:K363*ACYCLIC 1..3]->(b) RETURN toString(b.i) AS r',
  1, '->', 1, 3, NULL, NULL, 'acyclic', 'plain', false, NULL),
 (1003, 'ACYCLIC, undirected, named', 'MATCH p = (a:V363 {i: 4})-[:K363*ACYCLIC 1..3]-(b) RETURN toString(b.i) + '':'' + toString(length(p)) AS r',
  4, '-', 1, 3, NULL, NULL, 'acyclic', 'plain', true, NULL),
 (1004, 'WALK, named', 'MATCH p = (a:V363 {i: 1})-[:K363*WALK 1..3]->(b) RETURN toString(b.i) + '':'' + toString(length(p)) AS r',
  1, '->', 1, 3, NULL, NULL, 'walk', 'plain', true, NULL),
 (1005, 'WALK, unnamed', 'MATCH (a:V363 {i: 1})-[:K363*WALK 1..3]->(b) RETURN toString(b.i) AS r',
  1, '->', 1, 3, NULL, NULL, 'walk', 'plain', false, NULL),
 (1006, 'WALK, undirected, named', 'MATCH p = (a:V363 {i: 4})-[:K363*WALK 1..2]-(b) RETURN toString(b.i) + '':'' + toString(length(p)) AS r',
  4, '-', 1, 2, NULL, NULL, 'walk', 'plain', true, NULL),
 (1007, 'an empty bound list, *0..', 'MATCH (a:V363 {i: 1})-[rs:K363*0..1]->(b) WITH a, rs, b MATCH (a)-[rs*0..]->(c) RETURN toString(b.i) + '':'' + toString(c.i) AS r',
  NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '1:1,2:2,3:3,5:5'),
 (1008, 'an empty bound list, *0..1', 'MATCH (a:V363 {i: 1})-[rs:K363*0..1]->(b) WITH a, rs, b MATCH (a)-[rs*0..1]->(c) RETURN toString(b.i) + '':'' + toString(c.i) AS r',
  NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '1:1,2:2,3:3,5:5'),
 (1009, 'an empty bound list, *', 'MATCH (a:V363 {i: 1})-[rs:K363*0..1]->(b) WITH a, rs, b MATCH (a)-[rs*]->(c) RETURN toString(b.i) + '':'' + toString(c.i) AS r',
  NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '2:2,3:3,5:5');

CREATE TEMP TABLE v363_run (way text, n int, answer text);
-- edges written in the statement's own transaction
BEGIN;
SET LOCAL client_min_messages TO warning;
SELECT count(*) AS v363_graph FROM pdb_cypher($q$
    CREATE (n1:V363 {i: 1}), (n2:V363:M363 {i: 2}), (n3:V363 {i: 3}), (n4:V363:M363 {i: 4}),
           (n5:V363 {i: 5}), (n6:V363 {i: 6}),
           (n1)-[:K363 {w: 1}]->(n2), (n1)-[:K363 {w: 1}]->(n3), (n2)-[:K363 {w: 1}]->(n4),
           (n2)-[:K363 {w: 2}]->(n4), (n3)-[:K363 {w: 2}]->(n4), (n4)-[:K363 {w: 1}]->(n5),
           (n1)-[:K363 {w: 1}]->(n5), (n2)-[:K363 {w: 1}]->(n3), (n4)-[:K363 {w: 1}]->(n1),
           (n5)-[:K363 {w: 1}]->(n6), (n3)-[:X363]->(n6)$q$);
INSERT INTO v363_run SELECT 'in its transaction, defaults', n, v357_bag(q) FROM v363_form;
SELECT v357_fallbacks(true);
INSERT INTO v363_run SELECT 'in its transaction, fallbacks', n, v357_bag(q) FROM v363_form;
SELECT v357_fallbacks(false);
SELECT count(*) FROM pdb_cypher('MATCH (n:V363) DETACH DELETE n');
COMMIT;
-- committed: unbuilt, then built
SET client_min_messages TO warning;
SELECT count(*) AS v363_graph FROM pdb_cypher($q$
    CREATE (n1:V363 {i: 1}), (n2:V363:M363 {i: 2}), (n3:V363 {i: 3}), (n4:V363:M363 {i: 4}),
           (n5:V363 {i: 5}), (n6:V363 {i: 6}),
           (n1)-[:K363 {w: 1}]->(n2), (n1)-[:K363 {w: 1}]->(n3), (n2)-[:K363 {w: 1}]->(n4),
           (n2)-[:K363 {w: 2}]->(n4), (n3)-[:K363 {w: 2}]->(n4), (n4)-[:K363 {w: 1}]->(n5),
           (n1)-[:K363 {w: 1}]->(n5), (n2)-[:K363 {w: 1}]->(n3), (n4)-[:K363 {w: 1}]->(n1),
           (n5)-[:K363 {w: 1}]->(n6), (n3)-[:X363]->(n6)$q$);
RESET client_min_messages;
-- every form's paths, from the table, over the graph every way holds
UPDATE v363_form f SET expected = (
  SELECT coalesce(string_agg(x, ',' ORDER BY x), 'none') FROM (
     SELECT CASE WHEN f.named THEN o.b || ':' || o.len ELSE o.b::text END AS x
     FROM v363_paths(f.s, f.dir, f.lo, f.hi, f.w, f.excl, f.mode) o
     WHERE f.kind <> 'distinct' AND (f.kind <> 'end label' OR o.b IN (2, 4))
     UNION ALL
     SELECT DISTINCT o.b::text FROM v363_paths(f.s, f.dir, f.lo, f.hi, f.w, f.excl, f.mode) o
     WHERE f.kind = 'distinct') z)
WHERE f.expected IS NULL;
SELECT count(*) AS v363_forms,
       count(*) FILTER (WHERE expected LIKE '%,%,%') AS v363_several_paths,
       sum(length(expected) - length(replace(expected, ',', '')) + 1)
         FILTER (WHERE expected <> 'none') AS v363_paths_expected
FROM v363_form;
INSERT INTO v363_run SELECT 'unbuilt, defaults', n, v357_bag(q) FROM v363_form;
SELECT v357_fallbacks(true);
INSERT INTO v363_run SELECT 'unbuilt, fallbacks', n, v357_bag(q) FROM v363_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v363_built;
INSERT INTO v363_run SELECT 'built, defaults', n, v357_bag(q) FROM v363_form;
SELECT v357_fallbacks(true);
INSERT INTO v363_run SELECT 'built, fallbacks', n, v357_bag(q) FROM v363_form;
SELECT v357_fallbacks(false);

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v363_run JOIN v363_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected FROM v363_run JOIN v363_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

-- A walk refuses what it cannot answer whole, never cuts it short: a path
-- longer than the 32 relationships one walk holds when the bound asks for
-- more, and a walk whose per-node fetches outrun
-- plexaridb.cypher_dfs_spi_max_calls (0: no cap).
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$UNWIND range(1, 40) AS i CREATE (:L363 {i: i})$q$) r;
SELECT count(*) FROM pdb_cypher($q$MATCH (a:L363), (b:L363) WHERE b.i = a.i + 1 CREATE (a)-[:LN363]->(b)$q$) r;
RESET client_min_messages;
SELECT v357_bag('MATCH (a:L363 {i: 1})-[:LN363*]->(b) RETURN count(*) AS r') AS unbounded_on_40;
SELECT v357_bag('MATCH (a:L363 {i: 1})-[:LN363*..32]->(b) RETURN count(*) AS r') AS up_to_32_on_40;
SELECT v357_bag('MATCH (a:L363 {i: 9})-[:LN363*]->(b) RETURN count(*) AS r') AS unbounded_on_32;
SET plexaridb.cypher_dfs_spi_max_calls = 2;
SELECT v357_bag('MATCH (a:L363 {i: 1})-[:LN363*..5]->(b) RETURN count(*) AS r') AS budget_of_2;
SET plexaridb.cypher_dfs_spi_max_calls = 0;
SELECT v357_bag('MATCH (a:L363 {i: 1})-[:LN363*..5]->(b) RETURN count(*) AS r') AS no_budget;
RESET plexaridb.cypher_dfs_spi_max_calls;

DROP TABLE v363_form, v363_run;
DROP FUNCTION v363_paths(int, text, int, int, int, int, text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:V363 OR n:L363 DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- A pattern variable bound to null matches nothing
--
-- A node, relationship or relationship list that an earlier clause bound
-- constrains the pattern that names it again.  Bound to null, it matches
-- nothing, in every position -- the start, the end, an inner node, a node
-- named alone -- and an OPTIONAL MATCH over it keeps its row with nulls.
-- Expanding such a row as if the variable were free would be wrong: a
-- null end would match every neighbour, a null relationship every
-- relationship, and one null row in a batch would widen every row.  A
-- bound relationship list likewise constrains the walk whatever else the
-- pattern carries (a named path, a relationship map, a WHERE, end
-- properties).  Neo4j 5.26 gives the answers below.  Each form runs at
-- the defaults and with every fast path at its fallback, on an unbuilt
-- and on a built store, and on the built store through the opt-in graph
-- reader.
-- Graph: 1->2, 1->3, 2->4, 3->4, 4->5, all R365 {w: 1}; no V365None node.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$CREATE (a:V365 {i: 1})-[:R365 {w: 1}]->(b:V365 {i: 2})-[:R365 {w: 1}]->(d:V365 {i: 4}), (a)-[:R365 {w: 1}]->(c:V365 {i: 3})-[:R365 {w: 1}]->(d), (d)-[:R365 {w: 1}]->(:V365 {i: 5})$q$) r;
RESET client_min_messages;

CREATE TEMP TABLE v365_form (n int, form text, q text, expected text);
INSERT INTO v365_form VALUES
-- the end
(1, 'end, one hop', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(2, 'end, one hop, rows', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN z.i AS r', 'none'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(3, 'end, one hop, undirected', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]-(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(4, 'end, one hop, any type', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(5, 'end, one hop, distinct', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(DISTINCT a) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(6, 'end, one hop, grouped', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365)-[:R365]->(z) RETURN a.i AS r, count(*) AS c', 'none'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(7, 'end, walk', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365*]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(8, 'end, walk, rows', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365*1..2]->(z) RETURN z.i AS r LIMIT 3', 'none'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(9, 'end, walk, named', 'OPTIONAL MATCH (z:V365None) MATCH p = (a:V365 {i: 1})-[:R365*]->(z) RETURN count(p) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(10, 'end, walk from 0', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365*0..2]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(11, 'end, walk, distinct', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365*]->(z) RETURN count(DISTINCT z) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(12, 'end, walk, map', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365* {w: 1}]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- the start
(20, 'start, one hop', 'OPTIONAL MATCH (z:V365None) MATCH (z)-[:R365]->(b) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(21, 'start, one hop, labelled end', 'OPTIONAL MATCH (z:V365None) MATCH (z)-[:R365]->(b:V365) RETURN count(b) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(22, 'start, walk', 'OPTIONAL MATCH (z:V365None) MATCH (z)-[:R365*]->(b) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(23, 'start and end', 'OPTIONAL MATCH (y:V365None) OPTIONAL MATCH (z:V365None) MATCH (y)-[:R365]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- an inner node
(30, 'inner, one hop', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]->(z)-[:R365]->(d) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(31, 'inner, walk', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365*]->(z)-[:R365]->(d) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- a node named alone
(40, 'node alone', 'OPTIONAL MATCH (z:V365None) MATCH (z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(41, 'node alone, label', 'OPTIONAL MATCH (z:V365None) MATCH (z:V365) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(42, 'node alone, map', 'OPTIONAL MATCH (z:V365None) MATCH (z {i: 1}) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- a relationship and a relationship list
(50, 'relationship', 'OPTIONAL MATCH (:V365None)-[q:R365]->() MATCH (a)-[q]->(b) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(51, 'relationship, any type', 'OPTIONAL MATCH (:V365None)-[q]->() MATCH ()-[q]->() RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(52, 'list bound to null', 'OPTIONAL MATCH (:V365None)-[q:R365]->() WITH CASE WHEN q IS NULL THEN null ELSE [q] END AS qs MATCH (x)-[qs*]->(y) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(53, 'list, named path', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH p = (x)-[qs*]->(y) RETURN x.i * 10 + y.i AS r', '12'),
(54, 'list, map it holds', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH (x)-[qs* {w: 1}]->(y) RETURN x.i * 10 + y.i AS r', '12'),
(55, 'list, map it fails', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH (x)-[qs* {w: 2}]->(y) RETURN x.i * 10 + y.i AS r', 'none'),
(56, 'list, WHERE', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH (x)-[qs*]->(y) WHERE y.i > 0 RETURN x.i * 10 + y.i AS r', '12'),
(57, 'list, end map', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH (x)-[qs*]->(y:V365 {i: 2}) RETURN x.i * 10 + y.i AS r', '12'),
(58, 'list, a batch with a null', 'UNWIND [1, 9] AS k OPTIONAL MATCH (:V365 {i: k})-[q:R365]->(:V365 {i: 2}) WITH CASE WHEN q IS NULL THEN null ELSE [q] END AS qs MATCH (x)-[qs*]->(y) RETURN x.i * 10 + y.i AS r', '12'),
-- a batch with one null row
(60, 'batch, end, one hop', 'UNWIND [2, 9] AS k OPTIONAL MATCH (z:V365 {i: k}) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN k * 10 + z.i AS r', '22'),
(61, 'batch, end, walk', 'UNWIND [4, 9] AS k OPTIONAL MATCH (z:V365 {i: k}) MATCH (a:V365 {i: 1})-[:R365*]->(z) RETURN k * 10 + z.i AS r', '44,44'),
(62, 'batch, start', 'UNWIND [2, 9] AS k OPTIONAL MATCH (z:V365 {i: k}) MATCH (z)-[:R365]->(b) RETURN k * 10 + b.i AS r', '24'),
(63, 'batch, relationship', 'UNWIND [2, 9] AS k OPTIONAL MATCH (:V365 {i: k})-[q:R365]->() MATCH (a)-[q]->(b) RETURN a.i * 10 + b.i AS r', '24'),
-- an OPTIONAL MATCH over it keeps the row
(70, 'optional, end, one hop', 'OPTIONAL MATCH (z:V365None) OPTIONAL MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(*) * 10 + count(a) AS r', '10'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(71, 'optional, end, walk', 'OPTIONAL MATCH (z:V365None) OPTIONAL MATCH (a:V365 {i: 1})-[:R365*]->(z) RETURN count(*) * 10 + count(a) AS r', '10'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(72, 'optional, start', 'OPTIONAL MATCH (z:V365None) OPTIONAL MATCH (z)-[:R365]->(b) RETURN count(*) * 10 + count(b) AS r', '10'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(73, 'optional, node alone', 'OPTIONAL MATCH (z:V365None) OPTIONAL MATCH (z:V365) RETURN count(*) * 10 + count(z) AS r', '10'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(74, 'optional, relationship', 'OPTIONAL MATCH (:V365None)-[q:R365]->() OPTIONAL MATCH (a)-[q]->(b) RETURN count(*) * 10 + count(a) AS r', '10'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- subqueries and the other readers of a pattern
(80, 'EXISTS', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1}) WHERE EXISTS { MATCH (a)-[:R365]->(z) } RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(81, 'COUNT, one hop', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1}) RETURN COUNT { (a)-[:R365]->(z) } AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(82, 'COUNT, walk', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1}) RETURN COUNT { (a)-[:R365*]->(z) } AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(83, 'COLLECT', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1}) RETURN size(COLLECT { MATCH (a)-[:R365]->(z) RETURN z }) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(84, 'CALL, end', 'OPTIONAL MATCH (z:V365None) CALL { WITH z MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(*) AS c } RETURN c AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(85, 'CALL, start', 'OPTIONAL MATCH (z:V365None) CALL { WITH z MATCH (z)-[:R365]->(b) RETURN count(*) AS c } RETURN c AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(86, 'pattern comprehension', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1}) RETURN size([(a)-[:R365]->(z) | z]) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(87, 'shortestPath', 'OPTIONAL MATCH (z:V365None) MATCH p = shortestPath((a:V365 {i: 1})-[:R365*]->(z)) RETURN count(p) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(88, 'allShortestPaths', 'OPTIONAL MATCH (z:V365None) MATCH p = allShortestPaths((a:V365 {i: 1})-[:R365*]->(z)) RETURN count(p) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(89, 'ANY SHORTEST', 'OPTIONAL MATCH (z:V365None) MATCH p = ANY SHORTEST (a:V365 {i: 1})-[:R365*]->(z) RETURN count(p) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(90, 'through WITH', 'OPTIONAL MATCH (z:V365None) WITH z, 1 AS one MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- bound to a node, the pattern still holds to it
(95, 'bound end, one hop', 'OPTIONAL MATCH (z:V365 {i: 2}) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(*) AS r', '1'),
(96, 'bound end, walk', 'MATCH (z:V365 {i: 4}) WITH z MATCH (a:V365 {i: 1})-[:R365*]->(z) RETURN count(*) AS r', '2'),
(97, 'bound node alone', 'MATCH (z:V365 {i: 4}) WITH z MATCH (z:V365) RETURN z.i AS r', '4'),
(98, 'bound node alone, label it lacks', 'MATCH (z:V365 {i: 4}) WITH z MATCH (z:V365None) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(99, 'bound relationship', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH q MATCH (a)-[q]->(b) RETURN a.i * 10 + b.i AS r', '12'),
(100, 'bound end, sorted and limited', 'MATCH (z:V365 {i: 2}) WITH z MATCH (a:V365)-[:R365]->(z) RETURN a.i AS r ORDER BY r LIMIT 3', '1'),
(101, 'bound relationship, sorted and limited', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH q MATCH (a)-[q]->(b) RETURN b.i AS r ORDER BY r LIMIT 3', '2'),
(102, 'bound relationship, chain', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH q MATCH (a)-[q]->(b)-[:R365]->(c) RETURN count(*) AS r', '1'),
(103, 'bound end, chain', 'MATCH (z:V365 {i: 4}) WITH z MATCH (a:V365 {i: 1})-[:R365]->(m)-[:R365]->(z) RETURN count(*) AS r', '2'),
(104, 'end bound to null, chain', 'OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]->(m)-[:R365]->(z) RETURN count(*) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(105, 'bound end, grouped', 'MATCH (z:V365 {i: 4}) WITH z MATCH (a:V365)-[:R365]->(z) RETURN a.i AS r, count(*) AS c', '2,3'),
(106, 'bound start and end', 'MATCH (a:V365 {i: 1}), (z:V365 {i: 2}) WITH a, z MATCH (a)-[:R365]->(z) RETURN count(*) AS r', '1'),
(107, 'bound ends, a batch', 'UNWIND [2, 3, 5] AS k MATCH (z:V365 {i: k}) WITH z MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN z.i AS r', '2,3'),
(108, 'bound ends and nulls, a batch', 'UNWIND [2, 9, 3] AS k OPTIONAL MATCH (z:V365 {i: k}) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN z.i AS r', '2,3'),
(109, 'bound end, distinct ends', 'MATCH (z:V365 {i: 4}) WITH z MATCH (a:V365 {i: 1})-[:R365*]->(z) RETURN count(DISTINCT z) AS r', '1'),
(110, 'list, ANY SHORTEST', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH p = ANY SHORTEST (x)-[qs*]->(y) RETURN x.i * 10 + y.i AS r', '12'),
(111, 'list, shortestPath', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH p = shortestPath((x)-[qs*]->(y)) RETURN x.i * 10 + y.i AS r', 'error: Cypher plan error: SyntaxError: bound relationships are not allowed in shortestPath(...) or allShortestPaths(...)'),
(112, 'list bound to null, ANY SHORTEST', 'OPTIONAL MATCH (:V365None)-[q:R365]->() WITH CASE WHEN q IS NULL THEN null ELSE [q] END AS qs MATCH p = ANY SHORTEST (x)-[qs*]->(y) RETURN count(p) AS r', '0'),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
(113, 'list, ALL SHORTEST', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH p = ALL SHORTEST (x)-[qs*]->(y) RETURN x.i * 10 + y.i AS r', '12'),
(114, 'list, ANY SHORTEST, a WHERE it holds', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH p = ANY SHORTEST (x)-[qs*]->(y) WHERE y.i = 2 RETURN length(p) AS r', '1'),
(115, 'list, ANY SHORTEST, a WHERE it fails', 'MATCH (:V365 {i: 1})-[q:R365]->(:V365 {i: 2}) WITH [q] AS qs MATCH p = ANY SHORTEST (x)-[qs*]->(y) WHERE y.i = 3 RETURN length(p) AS r', 'none');

CREATE TEMP TABLE v365_run (way text, n int, answer text);
INSERT INTO v365_run SELECT 'unbuilt, defaults', n, v357_bag(q) FROM v365_form;
SELECT v357_fallbacks(true);
INSERT INTO v365_run SELECT 'unbuilt, fallbacks', n, v357_bag(q) FROM v365_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v365_built;
INSERT INTO v365_run SELECT 'built, defaults', n, v357_bag(q) FROM v365_form;
SELECT v357_fallbacks(true);
INSERT INTO v365_run SELECT 'built, fallbacks', n, v357_bag(q) FROM v365_form;
SELECT v357_fallbacks(false);
-- the opt-in graph reader, which serves a hop's topology from the store
SET plexaridb.expand_use_graph_reader = 'csr';
INSERT INTO v365_run SELECT 'built, graph reader', n, v357_bag(q) FROM v365_form;
RESET plexaridb.expand_use_graph_reader;

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v365_run JOIN v365_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected FROM v365_run JOIN v365_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

-- A binding the plan proves non-null keeps its plan: no gate under a hop
-- from a node a MATCH bound, and one under a hop into an OPTIONAL MATCH's.
SELECT pdb_cypher('EXPLAIN MATCH (a:V365 {i: 1}) WITH a MATCH (a)-[:R365]->(b) RETURN b.i AS r')::text NOT LIKE '%Filter%' AS v365_no_gate;
SELECT pdb_cypher('EXPLAIN OPTIONAL MATCH (z:V365None) MATCH (a:V365 {i: 1})-[:R365]->(z) RETURN count(*) AS r')::text LIKE '%Filter%' AS v365_gate;  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
-- A label restated on a node a scan bound with it is not checked again.
SELECT pdb_cypher('EXPLAIN MATCH (a:V365 {i: 1}) WITH a MATCH (a:V365)-[:R365]->(b) RETURN b.i AS r')::text NOT LIKE '%Filter%' AS v365_label_proven;
SELECT pdb_cypher('EXPLAIN MATCH (a:V365 {i: 1}) WITH a MATCH (a:V365None)-[:R365]->(b) RETURN b.i AS r')::text LIKE '%Filter%' AS v365_label_checked;  -- label-absent: the OPTIONAL MATCH misses, so its variable is null

DROP TABLE v365_form, v365_run;
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n:V365) DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- A count over a chain keeps relationship uniqueness
--
-- One MATCH binds each relationship once: (a)-[:U]->(b)<-[:U]-(c) never
-- uses the hop a->b again as the second hop.  A count tier (strategy)
-- that adds the middle node's degree per row would count that reuse: it
-- would answer one match per middle node for three pairs whose middle
-- nodes each have one incoming relationship, where none exists, and the
-- square of a degree for the undirected and in-in forms grouped by the
-- middle node.  Each form, grouped by the
-- start, the middle or the end node, or not at all, is checked against the
-- matches a join of the relationship table enumerates (every relationship
-- distinct, each hop in its direction, an undirected self-loop once), at
-- the defaults and with every fast path at its fallback, on edges the store
-- has not built and on a built store.
-- Graph (Q369): 1->2 twice, 2->1, 2->3, 3->1, 1->4, 4->2, 2->2 (a
-- self-loop), 5->5, all U369; 2->3, 3->2, 1->1 W369; 1->6 and 6->2 U369
-- through a Z369 node 6.  Three P369->B369 pairs, one incoming each.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$CREATE (:P369 {i: 1})-[:K369]->(:B369 {born: 10}), (:P369 {i: 2})-[:K369]->(:B369 {born: 20}), (:P369 {i: 3})-[:K369]->(:B369 {born: 30})$q$) r;
SELECT count(*) FROM pdb_cypher($q$CREATE (n1:Q369 {i: 1}), (n2:Q369 {i: 2}), (n3:Q369 {i: 3}), (n4:Q369 {i: 4}), (n5:Q369 {i: 5}), (n6:Z369 {i: 6}),
 (n1)-[:U369]->(n2), (n1)-[:U369]->(n2), (n2)-[:U369]->(n1), (n2)-[:U369]->(n3), (n3)-[:U369]->(n1), (n1)-[:U369]->(n4), (n4)-[:U369]->(n2),
 (n2)-[:U369]->(n2), (n5)-[:U369]->(n5), (n2)-[:W369]->(n3), (n3)-[:W369]->(n2), (n1)-[:W369]->(n1), (n1)-[:U369]->(n6), (n6)-[:U369]->(n2)$q$) r;
RESET client_min_messages;

-- the matches of (a)-[t1]-(b)-[t2]-(c)[-[t3]-(d)], hop directions d1, d2,
-- d3 ('->', '<-', '-'), every relationship distinct (uniq: the hops are of
-- one MATCH clause; across clauses a relationship may be bound again)
CREATE FUNCTION v369_matches(t1 text, d1 text, t2 text, d2 text,
                             t3 text DEFAULT NULL, d3 text DEFAULT NULL,
                             uniq boolean DEFAULT true)
RETURNS TABLE (a int, b int, c int, d int, al text, cl text) LANGUAGE sql AS $f$
WITH e AS (
  SELECT x.edge_id, x.edge_type, (f.properties->>'i')::int AS s, (t.properties->>'i')::int AS t,
         f.node_labels[1] AS sl, t.node_labels[1] AS tl
  FROM pdb_edges x JOIN pdb_nodes f ON f.node_id = x.from_node JOIN pdb_nodes t ON t.node_id = x.to_node
  WHERE f.node_labels && ARRAY['Q369', 'Z369']),
hop AS (
  SELECT 1 AS h, edge_id, s AS x, t AS y, sl AS xl, tl AS yl FROM e WHERE edge_type = t1 AND d1 IN ('->', '-')
  UNION ALL SELECT 1, edge_id, t, s, tl, sl FROM e WHERE edge_type = t1 AND d1 IN ('<-', '-') AND NOT (d1 = '-' AND s = t)
  UNION ALL SELECT 2, edge_id, s, t, sl, tl FROM e WHERE edge_type = t2 AND d2 IN ('->', '-')
  UNION ALL SELECT 2, edge_id, t, s, tl, sl FROM e WHERE edge_type = t2 AND d2 IN ('<-', '-') AND NOT (d2 = '-' AND s = t)
  UNION ALL SELECT 3, edge_id, s, t, sl, tl FROM e WHERE edge_type = t3 AND d3 IN ('->', '-')
  UNION ALL SELECT 3, edge_id, t, s, tl, sl FROM e WHERE edge_type = t3 AND d3 IN ('<-', '-') AND NOT (d3 = '-' AND s = t))
SELECT h1.x, h1.y, h2.y, h3.y, h1.xl, h2.yl
FROM hop h1 JOIN hop h2 ON h2.h = 2 AND h2.x = h1.y AND (h2.edge_id <> h1.edge_id OR NOT uniq)
LEFT JOIN hop h3 ON h3.h = 3 AND h3.x = h2.y AND h3.edge_id <> h1.edge_id AND h3.edge_id <> h2.edge_id
WHERE h1.h = 1 AND (t3 IS NULL) = (h3.edge_id IS NULL)
$f$;

CREATE FUNCTION v369_bag(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text;
BEGIN
  SELECT coalesce(string_agg(g || ':' || n, ',' ORDER BY g || ':' || n), 'none')
    INTO a
    FROM (SELECT CASE jsonb_typeof(r->'g') WHEN 'object' THEN r->'g'->>'i'
                 ELSE coalesce(r->>'g', '*') END AS g, r->>'n' AS n
          FROM pdb_cypher(q) r) x;
  RETURN a;
EXCEPTION WHEN others THEN
  RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END $$;

CREATE TEMP TABLE v369_form (n int, form text, q text, t1 text, d1 text, t2 text, d2 text,
                              t3 text, d3 text, grp text, dist boolean, cl text, expected text,
                              an int, uniq boolean DEFAULT true);
-- every direction pair over one type, grouped by each node and not at all
INSERT INTO v369_form
SELECT row_number() OVER (), d1.d || ' ' || d2.d || ', by ' || g.g || CASE WHEN g.dist THEN ', distinct' ELSE '' END,
  format('MATCH (a:Q369)%s(b)%s(c) RETURN %s',
         CASE d1.d WHEN '->' THEN '-[:U369]->' WHEN '<-' THEN '<-[:U369]-' ELSE '-[:U369]-' END,
         CASE d2.d WHEN '->' THEN '-[:U369]->' WHEN '<-' THEN '<-[:U369]-' ELSE '-[:U369]-' END,
         CASE WHEN g.g = '*' THEN '' ELSE g.g || '.i AS g, ' END
         || CASE WHEN g.dist THEN 'count(DISTINCT c) AS n' ELSE 'count(*) AS n' END),
  'U369', d1.d, 'U369', d2.d, NULL, NULL, g.g, g.dist, NULL, NULL
FROM (VALUES ('->'), ('<-'), ('-')) d1(d) CROSS JOIN (VALUES ('->'), ('<-'), ('-')) d2(d)
CROSS JOIN (VALUES ('a', false), ('b', false), ('c', false), ('*', false), ('b', true)) g(g, dist);
-- two types, an end label, three hops, the node itself, and the three
-- pairs with one incoming relationship each
INSERT INTO v369_form VALUES
 (101, 'two types, by b', 'MATCH (a:Q369)-[:U369]->(b)-[:W369]->(c) RETURN b.i AS g, count(*) AS n',
  'U369', '->', 'W369', '->', NULL, NULL, 'b', false, NULL, NULL),
 (102, 'end label, in-in, by b', 'MATCH (a:Q369)-[:U369]->(b)<-[:U369]-(c:Q369) RETURN b.i AS g, count(*) AS n',
  'U369', '->', 'U369', '<-', NULL, NULL, 'b', false, 'Q369', NULL),
 (103, 'three hops, by c', 'MATCH (a:Q369)-[:U369]->(b)-[:U369]->(c)-[:U369]->(d) RETURN c.i AS g, count(*) AS n',
  'U369', '->', 'U369', '->', 'U369', '->', 'c', false, NULL, NULL),
 (104, 'three hops, by b', 'MATCH (a:Q369)-[:U369]-(b)-[:U369]-(c)<-[:U369]-(d) RETURN b.i AS g, count(*) AS n',
  'U369', '-', 'U369', '-', 'U369', '<-', 'b', false, NULL, NULL),
 (105, 'by b, count of c', 'MATCH (a:Q369)-[:U369]->(b)<-[:U369]-(c) RETURN b.i AS g, count(c) AS n',
  'U369', '->', 'U369', '<-', NULL, NULL, 'b', false, NULL, NULL),
 (106, 'by the middle node itself', 'MATCH (a:Q369)-[:U369]-(b)-[:U369]->(c) RETURN b AS g, count(*) AS n',
  'U369', '-', 'U369', '->', NULL, NULL, 'node', false, NULL, NULL),
 (107, 'the finding, by the middle node', 'MATCH (a:P369)-[:K369]->(b)<-[:K369]-(c) RETURN b.born AS g, count(*) AS n',
  NULL, NULL, NULL, NULL, NULL, NULL, NULL, false, NULL, 'none'),
 (108, 'the finding, not grouped', 'MATCH (a:P369)-[:K369]->(b)<-[:K369]-(c) RETURN count(*) AS n',
  NULL, NULL, NULL, NULL, NULL, NULL, NULL, false, NULL, '*:0');
-- from one anchor: no keys, grouped by the end or the middle node; and
-- the same split over two MATCH clauses, where the second hop may bind the
-- first one's relationship again
INSERT INTO v369_form (n, form, q, t1, d1, t2, d2, grp, dist, an, uniq) VALUES
 (110, 'anchored, not grouped', 'MATCH (a:Q369 {i: 1})-[:U369]->(b)-[:U369]->(c) RETURN count(*) AS n',
  'U369', '->', 'U369', '->', '*', false, 1, true),
 (111, 'anchored, not grouped, two clauses', 'MATCH (a:Q369 {i: 1})-[:U369]->(b) MATCH (b)-[:U369]->(c) RETURN count(*) AS n',
  'U369', '->', 'U369', '->', '*', false, 1, false),
 (112, 'anchored, by c', 'MATCH (a:Q369 {i: 2})-[:U369]-(b)<-[:U369]-(c) RETURN c.i AS g, count(*) AS n',
  'U369', '-', 'U369', '<-', 'c', false, 2, true),
 (113, 'anchored, by c, two clauses', 'MATCH (a:Q369 {i: 2})-[:U369]-(b) MATCH (b)<-[:U369]-(c) RETURN c.i AS g, count(*) AS n',
  'U369', '-', 'U369', '<-', 'c', false, 2, false),
 (114, 'anchored, by b', 'MATCH (a:Q369 {i: 1})-[:U369]->(b)<-[:U369]-(c) RETURN b.i AS g, count(*) AS n',
  'U369', '->', 'U369', '<-', 'b', false, 1, true),
 (115, 'anchored, by b, two clauses', 'MATCH (a:Q369 {i: 1})-[:U369]->(b) MATCH (b)<-[:U369]-(c) RETURN b.i AS g, count(*) AS n',
  'U369', '->', 'U369', '<-', 'b', false, 1, false),
 (116, 'anchored, undirected, by c', 'MATCH (a:Q369 {i: 4})-[:U369]-(b)-[:U369]-(c) RETURN c.i AS g, count(*) AS n',
  'U369', '-', 'U369', '-', 'c', false, 4, true),
 (117, 'anchored, by b, distinct', 'MATCH (a:Q369 {i: 2})-[:U369]->(b)<-[:U369]-(c) RETURN b.i AS g, count(DISTINCT c) AS n',
  'U369', '->', 'U369', '<-', 'b', true, 2, true);
UPDATE v369_form f SET expected = CASE WHEN f.grp = '*' THEN
    (SELECT '*:' || count(*) FROM v369_matches(f.t1, f.d1, f.t2, f.d2, f.t3, f.d3, f.uniq) m
     WHERE m.al = 'Q369' AND (f.cl IS NULL OR m.cl = f.cl) AND (f.an IS NULL OR m.a = f.an))
  ELSE (SELECT coalesce(string_agg(g || ':' || c, ',' ORDER BY g || ':' || c), 'none')
        FROM (SELECT CASE f.grp WHEN 'a' THEN m.a WHEN 'b' THEN m.b WHEN 'c' THEN m.c
                                WHEN 'node' THEN m.b END::text AS g,
                     CASE WHEN f.dist THEN count(DISTINCT m.c) ELSE count(*) END AS c
              FROM v369_matches(f.t1, f.d1, f.t2, f.d2, f.t3, f.d3, f.uniq) m
              WHERE m.al = 'Q369' AND (f.cl IS NULL OR m.cl = f.cl) AND (f.an IS NULL OR m.a = f.an)
              GROUP BY 1) x) END
WHERE f.expected IS NULL;
SELECT count(*) AS v369_forms, count(*) FILTER (WHERE expected <> 'none' AND expected NOT LIKE '%:0') AS v369_with_matches
FROM v369_form;

CREATE TEMP TABLE v369_run (way text, n int, answer text);
INSERT INTO v369_run SELECT 'unbuilt, defaults', n, v369_bag(q) FROM v369_form;
SELECT v357_fallbacks(true);
INSERT INTO v369_run SELECT 'unbuilt, fallbacks', n, v369_bag(q) FROM v369_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v369_built;
INSERT INTO v369_run SELECT 'built, defaults', n, v369_bag(q) FROM v369_form;
SELECT v357_fallbacks(true);
INSERT INTO v369_run SELECT 'built, fallbacks', n, v369_bag(q) FROM v369_form;
SELECT v357_fallbacks(false);

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v369_run JOIN v369_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected FROM v369_run JOIN v369_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

DROP TABLE v369_form, v369_run;
DROP FUNCTION v369_matches(text, text, text, text, text, text, boolean);
DROP FUNCTION v369_bag(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:P369 OR n:B369 OR n:Q369 OR n:Z369 DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- A count over one hop keeps the Filter above it
--
-- A count tier (strategy) that matches the Aggregate through the Filter
-- over its hop either renders the Filter or declines (returns no result,
-- so the next strategy runs).  A tier that dropped the Filter when the
-- hop's end has no name would count every relationship for
-- MATCH (:V372)-[r:T372]->() WHERE id(r) = 999999999 RETURN count(r), and
-- likewise for WHERE type(r) = 'NOPE', a WITH between and a grouped
-- count, and every relationship of the tenant's under a tenant.  Each
-- form below is checked against its answer, on edges
-- the store has not built and on a built one, at the defaults and with
-- every fast path at its fallback, and under a tenant.
-- Graph: 1->2, 3->4, 3->5 T372, 2->3 U372, all of tenant t372; 6->7 T372
-- of tenant o372.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$CREATE (n1:V372 {i: 1, tenant_id: 't372'}), (n2:V372 {i: 2, tenant_id: 't372'}), (n3:V372 {i: 3, tenant_id: 't372'}),
 (n4:V372 {i: 4, tenant_id: 't372'}), (n5:V372 {i: 5, tenant_id: 't372'}), (n6:V372 {i: 6, tenant_id: 'o372'}), (n7:V372 {i: 7, tenant_id: 'o372'}),
 (n1)-[:T372 {w: 1}]->(n2), (n3)-[:T372 {w: 1}]->(n4), (n3)-[:T372]->(n5), (n2)-[:U372]->(n3), (n6)-[:T372]->(n7)$q$) r;
RESET client_min_messages;
CREATE TEMP TABLE v372_edge AS
SELECT (f.properties->>'i')::int * 10 + (t.properties->>'i')::int AS st, x.edge_id AS id
FROM pdb_edges x JOIN pdb_nodes f ON f.node_id = x.from_node JOIN pdb_nodes t ON t.node_id = x.to_node
WHERE f.node_labels @> ARRAY['V372'];

CREATE FUNCTION v372_bag(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text;
BEGIN
  SELECT coalesce(string_agg(coalesce(r->>'g', '*') || ':' || (r->>'n'), ','
                             ORDER BY coalesce(r->>'g', '*') || ':' || (r->>'n')), 'none')
    INTO a FROM pdb_cypher(q) r;
  RETURN a;
EXCEPTION WHEN others THEN
  RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END $$;

-- the forms, written with the relationships' ids (e12 is 1->2); the
-- answer for every tenant and the one under t372
CREATE TEMP TABLE v372_form (n int, form text, q text, everyone text, tenant text);
INSERT INTO v372_form
SELECT f.n, f.form, replace(replace(replace(replace(replace(f.q,
         'e12', (SELECT id FROM v372_edge WHERE st = 12)::text),
         'e23', (SELECT id FROM v372_edge WHERE st = 23)::text),
         'e34', (SELECT id FROM v372_edge WHERE st = 34)::text),
         'e35', (SELECT id FROM v372_edge WHERE st = 35)::text),
         'e67', (SELECT id FROM v372_edge WHERE st = 67)::text),
       f.everyone, f.tenant
FROM (VALUES
 (1, 'id, no relationship', 'MATCH (:V372)-[r:T372]->() WHERE id(r) = 999999999 RETURN count(r) AS n', '*:0', '*:0'),
 (2, 'type, no relationship', 'MATCH (:V372)-[r:T372]->() WHERE type(r) = ''NOPE'' RETURN count(*) AS n', '*:0', '*:0'),
 (3, 'id, one', 'MATCH (:V372)-[r:T372]->() WHERE id(r) = e12 RETURN count(r) AS n', '*:1', '*:1'),
 (4, 'id range', 'MATCH (:V372)-[r:T372]->() WHERE id(r) > e34 RETURN count(*) AS n', NULL, NULL),
 (5, 'untyped', 'MATCH (:V372)-[r]->() WHERE id(r) = e23 RETURN count(r) AS n', '*:1', '*:1'),
 (6, 'named start', 'MATCH (a:V372)-[r:T372]->() WHERE id(r) = e34 RETURN count(r) AS n', '*:1', '*:1'),
 (7, 'through a WITH', 'MATCH (:V372)-[r:T372]->() WITH r WHERE id(r) = e35 RETURN count(r) AS n', '*:1', '*:1'),
 (8, 'grouped, no relationship', 'MATCH (a:V372)-[r:T372]->() WHERE id(r) = 999999999 RETURN a.i AS g, count(r) AS n', 'none', 'none'),
 (9, 'grouped, type', 'MATCH (a:V372)-[r:T372]->() WHERE type(r) = ''T372'' RETURN a.i AS g, count(*) AS n', '1:1,3:2,6:1', '1:1,3:2'),
 (10, 'incoming, type', 'MATCH (:V372)<-[r:T372]-() WHERE type(r) = ''NOPE'' RETURN count(*) AS n', '*:0', '*:0'),
 (11, 'top one', 'MATCH (a:V372)-[r:T372]->() WHERE id(r) = e35 RETURN a.i AS g, count(r) AS n ORDER BY n DESC, g LIMIT 1', '3:1', '3:1'),
 (12, 'id list', 'MATCH (:V372)-[r:T372]->() WHERE id(r) IN [e12, e35] RETURN count(r) AS n', '*:2', '*:2'),
 (13, 'untyped, type', 'MATCH (:V372)-[r]->() WHERE type(r) = ''U372'' RETURN count(r) AS n', '*:1', '*:1'),
 (14, 'named end', 'MATCH (a:V372)-[r:T372]->(b) WHERE id(r) = 999999999 RETURN count(r) AS n', '*:0', '*:0'),
 (15, 'undirected', 'MATCH (:V372)-[r:T372]-() WHERE id(r) = e12 RETURN count(r) AS n', '*:2', '*:2'),
 (16, 'the other tenant''s', 'MATCH (:V372)-[r:T372]->() WHERE id(r) = e67 RETURN count(r) AS n', '*:1', '*:0'),
 (17, 'a source predicate, top one', 'MATCH (a:V372)-[r:T372]->(b) WHERE a.i + 0 = 3 RETURN a.i AS g, count(r) AS n ORDER BY n DESC, g LIMIT 1', '3:2', '3:2'),
 (18, 'grouped through a WITH', 'MATCH (a:V372)-[r:T372]->() WITH a, r WHERE id(r) = e34 RETURN a.i AS g, count(*) AS n', '3:1', '3:1')
) f(n, form, q, everyone, tenant);
-- the id range: the relationships after 3->4, of every tenant and of t372
UPDATE v372_form SET
  everyone = '*:' || (SELECT count(*) FROM v372_edge WHERE st IN (12, 34, 35, 67) AND id > (SELECT id FROM v372_edge WHERE st = 34)),
  tenant = '*:' || (SELECT count(*) FROM v372_edge WHERE st IN (12, 34, 35) AND id > (SELECT id FROM v372_edge WHERE st = 34))
WHERE n = 4;

CREATE TEMP TABLE v372_run (way text, n int, answer text);
INSERT INTO v372_run SELECT 'unbuilt, defaults', n, v372_bag(q) FROM v372_form;
SELECT v357_fallbacks(true);
INSERT INTO v372_run SELECT 'unbuilt, fallbacks', n, v372_bag(q) FROM v372_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v372_built;
INSERT INTO v372_run SELECT 'built, defaults', n, v372_bag(q) FROM v372_form;
SELECT v357_fallbacks(true);
INSERT INTO v372_run SELECT 'built, fallbacks', n, v372_bag(q) FROM v372_form;
SELECT v357_fallbacks(false);
SET plexaridb.tenant_id = 't372';
INSERT INTO v372_run SELECT 'under a tenant, defaults', n, v372_bag(q) FROM v372_form;
SELECT v357_fallbacks(true);
INSERT INTO v372_run SELECT 'under a tenant, fallbacks', n, v372_bag(q) FROM v372_form;
SELECT v357_fallbacks(false);
RESET plexaridb.tenant_id;

SELECT way, count(*) AS forms,
       count(*) FILTER (WHERE answer = CASE WHEN way LIKE 'under a tenant%' THEN tenant ELSE everyone END) AS as_expected
FROM v372_run JOIN v372_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer FROM v372_run JOIN v372_form USING (n)
WHERE answer IS DISTINCT FROM CASE WHEN way LIKE 'under a tenant%' THEN tenant ELSE everyone END
ORDER BY way, n;

DROP TABLE v372_form, v372_run, v372_edge;
DROP FUNCTION v372_bag(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n:V372) DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- One MATCH clause never binds one relationship twice
--
-- Relationship uniqueness holds across the whole clause: across its
-- comma-separated paths, and across a walk and the hops beside it.  A hop
-- must be checked against every hop of the clause, not only those chained
-- directly below it: otherwise MATCH (a)-[r:U]->(b), (c)-[s:U]->(d)
-- WHERE r = s answers every relationship (Neo4j: 0), and a hop after a
-- walk can reuse one of the walk's relationships.  Each form is checked
-- against a query over the relationship table that binds every
-- relationship of the clause once, at the defaults and with every fast
-- path at its fallback, on an unbuilt and a built store.
-- Graph: 1->2 twice, 2->1, 2->3, 3->3, 3->4, all U389; 2->4 W389; a
-- cycle of nine C389 from 11 through 19 back to 11; 41->42 D389 and
-- 43->42 E389; 51->52, 54->53, 51->53 J389; 61->63, 61->62, 63->64,
-- 64->62 H389.  The forms also cover the faster strategies, each of which
-- must keep the rule: a semi-join probe that asks whether a node has any
-- such relationship must apply the trail; a DISTINCT pushdown must not
-- keep one relationship per destination before the trail drops it; a
-- walk whose ends a hop above it reads must emit each end with every
-- trail; a walk over a bound list must look at its clause's other
-- relationships; and a second MATCH must leave an earlier walk's list as
-- it was (forms 31-33).
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$CREATE (n1:V389 {i: 1}), (n2:V389 {i: 2}), (n3:V389 {i: 3}), (n4:V389 {i: 4}),
 (n1)-[:U389]->(n2), (n1)-[:U389]->(n2), (n2)-[:U389]->(n1), (n2)-[:U389]->(n3), (n3)-[:U389]->(n3), (n3)-[:U389]->(n4),
 (n2)-[:W389]->(n4)$q$) r;
SELECT count(*) FROM pdb_cypher($q$UNWIND range(11, 19) AS i CREATE (:V389 {i: i})$q$) r;
SELECT count(*) FROM pdb_cypher($q$MATCH (x:V389), (y:V389) WHERE x.i >= 11 AND y.i = CASE x.i WHEN 19 THEN 11 ELSE x.i + 1 END
 CREATE (x)-[:C389]->(y)$q$) r;
SELECT count(*) FROM pdb_cypher($q$CREATE (n41:V389 {i: 41}), (n42:V389 {i: 42}), (n43:V389 {i: 43}),
 (n41)-[:D389]->(n42), (n43)-[:E389]->(n42)$q$) r;
SELECT count(*) FROM pdb_cypher($q$CREATE (n51:V389 {i: 51}), (n52:V389 {i: 52}), (n53:V389 {i: 53}), (n54:V389 {i: 54}),
 (n51)-[:J389]->(n52), (n54)-[:J389]->(n53), (n51)-[:J389]->(n53)$q$) r;
SELECT count(*) FROM pdb_cypher($q$CREATE (n61:V389 {i: 61}), (n62:V389 {i: 62}), (n63:V389 {i: 63}), (n64:V389 {i: 64}),
 (n61)-[:H389]->(n63), (n61)-[:H389]->(n62), (n63)-[:H389]->(n64), (n64)-[:H389]->(n62)$q$) r;
RESET client_min_messages;
CREATE TEMP TABLE v389_e AS
SELECT x.edge_id AS id, x.edge_type AS ty, (f.properties->>'i')::int AS s, (t.properties->>'i')::int AS t
FROM pdb_edges x JOIN pdb_nodes f ON f.node_id = x.from_node JOIN pdb_nodes t ON t.node_id = x.to_node
WHERE f.node_labels @> ARRAY['V389'];
-- the relationships read either way (an undirected hop; a self-loop once)
CREATE TEMP VIEW v389_u AS
SELECT id, ty, s, t FROM v389_e UNION ALL SELECT id, ty, t, s FROM v389_e WHERE s <> t;

CREATE FUNCTION v389_oracle(sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text;
BEGIN
  EXECUTE 'SELECT coalesce(string_agg(r::text, '','' ORDER BY r::text), ''none'') FROM (' || sql || ') q(r)' INTO a;
  RETURN a;
END $$;

CREATE TEMP TABLE v389_form (n int, form text, q text, oracle text, expected text);
INSERT INTO v389_form (n, form, q, oracle) VALUES
 (1, 'two patterns', 'MATCH (a:V389)-[r:U389]->(b), (c:V389)-[s:U389]->(d) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e x, v389_e y WHERE x.ty = 'U389' AND y.ty = 'U389' AND x.id <> y.id$o$),
 (2, 'two patterns, r = s', 'MATCH (a:V389)-[r:U389]->(b), (c:V389)-[s:U389]->(d) WHERE r = s RETURN count(*) AS r',
  $o$SELECT 0$o$),
 (3, 'two patterns, id(r) = id(s)', 'MATCH (a:V389)-[r:U389]->(b), (c:V389)-[s:U389]->(d) WHERE id(r) = id(s) RETURN count(*) AS r',
  $o$SELECT 0$o$),
 (4, 'three patterns', 'MATCH (a:V389)-[r:U389]->(b), (c:V389)-[s:U389]->(d), (e:V389)-[t:U389]->(f) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e x, v389_e y, v389_e z WHERE x.ty = 'U389' AND y.ty = 'U389' AND z.ty = 'U389'
     AND x.id <> y.id AND x.id <> z.id AND y.id <> z.id$o$),
 (5, 'two patterns sharing a node', 'MATCH (a:V389)-[r:U389]->(b), (b)-[s:U389]->(c) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e x JOIN v389_e y ON y.s = x.t WHERE x.ty = 'U389' AND y.ty = 'U389' AND x.id <> y.id$o$),
 (6, 'two undirected patterns', 'MATCH (a:V389)-[r:U389]-(b), (c:V389)-[s:U389]-(d) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_u x, v389_u y WHERE x.ty = 'U389' AND y.ty = 'U389' AND x.id <> y.id$o$),
 (7, 'two types', 'MATCH (a:V389)-[r:U389]->(b), (c:V389)-[s:W389]->(d) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e x, v389_e y WHERE x.ty = 'U389' AND y.ty = 'W389'$o$),
 (8, 'a walk, then a hop', 'MATCH (a:V389 {i: 1})-[r:U389*1..2]->(b)-[s:U389]->(c) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT 1, ARRAY[]::bigint[], 0
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e e ON e.s = w.cur WHERE e.ty = 'U389' AND w.len >= 1 AND e.id <> ALL (w.edges)$o$),
 (9, 'an unnamed walk, then a hop', 'MATCH (a:V389 {i: 1})-[:U389*1..2]->(b)-[s:U389]->(c) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT 1, ARRAY[]::bigint[], 0
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e e ON e.s = w.cur WHERE e.ty = 'U389' AND w.len >= 1 AND e.id <> ALL (w.edges)$o$),
 (10, 'a walk, then a hop, s IN r', 'MATCH (a:V389 {i: 1})-[r:U389*1..2]->(b)-[s:U389]->(c) WHERE s IN r RETURN count(*) AS r',
  $o$SELECT 0$o$),
 (11, 'a hop, then a walk', 'MATCH (a:V389 {i: 1})-[s:U389]->(b)-[r:U389*1..2]->(c) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT e.t, ARRAY[e.id], 0 FROM v389_e e WHERE e.ty = 'U389' AND e.s = 1
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w WHERE w.len >= 1$o$),
 (12, 'a walk on each side', 'MATCH (a:V389 {i: 1})-[r:U389*1..2]->(b), (c:V389 {i: 2})-[s:U389*1..2]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(st, cur, edges, len) AS (
       SELECT st, st, ARRAY[]::bigint[], 0 FROM (VALUES (1), (2)) v(st)
       UNION ALL SELECT w.st, e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w x, w y WHERE x.st = 1 AND y.st = 2 AND x.len >= 1 AND y.len >= 1
       AND NOT (x.edges && y.edges)$o$),
 (13, 'an unnamed walk on each side', 'MATCH (a:V389 {i: 1})-[:U389*1..2]->(b), (c:V389 {i: 2})-[:U389*1..2]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(st, cur, edges, len) AS (
       SELECT st, st, ARRAY[]::bigint[], 0 FROM (VALUES (1), (2)) v(st)
       UNION ALL SELECT w.st, e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w x, w y WHERE x.st = 1 AND y.st = 2 AND x.len >= 1 AND y.len >= 1
       AND NOT (x.edges && y.edges)$o$),
 (14, 'a walk and a pattern beside it', 'MATCH (a:V389 {i: 1})-[r:U389*1..2]->(b), (c:V389)-[s:U389]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT 1, ARRAY[]::bigint[], 0
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w, v389_e e WHERE e.ty = 'U389' AND w.len >= 1 AND e.id <> ALL (w.edges)$o$),
 (15, 'OPTIONAL MATCH of two patterns', 'MATCH (a:V389)-[r:U389]->(b) OPTIONAL MATCH (c:V389)-[s:U389]->(d), (b)-[t:U389]->(e) RETURN count(*) AS r',
  $o$SELECT sum(greatest(1, (SELECT count(*) FROM v389_e s, v389_e t WHERE s.ty = 'U389' AND t.ty = 'U389'
                                AND t.s = r.t AND s.id <> t.id)))
     FROM v389_e r WHERE r.ty = 'U389'$o$),
 (16, 'grouped by the shared node', 'MATCH (a:V389)-[r:U389]->(b), (b)-[s:U389]->(c) WITH b, count(*) AS k RETURN b.i * 100 + k AS r',
  $o$SELECT x.t * 100 + count(*) FROM v389_e x JOIN v389_e y ON y.s = x.t WHERE x.ty = 'U389' AND y.ty = 'U389' AND x.id <> y.id GROUP BY x.t$o$),
 (17, 'two clauses may share', 'MATCH (a:V389)-[r:U389]->(b) MATCH (c:V389)-[s:U389]->(d) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e x, v389_e y WHERE x.ty = 'U389' AND y.ty = 'U389'$o$),
 (18, 'a walk, two hops', 'MATCH (a:V389 {i: 2})-[r:U389*1..2]->(b)-[s:U389]->(c)-[t:U389]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT 2, ARRAY[]::bigint[], 0
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e e1 ON e1.s = w.cur JOIN v389_e e2 ON e2.s = e1.t
     WHERE e1.ty = 'U389' AND e2.ty = 'U389' AND w.len >= 1
       AND e1.id <> ALL (w.edges) AND e2.id <> ALL (w.edges) AND e1.id <> e2.id$o$),
 (19, 'OPTIONAL MATCH of two patterns, s = t', 'MATCH (a:V389)-[r:U389]->(b) OPTIONAL MATCH (b)-[s:U389]->(c), (d:V389)-[t:U389]->(e) WHERE s = t RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e WHERE ty = 'U389'$o$),
 (20, 'two patterns, r = s through a WITH', 'MATCH (a:V389)-[r:U389]->(b), (c:V389)-[s:U389]->(d) WITH r, s WHERE r = s RETURN count(*) AS r',
  $o$SELECT 0$o$),
 (21, 'two patterns, the rows', 'MATCH (a:V389 {i: 1})-[r:U389]->(b), (c:V389 {i: 1})-[s:U389]->(d) RETURN id(r) = id(s) AS r',
  $o$SELECT x.id = y.id FROM v389_e x, v389_e y WHERE x.s = 1 AND y.s = 1 AND x.ty = 'U389' AND y.ty = 'U389' AND x.id <> y.id$o$),
 -- a shortest path is not a pattern of the clause's uniqueness (Neo4j
 -- answers the same): the hop beside it may bind one of its relationships
 (22, 'a shortest path beside a hop', 'MATCH p = shortestPath((a:V389 {i: 1})-[:U389*]->(b:V389 {i: 4})), (c:V389)-[s:U389]->(d) RETURN count(*) AS r',
  $o$SELECT count(*) FROM v389_e WHERE ty = 'U389'$o$),
 -- a long chain: a hop checks every hop of the clause below it, not the
 -- nearest few (nine hops close the cycle once; a tenth repeats the first)
 (23, 'nine hops round a cycle of nine', 'MATCH (a:V389 {i: 11})-[r1:C389]->()-[r2:C389]->()-[r3:C389]->()-[r4:C389]->()-[r5:C389]->()-[r6:C389]->()-[r7:C389]->()-[r8:C389]->()-[r9:C389]->(z) RETURN z.i AS r',
  $o$SELECT 11$o$),
 (24, 'ten hops round a cycle of nine', 'MATCH (a:V389 {i: 11})-[r1:C389]->()-[r2:C389]->()-[r3:C389]->()-[r4:C389]->()-[r5:C389]->()-[r6:C389]->()-[r7:C389]->()-[r8:C389]->()-[r9:C389]->()-[r10:C389]->() RETURN count(*) AS r',
  $o$SELECT 0$o$),
 (25, 'a semi-join probe over a chain', 'MATCH (a:V389)-[:U389]->(b:V389 {i: 4})<-[:U389]-(c) RETURN DISTINCT a.i AS r',
  $o$SELECT DISTINCT x.s FROM v389_e x JOIN v389_e y ON y.t = x.t
     WHERE x.t = 4 AND x.ty = 'U389' AND y.ty = 'U389' AND x.id <> y.id$o$),
 (26, 'a semi-join probe beside a pattern', 'MATCH (a:V389)-[:D389]->(b), (c:V389)-[:D389]->() RETURN DISTINCT a.i AS r',
  $o$SELECT DISTINCT x.s FROM v389_e x, v389_e y WHERE x.ty = 'D389' AND y.ty = 'D389' AND x.id <> y.id$o$),
 (27, 'DISTINCT ends of a chain', 'MATCH (a:V389)-[:J389]->(b)-[:J389]-(c) RETURN DISTINCT c.i AS r',
  $o$SELECT DISTINCT u.t FROM v389_e x JOIN v389_u u ON u.s = x.t
     WHERE x.ty = 'J389' AND u.ty = 'J389' AND u.id <> x.id$o$),
 (28, 'DISTINCT ends of a hop after a walk', 'MATCH (a:V389 {i: 61})-[:H389*1..2]-(f)-[:H389]->(c) RETURN DISTINCT c.i AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT 61, ARRAY[]::bigint[], 0
       UNION ALL SELECT u.t, w.edges || u.id, w.len + 1 FROM w JOIN v389_u u ON u.s = w.cur
       WHERE u.ty = 'H389' AND w.len < 2 AND u.id <> ALL (w.edges))
     SELECT DISTINCT e.t FROM w JOIN v389_e e ON e.s = w.cur
     WHERE e.ty = 'H389' AND w.len >= 1 AND e.id <> ALL (w.edges)$o$),
 (29, 'a bound list beside a hop', 'MATCH (q:V389 {i: 1})-[r:U389*2..2]->() WITH r MATCH (x)-[s:U389]->(y)-[r*]->(z) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT 1, ARRAY[]::bigint[], 0
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e s ON s.t = 1
     WHERE w.len = 2 AND s.ty = 'U389' AND s.id <> ALL (w.edges)$o$),
 -- the walk may not use r, the only D389 relationship: no end
 (30, 'distinct ends of a walk beside a hop', 'MATCH (a:V389 {i: 41})-[r:D389]->(x), (a)-[:D389*1..2]-(f:V389)<-[:E389]-(c:V389) RETURN count(DISTINCT c) AS r',
  $o$SELECT 0$o$),
 -- a second clause leaves the first clause's walk its list: the walk still
 -- keeps off s, and the second clause's hop may bind any relationship
 (31, 'a hop, then a walk, then a second MATCH', 'MATCH (a:V389 {i: 1})-[s:U389]->(b)-[r:U389*1..2]->(c) MATCH (c)-[t:U389]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT e.t, ARRAY[e.id], 0 FROM v389_e e WHERE e.ty = 'U389' AND e.s = 1
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e t ON t.s = w.cur WHERE w.len >= 1 AND t.ty = 'U389'$o$),
 (32, 'a hop, then a walk, then a second MATCH of another type', 'MATCH (a:V389 {i: 1})-[s:U389]->(b)-[r:U389*1..2]->(c) MATCH (c)-[t:W389]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT e.t, ARRAY[e.id], 0 FROM v389_e e WHERE e.ty = 'U389' AND e.s = 1
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e t ON t.s = w.cur WHERE w.len >= 1 AND t.ty = 'W389'$o$),
 (33, 'a hop, then an unnamed walk, then a second MATCH', 'MATCH (a:V389 {i: 1})-[s:U389]->(b)-[:U389*1..2]->(c) MATCH (c)-[t:W389]->(d) RETURN count(*) AS r',
  $o$WITH RECURSIVE w(cur, edges, len) AS (
       SELECT e.t, ARRAY[e.id], 0 FROM v389_e e WHERE e.ty = 'U389' AND e.s = 1
       UNION ALL SELECT e.t, w.edges || e.id, w.len + 1 FROM w JOIN v389_e e ON e.s = w.cur
       WHERE e.ty = 'U389' AND w.len < 2 AND e.id <> ALL (w.edges))
     SELECT count(*) FROM w JOIN v389_e t ON t.s = w.cur WHERE w.len >= 1 AND t.ty = 'W389'$o$);
UPDATE v389_form SET expected = v389_oracle(oracle);
SELECT count(*) AS v389_forms, count(*) FILTER (WHERE expected NOT IN ('0', 'none')) AS v389_with_matches FROM v389_form;

-- a walk's variable is a list of relationships: s IN r types as a list
-- membership, with no type warning
SELECT r FROM pdb_cypher('MATCH (a:V389 {i: 1})-[r:U389*1..2]->(b)-[s:U389]->(c) WHERE s IN r RETURN count(*) AS n') r;

CREATE TEMP TABLE v389_run (way text, n int, answer text);
INSERT INTO v389_run SELECT 'unbuilt, defaults', n, v357_bag(q) FROM v389_form;
SELECT v357_fallbacks(true);
INSERT INTO v389_run SELECT 'unbuilt, fallbacks', n, v357_bag(q) FROM v389_form;
SELECT v357_fallbacks(false);
SELECT public.test_store_build() IS NOT NULL AS v389_built;
INSERT INTO v389_run SELECT 'built, defaults', n, v357_bag(q) FROM v389_form;
SELECT v357_fallbacks(true);
INSERT INTO v389_run SELECT 'built, fallbacks', n, v357_bag(q) FROM v389_form;
SELECT v357_fallbacks(false);

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v389_run JOIN v389_form USING (n) GROUP BY way ORDER BY way;
-- any form that does not (none)
SELECT way, n, form, answer, expected FROM v389_run JOIN v389_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

DROP VIEW v389_u;
DROP TABLE v389_form, v389_run, v389_e, v357_switch;
DROP FUNCTION v389_oracle(text);
DROP FUNCTION v357_bag(text);
DROP FUNCTION v357_fallbacks(boolean);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n:V389) DETACH DELETE n');
RESET client_min_messages;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
SELECT pdb_cypher('MATCH (n:GQLTest) DETACH DELETE n RETURN count(n)');
RESET client_min_messages;
