-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- ==============================================================================
-- PlexariDB Cypher Subquery Regression Test
-- ==============================================================================
-- Tests multi-hop EXISTS, COUNT {}, and CALL {} subquery support.
-- ==============================================================================

SET client_min_messages TO warning;

-- Start from an empty graph.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create test graph
SELECT pdb_create_node(100, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(101, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(102, 'Person', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_node(103, 'Company', '{"name": "TechCorp"}'::jsonb);
SELECT pdb_create_node(104, 'Company', '{"name": "DataCo"}'::jsonb);
SELECT pdb_create_node(105, 'City', '{"name": "NYC"}'::jsonb);

-- Relationships
SELECT pdb_create_edge(100, 101, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(100, 102, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(101, 102, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(100, 103, 'WORKS_AT', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(101, 104, 'WORKS_AT', '{"since": 2019}'::jsonb);
SELECT pdb_create_edge(103, 105, 'LOCATED_IN', '{}'::jsonb);
SELECT pdb_create_edge(104, 105, 'LOCATED_IN', '{}'::jsonb);

RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ==============================================================================
-- Multi-hop EXISTS Tests
-- ==============================================================================

-- Test 1: Single-hop EXISTS (baseline)
SELECT 'Single-hop EXISTS' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS]->(:Person) }
    RETURN p.name AS name ORDER BY name
');

-- Test 2: Two-hop EXISTS
SELECT 'Two-hop EXISTS' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS]->(:Person)-[:WORKS_AT]->(:Company) }
    RETURN p.name AS name ORDER BY name
');

-- Test 3: Three-hop EXISTS
SELECT 'Three-hop EXISTS' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS]->(:Person)-[:WORKS_AT]->(:Company)-[:LOCATED_IN]->(:City) }
    RETURN p.name AS name ORDER BY name
');

-- ==============================================================================
-- COUNT {} Subquery Tests
-- ==============================================================================

-- Test 4: COUNT {} - count friends
SELECT 'COUNT friends' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, COUNT { (p)-[:KNOWS]->() } AS friends
    ORDER BY name
');

-- Test 5: COUNT {} - count multi-hop paths
SELECT 'COUNT multi-hop paths' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (p:Person)
    RETURN p.name AS name, COUNT { (p)-[:KNOWS]->()-[:WORKS_AT]->() } AS knows_workers
    ORDER BY name
');

-- ==============================================================================
-- CALL {} Subquery Tests
-- ==============================================================================

-- Test 6: Simple standalone CALL {}
SELECT 'Standalone CALL subquery' AS test_description;
SELECT * FROM pdb_cypher('
    CALL { MATCH (n:Person) RETURN n.name AS name }
    RETURN name ORDER BY name
');

-- ==============================================================================
-- Correlated CALL {} Subquery Tests
-- ==============================================================================

-- Test 7: Correlated CALL {} — count friends per person
SELECT 'Correlated CALL - count friends' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (a:Person)
    CALL { WITH a MATCH (a)-[:KNOWS]->(b) RETURN count(b) AS cnt }
    RETURN a.name AS name, cnt ORDER BY name
');

-- Test 8: Correlated CALL {} — collect friend names (a collect's order is
-- the match order, which is not defined: compared sorted)
SELECT 'Correlated CALL - collect friends' AS test_description;
SELECT r->>'name' AS name,
       (SELECT jsonb_agg(x ORDER BY x) FROM jsonb_array_elements_text(r->'names') x) AS names
  FROM pdb_cypher('
    MATCH (a:Person)
    CALL { WITH a MATCH (a)-[:KNOWS]->(b:Person) RETURN collect(b.name) AS names }
    RETURN a.name AS name, names ORDER BY name
') r;

-- ==============================================================================
-- UNION Execution Tests
-- ==============================================================================

-- Test 9: UNION DISTINCT — combine Person and Company names
SELECT 'UNION DISTINCT' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (n:Person) RETURN n.name AS name
    UNION
    MATCH (n:Company) RETURN n.name AS name
');

-- Test 10: UNION ALL — duplicates preserved
SELECT 'UNION ALL' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (n:Person) RETURN n.name AS name
    UNION ALL
    MATCH (n:Person) RETURN n.name AS name
');

-- ==============================================================================
-- MERGE Relationship Tests
-- ==============================================================================

-- Test 11: MERGE relationship between existing nodes
SELECT 'MERGE relationship' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''})
    MERGE (a)-[r:FRIENDS]->(b)
    ON CREATE SET r.since = 2024
    RETURN type(r) AS rel_type
');

-- Test 12: MERGE relationship — match existing
SELECT 'MERGE relationship match existing' AS test_description;
SELECT * FROM pdb_cypher('
    MATCH (a:Person {name: ''Alice''}), (b:Person {name: ''Bob''})
    MERGE (a)-[r:FRIENDS]->(b)
    ON CREATE SET r.since = 2025
    ON MATCH SET r.updated = true
    RETURN type(r) AS rel_type
');

-- ==============================================================================
-- EXPLAIN Tests for Subqueries
-- ==============================================================================

-- Test 13: EXPLAIN shows EXISTS correctly (pattern match to avoid est-rows drift)
SELECT 'EXPLAIN with EXISTS' AS test_description;
SELECT _test_explain('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS]->(:Person) }
    RETURN p.name
') LIKE '%Filter [pattern-predicate]%' AS exists_has_pattern_pred;

-- Test 14: EXPLAIN shows correlated CALL (pattern match to avoid est-rows drift)
SELECT 'EXPLAIN correlated CALL' AS test_description;
SELECT _test_explain('
    MATCH (a:Person)
    CALL { WITH a MATCH (a)-[:KNOWS]->(b) RETURN count(b) AS cnt }
    RETURN a.name, cnt
') LIKE '%CallSubquery(correlated: a)%' AS call_has_correlated;

-- ==============================================================================
-- ====================================================================
-- The plan for CALL {} subqueries, uncorrelated and correlated
-- An uncorrelated CALL {} runs once; a correlated one binds the outer
-- variables it imports.
-- ====================================================================

-- EXPLAIN: uncorrelated CALL has CallSubquery node
SELECT _test_explain('CALL { MATCH (n:Person) RETURN count(n) AS total } MATCH (m:Person) RETURN m.name, total LIMIT 3')
    LIKE '%CallSubquery%' AS has_call_subquery;

-- EXPLAIN: correlated CALL annotates bound variables
SELECT _test_explain('MATCH (n:Person) CALL { WITH n MATCH (n)-[:KNOWS]->(m) RETURN count(m) AS friends } RETURN n.name, friends')
    LIKE '%correlated%' AS has_correlated;

-- EXPLAIN: a MATCH-only EXISTS is planned as a pattern-predicate filter,
-- not a subquery whose rows are all built
SELECT _test_explain('MATCH (n:Person) WHERE EXISTS { MATCH (n)-[:KNOWS]->(:Person) } RETURN n.name')
    LIKE '%pattern-predicate%' AS has_pattern_pred;

-- Correlated subquery correctness (no error)
SELECT r AS correlated
FROM pdb_cypher('MATCH (n:Person) CALL { WITH n MATCH (n)-[:KNOWS]->(m) RETURN count(m) AS friends } RETURN n.name, friends ORDER BY friends DESC, n.name LIMIT 3') AS r;

-- UNION inside CALL {}
SELECT r AS union_sub
FROM pdb_cypher('CALL { MATCH (n:Person) RETURN n.name AS name UNION ALL MATCH (c:Company) RETURN c.name AS name } RETURN name ORDER BY name') AS r;

-- ==============================================================================
-- OPTIONAL CALL {} subquery — null-pad when subquery is empty
-- ==============================================================================

-- Standalone OPTIONAL CALL: empty subquery returns null
SELECT pdb_cypher('OPTIONAL CALL { MATCH (n:OC1768NonExistent) RETURN n.name AS name } RETURN name AS result');  -- label-absent: a match that finds nothing

-- OPTIONAL CALL with results: returns normal data
SELECT pdb_cypher('OPTIONAL CALL { RETURN 42 AS val } RETURN val AS result');

-- Regular CALL still returns 0 rows when empty (not null-padded)
SELECT count(*) AS row_count FROM pdb_cypher('CALL { MATCH (n:OC1768NonExistent) RETURN n.name AS name } RETURN name') AS r;  -- label-absent: a match that finds nothing

-- Correlated OPTIONAL CALL: null-pads per outer row
SELECT pdb_cypher('UNWIND [10, 20] AS x OPTIONAL CALL { WITH x MATCH (n:OC1768NonExistent) WHERE n.id = x RETURN n.name AS name } RETURN x AS x, name AS name');  -- label-absent: a match that finds nothing

-- OPTIONAL CALL: non-empty subquery returns normal results (not null-padded)
SELECT pdb_cypher('UNWIND [1, 2] AS x OPTIONAL CALL { RETURN 99 AS val } RETURN x AS x, val AS val');

-- ==============================================================================
-- WHEN/ELSE Conditional Composition (Cypher 25)
-- ==============================================================================

-- WHEN true → THEN branch
SELECT 'WHEN/ELSE: true condition' AS test_description;
SELECT pdb_cypher('WHEN true THEN { RETURN ''yes'' AS result } ELSE { RETURN ''no'' AS result } END RETURN result');

-- WHEN false → ELSE branch
SELECT 'WHEN/ELSE: false condition' AS test_description;
SELECT pdb_cypher('WHEN false THEN { RETURN ''yes'' AS result } ELSE { RETURN ''no'' AS result } END RETURN result');

-- WHEN false with no ELSE → empty result
SELECT 'WHEN/ELSE: no ELSE, false' AS test_description;
SELECT pdb_cypher('WHEN false THEN { RETURN ''yes'' AS result } END RETURN result');

-- WHEN with expression condition
SELECT 'WHEN/ELSE: expression condition' AS test_description;
SELECT pdb_cypher('WHEN 1 + 1 = 2 THEN { RETURN ''math works'' AS msg } ELSE { RETURN ''math broken'' AS msg } END RETURN msg');

-- WHEN with multiple RETURN columns
SELECT 'WHEN/ELSE: multiple columns' AS test_description;
SELECT pdb_cypher('WHEN true THEN { RETURN ''hello'' AS a, 42 AS b } ELSE { RETURN ''bye'' AS a, 0 AS b } END RETURN a, b');

-- ==============================================================================
-- NEXT Sequential Composition (Cypher 25)
-- ==============================================================================

-- Basic NEXT: pipe value forward
SELECT 'NEXT: basic value piping' AS test_description;
SELECT pdb_cypher('RETURN 42 AS val NEXT RETURN val + 1 AS result');

-- NEXT with UNWIND: multiple rows flow through
SELECT 'NEXT: UNWIND with NEXT' AS test_description;
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x AS val NEXT RETURN val * 10 AS result');

-- NEXT chaining: three stages
SELECT 'NEXT: triple chain' AS test_description;
SELECT pdb_cypher('RETURN 5 AS x NEXT RETURN x * 2 AS y NEXT RETURN y + 1 AS z');

-- NEXT with multiple columns
SELECT 'NEXT: multiple columns' AS test_description;
SELECT pdb_cypher('RETURN 1 AS a, 2 AS b NEXT RETURN a + b AS sum');

-- NEXT with string operations
SELECT 'NEXT: string concat' AS test_description;
SELECT pdb_cypher('RETURN ''hello'' AS greeting NEXT RETURN greeting || '' world'' AS msg');

-- NEXT with UNWIND and triple chain
SELECT 'NEXT: UNWIND triple chain' AS test_description;
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x AS val NEXT RETURN val * val AS squared NEXT RETURN squared + 100 AS final');

-- ==============================================================================
-- An EXISTS body's WHERE reads an alias the outer WITH introduced.
-- ast_expr_references_var recurses into EXISTS / COUNT / COLLECT
-- subquery bodies, so an outer variable named only inside the body's
-- WHERE counts as used: the dead-variable pass keeps the WITH that
-- introduced it.  Were that Project dropped, the body would read a null
-- and render SQL like `WHERE n0.properties->>'name' = NULL`, which never
-- matches.  'Alice' is found and 'Eve' is not.
-- ==============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'SubqOuter';
SELECT plexaridb.pdb_create_node(500, 'SubqOuter', '{"name": "Alice"}'::jsonb);
SELECT plexaridb.pdb_create_node(501, 'SubqOuter', '{"name": "Bob"}'::jsonb);
SELECT 'EXISTS body sees outer WITH alias' AS test_description;
SELECT pdb_cypher($q$
  WITH 'Alice' AS who
  RETURN exists {
    MATCH (a:SubqOuter)
    WHERE a.name = who
  } AS found
$q$);
SELECT pdb_cypher($q$
  WITH 'Eve' AS who
  RETURN exists {
    MATCH (a:SubqOuter)
    WHERE a.name = who
  } AS found
$q$);
DELETE FROM pdb_nodes WHERE node_type = 'SubqOuter';

-- Cleanup
-- ==============================================================================

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ==============================================================================
-- Anti-join pushdown must not fire when the pattern's end node is a bound
-- variable.  The anti-join asks "x has no :T edge to any node with y's
-- labels", which for NOT (x)-[:T]->(y) with both endpoints bound would
-- drop pairs like (A, C) because A->B exists.  With both endpoints bound
-- the pattern is evaluated per pair.
-- ==============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'AntiJoinP';
SELECT plexaridb.pdb_create_node(520, 'AntiJoinP', '{"name": "A"}'::jsonb);
SELECT plexaridb.pdb_create_node(521, 'AntiJoinP', '{"name": "B"}'::jsonb);
SELECT plexaridb.pdb_create_node(522, 'AntiJoinP', '{"name": "C"}'::jsonb);
SELECT plexaridb.pdb_create_edge(520, 521, 'ANTIJ_KNOWS', '{}'::jsonb);

SELECT 'NOT pattern with both endpoints bound returns per-pair result' AS test_description;
SELECT pdb_cypher($q$
  MATCH (x:AntiJoinP), (y:AntiJoinP)
  WHERE x <> y AND NOT (x)-[:ANTIJ_KNOWS]->(y)
  RETURN x.name AS x, y.name AS y
  ORDER BY x, y
$q$);

SELECT 'NOT EXISTS with both endpoints bound returns per-pair result' AS test_description;
SELECT pdb_cypher($q$
  MATCH (x:AntiJoinP), (y:AntiJoinP)
  WHERE x <> y AND NOT EXISTS { (x)-[:ANTIJ_KNOWS]->(y) }
  RETURN x.name AS x, y.name AS y
  ORDER BY x, y
$q$);

SELECT 'NOT pattern with anonymous end still uses anti-join pushdown' AS test_description;
SELECT pdb_cypher($q$
  MATCH (x:AntiJoinP)
  WHERE NOT (x)-[:ANTIJ_KNOWS]->()
  RETURN x.name AS x
  ORDER BY x
$q$);

DELETE FROM pdb_edges WHERE edge_type = 'ANTIJ_KNOWS';
DELETE FROM pdb_nodes WHERE node_type = 'AntiJoinP';

-- ============================================================================
-- A subquery with a full body is planned again for each outer row, and a
-- name in the body (an anonymous relationship's among them) can take a
-- different slot than in the last evaluation.  Each row reads its own:
-- aggregating WITH + WHERE bodies under EXISTS {} and COLLECT {}, against
-- the same per-row figures from SQL, each query run twice in the session
-- (the second run from the plan cache, whose tree the first evaluated).
-- ============================================================================
SELECT pdb_cypher('CREATE (n1:V289N {id: 1}), (n2:V289N {id: 2}), (n3:V289N {id: 3}),
 (n4:V289N {id: 4}), (n5:V289N {id: 5}), (n6:V289N {id: 6}),
 (m1:V289M {id: 11, w: 5}), (m2:V289M {id: 12, w: 1}), (m3:V289M {id: 13, w: 2}), (m4:V289M {id: 14, w: 7}),
 (n1)-[:V289R]->(m1), (n1)-[:V289R]->(m2), (n1)-[:V289R]->(m3), (n2)-[:V289R]->(m4),
 (n4)-[:V289R]->(m1), (n4)-[:V289R]->(m4), (n5)-[:V289R]->(m1), (n5)-[:V289R]->(m2),
 (n5)-[:V289R]->(m3), (n5)-[:V289R]->(m4), (n6)-[:V289R]->(m2),
 (m1)-[:V289R]->(m2), (m1)-[:V289R]->(m3), (m4)-[:V289R]->(m1)') IS NOT NULL AS v289_fixture;

-- d: out-degree, s: the targets' w summed, h: two-hop paths
CREATE TEMP TABLE v289_n AS
SELECT (n.properties->>'id')::int AS id,
       (SELECT count(*) FROM pdb_edges e WHERE e.from_node = n.node_id) AS d,
       (SELECT coalesce(sum((t.properties->>'w')::int), 0)
          FROM pdb_edges e JOIN pdb_nodes t ON t.node_id = e.to_node
         WHERE e.from_node = n.node_id) AS s,
       (SELECT count(*) FROM pdb_edges e JOIN pdb_edges e2 ON e2.from_node = e.to_node
         WHERE e.from_node = n.node_id) AS h
FROM pdb_nodes n WHERE n.node_type = 'V289N';
SELECT string_agg(format('%s:d%s,s%s,h%s', id, d, s, h), ' ' ORDER BY id) AS v289_figures FROM v289_n;

-- body: the subquery, {T} the threshold; val: the value it returns for a
-- row that passes; pass: when a row passes
CREATE TEMP TABLE v289_form (form text, body text, val text, pass text);
INSERT INTO v289_form VALUES
 ('count_anonymous_rel', 'MATCH (n)-->(m) WITH n, count(*) AS c WHERE c >= {T} RETURN c',
  'd', 'd > 0 AND d >= {T}'),
 ('count_named_rel', 'MATCH (n)-[r:V289R]->(m) WITH n, count(r) AS c WHERE c >= {T} RETURN c',
  'd', 'd > 0 AND d >= {T}'),
 ('count_ungrouped', 'MATCH (n)-->(m) WITH count(*) AS c WHERE c >= {T} RETURN c',
  'd', 'd >= {T}'),
 ('sum_and_count', 'MATCH (n)-->(m) WITH n, count(m) AS c, sum(m.w) AS s WHERE s >= {T} * 4 RETURN c',
  'd', 'd > 0 AND s >= {T} * 4'),
 ('two_hops', 'MATCH (n)-->()-->(x) WITH n, count(*) AS c WHERE c >= {T} RETURN c',
  'h', 'h > 0 AND h >= {T}'),
 ('collect_size', 'MATCH (n)-->(m) WITH n.id AS nid, collect(m.w) AS ws WHERE size(ws) >= {T} RETURN size(ws)',
  'd', 'd > 0 AND d >= {T}'),
 ('alias_and_count', 'MATCH (n)-->(m) WITH n.id AS nid, count(*) AS c WHERE c >= {T} AND nid > 0 RETURN nid * 100 + c',
  'id * 100 + d', 'd > 0 AND d >= {T}');

CREATE FUNCTION pg_temp.v289_got(consumer text, body text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(CASE consumer
     WHEN 'exists' THEN (SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int)
         FROM pdb_cypher(format('MATCH (n:V289N) WHERE EXISTS { %s } RETURN n.id AS id', body)) r)
     ELSE (SELECT string_agg((r->>'id') || ':' || (r->'k')::text, ',' ORDER BY (r->>'id')::int)
         FROM pdb_cypher(format('MATCH (n:V289N) RETURN n.id AS id, COLLECT { %s } AS k', body)) r)
   END, '') $$;
CREATE FUNCTION pg_temp.v289_expected(consumer text, val text, pass text) RETURNS text LANGUAGE plpgsql AS
$$ DECLARE res text;
BEGIN
  IF consumer = 'exists' THEN
    EXECUTE format('SELECT coalesce(string_agg(id::text, '','' ORDER BY id), '''') FROM v289_n WHERE %s', pass)
      INTO res;
  ELSE
    EXECUTE format('SELECT string_agg(id || '':'' || CASE WHEN %s THEN ''['' || (%s) || '']'' ELSE ''[]'' END, '','' ORDER BY id) FROM v289_n',
                   pass, val)
      INTO res;
  END IF;
  RETURN res;
END $$;

CREATE TEMP TABLE v289_case AS
SELECT f.form, c.consumer, t.t, replace(f.body, '{T}', t.t::text) AS body,
       pg_temp.v289_expected(c.consumer, f.val, replace(f.pass, '{T}', t.t::text)) AS expected
FROM v289_form f
CROSS JOIN (VALUES ('exists'), ('collect')) c(consumer)
CROSS JOIN (VALUES (1), (2), (3)) t(t);
ALTER TABLE v289_case ADD COLUMN got1 text, ADD COLUMN got2 text;
UPDATE v289_case SET got1 = pg_temp.v289_got(consumer, body);
UPDATE v289_case SET got2 = pg_temp.v289_got(consumer, body);
SELECT form, count(*) AS cases,
       count(*) FILTER (WHERE got1 IS DISTINCT FROM expected) AS v289_wrong,
       count(*) FILTER (WHERE got2 IS DISTINCT FROM expected) AS v289_wrong_cached
FROM v289_case GROUP BY form ORDER BY form;
-- no trivial agreement: every EXISTS case keeps some outer rows and drops
-- others, and in some the first outer row is dropped while later ones pass
SELECT count(*) FILTER (WHERE expected = '') AS v289_empty,
       count(*) FILTER (WHERE expected = '1,2,3,4,5,6') AS v289_full,
       count(*) FILTER (WHERE expected NOT LIKE '1,%' AND expected <> '') AS v289_first_dropped
FROM v289_case WHERE consumer = 'exists';
SELECT form, consumer, t, expected, got1 FROM v289_case
WHERE got1 IS DISTINCT FROM expected OR got2 IS DISTINCT FROM expected
ORDER BY form, consumer, t;

-- A subquery inside a per-row subquery's body is planned while the outer
-- one runs; the outer body's names, read after it, are still its own.
SELECT string_agg((r->>'id') || ':' || (r->'k')::text, ',' ORDER BY (r->>'id')::int) AS v289_nested
FROM pdb_cypher('MATCH (n:V289N) RETURN n.id AS id,
  COLLECT { MATCH (n)-->(m) WHERE EXISTS { MATCH (m)-[q]->(x) WITH m, count(q) AS c WHERE c >= 1 RETURN c }
            WITH n.id AS nid, m.id AS mid RETURN nid * 100 + mid } AS k') r;
SELECT string_agg(id || ':' || coalesce(k, '[]'), ',' ORDER BY id) AS v289_nested_expected
FROM (SELECT n.id,
             (SELECT '[' || string_agg((n.id * 100 + (t.properties->>'id')::int)::text, ', '
                                       ORDER BY (t.properties->>'id')::int) || ']'
                FROM pdb_nodes src JOIN pdb_edges e ON e.from_node = src.node_id
                JOIN pdb_nodes t ON t.node_id = e.to_node
               WHERE src.node_type = 'V289N' AND (src.properties->>'id')::int = n.id
                 AND EXISTS (SELECT 1 FROM pdb_edges e2 WHERE e2.from_node = t.node_id)) AS k
      FROM v289_n n) x;

-- An aggregating EXISTS body over mixed labels: A and B have outgoing
-- relationships, C and D do not, so only A and B are returned.
SELECT pdb_cypher('CREATE (a:V289A {prop: 1})-[:V289X]->(b:V289B {prop: 1}), (a)-[:V289X]->(:V289C {prop: 2}),
 (a)-[:V289X]->(d:V289D {prop: 3}), (b)-[:V289X]->(d)') IS NOT NULL AS v289_tck_fixture;
SELECT string_agg(r->>'l', ',' ORDER BY r->>'l') AS v289_tck_exists
FROM pdb_cypher('MATCH (n:V289A|V289B|V289C|V289D) WHERE exists { MATCH (n)-->(m) WITH n, count(*) AS c WHERE c >= 1 RETURN true } RETURN labels(n)[0] AS l') r;

DROP TABLE v289_n, v289_form, v289_case;
SELECT pdb_cypher('MATCH (n) WHERE n:V289N OR n:V289M OR n:V289A OR n:V289B OR n:V289C OR n:V289D DETACH DELETE n') IS NOT NULL AS v289_cleanup;

-- ============================================================================
-- COUNT { } and EXISTS { } take a full query body, as COLLECT { } does:
-- COUNT counts the body's rows (after DISTINCT, an aggregate, UNION, SKIP
-- and LIMIT), EXISTS asks whether it has one.  Each body, correlated, is
-- compared per outer key with size(COLLECT { ... }) and its > 0 for the
-- same body; then the forms whose answers Neo4j 5 gives, the bodies that
-- write (refused), and the MATCH-only forms the probes keep serving.
-- ============================================================================
SELECT pdb_cypher('CREATE (a:V300P {id: 1}), (b:V300P {id: 2}), (c:V300P {id: 3}), (d:V300P {id: 4}),
 (a)-[:V300K]->(b), (a)-[:V300K]->(c), (b)-[:V300K]->(c), (c)-[:V300K]->(d)') IS NOT NULL AS v300_fixture;

-- outer: yields a unique key x and the imports; body: the COUNT/EXISTS
-- body; collect_body: the same rows with one RETURN column, for COLLECT
CREATE TEMP TABLE v300_case (name text, outer_q text, body text, collect_body text);
INSERT INTO v300_case VALUES
 ('unwind', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y', NULL),
 ('unwind_with_where', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, 5) AS y WITH y WHERE y <= x RETURN y', NULL),
 ('with_first', 'UNWIND [0, 1, 2, 3] AS x', 'WITH x WHERE x > 1 RETURN x', NULL),
 ('return_only', 'UNWIND [0, 1, 2, 3] AS x', 'RETURN x AS z', NULL),
 ('distinct', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND [x, x, 1] AS y RETURN DISTINCT y', NULL),
 ('aggregate', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN sum(y) AS s', NULL),
 ('aggregate_over_nothing', 'UNWIND [0, 1, 2, 3] AS x', 'MATCH (m:V300None) WHERE m.k = x RETURN count(*) AS n', NULL),  -- label-absent: a match that finds nothing
 ('union', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y UNION RETURN 1 AS y', NULL),
 ('union_all', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y UNION ALL RETURN 1 AS y', NULL),
 ('limit', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y LIMIT 2', NULL),
 ('skip', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y SKIP 1', NULL),
 ('call', 'UNWIND [0, 1, 2, 3] AS x', 'CALL { WITH x UNWIND range(1, x) AS y RETURN y } RETURN y', NULL),
 ('no_return', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y WITH y WHERE y > 1',
  'UNWIND range(1, x) AS y WITH y WHERE y > 1 RETURN y'),
 ('optional_match', 'MATCH (a:V300P) WITH a, a.id AS x', 'OPTIONAL MATCH (a)-[:V300K]->(b) RETURN b',
  'OPTIONAL MATCH (a)-[:V300K]->(b) RETURN b.id'),
 ('match_with', 'MATCH (a:V300P) WITH a, a.id AS x', 'MATCH (a)-[:V300K]->(b) WITH b WHERE b.id > 2 RETURN b',
  'MATCH (a)-[:V300K]->(b) WITH b WHERE b.id > 2 RETURN b.id'),
 ('match_count_return', 'MATCH (a:V300P) WITH a, a.id AS x', 'MATCH (a)-[:V300K]->(b) RETURN count(*) AS n', NULL),
 ('match_distinct_return', 'MATCH (a:V300P) WITH a, a.id AS x', 'MATCH (a)-[:V300K]->()-[:V300K]->(c) RETURN DISTINCT c',
  'MATCH (a)-[:V300K]->()-[:V300K]->(c) RETURN DISTINCT c.id'),
 ('match_only', 'MATCH (a:V300P) WITH a, a.id AS x', 'MATCH (a)-[:V300K]->()-[:V300K]->(c)',
  'MATCH (a)-[:V300K]->()-[:V300K]->(c) RETURN c.id');

CREATE TEMP TABLE v300_run AS
SELECT name,
       (SELECT string_agg((r->>'x') || ':' || (r->>'c') || '/' || (r->>'e'), ' ' ORDER BY (r->>'x')::int)
        FROM pdb_cypher(outer_q || ' RETURN x, COUNT { ' || body || ' } AS c, EXISTS { ' || body || ' } AS e') r) AS got,
       (SELECT string_agg((r->>'x') || ':' || (r->>'n') || '/' || ((r->>'n')::int > 0)::text, ' ' ORDER BY (r->>'x')::int)
        FROM pdb_cypher(outer_q || ' RETURN x, size(COLLECT { ' || coalesce(collect_body, body) || ' }) AS n') r) AS expected
FROM v300_case;
SELECT name, got IS NOT DISTINCT FROM expected AS v300_agrees FROM v300_run ORDER BY name;
SELECT name, expected, got FROM v300_run WHERE got IS DISTINCT FROM expected ORDER BY name;
-- the import varies the counts, except where a body answers one row
-- whatever it reads (an aggregate, a bare RETURN)
SELECT string_agg(name, ', ' ORDER BY name) AS v300_one_count_for_every_key
FROM v300_run
WHERE (SELECT count(DISTINCT split_part(e, '/', 1)) FROM
       unnest(string_to_array(regexp_replace(expected, '[0-9]+:', '', 'g'), ' ')) e) < 2;

-- the forms whose answers were read from Neo4j 5.26 with these literal
-- queries
SELECT r::text AS v300_neo4j_forms FROM pdb_cypher('RETURN
  COUNT { UNWIND [1, 2, 2] AS y RETURN DISTINCT y } AS distinct_rows,
  COUNT { UNWIND [] AS y RETURN count(*) AS n } AS aggregate_over_nothing,
  EXISTS { MATCH (n:V300None) RETURN count(*) AS n } AS exists_aggregate, // -- label-absent: a subquery that finds nothing
  COUNT { RETURN 1 AS a UNION RETURN 1 AS a } AS union_rows,
  COUNT { RETURN 1 AS a UNION ALL RETURN 1 AS a } AS union_all_rows,
  EXISTS { UNWIND [1, 2] AS y RETURN y SKIP 2 } AS skipped_past,
  COUNT { UNWIND [1, 2, 3] AS y RETURN y LIMIT 2 } AS limited,
  COUNT { UNWIND [1, 2, 3] AS y WITH y WHERE y > 1 } AS without_return,
  COUNT { RETURN 1 AS a, 2 AS b } AS two_columns,
  COUNT { OPTIONAL MATCH (n:V300None) RETURN n } AS optional_nothing') r;  -- label-absent: a subquery that finds nothing

-- a body that writes is refused, as Neo4j refuses it
SELECT * FROM pdb_cypher('MATCH (n:V300P) WHERE EXISTS { MATCH (n)-->(m) SET m.prop = 1 } RETURN n');
SELECT * FROM pdb_cypher('RETURN COUNT { CREATE (n:V300P) RETURN n } AS c');
SELECT * FROM pdb_cypher('RETURN COUNT { CALL { CREATE (n:V300P) RETURN n } RETURN n } AS c');
SELECT count(*) AS v300_nodes_after_refusals FROM pdb_nodes WHERE node_type = 'V300P';

-- the MATCH-only forms keep their shape (a MATCH right under the
-- EXISTS / COUNT node, which the pattern and SQL probes answer); a RETURN
-- that aggregates, deduplicates for COUNT, or pages makes a full body
CREATE FUNCTION pg_temp.v300_match_only(q text) RETURNS bool LANGUAGE sql AS
$$ SELECT EXISTS (SELECT 1 FROM pdb_cypher_parse(q) WITH ORDINALITY s(t, d, dp, o)
                  JOIN pdb_cypher_parse(q) WITH ORDINALITY u(t, d, dp, o)
                    ON u.o = s.o + 1 AND u.dp = s.dp + 1
                  WHERE s.t IN ('EXISTS', 'COUNT') AND u.t = 'MATCH') $$;
SELECT f AS v300_form, pg_temp.v300_match_only(q) AS match_only FROM (VALUES
 (1, 'match', 'MATCH (n) RETURN COUNT { MATCH (n)-->(m) } AS c'),
 (2, 'match + plain RETURN', 'MATCH (n) RETURN COUNT { MATCH (n)-->(m) RETURN m.id } AS c'),
 (3, 'exists match + RETURN true', 'MATCH (n) WHERE EXISTS { MATCH (n)-->() RETURN true } RETURN n'),
 (4, 'exists match + RETURN DISTINCT', 'MATCH (n) WHERE EXISTS { MATCH (n)-->(m) RETURN DISTINCT m } RETURN n'),
 (5, 'count match + RETURN DISTINCT', 'MATCH (n) RETURN COUNT { MATCH (n)-->(m) RETURN DISTINCT m } AS c'),
 (6, 'match + RETURN count(*)', 'MATCH (n) RETURN COUNT { MATCH (n)-->(m) RETURN count(*) } AS c'),
 (7, 'match + RETURN LIMIT', 'MATCH (n) WHERE EXISTS { MATCH (n)-->(m) RETURN m LIMIT 1 } RETURN n'),
 (8, 'match + WITH', 'MATCH (n) RETURN COUNT { MATCH (n)-->(m) WITH m RETURN m } AS c')) t(n, f, q)
ORDER BY n;

DROP TABLE v300_case, v300_run;
SELECT pdb_cypher('MATCH (n:V300P) DETACH DELETE n') IS NOT NULL AS v300_cleanup;

-- ==============================================================================
-- An anonymous element inside a subquery body never binds to one outside it
--
-- The planner names each anonymous node and relationship for itself; an
-- EXISTS, COUNT or COLLECT body is planned with the outer variables
-- imported, and its own anonymous elements must not take the same names
-- as the outer ones, which would resolve them to the outer, bound
-- elements.  Each query below is
-- compared with the same query with every element named, which the
-- outer planning cannot share.  On (1)->(2)->(3)->(4), (2)->(4), (1)->(4).
-- ==============================================================================
SELECT count(*) AS v298_fixture FROM pdb_cypher('CREATE (a:V298N {id: 1}), (b:V298N {id: 2}), (c:V298N {id: 3}), (d:V298N {id: 4}), (a)-[:R]->(b), (b)-[:R]->(c), (c)-[:R]->(d), (b)-[:R]->(d), (a)-[:R]->(d)');

-- the EXISTS body answers for (1, 2) and (2, 3), whose m has a way out
SELECT r::text AS v298_exists_rows FROM pdb_cypher('MATCH (n:V298N)-->(m) WHERE EXISTS { MATCH (m)-->(x) WITH x RETURN x } RETURN n.id AS n, m.id AS m ORDER BY n, m') r;
-- the COUNT body counts every way into m, not only the one from 1
SELECT r::text AS v298_count_rows FROM pdb_cypher('MATCH (:V298N {id: 1})-->(m) RETURN m.id AS m, COUNT { MATCH ()-->(m) WITH m RETURN m } AS k ORDER BY m') r;

-- name, the anonymous form, the named form
CREATE TEMP TABLE v298_case (name text, anon text, named text);
INSERT INTO v298_case VALUES
 ('exists_rel', 'MATCH (n:V298N)-->(m) WHERE EXISTS { MATCH (m)-->(x) WITH x RETURN x } RETURN n.id AS n, m.id AS m',
                'MATCH (n:V298N)-[r]->(m) WHERE EXISTS { MATCH (m)-[q]->(x) WITH x RETURN x } RETURN n.id AS n, m.id AS m'),
 ('exists_node', 'MATCH (:V298N {id: 1})-->(m) WHERE EXISTS { MATCH ()-->(m) WITH m, count(*) AS c WHERE c > 1 RETURN m } RETURN m.id AS m',
                 'MATCH (a:V298N {id: 1})-[r]->(m) WHERE EXISTS { MATCH (b)-[q]->(m) WITH m, count(*) AS c WHERE c > 1 RETURN m } RETURN m.id AS m'),
 ('count_node', 'MATCH (:V298N {id: 1})-->(m) RETURN m.id AS m, COUNT { MATCH ()-->(m) WITH m RETURN m } AS k',
                'MATCH (a:V298N {id: 1})-[r]->(m) RETURN m.id AS m, COUNT { MATCH (b)-[q]->(m) WITH m RETURN m } AS k'),
 ('count_rel', 'MATCH (n:V298N)-->(m) RETURN n.id AS n, m.id AS m, COUNT { MATCH (m)-->(x) WITH x RETURN x } AS k',
               'MATCH (n:V298N)-[r]->(m) RETURN n.id AS n, m.id AS m, COUNT { MATCH (m)-[q]->(x) WITH x RETURN x } AS k'),
 ('count_chain', 'MATCH (:V298N {id: 1})-->()-->(m) RETURN m.id AS m, COUNT { MATCH ()-->()-->(m) WITH m RETURN m } AS k',
                 'MATCH (a:V298N {id: 1})-[r1]->(b)-[r2]->(m) RETURN m.id AS m, COUNT { MATCH (c)-[q1]->(d)-[q2]->(m) WITH m RETURN m } AS k'),
 ('collect_rel', 'MATCH (n:V298N)-->(m) RETURN n.id AS n, m.id AS m, COLLECT { MATCH (m)-->(x) RETURN x.id } AS xs',
                 'MATCH (n:V298N)-[r]->(m) RETURN n.id AS n, m.id AS m, COLLECT { MATCH (m)-[q]->(x) RETURN x.id } AS xs'),
 ('collect_node', 'MATCH (:V298N {id: 1})-->(m) RETURN m.id AS m, COLLECT { MATCH ()-->(m) RETURN 1 } AS ones',
                  'MATCH (a:V298N {id: 1})-[r]->(m) RETURN m.id AS m, COLLECT { MATCH (b)-[q]->(m) RETURN 1 } AS ones'),
 ('nested', 'MATCH (n:V298N)-->(m) RETURN n.id AS n, m.id AS m, COLLECT { MATCH (m)-->(x) WHERE EXISTS { MATCH (x)-->() WITH x RETURN x } RETURN x.id } AS xs',
            'MATCH (n:V298N)-[r]->(m) RETURN n.id AS n, m.id AS m, COLLECT { MATCH (m)-[q]->(x) WHERE EXISTS { MATCH (x)-[q2]->(y) WITH x RETURN x } RETURN x.id } AS xs'),
 ('call_subquery', 'MATCH (n:V298N)-->(m) CALL { WITH m MATCH (m)-->(x) RETURN count(x) AS k } RETURN n.id AS n, m.id AS m, k',
                   'MATCH (n:V298N)-[r]->(m) CALL { WITH m MATCH (m)-[q]->(x) RETURN count(x) AS k } RETURN n.id AS n, m.id AS m, k');

-- each row as text, its lists sorted; compared as multisets
CREATE FUNCTION pg_temp.v298_rows(q text) RETURNS SETOF text LANGUAGE sql AS
$$ SELECT (SELECT jsonb_object_agg(k, CASE jsonb_typeof(v) WHEN 'array'
                 THEN (SELECT coalesce(jsonb_agg(e ORDER BY e), '[]') FROM jsonb_array_elements(v) e)
                 ELSE v END)::text
           FROM jsonb_each(r) j(k, v))
   FROM pdb_cypher(q) r $$;
SELECT name,
       (SELECT count(*) FROM pg_temp.v298_rows(anon)) AS anon_rows,
       (SELECT count(*) FROM pg_temp.v298_rows(named)) AS named_rows,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.v298_rows(anon) EXCEPT ALL
                              SELECT * FROM pg_temp.v298_rows(named)) d) AS anon_only,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.v298_rows(named) EXCEPT ALL
                              SELECT * FROM pg_temp.v298_rows(anon)) d) AS named_only
FROM v298_case ORDER BY name;

-- only the planner's own names are kept out of a body: a user's variable
-- keeps its name there, whatever it starts with
SELECT r::text AS v298_user_anon_name FROM pdb_cypher('WITH 1 AS _anon_x RETURN COUNT { UNWIND [1, 2] AS y WITH y WHERE y > _anon_x RETURN y } AS c, COLLECT { UNWIND [1, 2] AS y WITH y WHERE y > _anon_x RETURN y } AS ys') r;
SELECT r::text AS v298_user_anon_call FROM pdb_cypher('WITH 1 AS _anon_x CALL { WITH _anon_x RETURN _anon_x + 1 AS y } RETURN y') r;

DROP TABLE v298_case;
SELECT count(*) AS v298_cleanup FROM pdb_cypher('MATCH (n:V298N) DETACH DELETE n');

-- ==============================================================================
-- Every arm of a UNION in a subquery body reads its own variable table
--
-- The arms of a UNION start from the body's imports, each from a table of
-- its own: an arm that grows its table past its capacity (seven outer
-- names and an arm adding two) leaves the next arm's whole, no arm's
-- names land in another's, and the merged table takes every arm's names,
-- so every arm answers its own values.
-- ==============================================================================
SELECT count(*) AS v342_fixture FROM pdb_cypher('CREATE (a:V342N {k: 1})-[:R]->(:V342N {k: 4}), (:V342N {k: 2}), (:V342N {k: 3})');

-- growth: 10 + 20 from the first arm, 1 + ... + 7 = 28 from the second
SELECT r::text AS v342_growth_collect FROM pdb_cypher('WITH 1 AS a, 2 AS b, 3 AS c, 4 AS d, 5 AS e, 6 AS f, 7 AS g RETURN COLLECT { UNWIND [10] AS x UNWIND [20] AS y RETURN x + y AS v UNION RETURN a + b + c + d + e + f + g AS v } AS r') r;
SELECT r::text AS v342_growth_call FROM pdb_cypher('WITH 1 AS a, 2 AS b, 3 AS c, 4 AS d, 5 AS e, 6 AS f, 7 AS g CALL { WITH a, b, c, d, e, f, g UNWIND [10] AS x UNWIND [20] AS y RETURN x + y AS v UNION WITH a, b, c, d, e, f, g RETURN a + b + c + d + e + f + g AS v } RETURN v ORDER BY v') r;

-- no growth: each arm binds its own name; 11, 21 and 31 from a = 1
SELECT r::text AS v342_two_arms FROM pdb_cypher('WITH 1 AS a RETURN COLLECT { UNWIND [a + 10] AS x RETURN x AS v UNION UNWIND [a + 20] AS y RETURN y AS v } AS r') r;
SELECT r::text AS v342_three_arms FROM pdb_cypher('WITH 1 AS a RETURN COLLECT { UNWIND [a + 10] AS x RETURN x AS v UNION UNWIND [a + 20] AS y RETURN y AS v UNION UNWIND [a + 30] AS z RETURN z AS v } AS r') r;
SELECT r::text AS v342_three_arms_call FROM pdb_cypher('WITH 1 AS a CALL { WITH a UNWIND [a + 10] AS x RETURN x AS v UNION WITH a UNWIND [a + 20] AS y RETURN y AS v UNION WITH a UNWIND [a + 30] AS z RETURN z AS v } RETURN v ORDER BY v') r;
SELECT r::text AS v342_three_arms_count FROM pdb_cypher('WITH 1 AS a RETURN COUNT { UNWIND [a + 10] AS x RETURN x AS v UNION UNWIND [a + 20] AS y RETURN y AS v UNION UNWIND [a + 30] AS z RETURN z AS v } AS c') r;
-- three MATCH arms: 4 (the node 1 points at), then 2 and 3
SELECT r::text AS v342_three_match_arms FROM pdb_cypher('MATCH (n:V342N {k: 1}) RETURN COLLECT { MATCH (n)-->(x) RETURN x.k AS v UNION MATCH (y:V342N {k: 2}) RETURN y.k AS v UNION MATCH (z:V342N {k: 3}) RETURN z.k AS v } AS r') r;

SELECT count(*) AS v342_cleanup FROM pdb_cypher('MATCH (n:V342N) DETACH DELETE n');

-- ==============================================================================
-- A subquery body planned for each outer row finds the statement as written
--
-- A COUNT, EXISTS or COLLECT body with a WITH is planned again for every
-- outer row from the same tree, so planning leaves that tree as written:
-- the simplifier's rebuilt WHERE, the predicates peeled from an outer
-- inline property, the conjuncts pushed into a scan, an ORDER BY
-- rewritten over the aggregate or a RETURN alias all live on the
-- planner's copies.  Each shape below runs per row, outer rows in both
-- orders, against the same query flat or in a CALL planned once; every
-- row answers as the oracle does, not only the first.
-- ==============================================================================
SELECT count(*) AS v290_fixture FROM pdb_cypher('CREATE (a:V290 {k: 1}), (b:V290 {k: 2}), (c:V290 {k: 3}), (d:V290 {k: 4}), (a)-[:R]->(:V290B {k: 1}), (b)-[:R]->(:V290C {k: 1}), (c)-[:R]->(:V290B {k: 1}), (d)-[:R]->(:V290B {k: 2}), (d)-[:R]->(:V290B {k: 1})');

-- name, the per-row form, the flat or once-planned form
CREATE TEMP TABLE v290_case (name text, per_row text, oracle text);
INSERT INTO v290_case VALUES
 ('in_eq_label',
  'MATCH (n:V290) RETURN n.k AS k, COUNT { MATCH (n)-->(x) WHERE x.k IN [1, 2] AND x.k = 1 AND x:V290B WITH x RETURN x } AS c',
  'MATCH (n:V290) OPTIONAL MATCH (n)-->(x) WHERE x.k IN [1, 2] AND x.k = 1 AND x:V290B RETURN n.k AS k, count(x) AS c'),
 ('pushed_middle_conjunct',
  'MATCH (n:V290) RETURN n.k AS k, COUNT { MATCH (n)-->(x) WHERE x.k + 0 = 1 AND x:V290B AND x.k + 0 < 5 WITH x RETURN x } AS c',
  'MATCH (n:V290) OPTIONAL MATCH (n)-->(x) WHERE x.k + 0 = 1 AND x:V290B AND x.k + 0 < 5 RETURN n.k AS k, count(x) AS c'),
 ('outer_inline_property',
  'MATCH (n:V290) RETURN n.k AS k, COUNT { MATCH (n)-->(x {k: n.k - n.k + 1}) WHERE x:V290B WITH x RETURN x } AS c',
  'MATCH (n:V290) OPTIONAL MATCH (n)-->(x) WHERE x.k = n.k - n.k + 1 AND x:V290B RETURN n.k AS k, count(x) AS c'),
 ('with_where_in_eq',
  'MATCH (n:V290) RETURN n.k AS k, COUNT { MATCH (n)-->(x) WITH x WHERE x.k IN [1, 2] AND x.k = 1 AND x:V290B RETURN x } AS c',
  'MATCH (n:V290) OPTIONAL MATCH (n)-->(x) WHERE x.k IN [1, 2] AND x.k = 1 AND x:V290B RETURN n.k AS k, count(x) AS c'),
 ('order_by_aggregate',
  'MATCH (n:V290) RETURN n.k AS k, COLLECT { MATCH (n)-->(x) WITH x.k AS xk, count(*) AS c RETURN xk + c AS s ORDER BY xk + c } AS c',
  'MATCH (n:V290) CALL { WITH n MATCH (n)-->(x) WITH x.k AS xk, count(*) AS c RETURN xk + c AS s ORDER BY xk + c } RETURN n.k AS k, collect(s) AS c'),
 ('order_by_alias',
  'MATCH (n:V290) RETURN n.k AS k, COLLECT { MATCH (n)-->(x) RETURN x.k * 10 AS v ORDER BY v + 0 } AS c',
  'MATCH (n:V290) CALL { WITH n MATCH (n)-->(x) RETURN x.k * 10 AS v ORDER BY v + 0 } RETURN n.k AS k, collect(v) AS c');

-- each form with the outer rows ascending and descending (a WITH n ORDER BY
-- before the body), compared as multisets with the oracle
CREATE FUNCTION pg_temp.v290_ordered(q text, dir text) RETURNS text LANGUAGE sql AS
$$ SELECT replace(q, 'MATCH (n:V290) ', 'MATCH (n:V290) WITH n ORDER BY n.k ' || dir || ' ') $$;
SELECT name, dir,
       (SELECT count(*) FROM pg_temp.v298_rows(pg_temp.v290_ordered(per_row, dir))) AS rows,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.v298_rows(pg_temp.v290_ordered(per_row, dir)) EXCEPT ALL
                              SELECT * FROM pg_temp.v298_rows(oracle)) d) AS per_row_only,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.v298_rows(oracle) EXCEPT ALL
                              SELECT * FROM pg_temp.v298_rows(pg_temp.v290_ordered(per_row, dir))) d) AS oracle_only
FROM v290_case, (VALUES ('ASC'), ('DESC')) o(dir) ORDER BY name, dir;

-- the counts themselves, for the first shape: 1, 0, 1, 1
SELECT r::text AS v290_in_eq_label FROM pdb_cypher('MATCH (n:V290) WITH n ORDER BY n.k RETURN n.k AS k, COUNT { MATCH (n)-->(x) WHERE x.k IN [1, 2] AND x.k = 1 AND x:V290B WITH x RETURN x } AS c') r;

-- a CREATE's anonymous node is named in the statement's own memory
-- (check-planner-ast-strings.sh holds it; no body planned per row can
-- write): anonymous CREATE nodes still connect, per row through a CALL
SELECT r::text AS v290_create_per_row FROM pdb_cypher('UNWIND [1, 2, 3] AS i CALL { WITH i CREATE (:V290X {i: i})-[:R]->(:V290X {i: i + 10}) RETURN count(*) AS made } RETURN i, made ORDER BY i') r;
SELECT count(*) AS v290_created FROM pdb_cypher('MATCH (a:V290X)-[:R]->(b:V290X) WHERE b.i = a.i + 10 RETURN a') r;

-- a body built with NEXT is merged into one query the first time it is
-- analyzed; the merged clause list lives in the statement's memory, so the
-- next row reads it whole: v from [a, a + 10] over 2, doubled -- [22],
-- [24], [6, 26] -- and a + 4 through four NEXT parts
SELECT r::text AS v290_next_collect FROM pdb_cypher('UNWIND [1, 2, 3] AS i RETURN i, COLLECT { WITH i AS a UNWIND [a, a + 10] AS v RETURN v NEXT WITH v WHERE v > 2 RETURN v * 2 AS w } AS c ORDER BY i') r;
SELECT r::text AS v290_next_chain FROM pdb_cypher('UNWIND range(1, 4) AS i RETURN i, COLLECT { WITH i AS a RETURN a NEXT RETURN a + 1 AS b NEXT RETURN b + 1 AS d NEXT RETURN d + 1 AS e NEXT RETURN e + 1 AS f } AS c ORDER BY i') r;

DROP TABLE v290_case;
SELECT count(*) AS v290_cleanup FROM pdb_cypher('MATCH (n) WHERE n:V290 OR n:V290B OR n:V290C OR n:V290X DETACH DELETE n');

-- ==============================================================================
-- An inline property that reads an outer variable filters in every
-- position, on a named element or an anonymous one
--
-- (n)-->(:V344B {k: n.k}) keeps the B nodes whose k is n's: a MATCH or
-- OPTIONAL MATCH, a full COUNT, EXISTS or COLLECT body, a COUNT/EXISTS
-- pattern, a pattern comprehension -- with the element named or not, on
-- a node, on a relationship ({w: n.k}), on the path's first node.  Each
-- position answers what the named OPTIONAL MATCH with the WHERE answers;
-- a null n.k matches nothing.
-- ==============================================================================
SELECT count(*) AS v344_fixture FROM pdb_cypher('CREATE (a:V344Q {k: 1}), (b:V344Q {k: 2}), (c:V344Q {k: 3}), (:V344Q {k: 4}), (e:V344Q), (a)-[:R {w: 1}]->(:V344B {k: 1}), (a)-[:R {w: 2}]->(:V344B {k: 2}), (a)-[:R {w: 9}]->(:V344B {k: 1}), (b)-[:R {w: 2}]->(:V344B {k: 2}), (c)-[:R {w: 3}]->(:V344B {k: 2}), (e)-[:R {w: 5}]->(:V344B)');

-- name, the form, its oracle (both answer k and c)
CREATE TEMP TABLE v344_case (name text, q text, oracle text);
INSERT INTO v344_case
SELECT f.name, f.q, CASE f.kind
  WHEN 'node' THEN 'MATCH (n:V344Q) OPTIONAL MATCH (n)-->(b:V344B) WHERE b.k = n.k RETURN n.k AS k, count(b) AS c'
  WHEN 'node_matched' THEN 'MATCH (n:V344Q) OPTIONAL MATCH (n)-->(b:V344B) WHERE b.k = n.k WITH n, count(b) AS c WHERE c > 0 RETURN n.k AS k, c'
  WHEN 'node_exists' THEN 'MATCH (n:V344Q) OPTIONAL MATCH (n)-->(b:V344B) WHERE b.k = n.k WITH n, count(b) AS c RETURN n.k AS k, CASE WHEN c > 0 THEN 1 ELSE 0 END AS c'
  WHEN 'rel' THEN 'MATCH (n:V344Q) OPTIONAL MATCH (n)-[r:R]->(b:V344B) WHERE r.w = n.k RETURN n.k AS k, count(r) AS c'
  WHEN 'both' THEN 'MATCH (n:V344Q) OPTIONAL MATCH (n)-[r:R]->(b:V344B) WHERE r.w = n.k AND b.k = n.k RETURN n.k AS k, count(r) AS c'
  END
FROM (VALUES
 ('node', 'optional_named', 'MATCH (n:V344Q) OPTIONAL MATCH (n)-->(b:V344B {k: n.k}) RETURN n.k AS k, count(b) AS c'),
 ('node', 'optional_anon', 'MATCH (n:V344Q) OPTIONAL MATCH p = (n)-->(:V344B {k: n.k}) RETURN n.k AS k, count(p) AS c'),
 ('node_matched', 'match_named', 'MATCH (n:V344Q) MATCH (n)-->(b:V344B {k: n.k}) RETURN n.k AS k, count(b) AS c'),
 ('node_matched', 'match_anon', 'MATCH (n:V344Q) MATCH p = (n)-->(:V344B {k: n.k}) RETURN n.k AS k, count(p) AS c'),
 ('node', 'comprehension_named', 'MATCH (n:V344Q) RETURN n.k AS k, size([(n)-->(b:V344B {k: n.k}) | 1]) AS c'),
 ('node', 'comprehension_anon', 'MATCH (n:V344Q) RETURN n.k AS k, size([(n)-->(:V344B {k: n.k}) | 1]) AS c'),
 ('node', 'count_pattern_anon', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { (n)-->(:V344B {k: n.k}) } AS c'),
 ('node', 'count_match_anon', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (n)-->(:V344B {k: n.k}) RETURN 1 AS one } AS c'),
 ('node', 'count_with_named', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (n)-->(b:V344B {k: n.k}) WITH b RETURN b } AS c'),
 ('node', 'count_with_anon', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (n)-->(:V344B {k: n.k}) WITH 1 AS one RETURN one } AS c'),
 ('node', 'collect_named', 'MATCH (n:V344Q) RETURN n.k AS k, size(COLLECT { MATCH (n)-->(b:V344B {k: n.k}) RETURN 1 }) AS c'),
 ('node', 'collect_anon', 'MATCH (n:V344Q) RETURN n.k AS k, size(COLLECT { MATCH (n)-->(:V344B {k: n.k}) RETURN 1 }) AS c'),
 ('node_exists', 'exists_pattern_anon', 'MATCH (n:V344Q) RETURN n.k AS k, CASE WHEN EXISTS { (n)-->(:V344B {k: n.k}) } THEN 1 ELSE 0 END AS c'),
 ('node_exists', 'exists_with_anon', 'MATCH (n:V344Q) RETURN n.k AS k, CASE WHEN EXISTS { MATCH (n)-->(:V344B {k: n.k}) WITH 1 AS one RETURN one } THEN 1 ELSE 0 END AS c'),
 ('node', 'first_node_anon', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (:V344Q {k: n.k})-->(b:V344B) WHERE b.k = n.k WITH b RETURN b } AS c'),
 ('node', 'first_node_named', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (s:V344Q {k: n.k})-->(b:V344B) WHERE b.k = n.k WITH b RETURN b } AS c'),
 ('node', 'first_node_anon_pattern', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { (:V344Q {k: n.k})-->(b:V344B) WHERE b.k = n.k } AS c'),
 ('node', 'first_node_anon_match_only', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (:V344Q {k: n.k})-->(b:V344B) WHERE b.k = n.k RETURN 1 AS one } AS c'),
 ('rel', 'rel_optional_anon', 'MATCH (n:V344Q) OPTIONAL MATCH p = (n)-[:R {w: n.k}]->(:V344B) RETURN n.k AS k, count(p) AS c'),
 ('rel', 'rel_count_with_anon', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (n)-[:R {w: n.k}]->(:V344B) WITH 1 AS one RETURN one } AS c'),
 ('rel', 'rel_comprehension_anon', 'MATCH (n:V344Q) RETURN n.k AS k, size([(n)-[:R {w: n.k}]->(:V344B) | 1]) AS c'),
 ('rel', 'rel_comprehension_named', 'MATCH (n:V344Q) RETURN n.k AS k, size([(n)-[r:R {w: n.k}]->(b:V344B) | 1]) AS c'),
 ('both', 'both_comprehension_anon', 'MATCH (n:V344Q) RETURN n.k AS k, size([(n)-[:R {w: n.k}]->(:V344B {k: n.k}) | 1]) AS c'),
 ('both', 'both_count_with_anon', 'MATCH (n:V344Q) RETURN n.k AS k, COUNT { MATCH (n)-[:R {w: n.k}]->(:V344B {k: n.k}) WITH 1 AS one RETURN one } AS c')
) f(kind, name, q);

SELECT name,
       (SELECT count(*) FROM pg_temp.v298_rows(q)) AS rows,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.v298_rows(q) EXCEPT ALL
                              SELECT * FROM pg_temp.v298_rows(oracle)) d) AS form_only,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.v298_rows(oracle) EXCEPT ALL
                              SELECT * FROM pg_temp.v298_rows(q)) d) AS oracle_only
FROM v344_case ORDER BY name;

-- an anonymous source filters by its labels and map in a COUNT or EXISTS
-- pattern as a named one does (no node has the label: 0 and false), and a
-- comprehension's null property matches nothing
SELECT r::text AS v344_anonymous_source FROM pdb_cypher('MATCH (n:V344Q {k: 1}) RETURN COUNT { (:V344None)-->(:V344B) } AS anon_count, EXISTS { (:V344None)-->(:V344B) } AS anon_exists, COUNT { (s:V344None)-->(:V344B) } AS named_count') r;
SELECT r::text AS v344_null_property FROM pdb_cypher('RETURN size([(b:V344B {k: null}) | 1]) AS c') r;

-- the oracle itself: k 1 -> 2, 2 -> 1, 3 and 4 -> 0, null -> 0
SELECT r::text AS v344_oracle FROM pdb_cypher('MATCH (n:V344Q) OPTIONAL MATCH (n)-->(b:V344B) WHERE b.k = n.k RETURN n.k AS k, count(b) AS c ORDER BY k') r;

DROP TABLE v344_case;
SELECT count(*) AS v344_cleanup FROM pdb_cypher('MATCH (n) WHERE n:V344Q OR n:V344B DETACH DELETE n');

-- ==============================================================================
-- A variable-length pattern in an expression answers what the same MATCH
-- answers.  COUNT { }, EXISTS { }, a pattern predicate, size() in WHERE and
-- a pattern comprehension each plan a MATCH, walked by the variable-length
-- driver: a bare or MATCH-only body walks every length (COUNT
-- { (a)-[:R364T*]->(x) } answers 22 here, as MATCH does), two bound ends keep
-- relationship maps and paths that return to the source, and a
-- comprehension keeps *0..'s zero-length row, the relationship map and the
-- trail rule (no relationship twice in one path, so a cycle ends).  The
-- statement timeout turns a walk that does not end into a failure, not a
-- hang.
-- V364T nodes 1..5; R364T 1->2 {w:1}, 1->3 {w:2}, 2->4, 3->4, 4->5, 1->5
-- (all w:1) and 5->1 {w:9}, a cycle back to node 1.
-- ==============================================================================

SET statement_timeout = '60s';
SELECT count(*) FROM pdb_cypher('CREATE (n1:V364T {i: 1}), (n2:V364T {i: 2}), (n3:V364T {i: 3}),
    (n4:V364T {i: 4}), (n5:V364T {i: 5}),
    (n1)-[:R364T {w: 1}]->(n2), (n1)-[:R364T {w: 2}]->(n3), (n2)-[:R364T {w: 1}]->(n4),
    (n3)-[:R364T {w: 1}]->(n4), (n4)-[:R364T {w: 1}]->(n5), (n1)-[:R364T {w: 1}]->(n5),
    (n5)-[:R364T {w: 9}]->(n1)');

CREATE TEMP TABLE v364_pat (ord int, pat text, anon text);
INSERT INTO v364_pat VALUES
    (1, '(a)-[:R364T*]->(x)',                  '(a)-[:R364T*]->()'),
    (2, '(a)-[:R364T*0..2]->(x)',              '(a)-[:R364T*0..2]->()'),
    (3, '(a)-[:R364T*1.. {w: 1}]->(x)',        '(a)-[:R364T*1.. {w: 1}]->()'),
    (4, '(a)-[:R364T*]->(a)',                  '(a)-[:R364T*]->(a)'),
    (5, '(a)-[:R364T*]->(b)',                  '(a)-[:R364T*]->(b)'),
    (6, '(a)-[:R364T*3]->(x:V364T {i: 5})',    '(a)-[:R364T*3]->(:V364T {i: 5})'),
    (7, '(a)<-[:R364T*1..2]-(x)',              '(a)<-[:R364T*1..2]-()'),
    (8, '(a)-[:R364T*1..2]-(x)',               '(a)-[:R364T*1..2]-()');

-- one number per form; MATCH's count first
CREATE FUNCTION pg_temp.v364_n(q text) RETURNS int LANGUAGE sql AS $f$
    SELECT (SELECT r->>'c' FROM pdb_cypher(
        'MATCH (a:V364T {i: 1}), (b:V364T {i: 5}) ' || q) r)::int
$f$;
SELECT ord, pat, m AS match_paths,
       count_body, count_match, exists_body, predicate, size_where, comprehension, collect,
       count_body = m AND count_match = m AND exists_body = (m > 0)::int
           AND predicate = (m > 0)::int AND size_where = (m > 0)::int
           AND comprehension = m AND collect = m AS agrees
FROM v364_pat,
     LATERAL (SELECT
         pg_temp.v364_n(format('MATCH %s RETURN count(*) AS c', pat)) AS m,
         pg_temp.v364_n(format('RETURN COUNT { %s } AS c', pat)) AS count_body,
         pg_temp.v364_n(format('RETURN COUNT { MATCH %s } AS c', pat)) AS count_match,
         pg_temp.v364_n(format('RETURN CASE WHEN EXISTS { %s } THEN 1 ELSE 0 END AS c', pat)) AS exists_body,
         pg_temp.v364_n(format('WITH a, b WHERE %s RETURN count(*) AS c', anon)) AS predicate,
         pg_temp.v364_n(format('WITH a, b WHERE size(%s) > 0 RETURN count(*) AS c', anon)) AS size_where,
         pg_temp.v364_n(format('RETURN size([%s | 1]) AS c', pat)) AS comprehension,
         pg_temp.v364_n(format('RETURN size(COLLECT { MATCH %s RETURN 1 AS one }) AS c', pat)) AS collect) f
ORDER BY ord;

-- the comprehension's elements are MATCH's: the path lengths, sorted
SELECT (SELECT array_agg(v ORDER BY v) FROM jsonb_array_elements_text(r->'c') v) AS comprehension,
       (SELECT array_agg(v ORDER BY v) FROM jsonb_array_elements_text(m->'c') v) AS match
FROM pdb_cypher('MATCH (a:V364T {i: 1}) RETURN [p = (a)-[:R364T*0..2]->(x) | length(p)] AS c') r,
     pdb_cypher('MATCH (a:V364T {i: 1}) MATCH p = (a)-[:R364T*0..2]->(x) RETURN collect(length(p)) AS c') m;

-- a comprehension's WHERE and a nested variable-length body, per outer row
SELECT r FROM pdb_cypher('MATCH (s:V364T) WHERE s.i <= 2 RETURN s.i AS i,
    [(s)-[:R364T*1..3]->(x) WHERE x.i = 5 | x.i] AS to_five,
    COUNT { (s)-[:R364T*]->(y) WHERE COUNT { (y)-[:R364T*1..2]->() } > 1 } AS busy
    ORDER BY i') r;
SELECT r FROM pdb_cypher('MATCH (s:V364T) WHERE s.i <= 2
    MATCH (s)-[:R364T*1..3]->(x) WHERE x.i = 5 RETURN s.i AS i, count(*) AS to_five ORDER BY i') r;
SELECT r FROM pdb_cypher('MATCH (s:V364T) WHERE s.i <= 2 MATCH (s)-[:R364T*]->(y)
    WHERE COUNT { MATCH (y)-[:R364T*1..2]->(z) } > 1 RETURN s.i AS i, count(*) AS busy ORDER BY i') r;

-- Two or more relationships keep each relationship distinct, as MATCH does,
-- and walk an undirected hop either way: on one edge the comprehension
-- does not walk out and back, and two paths of one MATCH do not count the
-- same edge twice.  V364U: one edge 1 -> 2;
-- V364W: 1 -> 2 <- 3.
SELECT count(*) FROM pdb_cypher('CREATE (:V364U {n: 1})-[:T364]->(:V364U {n: 2}),
    (:V364W {n: 1})-[:T364]->(:V364W {n: 2})<-[:T364]-(:V364W {n: 3})');
SELECT r FROM pdb_cypher('MATCH (a:V364U {n: 1}) RETURN [(a)--()--(c) | c.n] AS comp,
    COUNT { (a)--()--(c) } AS cnt, COUNT { MATCH (a)--(x), (x)--(c) } AS two_paths') r;
SELECT r FROM pdb_cypher('MATCH (a:V364U {n: 1}) OPTIONAL MATCH (a)--()--(c)
    RETURN count(c) AS match_one_path') r;
SELECT r FROM pdb_cypher('MATCH (a:V364U {n: 1}) OPTIONAL MATCH (a)--(x), (x)--(c)
    RETURN count(c) AS match_two_paths') r;
SELECT r FROM pdb_cypher('MATCH (a:V364W {n: 1}) RETURN [(a)--()--(c) | c.n] AS comp,
    COUNT { (a)--(x)--(c) } AS cnt, EXISTS { (a)--()--(:V364W {n: 3}) } AS ex') r;
SELECT r FROM pdb_cypher('MATCH (a:V364W {n: 1}) MATCH (a)--(x)--(c)
    RETURN count(*) AS m, collect(c.n) AS cs') r;
SELECT pdb_cypher('MATCH (n) WHERE n:V364U OR n:V364W DETACH DELETE n');

-- Hops that cannot share an edge (each directed, one type each, the types
-- different) are still counted by the pattern comprehension's fast path,
-- which reads the built store (pdb_pattern_comp_native_hits() counts its
-- answers); the count equals the MATCH.  V364N: 1 -[:T364A]-> 2 -[:T364B]-> 3 and 1 -[:T364A]-> 4
-- -[:T364B]-> 3.
SELECT count(*) FROM pdb_cypher('CREATE (a:V364N {n: 1}), (b:V364N {n: 2}), (c:V364N {n: 3}),
    (d:V364N {n: 4}), (a)-[:T364A]->(b)-[:T364B]->(c), (a)-[:T364A]->(d)-[:T364B]->(c)');
SELECT public.test_store_build() IS NOT NULL AS v364_built;
SELECT pdb_pattern_comp_native_hits() AS v364_p0 \gset
SELECT r FROM pdb_cypher('MATCH (a:V364N {n: 1}), (c:V364N {n: 3})
    RETURN size([(a)-[:T364A]->(:V364N)-[:T364B]->(c) | 1]) AS comp') r;
SELECT r FROM pdb_cypher('MATCH (a:V364N {n: 1})-[:T364A]->(:V364N)-[:T364B]->(c:V364N {n: 3})
    RETURN count(*) AS m') r;
SELECT pdb_pattern_comp_native_hits() - :v364_p0 > 0 AS v364_native_served;
SELECT pdb_cypher('MATCH (n:V364N) DETACH DELETE n');

-- A name local to an expression is not imported by a subquery beside it.
-- A comprehension's variable x leaves scope at the comprehension's end, so
-- a later subquery in the clause binds its own x: the count is the 5 V364T
-- nodes and the ids are theirs.  Inside the comprehension a subquery does
-- import it (one row per element).
SELECT r FROM pdb_cypher('RETURN [x IN [1] | x] AS l, COUNT { MATCH (x:V364T) WITH x RETURN x } AS cnt,
    COLLECT { MATCH (x:V364T) RETURN x.i AS i ORDER BY i } AS ids,
    [x IN [1, 2] | COUNT { MATCH (n:V364T {i: x}) }] AS per_x') r;

RESET statement_timeout;
SELECT pdb_cypher('MATCH (n:V364T) DETACH DELETE n');

-- ============================================================================
-- A one-hop body's WHERE compares as MATCH does
-- ============================================================================
-- The body's SQL compares typed values, never an inner property's ->> text
-- with a quoted literal: m.n > 10 is false for 9 (though '9' > '10' as
-- text), 10.0 equals 10, a number never equals a string with the same text,
-- and m.b in a boolean place is a boolean, not text (SQLSTATE 42804).  A
-- WHERE the SQL cannot render typed is left to the residual evaluator, which
-- reads relationship variables too and is never dropped.  Every predicate below is counted three ways -- COUNT over a
-- MATCH body, COUNT over a bare body, EXISTS -- against the same MATCH: a
-- property of each stored type (and a JSON null, and none) against each
-- operator and each literal type, negated or not, outer values, IN, IS
-- NULL, the string predicates, id(), type(), identity, two properties.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9380000, 'V380H', ARRAY['V380H'], '{"n": 0}'),
    (9380001, 'V380M', ARRAY['V380M'], '{"n": 9, "s": "9", "f": 2.5, "b": true}'),
    (9380002, 'V380M', ARRAY['V380M'], '{"n": 100, "s": "abc", "f": 10.0, "b": false}'),
    (9380003, 'V380M', ARRAY['V380M'], '{"n": null, "s": 9, "f": "x"}'),
    (9380004, 'V380M', ARRAY['V380M'], '{}'),
    (9380010, 'V380X', ARRAY['V380X'], '{"n": 10, "s": "9", "f": 10, "b": true}');
SELECT count(pdb_create_edge(9380000, d, 'R380', w)) AS v380_edges
FROM (VALUES (9380001, '{"w": 5}'::jsonb), (9380002, '{"w": "5"}'::jsonb),
             (9380003, '{"w": 5.0}'::jsonb), (9380004, '{}'::jsonb)) AS x(d, w);

CREATE TEMP TABLE v380_p (id serial PRIMARY KEY, p text);
INSERT INTO v380_p (p)
SELECT format('%s %s %s', lhs, op, rhs)
FROM unnest(ARRAY['m.n', 'm.s', 'm.f', 'm.b', 'r.w']) AS lhs,
     unnest(ARRAY['=', '<>', '<', '>', '<=', '>=']) AS op,
     unnest(ARRAY['10', '9', '10.0', '2.5', '5', '''9''', '''abc''', 'true', 'null',
                  'x.n', 'x.s', 'x.f', 'x.b', 'x.missing', 't']) AS rhs;
INSERT INTO v380_p (p) SELECT 'NOT (' || p || ')' FROM v380_p;
INSERT INTO v380_p (p) VALUES
    ('10 > m.n'), ('''9'' = m.s'), ('NOT (10 > m.n)'),
    ('m.n IN [9, 100]'), ('m.n IN [9, null]'), ('m.n IN [''9'', 100.0]'), ('m.s IN [''9'']'),
    ('NOT (m.n IN [9, 100])'), ('NOT (m.n IN [9, null])'), ('m.n IN []'), ('NOT (m.n IN [])'),
    ('m.n IS NULL'), ('m.n IS NOT NULL'), ('NOT (m.n IS NULL)'), ('x.missing IS NULL'), ('x.n IS NULL'),
    ('m.s STARTS WITH ''9'''), ('NOT (m.s STARTS WITH ''9'')'), ('m.s CONTAINS ''b'''), ('NOT (m.s ENDS WITH ''c'')'),
    ('m.n > 50 AND m.n < 99'), ('m.n > 50 OR m.s = ''9'''), ('NOT (m.n > 50 AND m.s = ''abc'')'),
    ('NOT (m.n > 50 OR m.s = ''9'')'), ('m.b'), ('NOT m.b'), ('true'), ('false'), ('NOT false'), ('null'),
    ('id(m) = 9380001'), ('id(m) <> 9380001'), ('id(m) = ''9380001'''), ('NOT (id(m) = 9380001)'),
    ('type(r) = ''R380'''), ('type(r) = 5'), ('NOT (type(r) = ''R380'')'),
    ('m = x'), ('NOT (m = x)'), ('m.n = m.f'), ('m.n < r.w'), ('NOT (m.n = r.w)');

CREATE FUNCTION pg_temp.v380_one(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(x::text, ' ' ORDER BY x::text) INTO r FROM pdb_cypher(q) x;
    RETURN coalesce(r, '-');
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERROR ' || SQLSTATE;
END $$;

CREATE TEMP TABLE v380_r AS
SELECT id, p,
       pg_temp.v380_one(format('MATCH (x:V380X) WITH x, 10 AS t MATCH (h:V380H)-[r:R380]->(m) WHERE %s RETURN count(*) AS c', p)) AS by_match,
       pg_temp.v380_one(format('MATCH (x:V380X) WITH x, 10 AS t MATCH (h:V380H) RETURN COUNT { MATCH (h)-[r:R380]->(m) WHERE %s } AS c', p)) AS by_count,
       pg_temp.v380_one(format('MATCH (x:V380X) WITH x, 10 AS t MATCH (h:V380H) RETURN COUNT { (h)-[r:R380]->(m) WHERE %s } AS c', p)) AS by_bare,
       pg_temp.v380_one(format('MATCH (x:V380X) WITH x, 10 AS t MATCH (h:V380H) RETURN CASE WHEN EXISTS { MATCH (h)-[r:R380]->(m) WHERE %s } THEN 1 ELSE 0 END AS e', p)) AS by_exists
FROM v380_p;

-- How many predicates, and how many answer other than MATCH: none.
SELECT count(*) AS predicates,
       count(*) FILTER (WHERE by_count IS DISTINCT FROM by_match) AS count_differs,
       count(*) FILTER (WHERE by_bare IS DISTINCT FROM by_match) AS bare_differs,
       count(*) FILTER (WHERE by_exists IS DISTINCT FROM
                        (CASE WHEN by_match = '{"c": 0}' THEN '{"e": 0}' ELSE '{"e": 1}' END)) AS exists_differs,
       count(*) FILTER (WHERE by_match LIKE 'ERROR%') AS errors
FROM v380_r;
SELECT id, p, by_match, by_count, by_bare, by_exists FROM v380_r
WHERE by_count IS DISTINCT FROM by_match OR by_bare IS DISTINCT FROM by_match
   OR by_exists IS DISTINCT FROM (CASE WHEN by_match = '{"c": 0}' THEN '{"e": 0}' ELSE '{"e": 1}' END)
ORDER BY id;
-- The predicates that a text comparison would answer wrongly, shown with
-- their counts.
SELECT p, by_match, by_count FROM v380_r
WHERE p IN ('m.n > 10', 'm.n < 10', 'm.n = ''9''', 'm.s = 9', 'm.b = true', 'm.f = 10',
            'm.n > t', 'NOT (m.n > 10)', 'm.n IN [9, null]', 'NOT (m.n IN [9, null])')
ORDER BY id;
SELECT * FROM pdb_cypher('MATCH (h:V380H) RETURN EXISTS { MATCH (h)-[:R380]->(m) WHERE m.n > 50 AND m.n < 99 } AS e');
SELECT * FROM pdb_cypher('MATCH (h:V380H) WHERE EXISTS { (h)-[:R380]->(m) WHERE m.n > 1000 } RETURN h.n AS n');

-- With the subquery probes and literal normalization switched off, the
-- same answers.
SET plexaridb.subq_meet_probe = off;
SET plexaridb.subq_degree_probe = off;
SET plexaridb.cypher_lit_normalize = off;
SELECT count(*) AS differs
FROM v380_r r
WHERE pg_temp.v380_one(format('MATCH (x:V380X) WITH x, 10 AS t MATCH (h:V380H) RETURN COUNT { MATCH (h)-[r:R380]->(m) WHERE %s } AS c', r.p))
      IS DISTINCT FROM r.by_match;
RESET plexaridb.subq_meet_probe;
RESET plexaridb.subq_degree_probe;
RESET plexaridb.cypher_lit_normalize;

-- ============================================================================
-- A pattern in an expression answers as a MATCH would, whatever reads it:
-- the anti-join and the triadic closure push only what they render (the
-- types, the direction, an anonymous end's labels) and leave anything else
-- -- a map, labels written on a bound node -- to the Filter; and labels or a
-- map written on a node the row already binds hold that node to them (the
-- one-hop SQL, the comprehension and the comprehension's count over the
-- store pin the bound id and test them there).  Each form runs at the
-- defaults, with predicate pushdown off, with the subquery probes off and
-- on a built store, against a hand count.
-- Graph: (1)-[:R408 {w: 1}]->(2)-[:R408 {w: 2}]->(3), (2)-[:S408]->(3),
-- and a triangle t1->t2->t3, t1->t3 of K408.
-- ============================================================================
SET client_min_messages = warning;
SELECT count(*) FROM pdb_cypher('CREATE (a:P408 {i: 1}), (b:P408 {i: 2}), (c:P408 {i: 3}),
  (a)-[:R408 {w: 1}]->(b), (b)-[:R408 {w: 2}]->(c), (b)-[:S408]->(c),
  (t1:T408 {i: 1}), (t2:T408 {i: 2}), (t3:T408 {i: 3}),
  (t1)-[:K408 {w: 1}]->(t2), (t2)-[:K408 {w: 2}]->(t3), (t1)-[:K408 {w: 3}]->(t3)') r;
RESET client_min_messages;
CREATE TEMP TABLE p408_form (f text, want text, q text);
INSERT INTO p408_form VALUES
 ('start label: pattern', 'none', 'MATCH (a:P408) WHERE (a:Nope)-[:R408]->() RETURN a.i AS r'),
 ('start label: NOT pattern', '1,2,3', 'MATCH (a:P408) WHERE NOT (a:Nope)-[:R408]->() RETURN a.i AS r'),
 ('start label: EXISTS', 'none', 'MATCH (a:P408) WHERE EXISTS { (a:Nope)-[:R408]->() } RETURN a.i AS r'),
 ('start label: NOT EXISTS', '1,2,3', 'MATCH (a:P408) WHERE NOT EXISTS { (a:Nope)-[:R408]->() } RETURN a.i AS r'),
 ('start label: EXISTS MATCH', 'none', 'MATCH (a:P408) WHERE EXISTS { MATCH (a:Nope)-[:R408]->() } RETURN a.i AS r'),  -- label-absent: a match that finds nothing
 ('start label: COUNT', '10,20,30', 'MATCH (a:P408) RETURN a.i * 10 + COUNT { (a:Nope)-[:R408]->() } AS r'),
 ('start label: comprehension', '10,20,30', 'MATCH (a:P408) RETURN a.i * 10 + size([(a:Nope)-[:R408]->() | 1]) AS r'),
 ('start map: pattern', '2', 'MATCH (a:P408) WHERE (a {i: 2})-[:R408]->() RETURN a.i AS r'),
 ('start map: NOT pattern', '1,3', 'MATCH (a:P408) WHERE NOT (a {i: 2})-[:R408]->() RETURN a.i AS r'),
 ('start map: EXISTS', '2', 'MATCH (a:P408) WHERE EXISTS { (a {i: 2})-[:R408]->() } RETURN a.i AS r'),
 ('start map: NOT EXISTS', '1,3', 'MATCH (a:P408) WHERE NOT EXISTS { (a {i: 2})-[:R408]->() } RETURN a.i AS r'),
 ('start map: EXISTS MATCH', '2', 'MATCH (a:P408) WHERE EXISTS { MATCH (a {i: 2})-[:R408]->() } RETURN a.i AS r'),
 ('start map: COUNT', '10,21,30', 'MATCH (a:P408) RETURN a.i * 10 + COUNT { (a {i: 2})-[:R408]->() } AS r'),
 ('start map: comprehension', '10,21,30', 'MATCH (a:P408) RETURN a.i * 10 + size([(a {i: 2})-[:R408]->() | 1]) AS r'),
 ('end map miss: pattern', 'none', 'MATCH (a:P408) WHERE (a)-[:R408]->( {i: 9}) RETURN a.i AS r'),
 ('end map miss: NOT pattern', '1,2,3', 'MATCH (a:P408) WHERE NOT (a)-[:R408]->( {i: 9}) RETURN a.i AS r'),
 ('end map miss: EXISTS', 'none', 'MATCH (a:P408) WHERE EXISTS { (a)-[:R408]->( {i: 9}) } RETURN a.i AS r'),
 ('end map miss: NOT EXISTS', '1,2,3', 'MATCH (a:P408) WHERE NOT EXISTS { (a)-[:R408]->( {i: 9}) } RETURN a.i AS r'),
 ('end map miss: EXISTS MATCH', 'none', 'MATCH (a:P408) WHERE EXISTS { MATCH (a)-[:R408]->( {i: 9}) } RETURN a.i AS r'),
 ('end map miss: COUNT', '10,20,30', 'MATCH (a:P408) RETURN a.i * 10 + COUNT { (a)-[:R408]->( {i: 9}) } AS r'),
 ('end map miss: comprehension', '10,20,30', 'MATCH (a:P408) RETURN a.i * 10 + size([(a)-[:R408]->( {i: 9}) | 1]) AS r'),
 ('end map: pattern', '1', 'MATCH (a:P408) WHERE (a)-[:R408]->( {i: 2}) RETURN a.i AS r'),
 ('end map: NOT pattern', '2,3', 'MATCH (a:P408) WHERE NOT (a)-[:R408]->( {i: 2}) RETURN a.i AS r'),
 ('end map: EXISTS', '1', 'MATCH (a:P408) WHERE EXISTS { (a)-[:R408]->( {i: 2}) } RETURN a.i AS r'),
 ('end map: NOT EXISTS', '2,3', 'MATCH (a:P408) WHERE NOT EXISTS { (a)-[:R408]->( {i: 2}) } RETURN a.i AS r'),
 ('end map: EXISTS MATCH', '1', 'MATCH (a:P408) WHERE EXISTS { MATCH (a)-[:R408]->( {i: 2}) } RETURN a.i AS r'),
 ('end map: COUNT', '11,20,30', 'MATCH (a:P408) RETURN a.i * 10 + COUNT { (a)-[:R408]->( {i: 2}) } AS r'),
 ('end map: comprehension', '11,20,30', 'MATCH (a:P408) RETURN a.i * 10 + size([(a)-[:R408]->( {i: 2}) | 1]) AS r'),
 ('rel map miss: pattern', 'none', 'MATCH (a:P408) WHERE (a)-[:R408 {w: 9}]->() RETURN a.i AS r'),
 ('rel map miss: NOT pattern', '1,2,3', 'MATCH (a:P408) WHERE NOT (a)-[:R408 {w: 9}]->() RETURN a.i AS r'),
 ('rel map miss: EXISTS', 'none', 'MATCH (a:P408) WHERE EXISTS { (a)-[:R408 {w: 9}]->() } RETURN a.i AS r'),
 ('rel map miss: NOT EXISTS', '1,2,3', 'MATCH (a:P408) WHERE NOT EXISTS { (a)-[:R408 {w: 9}]->() } RETURN a.i AS r'),
 ('rel map miss: EXISTS MATCH', 'none', 'MATCH (a:P408) WHERE EXISTS { MATCH (a)-[:R408 {w: 9}]->() } RETURN a.i AS r'),
 ('rel map miss: COUNT', '10,20,30', 'MATCH (a:P408) RETURN a.i * 10 + COUNT { (a)-[:R408 {w: 9}]->() } AS r'),
 ('rel map miss: comprehension', '10,20,30', 'MATCH (a:P408) RETURN a.i * 10 + size([(a)-[:R408 {w: 9}]->() | 1]) AS r'),
 ('rel map: pattern', '2', 'MATCH (a:P408) WHERE (a)-[:R408 {w: 2}]->() RETURN a.i AS r'),
 ('rel map: NOT pattern', '1,3', 'MATCH (a:P408) WHERE NOT (a)-[:R408 {w: 2}]->() RETURN a.i AS r'),
 ('rel map: EXISTS', '2', 'MATCH (a:P408) WHERE EXISTS { (a)-[:R408 {w: 2}]->() } RETURN a.i AS r'),
 ('rel map: NOT EXISTS', '1,3', 'MATCH (a:P408) WHERE NOT EXISTS { (a)-[:R408 {w: 2}]->() } RETURN a.i AS r'),
 ('rel map: EXISTS MATCH', '2', 'MATCH (a:P408) WHERE EXISTS { MATCH (a)-[:R408 {w: 2}]->() } RETURN a.i AS r'),
 ('rel map: COUNT', '10,21,30', 'MATCH (a:P408) RETURN a.i * 10 + COUNT { (a)-[:R408 {w: 2}]->() } AS r'),
 ('rel map: comprehension', '10,21,30', 'MATCH (a:P408) RETURN a.i * 10 + size([(a)-[:R408 {w: 2}]->() | 1]) AS r'),
 ('hop target: NOT end map', '2,3', 'MATCH (x:P408)-[:R408]->(a) WHERE NOT (a)-[:R408]->(:P408 {i: 9}) RETURN a.i AS r'),
 ('hop target: NOT rel map', '3', 'MATCH (x:P408)-[:R408]->(a) WHERE NOT (a)-[:R408 {w: 2}]->() RETURN a.i AS r'),
 ('incoming: NOT end map', '1,3', 'MATCH (a:P408) WHERE NOT (a)<-[:R408]-({i: 1}) RETURN a.i AS r'),
 ('triadic: plain', '13', 'MATCH (a:T408)-[:K408]->(b)-[:K408]->(c) WHERE (a)-[:K408]->(c) RETURN a.i * 10 + c.i AS r'),
 ('triadic: rel map', 'none', 'MATCH (a:T408)-[:K408]->(b)-[:K408]->(c) WHERE (a)-[:K408 {w: 9}]->(c) RETURN a.i * 10 + c.i AS r'),
 ('triadic: end map', 'none', 'MATCH (a:T408)-[:K408]->(b)-[:K408]->(c) WHERE (a)-[:K408]->(c {i: 9}) RETURN a.i * 10 + c.i AS r'),
 ('triadic: start label', 'none', 'MATCH (a:T408)-[:K408]->(b)-[:K408]->(c) WHERE (a:Nope)-[:K408]->(c) RETURN a.i * 10 + c.i AS r'),
 ('triadic: EXISTS rel map', 'none', 'MATCH (a:T408)-[:K408]->(b)-[:K408]->(c) WHERE EXISTS { (a)-[:K408 {w: 9}]->(c) } RETURN a.i * 10 + c.i AS r'),
 ('bound end: restated label', 'none', 'MATCH (a:P408), (b:P408) WHERE (a)-[:R408]->(b:Nope) RETURN a.i AS r'),
 ('bound end: comprehension', '10,20,30', 'MATCH (a:P408 {i: 1}), (b:P408) RETURN b.i * 10 + size([(a)-[:R408]->(b:Nope) | 1]) AS r'),
 ('flipped: far label', '20', 'MATCH (b:P408 {i: 2}) RETURN b.i * 10 + size([(x:Nope)-[:R408]->(b) | 1]) AS r'),
 ('flipped: far map', '21', 'MATCH (b:P408 {i: 2}) RETURN b.i * 10 + size([(x {i: 1})-[:R408]->(b) | 1]) AS r'),
 ('flipped: anchor map', '20', 'MATCH (b:P408 {i: 2}) RETURN b.i * 10 + size([(x)-[:R408]->(b {i: 9}) | 1]) AS r'),
 ('body: restated label', 'none', 'MATCH (a:P408 {i: 1}) WHERE EXISTS { (a)-[:R408]->(m), (m:Nope)-[:S408]->() } RETURN a.i AS r'),
 ('body: restated map', '1', 'MATCH (a:P408 {i: 1}) WHERE EXISTS { (a)-[:R408]->(m), (m {i: 2})-[:S408]->() } RETURN a.i AS r'),
 ('body: restated map miss', 'none', 'MATCH (a:P408 {i: 1}) WHERE EXISTS { (a)-[:R408]->(m), (m {i: 9})-[:S408]->() } RETURN a.i AS r');
CREATE TEMP TABLE p408_run (way text, f text, r text);
CREATE FUNCTION p408_pass(way text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO p408_run SELECT way, f,
    (SELECT coalesce(string_agg(x->>'r', ',' ORDER BY (x->>'r')::int), 'none') FROM pdb_cypher(q) x)
  FROM p408_form;
END $$;
SELECT p408_pass('defaults');
SET plexaridb.optimizer_predicate_pushdown = off;
SELECT p408_pass('no pushdown');
RESET plexaridb.optimizer_predicate_pushdown;
SET plexaridb.subq_meet_probe = off;
SET plexaridb.subq_degree_probe = off;
SELECT p408_pass('no probes');
RESET plexaridb.subq_meet_probe;
RESET plexaridb.subq_degree_probe;
SELECT public.test_store_build() IS NOT NULL AS p408_built;
SELECT p408_pass('built');
SELECT f.f, f.want, string_agg(DISTINCT r.r, ' / ') AS got, count(*) AS ways
FROM p408_form f JOIN p408_run r USING (f) GROUP BY f.f, f.want ORDER BY f.f COLLATE "C";
-- every way that differs from the hand count: none
SELECT r.way, r.f, r.r, f.want FROM p408_run r JOIN p408_form f USING (f) WHERE r.r <> f.want ORDER BY r.way COLLATE "C", r.f COLLATE "C";
DROP FUNCTION p408_pass(text);
DROP TABLE p408_form, p408_run;
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:P408 OR n:T408 DETACH DELETE n') r;

-- ==============================================================================
-- A subquery body is planned and run again for each outer row, in memory
-- that is given back after the row.  Nothing the statement keeps may point
-- into it.  Each statement below computes a plain answer; the memory checks
-- of an assertion-enabled server are what a mistake here trips.
-- ==============================================================================
SELECT count(*) AS made FROM pdb_cypher('UNWIND range(1, 6) AS i CREATE (a:SqLifeA {k: i})-[:SQLIFE_R]->(b:SqLifeB {k: i * 10})-[:SQLIFE_S]->(c:SqLifeC {k: i * 100})');

-- With the plan cache off the statement's plan is not kept, and its
-- variables are its own all the same: the body's planning, row after row,
-- does not disturb them.
SET plexaridb.cypher_plan_cache_size = 0;
SELECT * FROM pdb_cypher('MATCH (n:SqLifeA) WHERE exists { MATCH (n)-[:SQLIFE_R]->(m:SqLifeB) WITH m WHERE m.k > 10 RETURN true } WITH n, n.k AS nk ORDER BY nk RETURN nk, n.k AS again');
SELECT * FROM pdb_cypher('MATCH (n:SqLifeA) WITH n, count { MATCH (n)-[:SQLIFE_R]->(m:SqLifeB) WITH m, m.k AS q RETURN q } AS c ORDER BY n.k RETURN n.k AS k, c');
SELECT * FROM pdb_cypher('MATCH (n:SqLifeA) WITH n ORDER BY n.k RETURN n.k AS k, collect { MATCH (n)-[:SQLIFE_R]->(m:SqLifeB) WITH m, m.k AS q, 1 AS a, 2 AS b, 3 AS c2 RETURN q } AS qs, n.k + 1 AS k1');
SELECT * FROM pdb_cypher_profile('MATCH (n:SqLifeA) WHERE exists { MATCH (n)-[:SQLIFE_R]->(m:SqLifeB) WITH m WHERE m.k > 10 RETURN true } RETURN count(n) AS n') AS profiled LIMIT 0;
RESET plexaridb.cypher_plan_cache_size;

-- An operand that is the same for every row is worked out once for a
-- Filter's scan.  A body under that Filter works its own out afresh for each
-- outer row: the earlier row's went with that row's memory.
SELECT * FROM pdb_cypher('MATCH (n:SqLifeA) WITH n, n.k AS k WHERE toString(k) <> ''x'' WITH n ORDER BY n.k RETURN n.k AS k, collect { UNWIND [n.k, n.k + 1] AS x RETURN toString(x) + ($p + $q) } AS qs', '{"p": "-a-string-long-enough-to-be-kept-out-of-line-", "q": "and-its-second-half"}');
SELECT * FROM pdb_cypher('MATCH (n:SqLifeA) WITH n, n.k AS k WHERE toString(k) <> ''x'' WITH n ORDER BY n.k RETURN n.k AS k, count { UNWIND [n.k, n.k + 1] AS x WITH toString(x) + ($p + $q) AS s WHERE size(s) > 0 RETURN s } AS c, exists { UNWIND [n.k] AS x WITH toString(x) + ($p + $q) AS s RETURN s } AS e', '{"p": "-a-string-long-enough-to-be-kept-out-of-line-", "q": "and-its-second-half"}');

-- A multi-hop statement whose inlined SQL runs Cypher of its own, with room
-- for one kept plan: the inner statement's plan does not push out the outer
-- one's while the outer one runs.  Both ways of asking agree.
SET plexaridb.expand_plan_cache_size = 1;
SELECT * FROM pdb_cypher($Q$MATCH (a:SqLifeA)-[:SQLIFE_R]->(b:SqLifeB)-[:SQLIFE_S]->(c:SqLifeC) WHERE id(c) IN pdb_sql("SELECT (r->>'i')::bigint FROM plexaridb.pdb_cypher('MATCH (x:SqLifeA)-[:SQLIFE_R]->(y:SqLifeB)-[:SQLIFE_S]->(z:SqLifeC) WHERE z.k > 200 RETURN id(z) AS i') r") RETURN count(*) AS n$Q$);
SELECT * FROM pdb_cypher('MATCH (a:SqLifeA)-[:SQLIFE_R]->(b:SqLifeB)-[:SQLIFE_S]->(c:SqLifeC) WHERE c.k > 200 RETURN count(*) AS n');
RESET plexaridb.expand_plan_cache_size;
SELECT count(*) AS removed FROM pdb_cypher('MATCH (n) WHERE n:SqLifeA OR n:SqLifeB OR n:SqLifeC DETACH DELETE n RETURN 1');
