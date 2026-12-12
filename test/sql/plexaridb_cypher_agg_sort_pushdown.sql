-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests ORDER BY and LIMIT pushed down into the SQL an aggregate runs.
-- The pushed-down sort and limit must return the rows a Cypher Sort and
-- Limit over the aggregate would return.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- The helper masks the row estimates in Cypher EXPLAIN output, so the plan
-- text does not depend on statistics.
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- Setup: nodes and edges for the aggregation tests, under a label no other
-- test uses.
SELECT pdb_cypher('CREATE (a:Agg271 {name: "Alice"})');
SELECT pdb_cypher('CREATE (b:Agg271 {name: "Bob"})');
SELECT pdb_cypher('CREATE (c:Agg271 {name: "Charlie"})');
SELECT pdb_cypher('CREATE (d:Agg271 {name: "Diana"})');

-- Alice -> Bob (2 edges), Alice -> Charlie (1 edge), Alice -> Diana (1 edge),
-- Bob -> Charlie (1 edge).
SELECT pdb_cypher('MATCH (a:Agg271 {name: "Alice"}), (b:Agg271 {name: "Bob"}) CREATE (a)-[:AGG271_LIKES]->(b)');
SELECT pdb_cypher('MATCH (a:Agg271 {name: "Alice"}), (b:Agg271 {name: "Bob"}) CREATE (a)-[:AGG271_FOLLOWS]->(b)');
SELECT pdb_cypher('MATCH (a:Agg271 {name: "Alice"}), (c:Agg271 {name: "Charlie"}) CREATE (a)-[:AGG271_LIKES]->(c)');
SELECT pdb_cypher('MATCH (a:Agg271 {name: "Alice"}), (d:Agg271 {name: "Diana"}) CREATE (a)-[:AGG271_LIKES]->(d)');
SELECT pdb_cypher('MATCH (b:Agg271 {name: "Bob"}), (c:Agg271 {name: "Charlie"}) CREATE (b)-[:AGG271_LIKES]->(c)');

-- ====================================================================
-- Test 1: an aggregate with ORDER BY ... DESC and LIMIT.
-- Bob has 2 incoming edges from Alice; Charlie has 2 (from Alice and Bob).
-- ====================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Agg271)-[]->(b:Agg271)
    RETURN b.name, count(*) AS cnt
    ORDER BY cnt DESC
    LIMIT 2
') AS result;

-- ====================================================================
-- Test 2: an aggregate with ORDER BY ... ASC.
-- ====================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Agg271)-[]->(b:Agg271)
    RETURN b.name, count(*) AS cnt
    ORDER BY cnt ASC
') AS result;

-- ====================================================================
-- Test 3: ORDER BY the group key (a property) instead of the aggregate.
-- ====================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Agg271)-[]->(b:Agg271)
    RETURN b.name, count(*) AS cnt
    ORDER BY b.name
') AS result;

-- ====================================================================
-- Test 4: EXPLAIN shows the sort and the limit pushed into the Aggregate.
-- ====================================================================
SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Agg271)-[]->(b:Agg271) RETURN b.name, count(*) AS cnt ORDER BY cnt DESC LIMIT 3') AS result;

-- ====================================================================
-- Test 5: an aggregate without ORDER BY pushes nothing down.  The rows
-- come in whatever order the aggregate emits them, which follows the
-- edge payload's scan order; the outer SQL orders them.
-- ====================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Agg271)-[]->(b:Agg271)
    RETURN b.name, count(*) AS cnt
') AS result ORDER BY result->>'b.name';

-- ====================================================================
-- Test 6: EXPLAIN with ORDER BY but no LIMIT pushes down only the sort.
-- ====================================================================
SELECT * FROM _test_cypher_explain('EXPLAIN MATCH (a:Agg271)-[]->(b:Agg271) RETURN b.name, count(*) AS cnt ORDER BY cnt DESC') AS result;

