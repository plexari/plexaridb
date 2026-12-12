-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ====================================================================
-- Test: ORDER BY + WHERE index optimization
-- Verifies that Sort pushdown into ScanNodes works correctly for
-- queries with ORDER BY, WHERE, and LIMIT clauses.
-- ====================================================================

-- ====================================================================
-- Setup: Create test data
-- ====================================================================
SELECT * FROM pdb_cypher('CREATE (n:SortPush298 {name: "Alice", age: 30, score: 95})') AS r;
SELECT * FROM pdb_cypher('CREATE (n:SortPush298 {name: "Bob", age: 25, score: 88})') AS r;
SELECT * FROM pdb_cypher('CREATE (n:SortPush298 {name: "Charlie", age: 35, score: 92})') AS r;
SELECT * FROM pdb_cypher('CREATE (n:SortPush298 {name: "Diana", age: 28, score: 97})') AS r;
SELECT * FROM pdb_cypher('CREATE (n:SortPush298 {name: "Eve", age: 22, score: 85})') AS r;

-- Rebuild the count store, so the row estimates (est-rows) the EXPLAIN
-- output below prints come from counts that hold exactly these five
-- nodes and are the same on every run.
SELECT count(*) > 0 AS count_store_rebuilt FROM pdb_count_store_rebuild();

-- ====================================================================
-- Test 1: EXPLAIN shows sort-pushdown with ORDER BY + LIMIT
-- ====================================================================
SELECT * FROM pdb_cypher('EXPLAIN MATCH (n:SortPush298) RETURN n.name ORDER BY n.name LIMIT 3') AS r;

-- ====================================================================
-- Test 2: EXPLAIN shows sort-pushdown without LIMIT
-- ====================================================================
SELECT * FROM pdb_cypher('EXPLAIN MATCH (n:SortPush298) RETURN n.name ORDER BY n.name') AS r;

-- ====================================================================
-- Test 3: EXPLAIN shows sort-pushdown + WHERE pushdown + LIMIT
-- ====================================================================
SELECT * FROM pdb_cypher('EXPLAIN MATCH (n:SortPush298) WHERE n.age > 25 RETURN n.name ORDER BY n.name LIMIT 3') AS r;

-- ====================================================================
-- Test 4: Correctness — ORDER BY ASC with LIMIT
-- ====================================================================
SELECT * FROM pdb_cypher('MATCH (n:SortPush298) RETURN n.name ORDER BY n.name LIMIT 3') AS r;

-- ====================================================================
-- Test 5: Correctness — ORDER BY DESC with LIMIT
-- ====================================================================
SELECT * FROM pdb_cypher('MATCH (n:SortPush298) RETURN n.name ORDER BY n.name DESC LIMIT 3') AS r;

-- ====================================================================
-- Test 6: Correctness — ORDER BY without LIMIT (all rows, sorted)
-- ====================================================================
SELECT * FROM pdb_cypher('MATCH (n:SortPush298) RETURN n.name ORDER BY n.name') AS r;

-- ====================================================================
-- Test 7: Correctness — WHERE + ORDER BY + LIMIT
-- ====================================================================
SELECT * FROM pdb_cypher('MATCH (n:SortPush298) WHERE n.age > 25 RETURN n.name, n.age ORDER BY n.name LIMIT 3') AS r;

-- ====================================================================
-- Test 8: Multi-key ORDER BY pushdown
-- ====================================================================
SELECT * FROM pdb_cypher('EXPLAIN MATCH (n:SortPush298) RETURN n.name, n.age ORDER BY n.age, n.name LIMIT 3') AS r;

-- ====================================================================
-- Test 9: Multi-key correctness
-- ====================================================================
SELECT * FROM pdb_cypher('MATCH (n:SortPush298) RETURN n.name, n.age ORDER BY n.age, n.name LIMIT 3') AS r;

-- ====================================================================
-- Cleanup
-- ====================================================================
SELECT * FROM pdb_cypher('MATCH (n:SortPush298) DELETE n') AS r;

-- ====================================================================
-- Top-K sort pushdown (ORDER BY + LIMIT -> top_k)
-- A Sort reorders rows, so the LIMIT above it must not reach a
-- VarExpand below it.
-- ====================================================================

