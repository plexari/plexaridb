-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher OPTIONAL MATCH Tests
-- Tests OPTIONAL MATCH for left-outer-join semantics
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: strip non-deterministic est-rows from EXPLAIN output
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- ==============================================================================
-- Setup: Create test graph
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Diana", "age": 28}'::jsonb);
SELECT pdb_create_node(10, 'Company', '{"name": "Acme"}'::jsonb);
SELECT pdb_create_node(11, 'Company', '{"name": "TechCo"}'::jsonb);

-- Alice knows Bob and Charlie; Diana knows nobody
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019}'::jsonb);
-- Alice and Bob work at Acme; Charlie and Diana have no job
SELECT pdb_create_edge(1, 10, 'WORKS_AT', '{"role": "engineer"}'::jsonb);
SELECT pdb_create_edge(2, 10, 'WORKS_AT', '{"role": "manager"}'::jsonb);

-- ==============================================================================
-- Test: OPTIONAL MATCH - all match
-- ==============================================================================
SELECT 'Test: OPTIONAL MATCH all match' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' OPTIONAL MATCH (n)-[:KNOWS]->(m) RETURN n.name AS person, m.name AS friend ORDER BY friend'
);

-- ==============================================================================
-- Test: OPTIONAL MATCH - some null (no friends)
-- ==============================================================================
SELECT 'Test: OPTIONAL MATCH no match returns null' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Diana'' OPTIONAL MATCH (n)-[:KNOWS]->(m) RETURN n.name AS person, m.name AS friend'
);

-- ==============================================================================
-- Test: OPTIONAL MATCH - mixed results
-- ==============================================================================
SELECT 'Test: OPTIONAL MATCH mixed' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) OPTIONAL MATCH (n)-[:WORKS_AT]->(c:Company) RETURN n.name AS person, c.name AS company ORDER BY person'
);

-- ==============================================================================
-- Test: Regular MATCH vs OPTIONAL MATCH difference
-- Count of results should differ
-- ==============================================================================
SELECT 'Test: Regular MATCH count' as test_description;
SELECT count(*) as cnt FROM pdb_cypher(
    'MATCH (n:Person)-[:WORKS_AT]->(c:Company) RETURN n.name, c.name'
);

SELECT 'Test: OPTIONAL MATCH count (should be >= regular)' as test_description;
SELECT count(*) as cnt FROM pdb_cypher(
    'MATCH (n:Person) OPTIONAL MATCH (n)-[:WORKS_AT]->(c:Company) RETURN n.name, c.name'
);

-- ==============================================================================
-- Test: OPTIONAL MATCH with WHERE on optional part
-- ==============================================================================
SELECT 'Test: OPTIONAL MATCH with WHERE' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' OPTIONAL MATCH (n)-[:KNOWS]->(m) WHERE m.age > 30 RETURN n.name AS person, m.name AS older_friend'
);

-- ==============================================================================
-- Test: Multiple OPTIONAL MATCH (chained)
-- ==============================================================================
SELECT 'Test: chained OPTIONAL MATCH' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' OPTIONAL MATCH (n)-[:KNOWS]->(m) OPTIONAL MATCH (n)-[:WORKS_AT]->(c) RETURN n.name AS person, m.name AS friend, c.name AS company ORDER BY friend'
);

-- ====================================================================
-- OPTIONAL MATCH property reference tracking
-- The planner prunes a node's properties when nothing above it reads them
-- (plan_references_var_above).  That check looks into the right child of
-- an Optional, a Cartesian product, a UNION and a CALL subquery, so a
-- property read there is fetched.
-- ====================================================================

