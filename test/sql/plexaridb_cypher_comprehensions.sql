-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher Comprehension Tests
-- Tests list comprehensions, collection predicates and map projections.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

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
SELECT pdb_create_node(100, 'Sentinel', '{"name": "S"}'::jsonb);

SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{}'::jsonb);

-- ==============================================================================
-- Test: List comprehension - basic WHERE filter
-- ==============================================================================
SELECT 'Test: list comp WHERE' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [x IN [1,2,3,4,5] WHERE x > 3] AS filtered'
);

-- ==============================================================================
-- Test: List comprehension - map expression
-- ==============================================================================
SELECT 'Test: list comp map expr' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [x IN [1,2,3] | x * x] AS squares'
);

-- ==============================================================================
-- Test: List comprehension - WHERE + map expression
-- ==============================================================================
SELECT 'Test: list comp WHERE + map' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [x IN [1,2,3,4,5] WHERE x > 2 | x * 10] AS result'
);

-- ==============================================================================
-- Test: List comprehension - identity (no filter, no map)
-- ==============================================================================
SELECT 'Test: list comp identity' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [x IN [10,20,30]] AS identity'
);

-- ==============================================================================
-- Test: List comprehension - empty result
-- ==============================================================================
SELECT 'Test: list comp empty result' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [x IN [1,2,3] WHERE x > 10] AS empty'
);

-- ==============================================================================
-- Test: any() predicate - true case
-- ==============================================================================
SELECT 'Test: any() true' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN any(x IN [1,2,3] WHERE x > 2) AS result'
);

-- ==============================================================================
-- Test: any() predicate - false case
-- ==============================================================================
SELECT 'Test: any() false' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN any(x IN [1,2,3] WHERE x > 10) AS result'
);

-- ==============================================================================
-- Test: all() predicate - true case
-- ==============================================================================
SELECT 'Test: all() true' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN all(x IN [1,2,3] WHERE x > 0) AS result'
);

-- ==============================================================================
-- Test: all() predicate - false case
-- ==============================================================================
SELECT 'Test: all() false' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN all(x IN [1,2,3] WHERE x > 2) AS result'
);

-- ==============================================================================
-- Test: none() predicate - true case
-- ==============================================================================
SELECT 'Test: none() true' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN none(x IN [1,2,3] WHERE x > 5) AS result'
);

-- ==============================================================================
-- Test: none() predicate - false case
-- ==============================================================================
SELECT 'Test: none() false' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN none(x IN [1,2,3] WHERE x > 0) AS result'
);

-- ==============================================================================
-- Test: single() predicate - true case
-- ==============================================================================
SELECT 'Test: single() true' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN single(x IN [1,2,3] WHERE x = 2) AS result'
);

-- ==============================================================================
-- Test: single() predicate - false case (multiple match)
-- ==============================================================================
SELECT 'Test: single() false' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN single(x IN [1,2,3] WHERE x > 1) AS result'
);

-- ==============================================================================
-- Test: Map projection - .prop shorthand
-- ==============================================================================
SELECT 'Test: map projection .prop' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n { .name, .age } AS proj ORDER BY n.name'
);

-- ==============================================================================
-- Test: Map projection - key: expr
-- ==============================================================================
SELECT 'Test: map projection key:expr' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n { .name, doubled: n.age * 2 } AS proj ORDER BY n.name'
);

-- ==============================================================================
-- Test: Map projection - wildcard { .* }
-- Copies every property of the source except internal fields (those whose
-- names start with `_`), as Neo4j does.
-- ==============================================================================
SELECT 'Test: map projection wildcard' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n { .* } AS proj ORDER BY n.name'
);

-- ==============================================================================
-- Test: Map projection - wildcard mixed with computed key
-- ==============================================================================
SELECT 'Test: map projection wildcard mixed' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) RETURN n { .*, doubled: n.age * 2 } AS proj ORDER BY n.name'
);

-- ==============================================================================
-- Test: a plain list literal
-- ==============================================================================
SELECT 'Test: regular list' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [1, 2, 3] AS list'
);

