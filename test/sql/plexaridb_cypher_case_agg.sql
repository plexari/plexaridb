-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load the extension.
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- Aggregation Functions Inside CASE Expressions
-- ==============================================================================
-- Neo4j supports aggregation inside CASE; Memgraph does not.
-- expr_is_aggregate() looks inside CASE expressions; without that the
-- query fails with "aggregate function cannot be used in scalar context".
-- ==============================================================================

SET client_min_messages TO warning;

-- Start from empty graph tables.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- Create the test data.
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30, "city": "NYC"}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25, "city": "NYC"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35, "city": "LA"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: CASE WHEN true THEN collect(...) returns the collected names
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN CASE WHEN true THEN COLLECT(p.name) ELSE [] END AS names');

-- ==============================================================================
-- Test 2: CASE WHEN false returns the ELSE branch (an empty list)
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN CASE WHEN false THEN COLLECT(p.name) ELSE [] END AS names');

-- ==============================================================================
-- Test 3: CASE around collect, grouped by city
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.city AS city, CASE WHEN true THEN COLLECT(p.name) ELSE [] END AS names ORDER BY city');

-- ==============================================================================
-- Test 4: CASE with count(*) inside
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN CASE WHEN true THEN COUNT(*) ELSE 0 END AS cnt');

-- ==============================================================================
-- Test 5: CASE with sum inside
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN CASE WHEN true THEN SUM(p.age) ELSE 0 END AS total');

-- ==============================================================================
-- Test 6: aggregation outside CASE still works
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN COLLECT(p.name) AS names');
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN COUNT(*) AS cnt');

-- ==============================================================================
-- Test 7: CASE without aggregation still works as a group key
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN CASE WHEN p.age > 30 THEN "senior" ELSE "junior" END AS category, COUNT(*) AS cnt ORDER BY category');

-- ==============================================================================
-- Test 8: grouped CASE around collect gathers each city's ages in its own row
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.city AS city, CASE WHEN true THEN COLLECT(p.age) ELSE [] END AS ages ORDER BY city');

-- ==============================================================================
-- Test 9: a WHEN with several values (Cypher 5 and GQL; Memgraph lacks it).
-- CASE x WHEN 1, 2, 3 THEN ... is desugared at parse time to a searched
-- CASE with IN-list predicates, so the AST and evaluator stay unchanged.
-- ==============================================================================
SELECT * FROM pdb_cypher('WITH 1 AS x RETURN CASE x WHEN 1, 2, 3 THEN "low" WHEN 4, 5 THEN "high" END AS r');
SELECT * FROM pdb_cypher('WITH 5 AS x RETURN CASE x WHEN 1, 2, 3 THEN "low" WHEN 4, 5 THEN "high" END AS r');
SELECT * FROM pdb_cypher('WITH 99 AS x RETURN CASE x WHEN 1, 2, 3 THEN "low" WHEN 4, 5 THEN "high" ELSE "?" END AS r');
SELECT * FROM pdb_cypher('WITH 4 AS x RETURN CASE x WHEN 1, 2 THEN "ab" WHEN 3 THEN "c" WHEN 4, 5 THEN "de" END AS r');