-- Setup: Opt665 people and Opt665M movies
SELECT pdb_create_node(66501, 'Opt665', '{"name": "Alice", "city": "NYC", "dept": "Eng"}'::jsonb);
SELECT pdb_create_node(66502, 'Opt665', '{"name": "Bob", "city": "LA", "dept": "Sales"}'::jsonb);
SELECT pdb_create_node(66503, 'Opt665', '{"name": "Charlie", "city": "Chicago", "dept": "Eng"}'::jsonb);
SELECT pdb_create_node(66504, 'Opt665', '{"name": "Dave", "city": "NYC", "dept": "HR"}'::jsonb);
SELECT pdb_create_node(66505, 'Opt665M', '{"title": "Matrix", "year": 1999}'::jsonb);
SELECT pdb_create_node(66506, 'Opt665M', '{"title": "Inception", "year": 2010}'::jsonb);
SELECT pdb_create_edge(66501, 66502, 'O665_KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(66502, 66503, 'O665_KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(66503, 66504, 'O665_KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(66501, 66505, 'O665_WATCH', '{}'::jsonb);
SELECT pdb_create_edge(66502, 66506, 'O665_WATCH', '{}'::jsonb);

-- OPTIONAL MATCH with property access in RETURN
SELECT * FROM pdb_cypher('
    MATCH (a:Opt665)-[:O665_KNOWS]->(b:Opt665)
    OPTIONAL MATCH (b)-[:O665_WATCH]->(m:Opt665M)
    RETURN a.name, b.name, m.title ORDER BY a.name, b.name
');

-- Multi-hop + OPTIONAL MATCH referencing intermediate node
SELECT * FROM pdb_cypher('
    MATCH (a:Opt665)-[:O665_KNOWS]->(b:Opt665)-[:O665_KNOWS]->(c:Opt665)
    OPTIONAL MATCH (b)-[:O665_WATCH]->(m:Opt665M)
    RETURN a.name, b.name, c.name, m.title ORDER BY a.name
');

-- OPTIONAL MATCH preserves intermediate node properties
SELECT * FROM pdb_cypher('
    MATCH (a:Opt665)-[:O665_KNOWS]->(b:Opt665)
    OPTIONAL MATCH (b)-[:O665_WATCH]->(m:Opt665M)
    RETURN b.name, b.city, m.title ORDER BY b.name
');

-- No matching optional: returns null correctly
SELECT * FROM pdb_cypher('
    MATCH (d:Opt665 {name: "Dave"})
    OPTIONAL MATCH (d)-[:O665_WATCH]->(m:Opt665M)
    RETURN d.name, m.title
');

-- Multiple OPTIONAL MATCH clauses
SELECT * FROM pdb_cypher('
    MATCH (a:Opt665)
    OPTIONAL MATCH (a)-[:O665_WATCH]->(m:Opt665M)
    OPTIONAL MATCH (a)-[:O665_KNOWS]->(b:Opt665)
    RETURN a.name, m.title, b.name ORDER BY a.name
');

-- EXPLAIN: shows Optional node in plan
SELECT _test_explain('
    MATCH (a:Opt665)-[:O665_KNOWS]->(b:Opt665)
    OPTIONAL MATCH (b)-[:O665_WATCH]->(m:Opt665M)
    RETURN a.name, b.name, m.title
') LIKE '%Optional%' AS has_optional;

-- Cleanup: the Opt665 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 66501 AND 66506;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 66501 AND 66506;

-- ====================================================================
-- More OPTIONAL MATCH shapes, cases D.1-A to D.1-N
--
-- These are shapes that queries ported from Neo4j rely on.  The expected
-- output holds Cypher's answer for each, so a change that alters one
-- fails here.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('OPTX_KNOWS','OPTX_WORKS','OPTX_LIKES');
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 95000 AND 95020;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 95000 AND 95020;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
  (95001, 'OptP', ARRAY['OptP']::text[], '{"name":"alice","age":30}'::jsonb, 1),
  (95002, 'OptP', ARRAY['OptP']::text[], '{"name":"bob","age":25}'::jsonb, 1),
  (95003, 'OptP', ARRAY['OptP']::text[], '{"name":"carol","age":40}'::jsonb, 1),
  (95004, 'OptP', ARRAY['OptP']::text[], '{"name":"dave","age":50}'::jsonb, 1),
  (95010, 'OptC', ARRAY['OptC']::text[], '{"name":"acme"}'::jsonb, 1),
  (95020, 'OptM', ARRAY['OptM']::text[], '{"title":"matrix"}'::jsonb, 1);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id) VALUES
  (95100001, 95001, 95002, 'OPTX_KNOWS', '{"since":2020}'::jsonb, 1),
  (95100002, 95001, 95003, 'OPTX_KNOWS', '{"since":2021}'::jsonb, 1),
  (95100003, 95001, 95010, 'OPTX_WORKS', '{"role":"eng"}'::jsonb, 1),
  (95100004, 95002, 95010, 'OPTX_WORKS', '{"role":"mgr"}'::jsonb, 1),
  (95100005, 95001, 95020, 'OPTX_LIKES', '{}'::jsonb, 1);

-- D.1-A: standalone OPTIONAL MATCH as the very first clause.
-- Match-fail produces 1 row of all-nulls (Cypher semantics).
SELECT * FROM pdb_cypher(
  'OPTIONAL MATCH (n:OptDoesNotExist999) RETURN n.name AS x, 1 AS keepalive');  -- label-absent: a match that finds nothing

-- Match-success returns one row per match (no all-null padding).
SELECT count(*) AS rows
FROM pdb_cypher('OPTIONAL MATCH (n:OptP) RETURN n.name AS x');

-- D.1-B: OPTIONAL MATCH binds an edge variable; edge properties are
-- accessible in RETURN.  The bound edge stays NULL when the optional pattern
-- doesn't match.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[r:OPTX_KNOWS]->(b)
   RETURN a.name AS person, b.name AS friend, r.since AS since
   ORDER BY person, friend');

-- D.1-C: count(m) over an OPTIONAL — must be 0 for unmatched rows
-- (count of NULL is 0 in Cypher), n>0 for matched.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[:OPTX_KNOWS]->(b)
   RETURN a.name AS person, count(b) AS cnt
   ORDER BY person');

-- D.1-D: collect(m) over an OPTIONAL — empty list when no match,
-- NOT a list with a NULL inside it.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[:OPTX_KNOWS]->(b)
   RETURN a.name AS person, collect(b.name) AS friends
   ORDER BY person');

-- D.1-E: WITH between MATCH and OPTIONAL MATCH (filter before optional).
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) WITH a WHERE a.age >= 30
   OPTIONAL MATCH (a)-[:OPTX_KNOWS]->(b)
   RETURN a.name AS person, b.name AS friend
   ORDER BY person, friend');

-- D.1-F: coalesce() on the optional value.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[:OPTX_WORKS]->(c)
   RETURN a.name AS person,
          coalesce(c.name, ''(unemployed)'') AS company
   ORDER BY person');

-- D.1-G: WHERE on a bound edge variable from OPTIONAL.  The edge
-- predicate effectively becomes part of the optional pattern; rows
-- that don't satisfy it surface as all-NULL on the optional side.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[r:OPTX_KNOWS]->(b) WHERE r.since >= 2021
   RETURN a.name AS person, b.name AS friend
   ORDER BY person, friend');

-- D.1-H: OPTIONAL var-length traversal.  When no variable-length path
-- exists, the bound endpoint is NULL.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP {name: "dave"})
   OPTIONAL MATCH (a)-[:OPTX_KNOWS*1..3]->(b)
   RETURN a.name AS person, b.name AS reachable');

-- D.1-I: aggregation BEFORE the optional.  The optional consumes
-- the aggregate row and emits a single all-NULL row for the
-- non-matching pattern.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) WITH count(a) AS total
   OPTIONAL MATCH (x:NotARealLabelXyz999) RETURN total, x.name AS x_name');  -- label-absent: a match that finds nothing

-- D.1-J: WITH after OPTIONAL MATCH filters NULLs (acts like INNER
-- JOIN when WHERE rejects NULL on the optional side).
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[:OPTX_KNOWS]->(b)
   WITH a, b WHERE b IS NOT NULL
   RETURN a.name AS person, b.name AS friend
   ORDER BY person, friend');

-- D.1-K: multiple disconnected patterns inside one OPTIONAL clause.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP {name:"alice"})
   OPTIONAL MATCH (a)-[:OPTX_KNOWS]->(b), (a)-[:OPTX_WORKS]->(c)
   RETURN a.name AS person, b.name AS friend, c.name AS company
   ORDER BY friend, company');

-- D.1-L: two OPTIONAL MATCHes with WITH (and an aggregation) between them.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (a)-[:OPTX_KNOWS]->(b)
   WITH a, count(b) AS friend_count
   OPTIONAL MATCH (a)-[:OPTX_WORKS]->(c)
   RETURN a.name AS person, friend_count, c.name AS company
   ORDER BY person');

-- D.1-M: path variable bound by an OPTIONAL MATCH; length() on a NULL
-- path is NULL.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP {name: "dave"})
   OPTIONAL MATCH p = (a)-[:OPTX_KNOWS]->(b)
   RETURN a.name AS person, length(p) AS plen');

-- D.1-N: WHERE on the OPTIONAL clause that cross-references an
-- outer-bound variable.  plan_match builds the WHERE Filter first,
-- then wraps it with Optional, so the Filter is INSIDE
-- Optional.right_child.  A Filter OUTSIDE the Optional node would drop
-- the all-NULL fallback rows that Optional produces when no match is
-- found — incorrect Cypher semantics.
--
-- N.1 also exercises inline-prop pattern syntax with an outer-ref
-- value (`{age: a.age}`), which is rewritten at plan time into an
-- equivalent WHERE predicate (`b.age = a.age`) so the existing
-- per-row WHERE evaluator handles the cross-reference.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 95005, 'OptP', ARRAY['OptP']::text[], '{"name":"erin","age":30}'::jsonb, 1
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes WHERE node_id = 95005);

-- N.1: inline-prop with outer ref + OPTIONAL.  Returns
-- alice→[erin], bob→[], carol→[], dave→[], erin→[alice] — same
-- result as the WHERE form below, proving the inline-prop rewrite
-- works.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (b:OptP {age: a.age}) WHERE b <> a
   RETURN a.name AS me, collect(b.name) AS same_age
   ORDER BY me');

-- N.2: WHERE comparison on outer-bound var.  Returns alice→[erin],
-- bob→[], carol→[], dave→[], erin→[alice] — every row of `a` appears
-- (with [] for those without same-age partners), proving the
-- OPTIONAL fallback works for cross-referencing residual Filters.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) OPTIONAL MATCH (b:OptP) WHERE b.age = a.age AND b <> a
   RETURN a.name AS me, collect(b.name) AS same_age
   ORDER BY me');

