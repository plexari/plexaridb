-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests predicate pushdown: a WHERE predicate on the node an Expand reaches
-- is written into the SQL that reads the neighbors, so rows that fail it
-- are never returned to the executor.  Each case checks the answer, and
-- some check that EXPLAIN marks the predicate [pushdown].

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Helper: replaces each row estimate in the Cypher EXPLAIN output with N, so
-- the output does not depend on table statistics.
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- Setup: five Person nodes, three of them with an email property
SELECT pdb_cypher('CREATE (a:Person {name: "Alice", age: 30, city: "Amsterdam", email: "alice@example.com"})');
SELECT pdb_cypher('CREATE (b:Person {name: "Bob", age: 25, city: "Berlin"})');
SELECT pdb_cypher('CREATE (c:Person {name: "Charlie", age: 35, city: "Chicago", email: "charlie@example.com"})');
SELECT pdb_cypher('CREATE (d:Person {name: "Diana", age: 28, city: "Dublin"})');
SELECT pdb_cypher('CREATE (e:Person {name: "Eve", age: 40, city: "Edinburgh", email: "eve@example.com"})');

-- Create edges: Alice knows everyone
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (c:Person {name: "Charlie"}) CREATE (a)-[:KNOWS]->(c)');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (d:Person {name: "Diana"}) CREATE (a)-[:KNOWS]->(d)');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (e:Person {name: "Eve"}) CREATE (a)-[:KNOWS]->(e)');

-- Bob knows Charlie and Diana
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (c:Person {name: "Charlie"}) CREATE (b)-[:KNOWS]->(c)');
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (d:Person {name: "Diana"}) CREATE (b)-[:KNOWS]->(d)');

-- ====================================================================
-- Test 1: STARTS WITH pushdown on destination vertex
-- The predicate becomes LIKE 'Ch%' in the Expand's SQL.
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name STARTS WITH "Ch"
    RETURN b.name AS name
') AS result
ORDER BY result->>'name';

-- Test 2: ENDS WITH pushdown on destination vertex
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name ENDS WITH "na"
    RETURN b.name AS name
') AS result;

-- Test 3: CONTAINS pushdown on destination vertex
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name CONTAINS "li"
    RETURN b.name AS name
') AS result
ORDER BY result->>'name';

-- Test 4: Regex pushdown on destination vertex
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name =~ "^[A-D].*"
    RETURN b.name AS name
') AS result
ORDER BY result->>'name';

-- Test 5: IS NULL pushdown — find neighbors without email
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.email IS NULL
    RETURN b.name AS name
') AS result
ORDER BY result->>'name';

-- Test 6: IS NOT NULL pushdown — find neighbors with email
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.email IS NOT NULL
    RETURN b.name AS name
') AS result
ORDER BY result->>'name';

-- Test 7: Combined pushdown — STARTS WITH + comparison on dst
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name STARTS WITH "C" AND b.age > 30
    RETURN b.name AS name
') AS result;