-- Setup: five S188 nodes in a chain, each with a score
SELECT pdb_create_node(18801, 'S188', '{"name": "Alice", "score": 95}'::jsonb);
SELECT pdb_create_node(18802, 'S188', '{"name": "Bob", "score": 70}'::jsonb);
SELECT pdb_create_node(18803, 'S188', '{"name": "Charlie", "score": 88}'::jsonb);
SELECT pdb_create_node(18804, 'S188', '{"name": "Diana", "score": 92}'::jsonb);
SELECT pdb_create_node(18805, 'S188', '{"name": "Eve", "score": 65}'::jsonb);
SELECT pdb_create_edge(18801, 18802, 'S188_K', '{}'::jsonb);
SELECT pdb_create_edge(18802, 18803, 'S188_K', '{}'::jsonb);
SELECT pdb_create_edge(18803, 18804, 'S188_K', '{}'::jsonb);
SELECT pdb_create_edge(18804, 18805, 'S188_K', '{}'::jsonb);

-- the explain helper the EXPLAIN checks below use, with est-rows masked
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- EXPLAIN: top-K annotation when LIMIT + ORDER BY present
SELECT _test_explain('MATCH (a:S188)-[:S188_K*1..2]->(b) RETURN b ORDER BY b.score LIMIT 3')
    LIKE '%top-K%' AS has_topk;

-- EXPLAIN: no top-K without LIMIT
SELECT _test_explain('MATCH (a:S188)-[:S188_K*1..2]->(b) RETURN b ORDER BY b.score')
    NOT LIKE '%top-K%' AS no_topk;

-- EXPLAIN: a VarExpand below a Sort carries no limit
SELECT _test_explain('MATCH (a:S188)-[:S188_K*1..3]->(b) RETURN b ORDER BY b._id LIMIT 5')
    NOT LIKE '%VarExpand%limit=%' AS no_var_limit_with_sort;

-- EXPLAIN: a VarExpand with no Sort above it carries the LIMIT
SELECT _test_explain('MATCH (a:S188)-[:S188_K*1..3]->(b) RETURN b LIMIT 5')
    LIKE '%limit=5%' AS var_limit_without_sort;

-- Cleanup: the S188 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 18801 AND 18805;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 18801 AND 18805;

-- ====================================================================
-- Range index-backed ORDER BY without filter
-- ORDER BY pushdown to SQL works without requiring WHERE clause.
-- ====================================================================

