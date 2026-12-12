-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: UNION/UNION ALL correctness, variable-length (VL) path endpoint
-- filters, and a statement reading its own writes.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- Section 1: UNION ALL column ordering
-- ============================================================================

-- Columns must follow first-branch order
SELECT * FROM pdb_cypher('RETURN 1 AS a, 2 AS b, 3 AS c UNION ALL RETURN 4 AS a, 5 AS b, 6 AS c');

-- Three-way UNION ALL preserves order
SELECT * FROM pdb_cypher('RETURN 1 AS x, 10 AS y UNION ALL RETURN 2 AS x, 20 AS y UNION ALL RETURN 3 AS x, 30 AS y');

-- UNION ALL + OPTIONAL MATCH
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:UTest {name: "Alice"})-[:KNOWS]->(b:UTest {name: "Bob"})');
SELECT pdb_cypher('CREATE (c:UTest {name: "Charlie"})');

SELECT * FROM pdb_cypher('
  MATCH (n:UTest) OPTIONAL MATCH (n)-[:KNOWS]->(f) RETURN n.name AS person, f.name AS friend ORDER BY person
  UNION ALL
  RETURN "nobody" AS person, null AS friend
');

-- UNION ALL with UNWIND
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x RETURN x UNION ALL UNWIND [3, 4] AS x RETURN x');

-- UNION DISTINCT deduplicates
SELECT * FROM pdb_cypher('RETURN 1 AS x UNION RETURN 1 AS x UNION RETURN 2 AS x');

-- ============================================================================
-- Section 2: Variable-length path endpoint property filter
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('
  CREATE (a:Person {name: "Alice"})-[:KNOWS]->(b:Person {name: "Bob"})-[:KNOWS]->(c:Person {name: "Charlie"})
');

-- Filter on endpoint: should return ONLY Charlie (not Alice or Bob)
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[*1..2]-(b:Person {name: "Charlie"})
  RETURN DISTINCT b.name AS endpoint
');

-- Reverse direction: filter on start endpoint
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Charlie"})-[*1..2]-(b:Person {name: "Alice"})
  RETURN DISTINCT b.name AS endpoint
');

-- VL path with no inline props (should still work, returning all reachable).
-- Alice is NOT among the results: variable-length patterns carry TRAIL
-- semantics (a relationship cannot repeat within one path), so there is
-- no Alice->Bob->Alice path and Alice is not reachable from herself in
-- 1..2 hops.  Bob and Charlie are.
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[*1..2]-(b:Person)
  RETURN DISTINCT b.name AS reachable ORDER BY reachable
');

-- VL path with non-matching inline props (should return empty)
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[*1..2]-(b:Person {name: "Nonexistent"})
  RETURN DISTINCT b.name AS endpoint
');

-- ============================================================================
-- Section 3: CREATE...WITH...MATCH reads its own writes
-- ============================================================================

-- Basic read-your-own-writes: CREATE then immediately MATCH the created node
SELECT * FROM pdb_cypher('
  CREATE (x:Temp259 {val: 99999})
  WITH x
  MATCH (found:Temp259 {val: 99999})
  RETURN found.val AS found_val
');

-- The SAME pattern against a NON-EMPTY pdb_nodes.  This is the case that
-- actually exercises the hazard: CREATE...WITH...MATCH plans as a
-- Cartesian product, and a planner that reorders its children purely
-- by estimated cardinality breaks it.  On an empty table the scan estimates
-- high and no swap happens, so the create runs first anyway; once rows
-- exist the scan estimates low, would be hoisted ahead of the CreateNode,
-- and the MATCH would run before the row it must find exists.  Asserting
-- only the empty-table form above would be a false pass.
SELECT 'Section 3b: read-your-own-writes with a non-empty table' AS test;
SELECT * FROM pdb_cypher('CREATE (filler:Temp259C {name: "filler"}) RETURN filler.name AS n');
SELECT * FROM pdb_cypher('
  CREATE (x:Temp259D {val: 88888})
  WITH x
  MATCH (found:Temp259D {val: 88888})
  RETURN found.val AS found_val
');

-- A write on EITHER side of the product blocks the reorder, not just
-- CREATE: SET is the same hazard.
SELECT 'Section 3c: SET then MATCH in one statement, non-empty table' AS test;
SELECT * FROM pdb_cypher('
  MATCH (d:Temp259D)
  SET d.val = 77777
  WITH d
  MATCH (found:Temp259D {val: 77777})
  RETURN found.val AS found_val
');

-- DELETE is a write too: the guard covers the whole mutation set, not
-- just CREATE and SET.  (A writing CALL — apoc.create.* — is also kept
-- from being reordered, and its rows are visible to a later clause of
-- the same statement; Section 3f below asserts that visibility.)
SELECT 'Section 3d: DELETE then MATCH in one statement' AS test;
SELECT * FROM pdb_cypher('CREATE (a:Temp259E {val: 1}), (b:Temp259E {val: 2}) RETURN a.val AS a');
SELECT * FROM pdb_cypher('
  MATCH (d:Temp259E {val: 1})
  DELETE d
  WITH count(*) AS deleted
  MATCH (remaining:Temp259E)
  RETURN remaining.val AS remaining_val
');

-- The assertions above do not DISCRIMINATE on their own.  Write nodes
-- carry no fabricated estimate, so the small fixtures here never make
-- the scan look cheaper than the create; no swap is attempted and they
-- pass with or without the guard.  This case gives the test its power:
-- the write side is driven by a multi-row MATCH so its estimate
-- genuinely exceeds the selective scan's, which is exactly when the
-- reorder would fire.  Without the guard it returns 0 — the scan
-- runs before the rows it must find exist — while the cases above
-- still pass.
SELECT 'Section 3e: reorder-eligible shape (write side estimated larger)' AS test;
SELECT * FROM pdb_cypher('
  UNWIND range(1, 20) AS i
  CREATE (b:Temp259F {seed: i})
  RETURN count(*) AS seeded
');
SELECT * FROM pdb_cypher('
  MATCH (b:Temp259F)
  CREATE (x:Temp259G {val: 7})
  WITH x
  MATCH (f:Temp259G {val: 7})
  RETURN count(f) > 0 AS found_created_rows
');

-- A writing procedure's rows must be visible to a later clause of the
-- SAME statement, exactly as CREATE's are.  The procedure body writes
-- inside its own command, so its rows carry that command's cid; the
-- downstream scans run SPI read-only and reuse the caller's snapshot,
-- so without advancing that snapshot's command id the MATCH finds
-- nothing while the write has in fact landed.
--
-- Asserted against BOTH an empty and a non-empty label, because the
-- reordering hazard of Sections 3b and 3e depends on the table's size,
-- and one state alone could pass by accident.
-- Each case asserts the row is BOTH written and seen, so a regression
-- that returns rows without writing (or writes without returning)
-- cannot pass.
SELECT 'Section 3f: writing CALL then MATCH, empty label' AS test;
SELECT * FROM pdb_cypher('
  CALL apoc.create.node(["Temp259H"], {val: 5551})
  YIELD node
  WITH node
  MATCH (f:Temp259H {val: 5551})
  RETURN f.val AS found_val
');
SELECT count(*) AS written_h FROM pdb_nodes WHERE node_labels && ARRAY['Temp259H'];

-- Same shape, now that the label is non-empty: both rows must come back.
SELECT 'Section 3f: writing CALL then MATCH, non-empty label' AS test;
SELECT * FROM pdb_cypher('
  CALL apoc.create.node(["Temp259H"], {val: 5552})
  YIELD node
  WITH node
  MATCH (f:Temp259H)
  RETURN f.val AS found_val ORDER BY found_val
');

-- The per-input-row CALL path (a driving UNWIND) is a second, separate
-- call site in exec_call; assert it too rather than assuming the
-- no-child-rows path covers it.
SELECT 'Section 3f: writing CALL driven by UNWIND' AS test;
SELECT * FROM pdb_cypher('
  UNWIND [6661, 6662] AS v
  CALL apoc.create.node(["Temp259I"], {val: v})
  YIELD node
  WITH node
  MATCH (f:Temp259I)
  RETURN count(f) AS seen
');

-- A read-only CALL must still work: the step that makes a procedure's
-- writes visible runs for every procedure, so this pins that
-- non-writing procedures still answer.
SELECT 'Section 3f: read-only CALL still works' AS test;
SELECT * FROM pdb_cypher('CALL db.labels() YIELD label RETURN count(label) > 0 AS has_labels');

-- scoped cleanup for the non-empty cases
SELECT * FROM pdb_cypher('MATCH (n:Temp259H) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Temp259I) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Temp259C) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Temp259D) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Temp259E) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Temp259F) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:Temp259G) DETACH DELETE n RETURN count(*) AS deleted');

-- CREATE then MATCH the created edge in a SEPARATE statement.  (The
-- combined CREATE+WITH+MATCH form is covered above, in both the empty
-- and non-empty cases.)  The scoped cleanup first removes any Temp259B
-- rows, so the MATCH below finds only the edge this CREATE wrote.
SET client_min_messages = warning;
DO $$ BEGIN PERFORM pdb_cypher('MATCH (n:Temp259B) DETACH DELETE n'); END $$;
RESET client_min_messages;
SELECT * FROM pdb_cypher('CREATE (a:Temp259B {name: "A"})-[:LINKED]->(b:Temp259B {name: "B"}) RETURN a.name AS aname');
SELECT * FROM pdb_cypher('MATCH (a:Temp259B {name: "A"})-[:LINKED]->(target) RETURN target.name AS target_name');

-- ============================================================================
-- Section 4: NULL handling in UNION DISTINCT
-- ============================================================================

-- NULL in UNION DISTINCT: should deduplicate nulls
SELECT * FROM pdb_cypher('RETURN null AS x UNION RETURN null AS x UNION RETURN 1 AS x');

-- NULL in UNION ALL: should keep all nulls
SELECT * FROM pdb_cypher('RETURN null AS x UNION ALL RETURN null AS x UNION ALL RETURN 1 AS x');

-- ============================================================================
-- Section 5: Undirected VL path symmetry
-- ============================================================================

-- Swapping endpoints in undirected VL should give same result count
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[*1..2]-(b:Person {name: "Charlie"})
  RETURN count(*) AS cnt
');

SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Charlie"})-[*1..2]-(b:Person {name: "Alice"})
  RETURN count(*) AS cnt
');

-- ============================================================================
-- Section 6: Cross-branch dedup with different bound-var layouts
--
-- When branches bind different variables (`a` in branch 1 vs `b` in
-- branch 2) but produce the same projected row, UNION (DISTINCT) must
-- still dedupe.  The hash key uses only the projected output cols,
-- not bound-var slots (which differ per branch and would otherwise
-- defeat dedup).
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'UTEST_E';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 555580001 AND 555589999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 555580001 AND 555589999;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT v.* FROM (VALUES
  (555580001, 'UTest', ARRAY['UTest']::text[], '{"name":"alice","city":"NYC"}'::jsonb, 1),
  (555580002, 'UTest', ARRAY['UTest']::text[], '{"name":"bob","city":"SF"}'::jsonb, 1),
  (555580003, 'UTest', ARRAY['UTest']::text[], '{"name":"carol","city":"NYC"}'::jsonb, 1)
) AS v(node_id, node_type, node_labels, properties, graph_id)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);

-- alice is in BOTH branches.  Expected: 2 rows (alice once, carol once).
SELECT * FROM pdb_cypher('
  MATCH (a:UTest {name:"alice"}) RETURN a.name AS who
  UNION
  MATCH (b:UTest {city:"NYC"}) RETURN b.name AS who
');

-- UNION ALL: 1 + 2 = 3 rows, alice twice.  Ordered in SQL because the two
-- branches' rows carry no order; the count and the duplicate are the point.
SELECT * FROM pdb_cypher('
  MATCH (a:UTest {name:"alice"}) RETURN a.name AS who
  UNION ALL
  MATCH (b:UTest {city:"NYC"}) RETURN b.name AS who
') ORDER BY 1;

-- Three-way UNION across different bound-var names.
-- Expected: alice, carol, bob — 3 rows.
SELECT * FROM pdb_cypher('
  MATCH (a:UTest {name:"alice"}) RETURN a.name AS who
  UNION
  MATCH (b:UTest {city:"NYC"}) RETURN b.name AS who
  UNION
  MATCH (c:UTest {city:"SF"}) RETURN c.name AS who
');

DELETE FROM pdb_edges WHERE edge_type = 'UTEST_E';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 555580001 AND 555589999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 555580001 AND 555589999;

-- ============================================================================
-- UNION compares the rows of its branches by the columns they return,
-- also when its left side is not a Project (a third branch, or a RETURN
-- with ORDER BY, LIMIT or DISTINCT): the branches' own variables must not
-- keep apart rows the branches share, and two rows whose 32-bit hashes
-- collide must not be taken for one.  Each union is checked against its
-- branches run alone (concatenated for UNION ALL, made distinct for
-- UNION), in one session after a warm-up statement, twice (a plan cache
-- shows only on a second run), at the full row hash and with it narrowed
-- to one bit (plexaridb.debug_row_hash_bits), so every row collides.  The
-- branches here name their variables apart.  V391* rows.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9391000 + i, 'V391', ARRAY['V391'], jsonb_build_object('i', i) FROM generate_series(1, 3) AS i;
-- V391U: 1->2, 2->1, 2->3, 3->2 (1 and 3 both reach 2)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (9391101, 9391001, 9391002, 'V391U', '{}'),
    (9391102, 9391002, 9391001, 'V391U', '{}'),
    (9391103, 9391002, 9391003, 'V391U', '{}'),
    (9391104, 9391003, 9391002, 'V391U', '{}');
SELECT * FROM pdb_cypher('MATCH (a:V391) RETURN count(*) AS warm_up');
CREATE FUNCTION pg_temp.v391_rows(q text) RETURNS text[] LANGUAGE sql AS $$
    SELECT coalesce(array_agg(r::text ORDER BY r::text), '{}') FROM pdb_cypher(q) r
$$;
CREATE FUNCTION pg_temp.v391_check(branches text[], all_rows boolean, bits int) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    q text := array_to_string(branches, CASE WHEN all_rows THEN ' UNION ALL ' ELSE ' UNION ' END);
    alone text[] := '{}';
    want text[];
    got text[];
    b text;
BEGIN
    PERFORM set_config('plexaridb.debug_row_hash_bits', bits::text, true);
    FOREACH b IN ARRAY branches LOOP
        alone := alone || pg_temp.v391_rows(b);
    END LOOP;
    SELECT coalesce(CASE WHEN all_rows THEN array_agg(x ORDER BY x)
                         ELSE array_agg(DISTINCT x ORDER BY x) END, '{}')
      INTO want FROM unnest(alone) AS x;
    got := pg_temp.v391_rows(q);
    RETURN CASE WHEN got = want THEN 'same'
                ELSE format('the union %s, the branches alone %s', got, want) END;
END $$;
CREATE TABLE v391_shapes (shape text, branches text[]);
INSERT INTO v391_shapes VALUES
    ('a value in the first and third branches', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v',
                                                      'MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 2 RETURN y.i AS v',
                                                      'MATCH (p:V391)-[:V391U]->(q) WHERE p.i = 3 RETURN q.i AS v']),
    ('equal counts', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN count(*) AS n',
                           'MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN count(*) AS n']),
    ('ORDER BY and LIMIT in a branch', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v ORDER BY v LIMIT 5',
                                             'MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v']),
    ('DISTINCT in a branch', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN DISTINCT b.i AS v',
                                   'MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v']),
    ('a grouped count', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v, count(*) AS n',
                              'MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v, count(*) AS n']);
SELECT s.shape, al.all_rows, run, w.bits, pg_temp.v391_check(s.branches, al.all_rows, w.bits) AS answer
  FROM v391_shapes s, (VALUES (true), (false)) AS al(all_rows), generate_series(1, 2) AS run,
       (VALUES (32), (1)) AS w(bits)
 ORDER BY s.shape COLLATE "C", 2, 3, 4 DESC;
-- The other set operations, at the full hash and at one bit: {1, 3}
-- EXCEPT {2} is 1, 3; {2} EXCEPT ALL {2} is nothing; {2} INTERSECT (ALL)
-- {2} is 2; DISTINCT over every hop's end is 1, 2, 3.
CREATE FUNCTION pg_temp.v391_setops(bits int) RETURNS TABLE (op text, answer text)
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('plexaridb.debug_row_hash_bits', bits::text, true);
    RETURN QUERY
    SELECT o.op, (SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-') FROM pdb_cypher(o.q) r)
      FROM (VALUES
        ('EXCEPT', 'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 2 RETURN b.i AS v EXCEPT MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v'),
        ('EXCEPT ALL', 'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v EXCEPT ALL MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v'),
        ('INTERSECT', 'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v INTERSECT MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v'),
        ('INTERSECT ALL', 'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v INTERSECT ALL MATCH (x:V391)-[:V391U]->(y) WHERE x.i = 3 RETURN y.i AS v'),
        ('DISTINCT', 'MATCH (a:V391)-[:V391U]->(b) RETURN DISTINCT b.i AS v')) AS o(op, q);
END $$;
SELECT * FROM (
  SELECT 32 AS bits, * FROM pg_temp.v391_setops(32)
  UNION ALL
  SELECT 1, * FROM pg_temp.v391_setops(1)) u
ORDER BY op COLLATE "C", bits DESC;

-- ============================================================================
-- Each UNION branch answers as it does alone when the branches reuse
-- their variable names.  The planner must not carry an earlier branch's
-- variables as bound into the next one, or a branch that reuses the
-- names -- (a)-->(b) after (a)-->(b) -- reads a and b as bound and matches
-- nothing.  The same check as above, the branches here sharing a and b.
-- ============================================================================
DELETE FROM v391_shapes;
INSERT INTO v391_shapes VALUES
    ('a count', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN count(*) AS n',
                      'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 2 RETURN count(*) AS n']),
    ('a count, an inline map', ARRAY['MATCH (a:V391 {i: 1})-[:V391U]->(b) RETURN count(*) AS n',
                                     'MATCH (a:V391 {i: 2})-[:V391U]->(b) RETURN count(*) AS n']),
    ('rows', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS b',
                   'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 2 RETURN b.i AS b']),
    ('a relationship variable', ARRAY['MATCH (a:V391)-[r:V391U]->(b) WHERE a.i = 1 RETURN count(r) AS n',
                                      'MATCH (a:V391)-[r:V391U]->(b) WHERE a.i = 2 RETURN count(r) AS n']),
    ('a walk', ARRAY['MATCH (a:V391 {i: 1})-[:V391U*1..2]->(b) RETURN b.i AS b',
                     'MATCH (a:V391 {i: 2})-[:V391U*1..2]->(b) RETURN b.i AS b']),
    ('two hops', ARRAY['MATCH (a:V391 {i: 1})-[:V391U]->(b)-[:V391U]->(c) RETURN c.i AS c',
                       'MATCH (a:V391 {i: 2})-[:V391U]->(b)-[:V391U]->(c) RETURN c.i AS c']),
    ('three branches', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN count(*) AS n',
                             'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 2 RETURN count(*) AS n',
                             'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 3 RETURN count(*) AS n']),
    ('OPTIONAL MATCH', ARRAY['MATCH (a:V391 {i: 3}) OPTIONAL MATCH (a)-[:V391U]->(b) RETURN a.i AS a, b.i AS b',
                             'MATCH (a:V391 {i: 2}) OPTIONAL MATCH (a)-[:V391U]->(b) RETURN a.i AS a, b.i AS b']),
    ('WITH and an aggregate', ARRAY['MATCH (a:V391)-[:V391U]->(b) WITH a, count(b) AS d WHERE a.i = 1 RETURN a.i AS a, d',
                                    'MATCH (a:V391)-[:V391U]->(b) WITH a, count(b) AS d WHERE a.i = 2 RETURN a.i AS a, d']),
    ('EXISTS', ARRAY['MATCH (a:V391) WHERE a.i = 1 AND EXISTS { (a)-[:V391U]->(b) } RETURN a.i AS a',
                     'MATCH (a:V391) WHERE a.i = 3 AND EXISTS { (a)-[:V391U]->(b) } RETURN a.i AS a']),
    ('COUNT', ARRAY['MATCH (a:V391 {i: 1}) RETURN COUNT { (a)-[:V391U]->(b) } AS n',
                    'MATCH (a:V391 {i: 2}) RETURN COUNT { (a)-[:V391U]->(b) } AS n']),
    ('a value in the first and third branches', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS b',
                                                      'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 2 RETURN b.i AS b',
                                                      'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 3 RETURN b.i AS b']),
    ('ORDER BY and LIMIT in a branch', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS v ORDER BY v LIMIT 5',
                                             'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 3 RETURN b.i AS v']),
    ('DISTINCT in a branch', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN DISTINCT b.i AS b',
                                   'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 3 RETURN b.i AS b']),
    ('a grouped count', ARRAY['MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 1 RETURN b.i AS b, count(*) AS n',
                              'MATCH (a:V391)-[:V391U]->(b) WHERE a.i = 3 RETURN b.i AS b, count(*) AS n']);
SELECT s.shape, al.all_rows, run, w.bits, pg_temp.v391_check(s.branches, al.all_rows, w.bits) AS answer
  FROM v391_shapes s, (VALUES (true), (false)) AS al(all_rows), generate_series(1, 2) AS run,
       (VALUES (32), (1)) AS w(bits)
 ORDER BY s.shape COLLATE "C", 2, 3, 4 DESC;
-- A UNION inside a CALL body, its branches reading the imported a: each
-- node's out- and in-neighbours.
SELECT * FROM pdb_cypher('MATCH (a:V391) CALL { WITH a MATCH (a)-[:V391U]->(b) RETURN b UNION ALL WITH a MATCH (b)-[:V391U]->(a) RETURN b } RETURN a.i AS a, b.i AS b ORDER BY a, b');
DROP TABLE v391_shapes;
DELETE FROM pdb_edges WHERE edge_type = 'V391U';
DELETE FROM pdb_nodes WHERE node_type = 'V391';

-- ============================================================================
-- Cleanup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