-- ==============================================================================
-- Test: an empty list
-- ==============================================================================
SELECT 'Test: empty list' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN [] AS empty'
);

-- ==============================================================================
-- Test: a map literal
-- ==============================================================================
SELECT 'Test: map literal' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN {key: ''val'', num: 42} AS map'
);

-- ==============================================================================
-- Test: list predicate functions
-- ==============================================================================

-- any() is true if any element satisfies the predicate.
SELECT 'Test: any() predicate' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN any(x IN [1,2,3] WHERE x > 2) AS has_gt2, any(x IN [1,2,3] WHERE x > 5) AS has_gt5'
);

-- all() is true if every element satisfies the predicate.
SELECT 'Test: all() predicate' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN all(x IN [1,2,3] WHERE x > 0) AS all_pos, all(x IN [1,2,3] WHERE x > 1) AS all_gt1'
);

-- none() is true if no element satisfies the predicate.
SELECT 'Test: none() predicate' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN none(x IN [1,2,3] WHERE x > 5) AS none_gt5, none(x IN [1,2,3] WHERE x > 2) AS none_gt2'
);

-- single() is true if exactly one element satisfies the predicate.
SELECT 'Test: single() predicate' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN single(x IN [1,2,3] WHERE x = 2) AS one_eq2, single(x IN [1,2,3] WHERE x > 1) AS one_gt1'
);

-- reduce() accumulates over a list.
SELECT 'Test: reduce() accumulator' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reduce(acc = 0, x IN [1,2,3,4] | acc + x) AS sum_result'
);