-- Setup: five S526 nodes with ages, the first three in a chain
SELECT pdb_create_node(52601, 'S526', '{"name": "Alice", "age": 35}'::jsonb);
SELECT pdb_create_node(52602, 'S526', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(52603, 'S526', '{"name": "Carol", "age": 40}'::jsonb);
SELECT pdb_create_node(52604, 'S526', '{"name": "Dave", "age": 20}'::jsonb);
SELECT pdb_create_node(52605, 'S526', '{"name": "Eve", "age": 30}'::jsonb);
SELECT pdb_create_edge(52601, 52602, 'S526K', '{}'::jsonb);
SELECT pdb_create_edge(52602, 52603, 'S526K', '{}'::jsonb);

-- EXPLAIN: ORDER BY ASC pushdown (no WHERE)
SELECT _test_explain('MATCH (n:S526) RETURN n.name ORDER BY n.age')
    LIKE '%sort-pushdown%' AS sort_push_asc;

-- EXPLAIN: ORDER BY DESC pushdown
SELECT _test_explain('MATCH (n:S526) RETURN n.name ORDER BY n.age DESC')
    LIKE '%sort-pushdown%' AS sort_push_desc;

-- Correctness: ASC order
SELECT * FROM pdb_cypher('MATCH (n:S526) RETURN n.name ORDER BY n.age') AS r;

-- Correctness: DESC order
SELECT * FROM pdb_cypher('MATCH (n:S526) RETURN n.name ORDER BY n.age DESC') AS r;

-- ORDER BY + LIMIT without WHERE
SELECT * FROM pdb_cypher('MATCH (n:S526) RETURN n.name ORDER BY n.age LIMIT 2') AS r;

-- ORDER BY on Expand destination
SELECT _test_explain('MATCH (a:S526)-[:S526K]->(b:S526) RETURN b.name ORDER BY b.age')
    LIKE '%sort-pushdown%' AS sort_push_expand;

-- Cleanup: the S526 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 52601 AND 52605;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 52601 AND 52605;

-- ====================================================================
-- ORDER BY preservation through predicate combination
-- ORDER BY hints survive when multiple WHERE conditions are combined.
-- ====================================================================

-- Setup: three S673 nodes in a chain, each with an age and a score
SELECT pdb_create_node(67301, 'S673', '{"name": "Alice", "age": 30, "score": 95}'::jsonb);
SELECT pdb_create_node(67302, 'S673', '{"name": "Bob", "age": 25, "score": 88}'::jsonb);
SELECT pdb_create_node(67303, 'S673', '{"name": "Charlie", "age": 35, "score": 92}'::jsonb);
SELECT pdb_create_edge(67301, 67302, 'S673K', '{}'::jsonb);
SELECT pdb_create_edge(67302, 67303, 'S673K', '{}'::jsonb);

-- EXPLAIN: ORDER BY preserved with combined WHERE
SELECT _test_explain('MATCH (n:S673) WHERE n.age > 20 AND n.score > 85 RETURN n.name ORDER BY n.name')
    LIKE '%sort-pushdown%' AS sort_preserved;

-- Correctness: combined WHERE + ORDER BY
SELECT * FROM pdb_cypher('MATCH (n:S673) WHERE n.age > 20 AND n.score > 85 RETURN n.name ORDER BY n.name') AS r;

-- ORDER BY on Expand with combined WHERE
SELECT * FROM pdb_cypher('
    MATCH (a:S673)-[:S673K]->(b:S673)
    WHERE a.age > 20 AND b.score > 85
    RETURN a.name, b.name ORDER BY b.name
') AS r;

-- Cleanup: the S673 nodes and edges
DELETE FROM pdb_edges WHERE from_node BETWEEN 67301 AND 67303;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 67301 AND 67303;

-- ====================================================================
-- A top-K Sort over an Expand whose post-hoc Filter runs a statement of
-- its own.  The sort-limit pushdown reads its candidate rows through
-- SPI_tuptable and SPI_processed, and the Filter's pattern comprehension
-- runs its own SPI statement, which replaces both; the pushdown must keep
-- its own rows, with two return columns and with one.  A plain post-hoc
-- Filter (the predicate left unpushed) can reject every candidate the
-- pushdown fetched; the pushdown then declines (hands the step back to
-- the normal plan) instead of returning nothing.  Each shape runs three
-- times and must match the same query's first rows without the LIMIT.
-- The labels W271S/W271SM/W271SK/W271SL/W271SC and the ids
-- 92711xx-92712xx belong to this section.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9271100 + g, 'W271S', ARRAY['W271S'], jsonb_build_object('id', g, 'k', g % 4) FROM generate_series(1, 6) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9271150 + g, 'W271SM', ARRAY['W271SM'], jsonb_build_object('id', 50 + g, 'cd', 1000 - 100 * g) FROM generate_series(1, 8) g;
-- everyone knows everyone else; persons 1, 3 and 5 like posts
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9271200 + a * 10 + b, 9271100 + a, 9271100 + b, 'W271SK', jsonb_build_object('w', (a * b) % 5)
FROM generate_series(1, 6) a, generate_series(1, 6) b WHERE a <> b;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9271280 + g, 9271100 + (2 * g - 1), 9271150 + g, 'W271SL', '{}' FROM generate_series(1, 3) g;
-- person 2 created every post (cd 900 down to 200)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9271290 + g, 9271102, 9271150 + g, 'W271SC', '{}' FROM generate_series(1, 8) g;
CREATE TEMP TABLE w271s_q (o int, q text, ref text, keep int);
INSERT INTO w271s_q VALUES
 (1, 'MATCH (a:W271S)<-[r:W271SK]-(b:W271S) WHERE size([(a)-[:W271SL]->(y) | y]) > 0 RETURN b.k AS c0, r.w AS c1 ORDER BY c0 DESC, c1 DESC LIMIT 3',
     'MATCH (a:W271S)<-[r:W271SK]-(b:W271S) WHERE size([(a)-[:W271SL]->(y) | y]) > 0 RETURN b.k AS c0, r.w AS c1 ORDER BY c0 DESC, c1 DESC', 3),
 (2, 'MATCH (a:W271S)<-[r:W271SK]-(b:W271S) WHERE size([(a)-[:W271SL]->(y) | y]) > 0 RETURN b.k AS c0 ORDER BY c0 LIMIT 3',
     'MATCH (a:W271S)<-[r:W271SK]-(b:W271S) WHERE size([(a)-[:W271SL]->(y) | y]) > 0 RETURN b.k AS c0 ORDER BY c0', 3);
SELECT q.o, k, (SELECT array_agg(r::text) FROM pdb_cypher(q.q) r)
             = (SELECT (array_agg(r::text))[1:q.keep] FROM pdb_cypher(q.ref) r) AS w271_top_rows_match
FROM w271s_q q, generate_series(1, 3) k ORDER BY q.o, k;
SELECT r AS w271_crash_shape FROM pdb_cypher((SELECT q FROM w271s_q WHERE o = 1)) r;
-- the plain Filter: m.cd <= 300 stays a post-hoc Filter with predicate
-- pushdown and filter-through-project off; the five highest candidates
-- (cd 900 to 500) all fail it
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.optimizer_filter_through_project = off;
SELECT k, r AS w271_plain_filter
FROM generate_series(1, 3) k, LATERAL pdb_cypher('MATCH (p:W271S {id: 1})-[:W271SK]->(f:W271S {id: 2}) MATCH (f)-[:W271SC]->(m:W271SM) WHERE m.cd <= 300 RETURN m.id AS id, m.cd AS cd ORDER BY cd DESC, id LIMIT 1') r
ORDER BY k;
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.optimizer_filter_through_project;
DROP TABLE w271s_q;
DELETE FROM pdb_edges WHERE edge_type IN ('W271SK', 'W271SL', 'W271SC');
DELETE FROM pdb_nodes WHERE node_type IN ('W271S', 'W271SM');

-- ====================================================================
-- The rows a pushed ORDER BY ... LIMIT keeps are the executor's.
-- A Limit's K cuts rows only across operators that keep every row (a
-- DISTINCT, a Filter or a second Sort stops it); a predicate never moves
-- below a Limit; the SQL a pushdown orders by is Cypher's order (the
-- executor's comparator: type order, byte-order strings, lists element
-- by element, temporals by component, a JSON null with the missing ones,
-- nulls last ascending and first descending).
-- Each shape is checked against its reference: the same statement with
-- the key wrapped as coalesce(k, k), which no pushdown can push, so the
-- executor's own Sort answers.
-- The labels W272V/W272H/W272E/W272L/W272U/W272M and the ids
-- 92720xx-92723xx belong to this section.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9272000 + i, 'W272V', ARRAY['W272V'],
       jsonb_build_object('id', i, 'g', i % 4) || coalesce(v::jsonb, '{}'::jsonb)