-- ====================================================================
-- Test 7: the same query again, planned from the plan cache, returns the
-- same rows as Test 1.
-- ====================================================================
SELECT * FROM pdb_cypher('
    MATCH (a:Agg271)-[]->(b:Agg271)
    RETURN b.name, count(*) AS cnt
    ORDER BY cnt DESC
    LIMIT 2
') AS result;

-- Clean up.
SELECT pdb_cypher('MATCH (n:Agg271) DETACH DELETE n');

-- ====================================================================
-- Top N nodes by degree: ORDER BY count(r) DESC LIMIT N over one
-- relationship pattern, counted per start node.
-- ====================================================================

-- Setup: five O426P nodes and ten O426K edges.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT v.* FROM (VALUES
    (42601, 'Person', ARRAY['O426P'], '{"name": "Alice"}'::jsonb, 1),
    (42602, 'Person', ARRAY['O426P'], '{"name": "Bob"}'::jsonb, 1),
    (42603, 'Person', ARRAY['O426P'], '{"name": "Charlie"}'::jsonb, 1),
    (42604, 'Person', ARRAY['O426P'], '{"name": "Diana"}'::jsonb, 1),
    (42605, 'Person', ARRAY['O426P'], '{"name": "Eve"}'::jsonb, 1))
    AS v (node_id, node_type, node_labels, properties, graph_id)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
    (42601, 42601, 42602, 'O426K', 1),
    (42602, 42601, 42603, 'O426K', 1),
    (42603, 42601, 42604, 'O426K', 1),
    (42604, 42601, 42605, 'O426K', 1),
    (42605, 42602, 42603, 'O426K', 1),
    (42606, 42602, 42604, 'O426K', 1),
    (42607, 42602, 42605, 'O426K', 1),
    (42608, 42603, 42604, 'O426K', 1),
    (42609, 42603, 42605, 'O426K', 1),
    (42610, 42604, 42605, 'O426K', 1);

-- The top 3 by out-degree are Alice (4), Bob (3) and Charlie (2).
SELECT * FROM pdb_cypher('
    MATCH (n:O426P)-[r:O426K]->(m) RETURN n.name, count(r) AS deg
    ORDER BY deg DESC LIMIT 3
');

-- Counting the end node, count(m), gives the same degree.
SELECT * FROM pdb_cypher('
    MATCH (n:O426P)-[:O426K]->(m) RETURN n.name, count(m) AS deg
    ORDER BY deg DESC LIMIT 1
');

-- So does count(*).
SELECT * FROM pdb_cypher('
    MATCH (n:O426P)-[:O426K]->(m) RETURN n.name, count(*) AS deg
    ORDER BY deg DESC LIMIT 1
');

-- Ascending order puts Diana (1) and Charlie (2) first; Eve has no outgoing
-- edge, so it has no row.
SELECT * FROM pdb_cypher('
    MATCH (n:O426P)-[r:O426K]->(m) RETURN n.name, count(r) AS deg
    ORDER BY deg ASC LIMIT 2
');

-- In-degree, with the pattern reversed: Eve has 4 incoming edges.
SELECT * FROM pdb_cypher('
    MATCH (n:O426P)<-[r:O426K]-(m) RETURN n.name, count(r) AS deg
    ORDER BY deg DESC LIMIT 1
');

-- Clean up the O426P nodes and O426K edges.
DELETE FROM pdb_edges WHERE edge_id BETWEEN 42601 AND 42610;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 42601 AND 42605;

-- ====================================================================
-- A WHERE on the second MATCH's end node holds when the aggregate groups
-- by that end node.
--
-- The query has this shape:
--   MATCH (...)-[...]->(post)-[:HAS_TAG]->(t:Tag {name:'X'})
--   WITH post
--   MATCH (post)-[:HAS_TAG]->(other:Tag) WHERE other.name <> 'X'
--   RETURN other.name, count(*)
--
-- The WHERE other.name <> 'X' attaches to the Expand as its end-node
-- filter (dst_where_expr), and the aggregate grouped by the end node
-- (try_dst_grouped_pushdown) must apply it: without it, the seed tag
-- appears as a group with an inflated count.
-- ====================================================================
SELECT pdb_cypher('CREATE (p:Agg271W {id: 1})');
SELECT pdb_cypher('CREATE (t:Agg271W {name: "Humayun"})');
SELECT pdb_cypher('CREATE (t:Agg271W {name: "Chile"})');
SELECT pdb_cypher('CREATE (t:Agg271W {name: "Jordan"})');
SELECT pdb_cypher('MATCH (p:Agg271W {id:1}), (t:Agg271W {name:"Humayun"}) CREATE (p)-[:AGG271W_TAG]->(t)');
SELECT pdb_cypher('MATCH (p:Agg271W {id:1}), (t:Agg271W {name:"Chile"})   CREATE (p)-[:AGG271W_TAG]->(t)');
SELECT pdb_cypher('MATCH (p:Agg271W {id:1}), (t:Agg271W {name:"Jordan"})  CREATE (p)-[:AGG271W_TAG]->(t)');

-- The query returns 2 rows, Chile and Jordan, and not Humayun.
SELECT pdb_cypher('
    MATCH (p:Agg271W {id: 1})
    WITH p
    MATCH (p)-[:AGG271W_TAG]->(other:Agg271W)
    WHERE other.name <> ''Humayun''
    RETURN other.name AS tagName, count(*) AS cnt
    ORDER BY cnt DESC, tagName
');

-- ============================================================================
-- An aggregating RETURN honours every ORDER BY key
-- ============================================================================
-- An expression key over a RETURN alias (or a key the planner rewrote to
-- the alias) is evaluated against the aggregate's output row, where a
-- name resolves only through the variable table.  A RETURN alias must be
-- found there as a WITH alias is; otherwise the key reads null on every
-- row and the rows keep their input order.  No graph is needed: the rows
-- come from UNWIND, in the input order 28587302437509, 24189256183395,
-- 5.
\set v194 'UNWIND [{p: 28587302437509, t: ''a'', c: 1}, {p: 28587302437509, t: ''b'', c: 2}, {p: 24189256183395, t: ''a'', c: 3}, {p: 24189256183395, t: ''c'', c: 4}, {p: 5, t: ''a'', c: 5}, {p: 5, t: ''a'', c: 6}, {p: 5, t: ''a'', c: 7}] AS r '
-- A plain alias as the tie-break: 5, 24189..., 28587...
SELECT pdb_cypher(:'v194' || 'RETURN r.p AS personId, count(DISTINCT r.c) AS replyCount ORDER BY replyCount DESC, personId ASC');
-- A function over the alias, with and without LIMIT: the same order.
SELECT pdb_cypher(:'v194' || 'RETURN r.p AS personId, collect(DISTINCT r.t) AS tagNames, count(DISTINCT r.c) AS replyCount ORDER BY replyCount DESC, toInteger(personId) ASC LIMIT 20');
SELECT pdb_cypher(:'v194' || 'RETURN r.p AS personId, count(DISTINCT r.c) AS replyCount ORDER BY replyCount DESC, toInteger(personId) ASC');
-- The function as the only key: 5, 24189..., 28587...
SELECT pdb_cypher(:'v194' || 'RETURN r.p AS personId, count(*) AS c ORDER BY toInteger(personId) ASC');
-- An expression over the group key itself, descending: 5, 28587..., 24189...
SELECT pdb_cypher(:'v194' || 'RETURN r.p AS personId, count(*) AS c ORDER BY c DESC, toInteger(r.p) DESC');
-- A string expression over the alias: 5, 24189..., 28587... (text order).
SELECT pdb_cypher(:'v194' || 'RETURN r.p AS personId, count(*) AS c ORDER BY c DESC, toString(personId) + ''x'' ASC');

-- Clean up the Agg271W nodes and edges.
DELETE FROM pdb_edges WHERE from_node IN (
    SELECT node_id FROM pdb_nodes WHERE 'Agg271W' = ANY(node_labels));
DELETE FROM pdb_nodes WHERE 'Agg271W' = ANY(node_labels);