-- N.3: plain MATCH (not OPTIONAL) with outer-ref inline-prop.
-- Same shape as N.1 minus the OPTIONAL — returns just the same-age
-- pairs (alice/erin).  Locks in that the inline-prop rewrite is
-- not OPTIONAL-specific.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP) MATCH (b:OptP {age: a.age}) WHERE b <> a
   RETURN a.name AS me, b.name AS partner
   ORDER BY me');

-- N.4: mixed pure + outer-ref inline-prop.  Confirms that the
-- pure portion stays in the JSONB containment fast path while the
-- non-pure portion peels into a WHERE.
SELECT * FROM pdb_cypher(
  'MATCH (a:OptP {name: "alice"})
   MATCH (b:OptP {age: a.age, name: "erin"})
   RETURN b.name AS partner');

-- N.5: edge inline-prop with outer-ref via the source node.
-- Same class as N.1 but for relationship patterns:
--   -[r:TYPE {prop: a.kind}]->
-- The relationship's inline map is evaluated per row, not once against an
-- empty row when the SQL is built: there an outer reference such as
-- `a.kind` would be NULL and drop every edge.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type,
                       properties, graph_id) VALUES
  (95100101, 95001, 95002, 'OPTX_KNOWS', '{"sentiment":30}'::jsonb, 1),
  (95100102, 95001, 95003, 'OPTX_KNOWS', '{"sentiment":40}'::jsonb, 1)