-- Test 8: EXPLAIN shows [pushdown] for STARTS WITH on dst vertex
SELECT result->>'plan' LIKE '%pushdown%' AS has_pushdown
FROM pdb_cypher('
    EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name STARTS WITH "Ch"
    RETURN b.name
') AS result;

-- Test 9: EXPLAIN shows [pushdown] for IS NULL on dst vertex
SELECT result->>'plan' LIKE '%pushdown%' AS has_pushdown
FROM pdb_cypher('
    EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.email IS NULL
    RETURN b.name
') AS result;

-- Test 10: EXPLAIN shows [pushdown] for regex on dst vertex
SELECT result->>'plan' LIKE '%pushdown%' AS has_pushdown
FROM pdb_cypher('
    EXPLAIN MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name =~ "^A.*"
    RETURN b.name
') AS result;

-- Test 11: Reversed operands — "Berlin" = b.city is pushed down too
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE "Berlin" = b.city
    RETURN b.name AS name
') AS result;

-- Test 12: CONTAINS on VarExpand destination (multi-hop)
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS*1..2]->(b:Person)
    WHERE b.name CONTAINS "iana"
    RETURN DISTINCT b.name AS name
') AS result;

-- Test 13: Multiple string predicates combined
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b:Person)
    WHERE b.name STARTS WITH "D" AND b.city CONTAINS "ubl"
    RETURN b.name AS name
') AS result;

-- ====================================================================
-- Scalar predicates run before pattern predicates
-- In a WHERE that mixes the two, the plan checks the cheap scalar
-- predicates first and runs a pattern predicate (EXISTS, COUNT) only on the
-- rows that pass them; EXPLAIN marks the split "pattern-predicate".
-- ====================================================================

-- Setup: TestPerson Alice knows Bob and Diana, and Bob knows Charlie.
SELECT pdb_cypher('CREATE (a:TestPerson {name: "Alice", age: 25})');
SELECT pdb_cypher('CREATE (b:TestPerson {name: "Bob", age: 35})');
SELECT pdb_cypher('CREATE (c:TestPerson {name: "Charlie", age: 20})');
SELECT pdb_cypher('CREATE (d:TestPerson {name: "Diana", age: 40})');
SELECT pdb_cypher('MATCH (a:TestPerson {name: "Alice"}), (b:TestPerson {name: "Bob"}) CREATE (a)-[:TEST_KNOWS]->(b)');
SELECT pdb_cypher('MATCH (b:TestPerson {name: "Bob"}), (c:TestPerson {name: "Charlie"}) CREATE (b)-[:TEST_KNOWS]->(c)');
SELECT pdb_cypher('MATCH (a:TestPerson {name: "Alice"}), (d:TestPerson {name: "Diana"}) CREATE (a)-[:TEST_KNOWS]->(d)');

-- EXPLAIN of a scalar and a pattern predicate shows the split.
SELECT result->>'plan' LIKE '%pattern-predicate%' AS has_pattern_split
FROM pdb_cypher('
    EXPLAIN MATCH (p:TestPerson)-[:TEST_KNOWS]->(f:TestPerson)
    WHERE p.age > 20 AND EXISTS { (f)-[:TEST_KNOWS]->(:TestPerson) }
    RETURN p.name, f.name
') AS result;

-- EXPLAIN: scalar-only WHERE has no pattern-predicate annotation
SELECT result->>'plan' NOT LIKE '%pattern-predicate%' AS no_pattern_split
FROM pdb_cypher('
    EXPLAIN MATCH (p:TestPerson) WHERE p.age > 20 RETURN p.name
') AS result;

-- Correctness: scalar + EXISTS
SELECT result->>'p.name' AS pname, result->>'f.name' AS fname
FROM pdb_cypher('
    MATCH (p:TestPerson)-[:TEST_KNOWS]->(f:TestPerson)
    WHERE p.age > 20 AND EXISTS { (f)-[:TEST_KNOWS]->(:TestPerson) }
    RETURN p.name, f.name ORDER BY p.name
') AS result;

-- Correctness: scalar + NOT EXISTS
SELECT result->>'p.name' AS pname, result->>'f.name' AS fname
FROM pdb_cypher('
    MATCH (p:TestPerson)-[:TEST_KNOWS]->(f:TestPerson)
    WHERE p.age > 20 AND NOT EXISTS { (f)-[:TEST_KNOWS]->(:TestPerson) }
    RETURN p.name, f.name ORDER BY p.name, f.name
') AS result;

-- Cleanup
SELECT pdb_cypher('MATCH (n:TestPerson) DETACH DELETE n');

-- ====================================================================
-- A pushed predicate is not checked twice
-- A scalar predicate pushed into the SQL of a ScanNodes or Expand is
-- removed from the Filter that runs after it, so each row is not tested
-- again.  The cases check that the answers stay right.
-- ====================================================================

-- Setup: FP666 Alice (NYC) knows Bob (LA) and Charlie (NYC).
SELECT pdb_cypher('CREATE (a:FP666 {name: "Alice", age: 30, city: "NYC", active: true})');
SELECT pdb_cypher('CREATE (b:FP666 {name: "Bob", age: 25, city: "LA", active: false})');
SELECT pdb_cypher('CREATE (c:FP666 {name: "Charlie", age: 35, city: "NYC", active: true})');
SELECT pdb_cypher('MATCH (a:FP666 {name: "Alice"}), (b:FP666 {name: "Bob"}) CREATE (a)-[:FK666 {since: 2020}]->(b)');
SELECT pdb_cypher('MATCH (a:FP666 {name: "Alice"}), (c:FP666 {name: "Charlie"}) CREATE (a)-[:FK666 {since: 2018}]->(c)');

-- Simple equality pushdown — correctness
SELECT result->>'name' AS name
FROM pdb_cypher('MATCH (n:FP666) WHERE n.name = "Alice" RETURN n.name AS name') AS result;

-- Numeric comparison pushdown — correctness
SELECT result->>'name' AS name
FROM pdb_cypher('MATCH (n:FP666) WHERE n.age > 28 RETURN n.name AS name ORDER BY n.name') AS result
ORDER BY result->>'name';

-- Combined pushdown — property on both source and dest
SELECT result->>'bname' AS bname
FROM pdb_cypher('
    MATCH (a:FP666)-[:FK666]->(b:FP666)
    WHERE a.city = "NYC" AND b.city = "LA"
    RETURN b.name AS bname
') AS result;

-- Edge property pushdown
SELECT result->>'bname' AS bname
FROM pdb_cypher('
    MATCH (a:FP666)-[r:FK666]->(b:FP666)
    WHERE r.since > 2019
    RETURN b.name AS bname
') AS result;

-- EXPLAIN marks the equality predicate [pushdown].
SELECT result->>'plan' LIKE '%pushdown%' AS has_pushdown
FROM pdb_cypher('EXPLAIN MATCH (n:FP666) WHERE n.name = "Alice" RETURN n.name') AS result;

-- Cleanup
SELECT pdb_cypher('MATCH (n:FP666) DETACH DELETE n');

-- Cleanup
SELECT pdb_cypher('MATCH (n:Person) DETACH DELETE n');

-- ============================================================================
-- A float literal in a pushed predicate is written into the SQL as the
-- same decimal text a stored float property holds.  Rendered to six
-- digits, 1.2345678 would match 1.23457 and 0.30000000000000004 nothing;
-- rendered to seventeen, 0.1 would miss a stored 0.1, and since the Filter
-- no longer checks a pushed predicate, the row would be lost.  Two
-- literals equal as numbers (1 and 1.0) are equal to the planner too.
-- Each form runs four ways: at the defaults, with
-- plexaridb.cypher_lit_normalize off, with predicate pushdown and
-- plexaridb.scan_probe off, and after a store build.  Every way gives the
-- same, hand-counted answer.
-- ============================================================================
SET client_min_messages = warning;
SELECT count(*) FROM pdb_cypher('CREATE (:FL398 {i: 1, q: 0.1, l: [0.1, 2]}), (:FL398 {i: 2, q: 0.2}),
  (:FL398 {i: 3, q: 0.30000000000000004}), (:FL398 {i: 4, q: 1.2345678}), (:FL398 {i: 5, q: 1.23457}),
  (:FL398 {i: 6, q: 1e20}), (:FL398 {i: 7, q: -0.5}), (:FL398 {i: 8, q: 3, x: 1}), (:FL398 {i: 9, q: 100, x: 2})') r;
SELECT count(*) FROM pdb_cypher('MATCH (a:FL398 {i: 1}), (b:FL398 {i: 2}) CREATE (a)-[:FLR398 {w: 0.1}]->(b), (b)-[:FLR398 {w: 0.2}]->(a)') r;
RESET client_min_messages;
CREATE TEMP TABLE fl398_form (f text, want text, q text);
INSERT INTO fl398_form VALUES
 ('eq 0.1',          '1',             'MATCH (n:FL398) WHERE n.q = 0.1 RETURN n.i AS r'),
 ('inline 0.2',      '2',             'MATCH (n:FL398 {q: 0.2}) RETURN n.i AS r'),
 ('ne 0.1',          '2,3,4,5,6,7,8,9', 'MATCH (n:FL398) WHERE n.q <> 0.1 RETURN n.i AS r'),
 ('ge 0.1',          '1,2,3,4,5,6,8,9', 'MATCH (n:FL398) WHERE n.q >= 0.1 RETURN n.i AS r'),
 ('lt 0.3...04',     '1,2,7',         'MATCH (n:FL398) WHERE n.q < 0.30000000000000004 RETURN n.i AS r'),
 ('le 0.3...04',     '1,2,3,7',       'MATCH (n:FL398) WHERE n.q <= 0.30000000000000004 RETURN n.i AS r'),
 ('eq 0.3...04',     '3',             'MATCH (n:FL398) WHERE n.q = 0.30000000000000004 RETURN n.i AS r'),
 ('in 7 digits',     '4',             'MATCH (n:FL398) WHERE n.q IN [1.2345678] RETURN n.i AS r'),
 ('in mixed',        '1,3,8,9',       'MATCH (n:FL398) WHERE n.q IN [0.1, 0.30000000000000004, 3.0, 100.0] RETURN n.i AS r'),
 ('in or',           '4',             'MATCH (n:FL398) WHERE n.q IN [1.2345678] OR n.i = 99 RETURN n.i AS r'),
 ('eq 1e20',         '6',             'MATCH (n:FL398) WHERE n.q = 1e20 RETURN n.i AS r'),
 ('eq -0.5',         '7',             'MATCH (n:FL398) WHERE n.q = -0.5 RETURN n.i AS r'),
 ('eq 3.0',          '8',             'MATCH (n:FL398) WHERE n.q = 3.0 RETURN n.i AS r'),
 ('value in list',   '1',             'MATCH (n:FL398) WHERE 0.1 IN n.l RETURN n.i AS r'),
 ('edge 0.1',        '2',             'MATCH (a:FL398)-[r:FLR398]->(b) WHERE r.w = 0.1 RETURN b.i AS r'),
 ('int and float',   '8',             'MATCH (n:FL398) WHERE n.x = 1 AND n.x = 1.0 RETURN n.i AS r'),
 ('in and in',       '8',             'MATCH (n:FL398) WHERE n.x IN [1, 2] AND n.x IN [1.0] RETURN n.i AS r'),
 ('in and eq',       '8',             'MATCH (n:FL398) WHERE n.x IN [1] AND n.x = 1.0 RETURN n.i AS r'),
 ('int, float apart','none',          'MATCH (n:FL398) WHERE n.x = 1 AND n.x = 1.5 RETURN n.i AS r');
CREATE TEMP TABLE fl398_run (way text, f text, r text);
CREATE FUNCTION fl398_pass(way text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO fl398_run SELECT way, f,
    (SELECT coalesce(string_agg(x->>'r', ',' ORDER BY (x->>'r')::int), 'none') FROM pdb_cypher(q) x)
  FROM fl398_form;
END $$;
SELECT fl398_pass('defaults');
SET plexaridb.cypher_lit_normalize = off;
SELECT fl398_pass('unnormalized');
RESET plexaridb.cypher_lit_normalize;
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.scan_probe = off;
SELECT fl398_pass('no pushdown, no probe');
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.scan_probe;
SELECT public.test_store_build() IS NOT NULL AS fl398_built;
SELECT fl398_pass('built');
-- Every form, every way, gives the hand-counted answer; the second query
-- lists any way that differs, and returns no rows.
SELECT f.f, f.want, string_agg(DISTINCT r.r, ' / ') AS got, count(*) AS ways
FROM fl398_form f JOIN fl398_run r USING (f) GROUP BY f.f, f.want ORDER BY f.f COLLATE "C";
SELECT r.way, r.f, r.r, f.want FROM fl398_run r JOIN fl398_form f USING (f) WHERE r.r <> f.want ORDER BY 1, 2;
DROP FUNCTION fl398_pass(text);
DROP TABLE fl398_form, fl398_run;
SELECT pdb_cypher('MATCH (n:FL398) DETACH DELETE n');