-- ==============================================================================
-- An aggregate anywhere in an item's expression makes the item an aggregate
-- -- under a subscript, a slice, a CASE's conditions or subject, a reduce or
-- a comprehension's source as under a function call -- and a variable the
-- item reads outside its aggregates must be a grouping key, however deep it
-- stands (a function call, CASE, list, map, comprehension), or the
-- projection is refused: AmbiguousAggregationExpression.
-- ==============================================================================
\set VERBOSITY terse
-- Refused: x is read outside the aggregate and not projected on its own.
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN toString(x) + ':' + toString(count(*)) AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN coalesce(x, count(*)) AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN CASE WHEN x > 1 THEN count(*) ELSE 0 END AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN [x, count(*)] AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN {a: x, b: count(*)} AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN [y IN collect(x) | y + x] AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x WITH toString(x) + toString(count(*)) AS s RETURN s$q$);
\set VERBOSITY default
-- Answered: x is a grouping key.
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN x, toString(x) + ':' + toString(count(*)) AS s ORDER BY x$q$);
SELECT * FROM pdb_cypher($q$UNWIND [{a: 1}, {a: 2}] AS m RETURN m.a, toString(m.a) + toString(count(*)) AS s ORDER BY s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2, 2] AS x RETURN x, collect(x)[0] AS s ORDER BY x$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2, 2] AS x RETURN x, CASE WHEN count(*) > 1 THEN 'many' ELSE 'one' END AS s ORDER BY x$q$);
-- Answered: the aggregate under each kind of expression (one group).
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN collect(x)[0] AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN collect(x)[0..1] AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN CASE WHEN count(*) > 1 THEN 'many' ELSE 'one' END AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN CASE count(*) WHEN 2 THEN 'two' ELSE 'other' END AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN reduce(acc = 0, y IN collect(x) | acc + y) AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN [y IN collect(x) | y * 2] AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN size(collect(x)) AS s$q$);
-- A variable-length match's end nodes are kept whole under an aggregate
-- that counts every path, also when the aggregate sits inside an
-- expression: three paths lead from 1 to 5 (the distinct end count is 1).
SELECT count(*) AS created FROM pdb_cypher($q$CREATE (a:V358W {i: 1}), (b:V358W {i: 2}), (c:V358W {i: 3}),
  (d:V358W {i: 4}), (e:V358W {i: 5}), (a)-[:V358R]->(b), (a)-[:V358R]->(c), (a)-[:V358R]->(d),
  (b)-[:V358R]->(e), (c)-[:V358R]->(e), (d)-[:V358R]->(e)$q$);
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN count(*) AS c$q$);
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN toString(count(*)) AS c$q$);
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN count(*) + 0 AS c$q$);
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN size(collect(b)) AS c$q$);
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN toString(count(DISTINCT b)) AS c$q$);
-- An aggregate that counts rows without naming the end (count(1),
-- count(), sum(1)) needs every path too.
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN count(1) AS c$q$);
SELECT * FROM pdb_cypher($q$MATCH (a:V358W {i: 1})-[:V358R*]->(b:V358W {i: 5}) RETURN sum(1) AS c$q$);
-- Grouped, the aggregate under a wrapper keeps its own DISTINCT, its own
-- count(*) and its own parameters.
SELECT * FROM pdb_cypher($q$UNWIND [1, 1, 2] AS x RETURN 'k' AS k, size(collect(DISTINCT x)) AS s$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 1, 2] AS x RETURN x AS k, toString(count(*)) AS s ORDER BY k$q$);
SELECT * FROM pdb_cypher($q$UNWIND [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] AS x RETURN 'k' AS k, toString(percentileCont(x, 0.9)) AS s$q$);
-- DISTINCT belongs to an aggregate function; elsewhere it is refused.
\set VERBOSITY terse
SELECT * FROM pdb_cypher($q$UNWIND [1, 2] AS x RETURN toString(DISTINCT count(*)) AS s$q$);
\set VERBOSITY default
-- A fast path for a two-hop match from one high-degree start node fills a
-- single aggregate column; with a second aggregate it declines (returns no
-- result, so the general executor runs the query) and both columns answer.
-- The start node is found by id and has 120 outgoing edges.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9358000 + g, 'V358H', ARRAY['V358H'], jsonb_build_object('i', g, 'name', 'h' || g)
  FROM generate_series(0, 123) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9358500 + g, 9358000, 9358000 + g, 'V358G' FROM generate_series(1, 120) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9358700 + g, 9358000 + g, 9358121 + (g % 3), 'V358G' FROM generate_series(1, 120) g;
SELECT * FROM pdb_cypher($q$MATCH (s:V358H)-[:V358G]->(m:V358H)-[:V358G]->(t:V358H) WHERE id(s) = 9358000 RETURN s.name AS g, count(DISTINCT t) AS d, count(*) AS c$q$);
-- The rule: every aggregate answers the same bare and under a wrapper (a
-- call, a subscript, a CASE), grouped and ungrouped -- one WITH computes
-- them all, the next clause compares.  A wrapper that hid the aggregate
-- from any decision would answer differently.
SELECT a.agg, g.grouped,
       (SELECT bool_and((r->>'same')::boolean)
          FROM pdb_cypher(format(
               'UNWIND [1, 1, 2, 3, 3, 3] AS x WITH %s %s AS b, coalesce(%s, null) AS w1, '
               '[%s][0] AS w2, CASE WHEN true THEN %s END AS w3 '
               'RETURN b = w1 AND b = w2 AND b = w3 AS same',
               CASE WHEN g.grouped THEN 'x % 2 AS k,' ELSE '' END,
               a.agg, a.agg, a.agg, a.agg)) r) AS same
  FROM (VALUES ('count(*)'), ('count(x)'), ('count(DISTINCT x)'), ('sum(x)'),
               ('sum(DISTINCT x)'), ('avg(x)'), ('min(x)'), ('max(x)'),
               ('collect(x)'), ('collect(DISTINCT x)'), ('percentileCont(x, 0.9)'),
               ('percentileDisc(x, 0.9)'), ('stDev(x)')) a(agg)
 CROSS JOIN (VALUES (false), (true)) g(grouped)
 ORDER BY a.agg, g.grouped;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
