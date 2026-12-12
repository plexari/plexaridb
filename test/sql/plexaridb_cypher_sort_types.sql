-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Type-aware sorting and comparison for non-scalar Cypher types
-- Ordering by COLLECT results and by values of mixed types, cases other
-- engines have reported wrong (Memgraph issue 954, NebulaGraph issue 5374)
--
-- Verifies:
-- 1. ORDER BY with COLLECT() results (JSONB arrays) produces meaningful ordering
-- 2. Comparison operators (<, >, <=, >=) work on lists element-wise
-- 3. Comparing values of different types with < answers null, as Cypher
--    specifies; ORDER BY across types follows Cypher's order (Section 11)
-- 4. Boolean ordering: false < true
-- 5. String ordering in sort is correct
-- 6. List of different lengths: shorter prefix-equal list sorts first

-- ============================================================================
-- Setup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:SortPerson {name: "Alice", score: 30}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:SortPerson {name: "Bob", score: 10}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:SortPerson {name: "Charlie", score: 20}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:SortPerson {name: "Diana", score: 40}) RETURN d.name');

-- Alice -> Bob, Alice -> Charlie, Bob -> Charlie, Charlie -> Diana
SELECT pdb_cypher('MATCH (a:SortPerson {name: "Alice"}), (b:SortPerson {name: "Bob"}) CREATE (a)-[:KNOWS]->(b) RETURN a.name');
SELECT pdb_cypher('MATCH (a:SortPerson {name: "Alice"}), (c:SortPerson {name: "Charlie"}) CREATE (a)-[:KNOWS]->(c) RETURN a.name');
SELECT pdb_cypher('MATCH (b:SortPerson {name: "Bob"}), (c:SortPerson {name: "Charlie"}) CREATE (b)-[:KNOWS]->(c) RETURN b.name');
SELECT pdb_cypher('MATCH (c:SortPerson {name: "Charlie"}), (d:SortPerson {name: "Diana"}) CREATE (c)-[:KNOWS]->(d) RETURN c.name');

-- ============================================================================
-- Section 1: ORDER BY with COLLECT (list values)
-- ============================================================================

SELECT 'Section 1: ORDER BY collect() result' AS section;