FROM (VALUES
  (1, NULL), (2, '{"v": null}'), (3, '{"v": false}'), (4, '{"v": true}'),
  (5, '{"v": -1}'), (6, '{"v": 1}'), (7, '{"v": 1.5}'), (8, '{"v": 2}'),
  (9, '{"v": "A"}'), (10, '{"v": "B"}'), (11, '{"v": "a"}'), (12, '{"v": "b"}'),
  (13, '{"v": [1]}'), (14, '{"v": [1, 2]}'), (15, '{"v": [1, 2, 3]}'),
  (16, '{"v": [1, 3]}'), (17, '{"v": [2]}'), (18, '{"v": []}')
) AS t(i, v);
-- dates as Cypher stores them ({day, year, month}: jsonb's key order would
-- compare the day first)
SELECT count(*) AS w272_dates FROM pdb_cypher('MATCH (n:W272V) WHERE n.id IN [1, 5, 9] SET n.d = CASE n.id WHEN 1 THEN date("2020-01-02") WHEN 5 THEN date("2019-12-31") ELSE date("2020-02-01") END RETURN n') r;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9272100, 'W272H', ARRAY['W272H'], '{"id": 100}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9272100 + i, 9272100, 9272000 + i, 'W272E', '{}' FROM generate_series(1, 18) i;
-- nodes 10, 12, 14 and 16 like the hub
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9272150 + i, 9272000 + i, 9272100, 'W272L', '{}' FROM generate_series(10, 16, 2) i;

-- Cypher's order of the one key, by the executor (the reference form)
SELECT string_agg(r->>'v', ' | ' ORDER BY o) AS w272_cypher_order_asc
FROM pdb_cypher('MATCH (n:W272V) RETURN n.id AS id, n.v AS v ORDER BY coalesce(n.v, n.v), n.id') WITH ORDINALITY AS t(r, o);
SELECT string_agg(r->>'id', ' ' ORDER BY o) AS w272_cypher_order_desc
FROM pdb_cypher('MATCH (n:W272V) RETURN n.id AS id ORDER BY coalesce(n.v, n.v) DESC, n.id') WITH ORDINALITY AS t(r, o);

CREATE FUNCTION pg_temp.w272_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r::text, ' ' ORDER BY o), '') FROM pdb_cypher(q) WITH ORDINALITY AS t(r, o) $$;
-- s: the statement; %1$s the key, %2$s the direction, %3$s the LIMIT
CREATE TEMP TABLE w272_shapes (s int, what text, q text, key text, ref_key text, n int);
INSERT INTO w272_shapes VALUES
 (1, 'scan', 'MATCH (n:W272V) RETURN n.id AS id ORDER BY %1$s %2$s, n.id LIMIT %3$s', 'n.v', 'coalesce(n.v, n.v)', 18),
 (2, 'scan, dates', 'MATCH (n:W272V) RETURN n.id AS id ORDER BY %1$s %2$s, n.id LIMIT %3$s', 'n.d', 'coalesce(n.d, n.d)', 18),
 (3, 'expand', 'MATCH (h:W272H)-[:W272E]->(n:W272V) RETURN n.id AS id ORDER BY %1$s %2$s, n.id LIMIT %3$s', 'n.v', 'coalesce(n.v, n.v)', 18),
 (4, 'expand, dates', 'MATCH (h:W272H)-[:W272E]->(n:W272V) RETURN n.id AS id ORDER BY %1$s %2$s, n.id LIMIT %3$s', 'n.d', 'coalesce(n.d, n.d)', 18),
 (5, 'expand, DISTINCT', 'MATCH (h:W272H)-[:W272E]->(n:W272V) RETURN DISTINCT n.v AS v ORDER BY %1$s %2$s LIMIT %3$s', 'v', 'coalesce(v, v)', 17),
 (6, 'grouped', 'MATCH (n:W272V) RETURN n.v AS v, count(*) AS c ORDER BY %1$s %2$s LIMIT %3$s', 'v', 'coalesce(v, v)', 17);