ON CONFLICT DO NOTHING;

-- alice's age=30; alice→bob has sentiment=30 (matches a.age).
-- alice→carol has sentiment=40 (no match).
-- Other alice edges from the setup above (95100001..95100005) have `since` not
-- `sentiment`, so they all fail the inline-prop existence test.
-- Expect 1 row: alice→bob.
SELECT cy ->> 'person' AS person, cy ->> 'friend' AS friend
FROM pdb_cypher(
  'MATCH (a:OptP)-[r:OPTX_KNOWS {sentiment: a.age}]->(b:OptP)
   RETURN a.name AS person, b.name AS friend
   ORDER BY person, friend') AS cy;

-- Cleanup for cases D.1-A to D.1-N
DELETE FROM pdb_edges WHERE edge_type IN ('OPTX_KNOWS','OPTX_WORKS','OPTX_LIKES');
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 95000 AND 95020;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 95000 AND 95020;

-- ====================================================================
-- An OPTIONAL MATCH extends the rows of the clauses before it.
-- When they produce none, it produces none; only an OPTIONAL MATCH with
-- no clause before it starts from one empty row (D.1-A).  W266P,
-- W266None, W266C and the 9266xxx ids are this section's.
-- ====================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W266C';
DELETE FROM pdb_nodes WHERE node_type IN ('W266P', 'W266Post');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9266001, 'W266P', ARRAY['W266P'], '{"n": 1}'),
  (9266002, 'W266P', ARRAY['W266P'], '{"n": 2}'),
  (9266011, 'W266Post', ARRAY['W266Post'], '{"t": "a"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (9266101, 9266011, 9266001, 'W266C', '{}');
-- a MATCH that finds nothing: no rows, with or without an aggregate
-- grouping on its variable
SELECT count(*) AS w266_after_empty_match
  FROM pdb_cypher('MATCH (f:W266None) OPTIONAL MATCH (f)<-[:W266C]-(p) RETURN f, p');  -- label-absent: a match that finds nothing
SELECT count(*) AS w266_after_empty_match_grouped
  FROM pdb_cypher('MATCH (f:W266None) OPTIONAL MATCH (f)<-[:W266C]-(p) WITH f, collect(p) AS ps RETURN f.n AS n, ps');  -- label-absent: a match that finds nothing
-- an aggregate with no grouping key still answers its one row
SELECT * FROM pdb_cypher('MATCH (f:W266None) OPTIONAL MATCH (f)<-[:W266C]-(p) RETURN count(p) AS n');  -- label-absent: a match that finds nothing
-- a WITH that filters every row out, and an UNWIND of nothing
SELECT count(*) AS w266_after_empty_with
  FROM pdb_cypher('MATCH (f:W266P) WITH f WHERE f.n > 100 OPTIONAL MATCH (f)<-[:W266C]-(p) RETURN f, p');
SELECT count(*) AS w266_after_empty_unwind
  FROM pdb_cypher('UNWIND [] AS x OPTIONAL MATCH (f:W266P) RETURN x, f');
-- with no clause before it: one all-null row, and a second OPTIONAL
-- MATCH extends that row
SELECT * FROM pdb_cypher('OPTIONAL MATCH (f:W266None) RETURN f');  -- label-absent: a match that finds nothing
SELECT * FROM pdb_cypher('OPTIONAL MATCH (f:W266None) OPTIONAL MATCH (f)<-[:W266C]-(p) RETURN f, p');  -- label-absent: a match that finds nothing
-- rows before it: each kept, matched or null-extended
SELECT * FROM pdb_cypher('MATCH (f:W266P) OPTIONAL MATCH (f)<-[:W266C]-(p) RETURN f.n AS n, p.t AS t ORDER BY n');
SELECT * FROM pdb_cypher('WITH 1 AS x OPTIONAL MATCH (f:W266None) RETURN x, f');  -- label-absent: a match that finds nothing
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x OPTIONAL MATCH (f:W266None) RETURN x, f ORDER BY x');  -- label-absent: a match that finds nothing
-- in a subquery that imports nothing: first in its body, it starts from
-- one empty row of its own, not the outer row; after an importing WITH
-- over no rows, none
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS i CALL { OPTIONAL MATCH (n:W266None) RETURN n } RETURN i, n ORDER BY i');  -- label-absent: a match that finds nothing
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS i CALL { OPTIONAL MATCH (n:W266P) RETURN n.n AS z } RETURN i, z ORDER BY i, z');
SELECT count(*) AS w266_empty_import
  FROM pdb_cypher('MATCH (a:W266None) CALL { WITH a OPTIONAL MATCH (a)-->(x) RETURN x } RETURN a, x');  -- label-absent: a match that finds nothing
DELETE FROM pdb_edges WHERE edge_type = 'W266C';
DELETE FROM pdb_nodes WHERE node_type IN ('W266P', 'W266Post');

-- ==============================================================================
-- A WHERE after an OPTIONAL MATCH filters its rows, nulls included
-- ==============================================================================
-- A predicate from a clause after an OPTIONAL MATCH (a later MATCH's WHERE,
-- a WITH's WHERE) filters the rows the OPTIONAL MATCH answers: one whose
-- optional variable is null fails it.  Placed in the optional pattern it
-- would only choose which optional binds occur, and the null row would
-- pass.  A pattern over the null variable is not null but false (it
-- matches nothing, as in Neo4j), so NOT of it keeps the null row.  The
-- OPTIONAL MATCH's own WHERE does choose the binds.  A chain
-- 1 -> 2 -> ... -> 6 by n (r.w the source's n): person 6 has no outgoing
-- relationship.  Each shape with pushdown on and off, against its answer.
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:V303P {n: i})') IS NOT NULL AS v303_people;
SELECT pdb_cypher('MATCH (a:V303P), (b:V303P) WHERE b.n = a.n + 1 CREATE (a)-[:V303R {w: a.n}]->(b)') IS NOT NULL AS v303_chain;
CREATE FUNCTION pg_temp.v303_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-') FROM pdb_cypher(q) r $$;
CREATE TEMP TABLE v303_case (n int, shape text, q text, want text);
INSERT INTO v303_case VALUES
 (1, 'node, none match', $c$MATCH (x:V303P {n: 6}) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n = 2 RETURN x.n AS x, a.n AS a$c$, '-'),
 (2, 'node, other value', $c$MATCH (x:V303P {n: 1}) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n = 3 RETURN x.n AS x, a.n AS a$c$, '-'),
 (3, 'node, matching', $c$MATCH (x:V303P {n: 1}) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n = 2 RETURN x.n AS x, a.n AS a$c$, '{"a": 2, "x": 1}'),
 (4, 'relationship', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[r:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE r.w = 1 RETURN x.n AS x, a.n AS a$c$, '{"a": 2, "x": 1}'),
 (5, 'IN list', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n IN [2, 4] RETURN x.n AS x, a.n AS a$c$, '{"a": 2, "x": 1} {"a": 4, "x": 3}'),
 (6, 'label', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a:V303P RETURN x.n AS x, a.n AS a$c$,
     '{"a": 2, "x": 1} {"a": 3, "x": 2} {"a": 4, "x": 3} {"a": 5, "x": 4} {"a": 6, "x": 5}'),
 (7, 'OR', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n = 2 OR a.n = 5 RETURN x.n AS x, a.n AS a$c$, '{"a": 2, "x": 1} {"a": 5, "x": 4}'),
 (8, 'path', $c$MATCH (x:V303P) OPTIONAL MATCH p = (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE length(p) = 1 RETURN x.n AS x, a.n AS a$c$,
     '{"a": 2, "x": 1} {"a": 3, "x": 2} {"a": 4, "x": 3} {"a": 5, "x": 4} {"a": 6, "x": 5}'),
 (9, 'variable length', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R*1..2]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n = 6 RETURN x.n AS x, a.n AS a$c$, '{"a": 6, "x": 4} {"a": 6, "x": 5}'),
 (10, 'WITH WHERE', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) WITH x, a WHERE a.n = 2 RETURN x.n AS x, a.n AS a$c$, '{"a": 2, "x": 1}'),
 (11, 'IS NULL', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE a.n IS NULL RETURN x.n AS x, a.n AS a$c$, '{"a": null, "x": 6}'),
 (12, 'anti-join', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE NOT (a)-[:V303R]->() RETURN x.n AS x, a.n AS a$c$, '{"a": 6, "x": 5} {"a": null, "x": 6}'),
 (13, 'id', $c$MATCH (x:V303P {n: 6}) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) MATCH (b:V303P {n: 1}) WHERE id(a) >= 0 RETURN x.n AS x, a.n AS a$c$, '-'),
 (14, 'own WHERE', $c$MATCH (x:V303P) OPTIONAL MATCH (x)-[:V303R]->(a:V303P) WHERE a.n = 2 RETURN x.n AS x, a.n AS a$c$,
     '{"a": 2, "x": 1} {"a": null, "x": 2} {"a": null, "x": 3} {"a": null, "x": 4} {"a": null, "x": 5} {"a": null, "x": 6}');
CREATE TEMP TABLE v303_run (n int, shape text, rows_on text, rows_off text, want text);
INSERT INTO v303_run SELECT n, shape, pg_temp.v303_rows(q), NULL, want FROM v303_case;
SET plexaridb.optimizer_predicate_pushdown = off;
UPDATE v303_run r SET rows_off = pg_temp.v303_rows(c.q) FROM v303_case c WHERE c.n = r.n;
RESET plexaridb.optimizer_predicate_pushdown;
SELECT n, shape, rows_on = want AS v303_answers, rows_off = want AS v303_off_answers, rows_on
FROM v303_run ORDER BY n;
DROP TABLE v303_case, v303_run;
SELECT pdb_cypher('MATCH (n:V303P) DETACH DELETE n') IS NOT NULL AS v303_cleanup;

-- An OPTIONAL MATCH whose WHERE is known false binds nothing: every input
-- row goes on with the optional variables null, and a standalone one gives
-- one null row -- never no row.  Each answer beside the one it must give,
-- with the predicate simplification on and off.
SELECT count(*) AS v405_seeded FROM pdb_cypher('CREATE (:V405P {id: 1})-[:V405R {w: 1}]->(:V405Q {k: 1}), (:V405P {id: 2})');
CREATE FUNCTION pg_temp.v405_rows(q text, params jsonb DEFAULT NULL) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-') FROM pdb_cypher(q, params) r $$;
CREATE TEMP TABLE v405_case (n int, shape text, q text, params jsonb, want text);
INSERT INTO v405_case VALUES
 (1, 'WHERE 1 = 0', $c$MATCH (a:V405P) OPTIONAL MATCH (a)-->(b) WHERE 1 = 0 RETURN a.id AS a, b$c$, NULL, '{"a": 1, "b": null} {"a": 2, "b": null}'),
 (2, 'standalone WHERE false', $c$OPTIONAL MATCH (n:V405P) WHERE false RETURN n$c$, NULL, '{"n": null}'),
 (3, 'AND false', $c$MATCH (a:V405P) OPTIONAL MATCH (a)-->(b) WHERE b.k = 1 AND false RETURN a.id AS a, b.k AS k$c$, NULL, '{"a": 1, "k": null} {"a": 2, "k": null}'),
 (4, 'a parameter known false', $c$MATCH (a:V405P) OPTIONAL MATCH (a)-->(b) WHERE $f RETURN a.id AS a, b.k AS k$c$, '{"f": false}', '{"a": 1, "k": null} {"a": 2, "k": null}'),
 (5, 'after a WITH', $c$MATCH (a:V405P) WITH a OPTIONAL MATCH (a)-[r]->(b) WHERE 1 = 2 RETURN a.id AS a, r, b$c$, NULL, '{"a": 1, "b": null, "r": null} {"a": 2, "b": null, "r": null}'),
 (6, 'contradictory equalities', $c$MATCH (a:V405P) OPTIONAL MATCH (a)-->(b) WHERE b.k = 1 AND b.k = 2 RETURN a.id AS a, b.k AS k$c$, NULL, '{"a": 1, "k": null} {"a": 2, "k": null}'),
 (7, 'counted', $c$MATCH (a:V405P) OPTIONAL MATCH (a)-->(b) WHERE false RETURN count(a) AS na, count(b) AS nb$c$, NULL, '{"na": 2, "nb": 0}'),
 (8, 'a later MATCH reads the input', $c$MATCH (a:V405P {id: 1}) OPTIONAL MATCH (a)-->(b) WHERE false MATCH (a)-->(c) RETURN a.id AS a, b, c.k AS k$c$, NULL, '{"a": 1, "b": null, "k": 1}'),
 (9, 'WHERE true still binds', $c$MATCH (a:V405P) OPTIONAL MATCH (a)-->(b) WHERE true RETURN a.id AS a, b.k AS k$c$, NULL, '{"a": 1, "k": 1} {"a": 2, "k": null}');
CREATE TEMP TABLE v405_run (n int, shape text, rows_on text, rows_off text, want text);
INSERT INTO v405_run SELECT n, shape, pg_temp.v405_rows(q, params), NULL, want FROM v405_case;
SET plexaridb.opt_predicate_simplification = off;
UPDATE v405_run r SET rows_off = pg_temp.v405_rows(c.q, c.params) FROM v405_case c WHERE c.n = r.n;
RESET plexaridb.opt_predicate_simplification;
SELECT n, shape, rows_on = want AS v405_answers, rows_off = want AS v405_off_answers, rows_on
FROM v405_run ORDER BY n;
DROP TABLE v405_case, v405_run;
-- A write before it runs, and its rows null-fill.
SELECT * FROM pdb_cypher('CREATE (c:V405P {id: 3}) WITH c OPTIONAL MATCH (c)-->(b) WHERE false RETURN c.id AS c, b');
SELECT pdb_cypher('MATCH (n) WHERE n:V405P OR n:V405Q DETACH DELETE n') IS NOT NULL AS v405_cleanup;

-- An OPTIONAL MATCH's WHERE decides which optional binds occur, also when
-- it reads only the input variable: an input row that fails it goes on
-- once with the optional variables null, never drops out.  The pattern's
-- plan ends at the input it shares with the Optional, so a predicate
-- placed there would drop input rows.  Each answer beside the one it must
-- give, with predicate pushdown on and off, and beside the same question
-- asked as a pattern comprehension, which shares nothing.
SELECT count(*) AS v651_seeded FROM pdb_cypher('CREATE (:V651A {id: 1, y: 1})-[:V651R]->(:V651B {x: 1}), (:V651A {id: 2, y: 2})-[:V651R]->(:V651B {x: 1}), (:V651A {id: 3, y: 2})-[:V651R]->(:V651B {x: 5})');
CREATE TEMP TABLE v651_case (n int, shape text, q text, equiv text, want text);
INSERT INTO v651_case VALUES
 (1, 'input only', $c$MATCH (a:V651A) OPTIONAL MATCH (a)-->(b) WHERE a.y = 2 RETURN a.id AS a, b.x AS bx$c$,
  $c$MATCH (a:V651A) WITH a, [(a)-->(b) WHERE a.y = 2 | b.x] AS xs UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx RETURN a.id AS a, bx$c$,
  '{"a": 1, "bx": null} {"a": 2, "bx": 1} {"a": 3, "bx": 5}'),
 (2, 'input and optional', $c$MATCH (a:V651A) OPTIONAL MATCH (a)-->(b) WHERE b.x = 1 AND a.y = 2 RETURN a.id AS a, b.x AS bx$c$,
  $c$MATCH (a:V651A) WITH a, [(a)-->(b) WHERE b.x = 1 AND a.y = 2 | b.x] AS xs UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx RETURN a.id AS a, bx$c$,
  '{"a": 1, "bx": null} {"a": 2, "bx": 1} {"a": 3, "bx": null}'),
 (3, 'optional only', $c$MATCH (a:V651A) OPTIONAL MATCH (a)-->(b) WHERE b.x = 1 RETURN a.id AS a, b.x AS bx$c$,
  $c$MATCH (a:V651A) WITH a, [(a)-->(b) WHERE b.x = 1 | b.x] AS xs UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx RETURN a.id AS a, bx$c$,
  '{"a": 1, "bx": 1} {"a": 2, "bx": 1} {"a": 3, "bx": null}'),
 (4, 'two OPTIONAL MATCHes', $c$MATCH (a:V651A) OPTIONAL MATCH (a)-->(b) WHERE a.y = 2 OPTIONAL MATCH (a)-->(c) WHERE c.x = 5 AND a.y = 2 RETURN a.id AS a, b.x AS bx, c.x AS cx$c$,
  $c$MATCH (a:V651A) WITH a, [(a)-->(b) WHERE a.y = 2 | b.x] AS xs, [(a)-->(c) WHERE c.x = 5 AND a.y = 2 | c.x] AS ys UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx UNWIND CASE WHEN size(ys) = 0 THEN [null] ELSE ys END AS cx RETURN a.id AS a, bx, cx$c$,
  '{"a": 1, "bx": null, "cx": null} {"a": 2, "bx": 1, "cx": null} {"a": 3, "bx": 5, "cx": 5}'),
 (5, 'second OPTIONAL MATCH reads the first input', $c$MATCH (a:V651A) OPTIONAL MATCH (a)-->(b) OPTIONAL MATCH (a)-->(c) WHERE a.y = 1 RETURN a.id AS a, b.x AS bx, c.x AS cx$c$,
  $c$MATCH (a:V651A) WITH a, [(a)-->(b) | b.x] AS xs, [(a)-->(c) WHERE a.y = 1 | c.x] AS ys UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx UNWIND CASE WHEN size(ys) = 0 THEN [null] ELSE ys END AS cx RETURN a.id AS a, bx, cx$c$,
  '{"a": 1, "bx": 1, "cx": 1} {"a": 2, "bx": 1, "cx": null} {"a": 3, "bx": 5, "cx": null}'),
 (6, 'after a WITH', $c$MATCH (a:V651A) WITH a OPTIONAL MATCH (a)-->(b) WHERE a.y = 2 RETURN a.id AS a, b.x AS bx$c$,
  $c$MATCH (a:V651A) WITH a, [(a)-->(b) WHERE a.y = 2 | b.x] AS xs UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx RETURN a.id AS a, bx$c$,
  '{"a": 1, "bx": null} {"a": 2, "bx": 1} {"a": 3, "bx": 5}'),
 (7, 'a variable of an earlier hop', $c$MATCH (a:V651A)-->(z) OPTIONAL MATCH (a)-->(b) WHERE z.x = 5 RETURN a.id AS a, b.x AS bx$c$,
  $c$MATCH (a:V651A)-->(z) WITH a, [(a)-->(b) WHERE z.x = 5 | b.x] AS xs UNWIND CASE WHEN size(xs) = 0 THEN [null] ELSE xs END AS bx RETURN a.id AS a, bx$c$,
  '{"a": 1, "bx": null} {"a": 2, "bx": null} {"a": 3, "bx": 5}');
CREATE TEMP TABLE v651_run (n int, shape text, rows_on text, rows_off text, rows_equiv text, want text);
INSERT INTO v651_run SELECT n, shape, pg_temp.v405_rows(q), NULL, pg_temp.v405_rows(equiv), want FROM v651_case;
SET plexaridb.optimizer_predicate_pushdown = off;
UPDATE v651_run r SET rows_off = pg_temp.v405_rows(c.q) FROM v651_case c WHERE c.n = r.n;
RESET plexaridb.optimizer_predicate_pushdown;
SELECT n, shape, rows_on = want AS v651_answers, rows_off = want AS v651_off_answers,
       rows_equiv = want AS v651_equiv_answers, rows_on
FROM v651_run ORDER BY n;
DROP TABLE v651_case, v651_run;
SELECT pdb_cypher('MATCH (n) WHERE n:V651A OR n:V651B DETACH DELETE n') IS NOT NULL AS v651_cleanup;

-- The input an OPTIONAL MATCH shares with its pattern is planned once and
-- read by both; each planning pass visits it once.  Here only the pattern
-- reads the input's property (b.k < a.k), the rest of the statement only
-- its id, so pruning the input's properties for the Optional's own side
-- would starve the pattern.  The rows against the same question asked in
-- plain SQL, at the defaults and with each pruning pass off; through an
-- identity WITH (the shared input is then a projection the dead-variable
-- pass removes for both readers) and with a second OPTIONAL MATCH.
SELECT count(*) AS v632_seeded FROM pdb_cypher('CREATE (:V632S {id: 1, k: 5})-[:V632R]->(:V632T {k: 3}), (:V632S {id: 2, k: 1})-[:V632R]->(:V632T {k: 3}), (:V632S {id: 3, k: 9})');
CREATE FUNCTION pg_temp.v632_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg((r->>'ia') || ':' || coalesce(r->>'bk', '-'), ' ' ORDER BY (r->>'ia')::bigint, r->>'bk'), '-') FROM pdb_cypher(q) r $$;
CREATE TEMP TABLE v632_want AS
SELECT coalesce(string_agg(a.node_id || ':' || coalesce(b.properties->>'k', '-'), ' ' ORDER BY a.node_id, b.properties->>'k'), '-') AS want
FROM pdb_nodes a
LEFT JOIN (pdb_edges e JOIN pdb_nodes b ON b.node_id = e.to_node)
       ON e.from_node = a.node_id AND (b.properties->>'k')::int < (a.properties->>'k')::int