-- Collect friends per person, ORDER BY the list ASC.
-- The intermediate `WITH n, m ORDER BY m.name` makes collect()'s input
-- deterministic (otherwise list order is plan-dependent and the test
-- becomes unstable across query-planner changes).
SELECT * FROM pdb_cypher('
  MATCH (n:SortPerson)-[:KNOWS]->(m:SortPerson)
  WITH n, m ORDER BY m.name
  WITH n, collect(m.name) AS friends
  RETURN n.name AS name, friends
  ORDER BY friends
');

-- ORDER BY collect() DESC
SELECT * FROM pdb_cypher('
  MATCH (n:SortPerson)-[:KNOWS]->(m:SortPerson)
  WITH n, m ORDER BY m.name
  WITH n, collect(m.name) AS friends
  RETURN n.name AS name, friends
  ORDER BY friends DESC
');

-- ============================================================================
-- Section 2: List comparison operators
-- ============================================================================

SELECT 'Section 2: List comparison operators' AS section;

-- Element-wise: [1,2,3] < [1,2,4]
SELECT * FROM pdb_cypher('
  WITH [1, 2, 3] AS a, [1, 2, 4] AS b
  RETURN a < b AS lt, a > b AS gt, a = b AS eq, a <= b AS lte, a >= b AS gte
');

-- Equal lists
SELECT * FROM pdb_cypher('
  WITH [1, 2, 3] AS a, [1, 2, 3] AS b
  RETURN a < b AS lt, a > b AS gt, a = b AS eq, a <= b AS lte, a >= b AS gte
');

-- Shorter prefix list: [1, 2] < [1, 2, 3]
SELECT * FROM pdb_cypher('
  WITH [1, 2] AS a, [1, 2, 3] AS b
  RETURN a < b AS shorter_lt
');

-- Empty list vs non-empty: [] < [1]
SELECT * FROM pdb_cypher('
  WITH [] AS a, [1] AS b
  RETURN a < b AS empty_lt
');

-- ============================================================================
-- Section 3: Cross-type comparison answers null (values of different
-- types are not comparable with <)
-- ============================================================================

SELECT 'Section 3: Cross-type ordering' AS section;

-- a boolean < a number: null
SELECT * FROM pdb_cypher('
  WITH true AS a, 42 AS b
  RETURN a < b AS bool_lt_num
');

-- a number < a string: null
SELECT * FROM pdb_cypher('
  WITH 42 AS a, "hello" AS b
  RETURN a < b AS num_lt_str
');

-- a string < a list: null
SELECT * FROM pdb_cypher('
  WITH "hello" AS a, [1, 2] AS b
  RETURN a < b AS str_lt_list
');

-- ============================================================================
-- Section 4: Boolean ordering (false < true)
-- ============================================================================

SELECT 'Section 4: Boolean ordering' AS section;

SELECT * FROM pdb_cypher('
  UNWIND [true, false, true, false] AS val
  RETURN val ORDER BY val
');

-- ============================================================================
-- Section 5: String ordering
-- ============================================================================

SELECT 'Section 5: String ordering' AS section;

SELECT * FROM pdb_cypher('
  UNWIND ["cherry", "apple", "banana", "date"] AS fruit
  RETURN fruit ORDER BY fruit
');

-- ============================================================================
-- Section 6: Numeric ordering
-- ============================================================================

SELECT 'Section 6: Numeric ordering' AS section;

SELECT * FROM pdb_cypher('
  MATCH (n:SortPerson) RETURN n.name, n.score ORDER BY n.score
');

SELECT * FROM pdb_cypher('
  MATCH (n:SortPerson) RETURN n.name, n.score ORDER BY n.score DESC
');

-- ============================================================================
-- Section 7: ORDER BY with nested lists
-- ============================================================================

SELECT 'Section 7: Nested list ordering' AS section;

SELECT * FROM pdb_cypher('
  WITH [[1, 2], [3]] AS a, [[1, 2], [4]] AS b
  RETURN a < b AS nested_lt
');

-- ============================================================================
-- Section 8: NULL handling in comparisons
-- ============================================================================

SELECT 'Section 8: NULL handling in comparisons' AS section;

-- NULLs sort last in an ascending ORDER BY
SELECT * FROM pdb_cypher('
  UNWIND [3, null, 1, null, 2] AS val
  RETURN val ORDER BY val
');

-- ============================================================================
-- Section 9: ORDER BY multiple keys including collect
-- ============================================================================

SELECT 'Section 9: Multi-key ORDER BY with collect' AS section;

-- Sort by name first, then by friend list. Pre-order m so collect()
-- list elements are deterministic.
SELECT * FROM pdb_cypher('
  MATCH (n:SortPerson)-[:KNOWS]->(m:SortPerson)
  WITH n, m ORDER BY m.name
  WITH n, collect(m.name) AS friends
  RETURN n.name, friends
  ORDER BY n.name, friends
');

-- ============================================================================
-- Section 10: List comparison with strings
-- ============================================================================

SELECT 'Section 10: String list comparison' AS section;

SELECT * FROM pdb_cypher('
  WITH ["apple", "banana"] AS a, ["apple", "cherry"] AS b
  RETURN a < b AS lt
');

SELECT * FROM pdb_cypher('
  WITH ["z"] AS a, ["a", "b", "c"] AS b
  RETURN a < b AS z_lt_abc
');

-- ============================================================================
-- Section 11: a sort reads each row's keys once
-- ============================================================================
-- A sort reads each row's keys before it sorts and compares strings,
-- booleans and numbers as plain values; only lists, maps and temporal
-- values are compared as JSONB (pdb_cypher_sort_jsonb_compares counts
-- those).  The rows are UNWIND's, so no sort is pushed into SQL.

SELECT 'Section 11: sort keys read once per row' AS section;

-- 300 rows keyed by a number with ties, then a string: the heap of a
-- LIMIT and the full sort both order them as SQL's byte order does, and
-- neither makes a JSONB comparison
SELECT pdb_cypher_sort_jsonb_compares() AS w248_c0 \gset
SELECT bool_and(t.ord = e.ord) AND count(*) = 300 AS w248_full_sort_matches_sql
FROM (SELECT (x->>'k')::int AS k, x->>'s' AS s, ord
      FROM pdb_cypher('UNWIND range(1, 300) AS i
                       RETURN i % 7 AS k, "s" + toString(1000 - i) AS s
                       ORDER BY k DESC, s', NULL) WITH ORDINALITY AS c(x, ord)) t
JOIN (SELECT k, s, row_number() OVER (ORDER BY k DESC, s COLLATE "C") AS ord
      FROM (SELECT i % 7 AS k, 's' || (1000 - i) AS s
            FROM generate_series(1, 300) i) g) e
  ON e.k = t.k AND e.s = t.s;
SELECT x->>'k' AS k, x->>'s' AS s
FROM pdb_cypher('UNWIND range(1, 300) AS i
                 RETURN i % 7 AS k, "s" + toString(1000 - i) AS s
                 ORDER BY k DESC, s LIMIT 5', NULL) AS x;
SELECT pdb_cypher_sort_jsonb_compares() - :w248_c0 AS w248_scalar_key_jsonb_compares;

-- every kind in Cypher's ascending order: maps and lists, strings,
-- booleans, numbers, null; the containers alone are compared as JSONB
SELECT pdb_cypher_sort_jsonb_compares() AS w248_c1 \gset
SELECT x->'v' AS v
FROM pdb_cypher('UNWIND [3, "b", true, null, 1.5, "a", false, 2, [1], {m: 1}] AS v
                 RETURN v ORDER BY v', NULL) AS x;
SELECT pdb_cypher_sort_jsonb_compares() - :w248_c1 > 0 AS w248_containers_compared_as_jsonb;

-- integers past 2^53 share a float8 image: the exact comparison orders them
SELECT x->'v' AS v
FROM pdb_cypher('UNWIND [9007199254740993, 9007199254740992, 9007199254740994] AS v
                 RETURN v ORDER BY v', NULL) AS x;

-- null sorts last ascending, so first descending
SELECT x->'v' AS v
FROM pdb_cypher('UNWIND [2, null, 1, null] AS v RETURN v ORDER BY v DESC', NULL) AS x;

-- ties share a rank: the tie test reads the same keys
SELECT x->'v' AS v, x->'r' AS r, x->'dr' AS dr
FROM pdb_cypher('UNWIND [5, 3, 5, 1, 3] AS v
                 RETURN v, rank() AS r, dense_rank() AS dr ORDER BY v DESC', NULL) AS x;

-- ============================================================================
-- An alias, or a projected expression, at any depth of a sort key
-- ============================================================================
-- The nodes are created b, c, a, so a key that read null, or read another
-- column, keeps that order or another wrong one.  Without aggregation the
-- sort runs before the projection and an alias reads as its definition,
-- inside every kind of expression, except where a comprehension,
-- quantifier or reduce binds the name again.  A subquery or pattern
-- comprehension reading an alias reads its value.  A comprehension in a
-- sort key binds its variable as it does anywhere else.

SELECT count(*) FROM pdb_cypher('CREATE (:SortKey {name: "b", k: 2})');
SELECT count(*) FROM pdb_cypher('CREATE (:SortKey {name: "c", k: 3})');
SELECT count(*) FROM pdb_cypher('CREATE (:SortKey:SortKeyZ {name: "a", k: 1})');

CREATE FUNCTION pg_temp.sort_key_order(q text) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(x->>'nm', '' ORDER BY i)
    FROM plexaridb.pdb_cypher(q) WITH ORDINALITY AS t(x, i)
$$;

SELECT what, pg_temp.sort_key_order(q) AS sorted
FROM (VALUES
    (1, 'map literal', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY {v: nm}.v'),
    (2, 'list comprehension', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY [x IN [nm] | x][0]'),
    (3, 'comprehension variable named like an alias', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS x ORDER BY [x IN [p.k * -1] | x][0]'),
    (4, 'comprehension over a variable', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY [x IN [p.k] | x][0] DESC'),
    (5, 'quantifier', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY any(x IN ["a"] WHERE x = nm) DESC, p.k DESC'),
    (6, 'reduce', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS k ORDER BY reduce(s = 0, x IN [k] | s - x)'),
    (7, 'reduce accumulator named like an alias', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS s ORDER BY reduce(s = 10, x IN [p.k] | s - x)'),
    (8, 'map projection', 'MATCH (p:SortKey) RETURN p.name AS nm, p AS q ORDER BY q{.name}.name'),
    (9, 'label check', 'MATCH (p:SortKey) RETURN p.name AS nm, p AS q ORDER BY q:SortKeyZ DESC, p.k DESC'),
    (10, 'type cast', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS k ORDER BY (k * -1)::int'),
    (11, 'EXISTS', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY EXISTS { MATCH (o:SortKey) WHERE o.name < nm }'),
    (12, 'COUNT', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY COUNT { MATCH (o:SortKey) WHERE o.name > nm }'),
    (13, 'COLLECT', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY size(COLLECT { MATCH (o:SortKey) WHERE o.name > nm RETURN o.name })'),
    (14, 'pattern comprehension', 'MATCH (p:SortKey) RETURN p.name AS nm ORDER BY size([(o:SortKey) WHERE o.name > nm | o])'),
    (15, 'WITH, COUNT over an alias', 'MATCH (p:SortKey) WITH p.name AS nm ORDER BY COUNT { MATCH (o:SortKey) WHERE o.name > nm } RETURN nm'),
    (16, 'WITH, comprehension over a variable', 'MATCH (p:SortKey) WITH p ORDER BY [x IN [p.k] | x][0] DESC RETURN p.name AS nm')
) AS v(n, what, q)
ORDER BY n;

-- With aggregation the sort reads the aggregate's rows, which hold the
-- projected items: a sub-expression equal to one, at any depth, reads it.
-- Equal means the same structure, not the same text: `(p.k - 10) * -1`
-- and `p.k - 10 * -1` read alike without their parentheses, and so do two
-- comprehensions.  A name a comprehension binds again is not the item.
SELECT what, pg_temp.sort_key_order(q) AS sorted
FROM (VALUES
    (1, 'comprehension', 'MATCH (p:SortKey) RETURN p.name AS nm, count(*) AS c ORDER BY [x IN [p.name] | x][0]'),
    (2, 'map literal', 'MATCH (p:SortKey) RETURN p.name AS nm, count(*) AS c ORDER BY {v: p.name}.v'),
    (3, 'CASE', 'MATCH (p:SortKey) RETURN p.name AS nm, count(*) AS c ORDER BY CASE WHEN true THEN p.name END'),
    (4, 'subscript', 'MATCH (p:SortKey) RETURN p.name AS nm, count(*) AS c ORDER BY [p.name][0]'),
    (5, 'reduce', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS k, count(*) AS c ORDER BY reduce(s = 0, x IN [p.k] | s - x)'),
    (6, 'comprehension rebinding the variable', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS k, count(*) AS c ORDER BY [p IN [{k: -p.k}] | p.k][0]'),
    (7, 'parentheses', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS k, (p.k - 10) * -1 AS x, count(*) AS c ORDER BY p.k - 10 * -1'),
    (8, 'two comprehensions', 'MATCH (p:SortKey) RETURN p.name AS nm, p.k AS k, [y IN [p.k] | -y] AS l, count(*) AS c ORDER BY [x IN [p.k] | x]')
) AS v(n, what, q)
ORDER BY n;

-- The WHERE of a WITH DISTINCT reads the projected rows the same way.
SELECT pg_temp.sort_key_order('MATCH (p:SortKey) WITH DISTINCT p.name AS nm WHERE [x IN [p.name] | x][0] = "b" RETURN nm') AS distinct_where;

-- ============================================================================
-- A sort by an alias whose definition draws a new value each time it is
-- evaluated (rand()) sorts by the value the row returns: the returned
-- column is non-decreasing over 50 rows, which a second draw for the sort
-- would break.
-- ============================================================================

SELECT n, (SELECT bool_and(prev IS NULL OR prev <= cur) FROM (
           SELECT (r->>'r')::float8 AS cur,
                  lag((r->>'r')::float8) OVER (ORDER BY i) AS prev
           FROM pdb_cypher(q) WITH ORDINALITY AS t(r, i)) s) AS sorted
FROM (VALUES
 (1, 'UNWIND range(1, 50) AS i RETURN i, rand() AS r ORDER BY r'),
 (2, 'UNWIND range(1, 50) AS i RETURN i, rand() AS r ORDER BY r + 0'),
 (3, 'UNWIND range(1, 50) AS i WITH i, rand() AS r ORDER BY r RETURN i, r'),
 (4, 'UNWIND range(1, 50) AS i WITH i, rand() AS r ORDER BY r + 0 RETURN i, r'),
 (5, 'UNWIND range(1, 50) AS i RETURN DISTINCT i, rand() AS r ORDER BY r'),
 (6, 'UNWIND range(1, 50) AS i RETURN i, toInteger(rand() * 1000) + i AS r ORDER BY r'),
 (7, 'UNWIND range(1, 50) AS i RETURN i, rand() AS r ORDER BY COUNT { UNWIND [1] AS z WITH z WHERE z < r } + r')) t(n, q)
ORDER BY n;

-- ============================================================================
-- After an aggregate or DISTINCT, a key equal to a projected pattern
-- comprehension or subquery reads the projected value; one whose body
-- differs reads a variable the projection dropped and is refused.
-- ============================================================================

SELECT pdb_cypher('CREATE (a:PC585 {k: 1})-[:R]->(:PC585 {x: 30}), (b:PC585 {k: 2})-[:R]->(:PC585 {x: 10}), (c:PC585 {k: 3})-[:R]->(:PC585 {x: 20})') IS NOT NULL AS pc_setup;
SELECT r FROM pdb_cypher('MATCH (n:PC585) WHERE n.k IS NOT NULL RETURN [(n)-->(m) | m.x] AS l, count(*) AS c ORDER BY [(n)-->(m) | m.x]') r;
SELECT r FROM pdb_cypher('MATCH (n:PC585) WHERE n.k IS NOT NULL RETURN COUNT { (n)-->(m) WHERE m.x > 15 } AS c2, count(*) AS c ORDER BY COUNT { (n)-->(m) WHERE m.x > 15 }') r;
SELECT r FROM pdb_cypher('MATCH (n:PC585) WHERE n.k IS NOT NULL RETURN DISTINCT [(n)-->(m) | m.x] AS l ORDER BY [(n)-->(m) | m.x] DESC') r;
SELECT r FROM pdb_cypher('MATCH (n:PC585) WHERE n.k IS NOT NULL RETURN [(n)-->(m) | m.x] AS l, count(*) AS c ORDER BY [(n)-->(m) | m.k]') r;
SELECT pdb_cypher('MATCH (n:PC585) DETACH DELETE n') IS NOT NULL AS pc_cleanup;

-- ============================================================================
-- A subquery that draws (COLLECT { RETURN rand() }) is also computed once
-- for the sort and the returned column.
-- ============================================================================

SELECT n, (SELECT bool_and(prev IS NULL OR prev <= cur) FROM (
           SELECT (r->'r'->>0)::float8 AS cur,
                  lag((r->'r'->>0)::float8) OVER (ORDER BY i) AS prev
           FROM pdb_cypher(q) WITH ORDINALITY AS t(r, i)) s) AS sorted
FROM (VALUES
 (1, 'UNWIND range(1, 50) AS i RETURN i, COLLECT { RETURN rand() AS x } AS r ORDER BY r'),
 (2, 'UNWIND range(1, 50) AS i WITH i, COLLECT { RETURN rand() AS x } AS r ORDER BY r RETURN r')) t(n, q)
ORDER BY n;

-- ============================================================================
-- Statements differing only in a subquery body's trailing clauses, run in
-- one session: each answers for its own body, not a plan kept for another.
-- ============================================================================

SELECT pdb_cypher('CREATE (a:FB585 {k: 1})-[:R]->(:FB585 {x: 30, y: 1}), (a)-[:R]->(:FB585 {x: 10, y: 2}), (a)-[:R]->(:FB585 {x: 20, y: 3})') IS NOT NULL AS fb_setup;
SELECT t, r FROM (VALUES
 (1, 'limit 1',  'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m) RETURN m LIMIT 1 } AS c'),
 (2, 'limit 2',  'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m) RETURN m LIMIT 2 } AS c'),
 (3, 'skip 1',   'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m) RETURN m SKIP 1 } AS c'),
 (4, 'skip 2',   'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m) RETURN m SKIP 2 } AS c'),
 (5, 'by x',     'MATCH (n:FB585 {k: 1}) RETURN COLLECT { MATCH (n)-->(m) RETURN m.x ORDER BY m.x LIMIT 1 } AS c'),
 (6, 'by y',     'MATCH (n:FB585 {k: 1}) RETURN COLLECT { MATCH (n)-->(m) RETURN m.x ORDER BY m.y LIMIT 1 } AS c'),
 (7, 'match',    'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m:FB585None) RETURN n } AS c'),  -- label-absent: MATCH and OPTIONAL MATCH differ on no match
 (8, 'optional', 'MATCH (n:FB585 {k: 1}) RETURN COUNT { OPTIONAL MATCH (n)-->(m:FB585None) RETURN n } AS c'),  -- label-absent: the same, kept by OPTIONAL MATCH
 (9, 'all',      'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m) RETURN m.y } AS c'),
 (10, 'distinct', 'MATCH (n:FB585 {k: 1}) RETURN COUNT { MATCH (n)-->(m) WITH m.y % 2 AS p RETURN DISTINCT p } AS c')) v(n, t, q),
 LATERAL (SELECT r FROM pdb_cypher(q) r) x
ORDER BY n;
SELECT pdb_cypher('MATCH (n:FB585) DETACH DELETE n') IS NOT NULL AS fb_cleanup;

-- ============================================================================
-- Cleanup
-- ============================================================================

SELECT * FROM pdb_cypher('MATCH (n:SortPerson) DETACH DELETE n');
SELECT * FROM pdb_cypher('MATCH (n:SortKey) DETACH DELETE n');