-- every LIMIT, both directions: the pushdown's rows are the reference's
SELECT s.s, s.what,
       count(*) FILTER (WHERE pg_temp.w272_rows(format(s.q, s.key, d, k))
                        IS DISTINCT FROM pg_temp.w272_rows(format(s.q, s.ref_key, d, k)))
         AS w272_mismatches,
       count(*) AS checked
FROM w272_shapes s, (VALUES ('ASC'), ('DESC')) dd(d), LATERAL generate_series(1, s.n) k
GROUP BY s.s, s.what ORDER BY s.s;
-- the scan and expand shapes push their ORDER BY into SQL
SELECT s.s, (SELECT r::text FROM pdb_cypher('EXPLAIN ' || format(s.q, s.key, 'DESC', 3)) r)
            LIKE '%sort-pushdown%' AS w272_pushed
FROM w272_shapes s WHERE s.s IN (1, 3) ORDER BY s.s;
-- DISTINCT through the sort-limit pushdown folds a JSON null with the
-- missing value: one null row
SELECT count(*) FILTER (WHERE r->'v' = 'null'::jsonb) AS w272_null_rows, count(*) AS w272_rows
FROM pdb_cypher('MATCH (h:W272H)-[:W272E]->(n:W272V) RETURN DISTINCT n.v AS v ORDER BY v LIMIT 30') r;

-- A top-K below DISTINCT: g has four values, each on several nodes
SELECT r AS w272_topk_under_distinct
FROM pdb_cypher('MATCH (n:W272V) RETURN DISTINCT n.g AS g ORDER BY g DESC LIMIT 3') r;
SELECT r AS w272_topk_under_distinct_param
FROM pdb_cypher('MATCH (h:W272H)-[:W272E]->(n:W272V) WHERE n.id > $p RETURN DISTINCT n.g AS g ORDER BY g LIMIT 3', '{"p": 4}') r;
-- A Filter the sort pushdown does not push: the scan's first rows fail
-- it, so a LIMIT applied below it would keep none of the four that pass
SELECT r AS w272_limit_below_filter
FROM pdb_cypher('MATCH (n:W272V) WHERE size([(n)-[:W272L]->(y) | y]) > 0 RETURN n.id AS id ORDER BY n.id LIMIT 3') r;
SELECT r AS w272_limit_below_count_filter
FROM pdb_cypher('MATCH (n:W272V) WHERE COUNT { (n)-[:W272L]->() } > 0 RETURN n.id AS id ORDER BY n.id LIMIT 3') r;
-- A LIMIT reaches only the first Sort: the WITH's descending sort keeps
-- every row
SELECT r AS w272_limit_first_sort_only
FROM pdb_cypher('MATCH (n:W272V) WITH n.id AS i ORDER BY i DESC RETURN i ORDER BY i LIMIT 3') r;
-- A predicate stays above a WITH's LIMIT: none of the first three ids is
-- over 10, and a WITH's own WHERE filters what its LIMIT kept
SELECT count(*) AS w272_later_match_predicate
FROM pdb_cypher('MATCH (n:W272V) WITH n ORDER BY n.id LIMIT 3 MATCH (h:W272H)-[:W272E]->(n) WHERE n.id > 10 RETURN n.id AS id') r;
SELECT r AS w272_with_where_after_limit
FROM pdb_cypher('MATCH (n:W272V) WITH n ORDER BY n.id LIMIT 5 WHERE n.id > 3 RETURN n.id AS id') r;
SELECT r AS w272_with_skip_where
FROM pdb_cypher('MATCH (n:W272V) WITH n ORDER BY n.id SKIP 2 LIMIT 3 WHERE n.id < 5 RETURN n.id AS id') r;