-- reduce() with string concatenation.
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) RETURN reduce(s = '''', x IN [''a'',''b'',''c''] | s + x) AS concat_result'
);

-- any() and all() in a WHERE clause.
SELECT 'Test: predicates in WHERE' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) WITH [1,2,3,4,5] AS nums WHERE any(x IN nums WHERE x > 4) RETURN nums AS result'
);

-- ==============================================================================
-- Pattern Comprehensions
--
-- [(a)-[:TYPE]->(b) WHERE pred | proj] runs the embedded graph pattern
-- as a subquery, anchored on an outer-bound variable, and returns
-- a list of projections — one element per match.
-- ==============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'PCMP_KNOWS';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 555550001 AND 555559999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 555550001 AND 555559999;

-- alice→bob, alice→carol, bob→carol.  The ids sit in a high range of
-- their own, which the cleanup above deletes by range.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
  (555550001, 'PcmpP', ARRAY['PcmpP']::text[], '{"name":"alice","age":30}'::jsonb, 1),
  (555550002, 'PcmpP', ARRAY['PcmpP']::text[], '{"name":"bob","age":25}'::jsonb, 1),
  (555550003, 'PcmpP', ARRAY['PcmpP']::text[], '{"name":"carol","age":40}'::jsonb, 1),
  (555550004, 'PcmpP', ARRAY['PcmpP']::text[], '{"name":"dave","age":35}'::jsonb, 1);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (555550010001, 555550001, 555550002, 'PCMP_KNOWS', 1),
  (555550010002, 555550001, 555550003, 'PCMP_KNOWS', 1),
  (555550010003, 555550002, 555550003, 'PCMP_KNOWS', 1)
ON CONFLICT DO NOTHING;

-- Test: pattern comprehension over an outer-bound variable.
-- Expected: alice → [bob, carol].
SELECT 'Test: pattern comp — friends of alice' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpP {name:"alice"}) RETURN [(a)-[:PCMP_KNOWS]->(f) | f.name] AS friends'
);

-- Test: pattern comprehension WITH filter.
-- Expected: only the friend with age > 30, i.e. ["carol"].
SELECT 'Test: pattern comp — WHERE filter' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpP {name:"alice"}) RETURN [(a)-[:PCMP_KNOWS]->(f) WHERE f.age > 30 | f.name] AS older_friends'
);

-- Test: a pattern comprehension per row runs once per outer MATCH row and
-- produces a list specific to each row.
-- Expected: alice→[bob,carol], bob→[carol], carol→[], dave→[].
SELECT 'Test: pattern comp — per-row' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpP) RETURN a.name AS person, [(a)-[:PCMP_KNOWS]->(f) | f.name] AS knows ORDER BY person'
);

-- Test: size() over a pattern comprehension counts the matches.
-- Expected: alice→2, bob→1, carol→0, dave→0.
SELECT 'Test: size() over pattern comp' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpP) RETURN a.name AS person, size([(a)-[:PCMP_KNOWS]->(f) | f]) AS friend_count ORDER BY person'
);

-- Test: a pattern comprehension returning a literal, used as an existence
-- probe.  Expected: alice→[1,1], bob→[1], carol→[], dave→[].
SELECT 'Test: pattern comp — literal projection' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpP) RETURN a.name AS person, [(a)-[:PCMP_KNOWS]->(f) | 1] AS markers ORDER BY person'
);

-- Test: a pattern comprehension filter that references an outer variable:
-- "friends with the same age as me".  No pair in this data has matching
-- ages, so every result is empty; the statement checks that the outer
-- variable is bound inside the embedded pattern's WHERE.
SELECT 'Test: pattern comp — outer-var ref in filter' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpP) RETURN a.name AS me, [(a)-[:PCMP_KNOWS]->(f) WHERE f.age = a.age | f.name] AS same_age_friends ORDER BY me'
);

-- Clean up the pattern comprehension test nodes.
DELETE FROM pdb_edges WHERE edge_type = 'PCMP_KNOWS';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 555550001 AND 555559999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 555550001 AND 555559999;

-- ==============================================================================
-- Variable-length pattern comprehensions
--
-- [(a)-[:TYPE*MIN..MAX]->(b) | proj] expands paths of any length in
-- [MIN, MAX] from the anchor, through a recursive CTE: every node within
-- MIN to MAX hops is returned, not only the 1-hop neighbours.
-- ==============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'PCMP_VL';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 555560001 AND 555569999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 555560001 AND 555569999;

-- alice→bob→carol→dave→erin (chain of 4 edges).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id) VALUES
  (555560001, 'PcmpVL', ARRAY['PcmpVL']::text[], '{"name":"alice"}'::jsonb, 1),
  (555560002, 'PcmpVL', ARRAY['PcmpVL']::text[], '{"name":"bob"}'::jsonb, 1),
  (555560003, 'PcmpVL', ARRAY['PcmpVL']::text[], '{"name":"carol"}'::jsonb, 1),
  (555560004, 'PcmpVL', ARRAY['PcmpVL']::text[], '{"name":"dave"}'::jsonb, 1),
  (555560005, 'PcmpVL', ARRAY['PcmpVL']::text[], '{"name":"erin"}'::jsonb, 1);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (555560100001, 555560001, 555560002, 'PCMP_VL', 1),
  (555560100002, 555560002, 555560003, 'PCMP_VL', 1),
  (555560100003, 555560003, 555560004, 'PCMP_VL', 1),
  (555560100004, 555560004, 555560005, 'PCMP_VL', 1)
ON CONFLICT DO NOTHING;

-- Test: *1..2 — alice's 1-hop and 2-hop reachable nodes.
-- Expected: [bob, carol] (1-hop=bob, 2-hop=carol).
SELECT 'Test: var-len pattern comp *1..2' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpVL {name:"alice"}) RETURN [(a)-[:PCMP_VL*1..2]->(b) | b.name] AS reach'
);

-- Test: *1..3.  Expected: [bob, carol, dave].
SELECT 'Test: var-len pattern comp *1..3' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpVL {name:"alice"}) RETURN [(a)-[:PCMP_VL*1..3]->(b) | b.name] AS reach'
);

-- Test: *2..3 (multi-hop only, skipping the immediate neighbours).
-- Expected: [carol, dave].
SELECT 'Test: var-len pattern comp *2..3' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpVL {name:"alice"}) RETURN [(a)-[:PCMP_VL*2..3]->(b) | b.name] AS reach'
);

-- Test: *1..3 with WHERE filter.  Expected: [bob, dave] (carol filtered).
SELECT 'Test: var-len pattern comp + WHERE' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (a:PcmpVL {name:"alice"}) RETURN [(a)-[:PCMP_VL*1..3]->(b) WHERE b.name <> "carol" | b.name] AS reach'
);

-- Clean up the variable-length test nodes.
DELETE FROM pdb_edges WHERE edge_type = 'PCMP_VL';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 555560001 AND 555569999;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 555560001 AND 555569999;

-- ==============================================================================
-- A pattern comprehension with both ends bound counts its matches
-- ==============================================================================
-- A comprehension anchored on its bound start compares the far end with
-- the bound end, so it counts only the paths to e, not every path from s.
-- A WITH alias referenced only inside a comprehension's pattern
-- (`WITH startNode(r) AS s ... size([(s)-->(e) | 1])`) stays a live
-- variable, so the comprehension reads its anchor instead of a null and an
-- empty list.
-- The data: s replies to two posts by e and two by t, e to one by s.
-- The same statements run before a store build (SQL through SPI) and
-- after it (reading the store).
SELECT pdb_cypher('CREATE (s:V193P {id: 1})-[:V193KNOWS]->(e:V193P {id: 2}), (t:V193P {id: 3}), (s)-[:V193KNOWS]->(t),
 (c1:V193C {id: 10})-[:V193CREATOR]->(s), (c1)-[:V193REPLY]->(m1:V193M {id: 100}), (m1)-[:V193CREATOR]->(e),
 (c2:V193C {id: 11})-[:V193CREATOR]->(s), (c2)-[:V193REPLY]->(m2:V193M {id: 101}), (m2)-[:V193CREATOR]->(e),
 (c3:V193C {id: 12})-[:V193CREATOR]->(e), (c3)-[:V193REPLY]->(m3:V193M {id: 102}), (m3)-[:V193CREATOR]->(s),
 (c4:V193C {id: 13})-[:V193CREATOR]->(s), (c4)-[:V193REPLY]->(m4:V193M {id: 103}), (m4)-[:V193CREATOR]->(t),
 (c5:V193C {id: 14})-[:V193CREATOR]->(s), (c5)-[:V193REPLY]->(m5:V193M {id: 104}), (m5)-[:V193CREATOR]->(t)') IS NOT NULL AS v193_fixture;

\set v193_three 'MATCH (s:V193P {id: 1}), (e:V193P {id: 2}) RETURN size([(s)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(e) | 1]) AS se, size([(e)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(s) | 1]) AS es'
\set v193_one 'MATCH (s:V193P {id: 1}), (e:V193P {id: 2}) RETURN size([(s)-[:V193KNOWS]->(e) | 1]) AS one_bound, size([(s)-[:V193KNOWS]->(x) | 1]) AS one_free, size([(s)-[:V193KNOWS*1..2]->(e) | 1]) AS vl_bound, size([(s)-[:V193KNOWS*1..2]->(x) | 1]) AS vl_free'
\set v193_alias 'MATCH (s:V193P {id: 1})-[r:V193KNOWS]->(e:V193P {id: 2}) WITH startNode(r) AS s2, endNode(r) AS e2 RETURN size([(s2)-[:V193KNOWS]->(e2) | 1]) AS one, size([(s2)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(e2) | 1]) AS three'
\set v193_ic14 'MATCH path = allShortestPaths((person1:V193P {id: 1})-[:V193KNOWS*0..]-(person2:V193P {id: 2})) WITH path, [n IN nodes(path) | n.id] AS personIdsInPath UNWIND relationships(path) AS r WITH personIdsInPath, startNode(r) AS s, endNode(r) AS e WITH personIdsInPath, size([(s)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(e) | 1]) + size([(e)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(s) | 1]) AS w1, size([(s)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193C)-[:V193CREATOR]->(e) | 1]) + size([(e)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193C)-[:V193CREATOR]->(s) | 1]) AS w2 WITH personIdsInPath, sum(w1) * 1.0 + sum(w2) * 0.5 AS pathWeight RETURN personIdsInPath, pathWeight ORDER BY pathWeight DESC'

-- Before the store build.  Expected: se 2 / es 1; one_bound 1, one_free 2,
-- vl_bound 1, vl_free 2; the aliases 1 / 2; the weighted shortest-path
-- query 3.0 (2 + 1 post replies).
SELECT pdb_cypher(:'v193_three');
SELECT pdb_cypher(:'v193_one');
SELECT pdb_cypher(:'v193_alias');
SELECT pdb_cypher(:'v193_ic14');
-- After the store build: the same answers.
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
SELECT pdb_cypher(:'v193_three');
SELECT pdb_cypher(:'v193_one');
SELECT pdb_cypher(:'v193_alias');
SELECT pdb_cypher(:'v193_ic14');
-- A statement that fills the comprehension memo (cached comprehension
-- results, keyed by expression pointer) and then errors must not leave
-- its entries for the next statement: the plan cache hands the same text
-- the same expression pointers, so the memo is cleared before execution
-- as well as after.  The erroring statement runs twice (the second must
-- fail the same way, not read the first's cached Datum from freed
-- memory), then the answer.  The error is an integer divided by zero; a
-- float divided by zero is an infinity, no error.
\set v193_ic14_err 'MATCH path = allShortestPaths((person1:V193P {id: 1})-[:V193KNOWS*0..]-(person2:V193P {id: 2})) WITH path, [n IN nodes(path) | n.id] AS personIdsInPath UNWIND relationships(path) AS r WITH personIdsInPath, startNode(r) AS s, endNode(r) AS e WITH personIdsInPath, size([(s)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(e) | 1]) + size([(e)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193M)-[:V193CREATOR]->(s) | 1]) AS w1, size([(s)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193C)-[:V193CREATOR]->(e) | 1]) + size([(e)<-[:V193CREATOR]-(:V193C)-[:V193REPLY]->(:V193C)-[:V193CREATOR]->(s) | 1]) AS w2 WITH personIdsInPath, sum(w1) * 1.0 + sum(w2) * 0.5 AS pathWeight RETURN personIdsInPath, toInteger(pathWeight) / 0 AS boom ORDER BY pathWeight DESC'
SELECT pdb_cypher(:'v193_ic14_err');
SELECT pdb_cypher(:'v193_ic14_err');
SELECT pdb_cypher(:'v193_ic14');
SELECT pdb_cypher('MATCH (n) WHERE n:V193P OR n:V193C OR n:V193M DETACH DELETE n') IS NOT NULL AS v193_cleanup;

-- ==============================================================================
-- A comprehension with both ends bound answers what the same MATCH answers,
-- before and after the store is built and on every row of an UNWIND
-- ==============================================================================
-- s (9196001) wrote four comments, two replying to posts by e (9196002) and
-- two to posts by t (9196003); e wrote one comment replying to a post by s.
-- From s the pattern reads four comments, from e it reads two posts, so a
-- planner that drives the walk from the cheaper end starts at e; either end
-- must give the same counts.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9196001, 'V196P', ARRAY['V196P'], '{"id": 1}'), (9196002, 'V196P', ARRAY['V196P'], '{"id": 2}'), (9196003, 'V196P', ARRAY['V196P'], '{"id": 3}'),
       (9196011, 'V196C', ARRAY['V196C'], '{}'), (9196012, 'V196C', ARRAY['V196C'], '{}'), (9196013, 'V196C', ARRAY['V196C'], '{}'), (9196014, 'V196C', ARRAY['V196C'], '{}'), (9196015, 'V196C', ARRAY['V196C'], '{}'),
       (9196021, 'V196M', ARRAY['V196M'], '{}'), (9196022, 'V196M', ARRAY['V196M'], '{}'), (9196023, 'V196M', ARRAY['V196M'], '{}'), (9196024, 'V196M', ARRAY['V196M'], '{}'), (9196025, 'V196M', ARRAY['V196M'], '{}');
SELECT count(pdb_create_edge(c, p, 'V196CREATOR', '{}'::jsonb)) AS v196_creators
FROM (VALUES (9196011, 9196001), (9196012, 9196001), (9196014, 9196001), (9196015, 9196001), (9196013, 9196002),
             (9196021, 9196002), (9196022, 9196002), (9196023, 9196001), (9196024, 9196003), (9196025, 9196003)) AS x(c, p);
SELECT count(pdb_create_edge(c, m, 'V196REPLY', '{}'::jsonb)) AS v196_replies
FROM (VALUES (9196011, 9196021), (9196012, 9196022), (9196013, 9196023), (9196014, 9196024), (9196015, 9196025)) AS x(c, m);
-- The MATCH counts the comprehension must equal: 2 and 1.
--
-- The pattern repeats V196CREATOR, so one edge could serve two of its
-- hops.  Such a comprehension is planned as a MATCH
-- (cypher_pattern_needs_match), which keeps its relationships distinct.
-- The shortcuts that keep no two relationships distinct (the SQL assembly,
-- its anchor choice, the native count and its memo) serve only patterns
-- whose hops cannot share an edge (every hop directed, one type each, all
-- different), so the plan here is the MATCH's.
SELECT pdb_cypher('MATCH (s:V196P {id: 1})<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(e:V196P {id: 2}) RETURN count(*) AS se');
SELECT pdb_cypher('MATCH (e:V196P {id: 2})<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(s:V196P {id: 1}) RETURN count(*) AS es');
-- Before the store is built (the edges are in the delta): 2 and 1.
SELECT pdb_cypher('MATCH (s:V196P {id: 1}), (e:V196P {id: 2})
                   RETURN size([(s)<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(e) | 1]) AS se,
                          size([(e)<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(s) | 1]) AS es');
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
-- With the store built, on each row of an UNWIND: 2 and 1.
SELECT pdb_cypher('UNWIND [1, 2] AS k MATCH (s:V196P {id: 1}), (e:V196P {id: 2})
                   RETURN k, size([(s)<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(e) | 1]) AS se,
                             size([(e)<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(s) | 1]) AS es');
-- A map that is not a literal: one element per path.
SELECT pdb_cypher('MATCH (s:V196P {id: 1}), (e:V196P {id: 2})
                   RETURN [(s)<-[:V196CREATOR]-(:V196C)-[:V196REPLY]->(:V196M)-[:V196CREATOR]->(e) | id(e) > 0] AS flags');
DELETE FROM pdb_edges WHERE from_node BETWEEN 9196001 AND 9196099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 9196001 AND 9196099;
DO $$ BEGIN PERFORM public.test_store_build(); END $$;

-- ==============================================================================
-- A comprehension nested in another's WHERE or map, or in a path
-- comprehension.  The inner comprehension runs its own SPI statement,
-- which replaces SPI_tuptable and SPI_processed, so the outer one must
-- not read its rows from them while the inner runs: it would see one
-- match where three are right.  Each form runs three times in one
-- session, beside the same figures with the inner comprehension in a WITH.
-- The data: a knows b1..b4; b1 likes two posts, b2 none, b3 one, b4 three.
-- The labels W271Q, W271QM, W271QK and W271QL and the ids 92710xx belong
-- to this section.
-- ==============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9271000 + g, 'W271Q', ARRAY['W271Q'], jsonb_build_object('id', g) FROM generate_series(0, 4) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9271010 + g, 'W271QM', ARRAY['W271QM'], jsonb_build_object('id', 10 + g) FROM generate_series(1, 6) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9271020 + g, 9271000, 9271000 + g, 'W271QK', '{}' FROM generate_series(1, 4) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (9271031, 9271001, 9271011, 'W271QL', '{}'), (9271032, 9271001, 9271012, 'W271QL', '{}'),
 (9271033, 9271003, 9271013, 'W271QL', '{}'),
 (9271034, 9271004, 9271014, 'W271QL', '{}'), (9271035, 9271004, 9271015, 'W271QL', '{}'),
 (9271036, 9271004, 9271016, 'W271QL', '{}');
-- The figures with the inner comprehension in a WITH: 3 liking friends
-- (ids 1, 3 and 4, summing to 8) and 6 likes in all.
SELECT r AS w271_with_where FROM pdb_cypher('MATCH (a:W271Q {id: 0})-[:W271QK]->(b) WITH b, size([(b)-[:W271QL]->(y) | y]) AS s WHERE s > 0 RETURN count(b) AS n, sum(b.id) AS ids') r;
SELECT r AS w271_with_map FROM pdb_cypher('MATCH (a:W271Q {id: 0})-[:W271QK]->(b) RETURN sum(size([(b)-[:W271QL]->(y) | y])) AS n') r;
CREATE TEMP TABLE w271_q (o int, q text);
INSERT INTO w271_q VALUES
 (1, 'MATCH (a:W271Q {id: 0}) RETURN size([(a)-[:W271QK]->(b) WHERE size([(b)-[:W271QL]->(y) | y]) > 0 | b.id]) AS n'),
 (2, 'MATCH (a:W271Q {id: 0}) RETURN reduce(t = 0, v IN [(a)-[:W271QK]->(b) WHERE size([(b)-[:W271QL]->(y) | y]) > 0 | b.id] | t + v) AS n'),
 (3, 'MATCH (a:W271Q {id: 0}) RETURN reduce(t = 0, v IN [(a)-[:W271QK]->(b) | size([(b)-[:W271QL]->(y) | y])] | t + v) AS n'),
 (4, 'MATCH (a:W271Q {id: 0}) RETURN size([p = (a)-[:W271QK]->(b) WHERE size([(b)-[:W271QL]->(y) | y]) > 0 | length(p)]) AS n');
SELECT q.o, k, r::text AS w271_nested FROM w271_q q, generate_series(1, 3) k, LATERAL pdb_cypher(q.q) r ORDER BY q.o, k;
DROP TABLE w271_q;
DELETE FROM pdb_edges WHERE edge_type IN ('W271QK', 'W271QL');
DELETE FROM pdb_nodes WHERE node_type IN ('W271Q', 'W271QM');

-- ==============================================================================
-- A map projection applies to a variable alone, as in Neo4j 5: `m {.a}`,
-- which a property or a subscript may follow.  On a literal, a property, a
-- subscript, a parenthesised expression or another projection it is a
-- syntax error, and so is a map after a relationship's WHERE.
-- ==============================================================================
CREATE FUNCTION w338_parse(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(x::text, ', ') INTO r FROM pdb_cypher(q) x;
    RETURN 'accepted: ' || coalesce(r, '(no rows)');
EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'Cypher parse error:%' THEN
        RETURN 'parse error';
    END IF;
    RETURN 'error: ' || SQLERRM;
END $$;
SELECT ord, q, w338_parse(q) AS answer FROM (VALUES
    -- on a variable
    (1, $q$WITH {a: 1, b: 2} AS m RETURN m {.a} AS x$q$),
    (2, $q$WITH {a: 1} AS m RETURN m {.a}.a AS x$q$),
    (3, $q$WITH {a: 1} AS m RETURN m {.a}['a'] AS x$q$),
    (4, $q$WITH {a: 1} AS m RETURN [m {.a}] AS x$q$),
    (5, $q$WITH {a: 1} AS m RETURN m {.*, b: 2} AS x$q$),
    (6, $q$WITH {a: 1} AS m RETURN m{a: m.a + 1} AS x$q$),
    -- on anything else
    (11, $q$RETURN 0 {w: 1} AS x$q$),
    (12, $q$RETURN {a: 1} {.a} AS x$q$),
    (13, $q$WITH {a: {b: 1}} AS m RETURN m.a {.b} AS x$q$),
    (14, $q$WITH [{a: 1}] AS l RETURN l[0] {.a} AS x$q$),
    (15, $q$WITH {a: 1} AS m RETURN (m) {.a} AS x$q$),
    (16, $q$WITH {a: 1} AS m RETURN m {.a} {.a} AS x$q$),
    (17, $q$WITH {a: 1} AS m RETURN toString(m) {.a} AS x$q$),
    (18, $q$MATCH (n)-[r WHERE r.w > 0 {w: 1}]->() RETURN n$q$)
) AS t(ord, q) ORDER BY ord;
DROP FUNCTION w338_parse(text);

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_comprehensions tests completed' as status;