WHERE 'V632S' = ANY (a.node_labels);
CREATE TEMP TABLE v632_case (n int, shape text, q text);
INSERT INTO v632_case VALUES
 (1, 'pattern reads the input', $c$MATCH (a:V632S) OPTIONAL MATCH (a)-->(b) WHERE b.k < a.k RETURN id(a) AS ia, b.k AS bk$c$),
 (2, 'through an identity WITH', $c$MATCH (a:V632S) WITH a OPTIONAL MATCH (a)-->(b) WHERE b.k < a.k RETURN id(a) AS ia, b.k AS bk$c$),
 (3, 'a second OPTIONAL MATCH reads it', $c$MATCH (a:V632S) OPTIONAL MATCH (a)-->(c) OPTIONAL MATCH (a)-->(b) WHERE b.k < a.k RETURN id(a) AS ia, b.k AS bk$c$);
CREATE TEMP TABLE v632_run (n int, shape text, setting text, got text);
INSERT INTO v632_run SELECT n, shape, 'defaults', pg_temp.v632_rows(q) FROM v632_case;
SET plexaridb.optimizer_column_pruning = off;
INSERT INTO v632_run SELECT n, shape, 'column pruning off', pg_temp.v632_rows(q) FROM v632_case;
RESET plexaridb.optimizer_column_pruning;
SET plexaridb.optimizer_skip_dst_props = off;
INSERT INTO v632_run SELECT n, shape, 'skip_dst_props off', pg_temp.v632_rows(q) FROM v632_case;
RESET plexaridb.optimizer_skip_dst_props;
SET plexaridb.opt_dead_variable_elim = off;
INSERT INTO v632_run SELECT n, shape, 'dead variables off', pg_temp.v632_rows(q) FROM v632_case;
RESET plexaridb.opt_dead_variable_elim;
SELECT n, shape, setting, got = (SELECT want FROM v632_want) AS v632_matches_sql
FROM v632_run ORDER BY n, setting;
-- The answer compared holds a row whose pattern bound and one whose did not.
SELECT want LIKE '%:3%' AS v632_some_bound, want LIKE '%:-%' AS v632_some_null FROM v632_want;
DROP TABLE v632_want, v632_case, v632_run;
SELECT pdb_cypher('MATCH (n) WHERE n:V632S OR n:V632T DETACH DELETE n') IS NOT NULL AS v632_cleanup;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_optional tests completed' as status;