-- DISTINCT ON with a LIMIT: 120 neighbours whose ids fall as their node
-- ids rise; DISTINCT ON orders by the node id first, so a LIMIT applied
-- there would keep the first hundred node ids and miss the smallest ids
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9272200, 'W272U', ARRAY['W272U'], '{"id": 200}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9272200 + g, 'W272M', ARRAY['W272M'], jsonb_build_object('id', 1000 - g) FROM generate_series(1, 120) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9272200 + g, CASE WHEN g % 2 = 0 THEN 9272200 ELSE 9272200 + g END,
       CASE WHEN g % 2 = 0 THEN 9272200 + g ELSE 9272200 END, 'W272X', '{}'
FROM generate_series(1, 120) g;
SELECT r AS w272_distinct_on_limit
FROM pdb_cypher('MATCH (a:W272U {id: 200})--(m) RETURN DISTINCT m.id AS i ORDER BY i LIMIT 2') r;

DROP TABLE w272_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W272E', 'W272L', 'W272X');
DELETE FROM pdb_nodes WHERE node_type IN ('W272V', 'W272H', 'W272U', 'W272M');

-- ====================================================================
-- Under RETURN DISTINCT ... ORDER BY ... LIMIT k the executor's
-- Sort keeps only the rows through the k-th distinct key, ties included,
-- when every key is a projected item (plexaridb.sort_distinct_cut): rows
-- the DISTINCT folds together tie on each key, so the first k distinct
-- rows lie within the first k keys.  A list, map or temporal key keeps
-- every row.  Each statement is checked at every LIMIT against itself
-- with the cut off; the counters show the cut, and its extension when
-- the first k rows hold fewer than k keys.  The labels
-- W277H/W277V/W277U/W277Z/W277E/W277F and the ids 92770xx-92774xx belong
-- to this section.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9277000, 'W277H', ARRAY['W277H'], '{"id": 0}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9277000 + i, 'W277V', ARRAY['W277V'],
       jsonb_build_object('id', i, 'g', i % 4, 'l', jsonb_build_array(i % 3))
FROM generate_series(1, 40) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9277100 + i, 'W277U', ARRAY['W277U'], jsonb_build_object('id', 100 + i, 'k', i % 3)
FROM generate_series(1, 6) i;
-- every row but the last few folds: 30 nodes z = 0, one z = 1, five z = 2
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9277200 + i, 'W277Z', ARRAY['W277Z'],
       jsonb_build_object('id', 200 + i, 'z', CASE WHEN i <= 30 THEN 0 WHEN i = 31 THEN 1 ELSE 2 END)
FROM generate_series(1, 36) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9277000 + i, 9277000, 9277000 + i, 'W277E', '{}'::jsonb FROM generate_series(1, 40) i
UNION ALL SELECT 9277300 + i, 9277000, 9277200 + i, 'W277E', '{}'::jsonb FROM generate_series(1, 36) i
UNION ALL SELECT 9277100 + i, 9277000 + i, 9277100 + (i % 6) + 1, 'W277F', '{}'::jsonb FROM generate_series(1, 40) i
UNION ALL SELECT 9277150 + i, 9277000 + i, 9277100 + ((i * 5) % 6) + 1, 'W277F', '{}'::jsonb FROM generate_series(1, 40) i
UNION ALL SELECT 9277400 + i, 9277200 + i, 9277101, 'W277F', '{}'::jsonb FROM generate_series(1, 36) i;

CREATE FUNCTION pg_temp.w277_rows(q text, cut text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text;
BEGIN
  PERFORM set_config('plexaridb.sort_distinct_cut', cut, true);
  SELECT coalesce(string_agg(r::text, ' ' ORDER BY o), '') INTO a
  FROM pdb_cypher(q) WITH ORDINALITY AS t(r, o);
  RETURN a;
END $$;
-- %s: the LIMIT; every ORDER BY orders the distinct rows totally
CREATE TEMP TABLE w277_shapes (s int, what text, q text, n int);
INSERT INTO w277_shapes VALUES
 (1, 'two keys', 'MATCH (h:W277H)-[:W277E]->(n:W277V)-[:W277F]->(u:W277U) RETURN DISTINCT n.g AS g, u.k AS k ORDER BY g, k LIMIT %s', 13),
 (2, 'two keys, descending', 'MATCH (h:W277H)-[:W277E]->(n:W277V)-[:W277F]->(u:W277U) RETURN DISTINCT n.g AS g, u.k AS k ORDER BY g DESC, k DESC LIMIT %s', 13),
 (3, 'properties for keys', 'MATCH (h:W277H)-[:W277E]->(n:W277V)-[:W277F]->(u:W277U) RETURN DISTINCT n.g AS g, u.k AS k ORDER BY n.g, u.k LIMIT %s', 13),
 (4, 'SKIP', 'MATCH (h:W277H)-[:W277E]->(n:W277V)-[:W277F]->(u:W277U) RETURN DISTINCT n.g AS g, u.k AS k ORDER BY g, k SKIP 2 LIMIT %s', 11),
 (5, 'every row but the last few folds', 'MATCH (h:W277H)-[:W277E]->(n:W277Z)-[:W277F]->(u:W277U) RETURN DISTINCT n.z AS z ORDER BY z LIMIT %s', 4),
 (6, 'a list key', 'MATCH (h:W277H)-[:W277E]->(n:W277V)-[:W277F]->(u:W277U) RETURN DISTINCT n.l AS l ORDER BY l LIMIT %s', 4);
SELECT s.s, s.what,
       count(*) FILTER (WHERE pg_temp.w277_rows(format(s.q, k), 'on')
                        IS DISTINCT FROM pg_temp.w277_rows(format(s.q, k), 'off'))
         AS w277_mismatches,
       count(*) AS checked
FROM w277_shapes s, LATERAL generate_series(1, s.n) k
GROUP BY s.s, s.what ORDER BY s.s;
-- one key of two items: the distinct rows tie on it, so which of a tied
-- key's rows comes first is either's; the keys answered are fixed
SELECT k,
       (SELECT string_agg(r->>'g', ' ' ORDER BY o) FROM pdb_cypher(format(
          'MATCH (h:W277H)-[:W277E]->(n:W277V)-[:W277F]->(u:W277U) RETURN DISTINCT n.g AS g, u.k AS k ORDER BY g LIMIT %s', k))
          WITH ORDINALITY AS t(r, o)) AS w277_tied_keys
FROM generate_series(2, 8, 3) k;
-- the cut, and its extension: the first rows of the folding set hold one key
SELECT pdb_cypher_sort_distinct_cuts() AS c0, pdb_cypher_sort_distinct_extends() AS e0 \gset
SELECT pg_temp.w277_rows(format(q, 2), 'on') AS w277_folding_rows FROM w277_shapes WHERE s = 5;
SELECT pdb_cypher_sort_distinct_cuts() - :c0 AS w277_cuts,
       pdb_cypher_sort_distinct_extends() - :e0 AS w277_extends;
SELECT pdb_cypher_sort_distinct_cuts() AS c0 \gset
SELECT pg_temp.w277_rows(format(q, 3), 'on') AS w277_two_key_rows FROM w277_shapes WHERE s = 1;
SELECT pdb_cypher_sort_distinct_cuts() - :c0 AS w277_two_key_cuts;
-- a list key, and the cut off, cut nothing
SELECT pdb_cypher_sort_distinct_cuts() AS c0 \gset
SELECT pg_temp.w277_rows(format(q, 2), 'on') AS w277_list_rows FROM w277_shapes WHERE s = 6;
SELECT pg_temp.w277_rows(format(q, 2), 'off') AS w277_off_rows FROM w277_shapes WHERE s = 1;
SELECT pdb_cypher_sort_distinct_cuts() - :c0 AS w277_uncut;
-- the plan names the cut, its k the LIMIT and the SKIP; a key that is no
-- projected item takes none
SELECT (SELECT r->>'plan' FROM pdb_cypher('EXPLAIN ' || format(q, 3)) r) LIKE '%[distinct-cut k=5]%' AS w277_planned
FROM w277_shapes WHERE s = 4;
SELECT (SELECT r->>'plan' FROM pdb_cypher('EXPLAIN MATCH (h:W277H)-[:W277E]->(n:W277V) RETURN DISTINCT n.g AS g ORDER BY coalesce(g, g) LIMIT 2') r)
       LIKE '%distinct-cut%' AS w277_unprojected_key_cut;

DROP TABLE w277_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('W277E', 'W277F');
DELETE FROM pdb_nodes WHERE node_type IN ('W277H', 'W277V', 'W277U', 'W277Z');

-- ==============================================================================
-- A sort key names the projection's alias, never the pattern variable it shadows
--
-- An ORDER BY ... LIMIT over an expand is answered by fetching the best k
-- destinations and projecting only those.  That projection must read each
-- item by its alias, not from the slot of a pattern variable with the same
-- name: RETURN b.i AS b ORDER BY b LIMIT 5 returns the property b.i, not
-- a node.  Each form below must give its expected answer, at the defaults
-- and with the pushdown off (the rows sorted whole).
-- The graph: W394 nodes 1->2 (w 10), 2->1 (w 20), 2->3 (w 30) and
-- 3->2 (w 40), every edge of type U394.
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE (n1:W394 {i: 1}), (n2:W394 {i: 2}), (n3:W394 {i: 3}),
 (n1)-[:U394 {w: 10}]->(n2), (n2)-[:U394 {w: 20}]->(n1), (n2)-[:U394 {w: 30}]->(n3), (n3)-[:U394 {w: 40}]->(n2)') r;
RESET client_min_messages;

CREATE FUNCTION v394_rows(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a text;
BEGIN
  SELECT coalesce(string_agg(r::text, ' ' ORDER BY o), 'none') INTO a
    FROM pdb_cypher(q) WITH ORDINALITY AS t(r, o);
  RETURN a;
EXCEPTION WHEN others THEN
  RETURN 'error: ' || split_part(SQLERRM, ' at line', 1);
END $$;

CREATE TEMP TABLE v394_form (n int, form text, q text, expected text);
INSERT INTO v394_form VALUES
 (1, 'the finding', 'MATCH (a:W394)-[:U394]->(b) WHERE a.i = 1 RETURN b.i AS b ORDER BY b LIMIT 5', '{"b": 2}'),
 (2, 'descending', 'MATCH (a:W394)-[:U394]->(b) RETURN b.i AS b ORDER BY b DESC LIMIT 2', '{"b": 3} {"b": 2}'),
 (3, 'with SKIP', 'MATCH (a:W394)-[:U394]->(b) RETURN b.i AS b ORDER BY b SKIP 1 LIMIT 2', '{"b": 2} {"b": 2}'),
 (4, 'DISTINCT', 'MATCH (a:W394)-[:U394]->(b) RETURN DISTINCT b.i AS b ORDER BY b LIMIT 5', '{"b": 1} {"b": 2} {"b": 3}'),
 (5, 'two items, two keys', 'MATCH (a:W394)-[:U394]->(b) RETURN b.i AS b, a.i AS x ORDER BY b, x LIMIT 3', '{"b": 1, "x": 2} {"b": 2, "x": 1} {"b": 2, "x": 3}'),
 (6, 'two items, one key', 'MATCH (a:W394)-[:U394]->(b) RETURN b.i AS b, a.i AS x ORDER BY b DESC LIMIT 1', '{"b": 3, "x": 2}'),
 (7, 'a relationship shadowed', 'MATCH (a:W394)-[r:U394]->(b) RETURN r.w AS r ORDER BY r LIMIT 2', '{"r": 10} {"r": 20}'),
 (8, 'the source shadowed', 'MATCH (a:W394)-[:U394]->(b) RETURN b.i AS a ORDER BY a DESC LIMIT 2', '{"a": 3} {"a": 2}'),
 (9, 'the other variable''s alias', 'MATCH (a:W394)-[:U394]->(b) RETURN a.i AS b ORDER BY b DESC LIMIT 2', '{"b": 3} {"b": 2}'),
 (10, 'two aliases swapped', 'MATCH (a:W394)-[:U394]->(b) RETURN a.i AS b, b.i AS a ORDER BY b, a LIMIT 3', '{"a": 2, "b": 1} {"a": 1, "b": 2} {"a": 3, "b": 2}'),
 (11, 'through a WITH', 'MATCH (a:W394)-[:U394]->(b) WITH b.i AS b ORDER BY b LIMIT 2 RETURN b', '{"b": 1} {"b": 2}'),
 (12, 'DISTINCT through a WITH', 'MATCH (a:W394)-[:U394]->(b) WITH DISTINCT b.i AS b ORDER BY b DESC LIMIT 2 RETURN b', '{"b": 3} {"b": 2}'),
 (13, 'an aggregate', 'MATCH (a:W394)-[:U394]->(b) RETURN b.i AS b, count(*) AS n ORDER BY b LIMIT 2', '{"b": 1, "n": 1} {"b": 2, "n": 2}');

CREATE TEMP TABLE v394_run (way text, n int, answer text);
INSERT INTO v394_run SELECT 'defaults', n, v394_rows(q) FROM v394_form;
SET plexaridb.sort_limit_pushdown = off;
INSERT INTO v394_run SELECT 'pushdown off', n, v394_rows(q) FROM v394_form;
RESET plexaridb.sort_limit_pushdown;

SELECT way, count(*) AS forms, count(*) FILTER (WHERE answer = expected) AS as_expected
FROM v394_run JOIN v394_form USING (n) GROUP BY way ORDER BY way;
-- List any form whose answer differs from the expected one (there are none)
SELECT way, n, form, answer FROM v394_run JOIN v394_form USING (n)
WHERE answer IS DISTINCT FROM expected ORDER BY way, n;

DROP TABLE v394_form, v394_run;
DROP FUNCTION v394_rows(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('MATCH (n:W394) DETACH DELETE n');
RESET client_min_messages;
