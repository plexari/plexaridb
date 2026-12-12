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
-- Pattern rewriting
-- ==============================================================================
-- Holds three behaviours of how patterns are rewritten:
-- a relationship pattern with several types matches every type it names;
-- a pattern comprehension accepts a pattern of several hops;
-- an undirected VarExpand reaches its own source node around a cycle.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate: TRUNCATE ... CASCADE empties every graph table in one
-- statement, so no edge left by an earlier test in a shared database can
-- reach these MATCHes.
TRUNCATE pdb_edge_scope, pdb_edge_payload, pdb_edges_topology, pdb_node_graphs, pdb_nodes CASCADE;
-- Build the store fresh so the variable-length MATCHes below read only
-- this file's edges.
SELECT pdb_memory_cleanup();
SELECT public.test_store_build();
RESET client_min_messages;

-- The test graph: three people in a KNOWS triangle, two companies and a
-- city.
SELECT pdb_create_node(300, 'Person', '{"name": "Alice"}'::jsonb);
SELECT pdb_create_node(301, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(302, 'Person', '{"name": "Charlie"}'::jsonb);
SELECT pdb_create_node(303, 'Company', '{"name": "TechCorp"}'::jsonb);
SELECT pdb_create_node(304, 'Company', '{"name": "DataCo"}'::jsonb);
SELECT pdb_create_node(305, 'City', '{"name": "NYC"}'::jsonb);

-- KNOWS edges
SELECT pdb_create_edge(300, 301, 'KNOWS', '{}'::jsonb);     -- Alice->Bob
SELECT pdb_create_edge(301, 302, 'KNOWS', '{}'::jsonb);     -- Bob->Charlie
SELECT pdb_create_edge(302, 300, 'KNOWS', '{}'::jsonb);     -- Charlie->Alice closes the cycle

-- WORKS_AT edges
SELECT pdb_create_edge(300, 303, 'WORKS_AT', '{}'::jsonb);  -- Alice->TechCorp
SELECT pdb_create_edge(301, 304, 'WORKS_AT', '{}'::jsonb);  -- Bob->DataCo

-- LOCATED_IN edges
SELECT pdb_create_edge(303, 305, 'LOCATED_IN', '{}'::jsonb); -- TechCorp->NYC
SELECT pdb_create_edge(304, 305, 'LOCATED_IN', '{}'::jsonb); -- DataCo->NYC

-- One LIKES edge, for the tests of several types.
SELECT pdb_create_edge(300, 302, 'LIKES', '{}'::jsonb);     -- Alice->Charlie

RESET client_min_messages;

-- ==============================================================================
-- A relationship pattern with several types
-- ==============================================================================

-- Test 1: a MATCH over KNOWS|LIKES returns the targets of both types.
-- Alice KNOWS Bob and LIKES Charlie, so the result is Bob and Charlie.
SELECT 'Test 1: Multi-type edge MATCH' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS|:LIKES]->(b:Person)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- Test 2: a single type matches only that type.
SELECT 'Test 2: Single-type regression' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS]->(b)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- Test 3: three types (KNOWS, LIKES, WORKS_AT).
-- Alice-[:KNOWS]->Bob, Alice-[:LIKES]->Charlie, Alice-[:WORKS_AT]->TechCorp
SELECT 'Test 3: Three-type edge' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS|:LIKES|:WORKS_AT]->(b)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- Test 4: several types in an EXISTS subquery.  Alice has outgoing KNOWS
-- and LIKES edges to Person nodes, Bob a KNOWS edge to Charlie, and
-- Charlie a KNOWS edge to Alice, so all three match.
SELECT 'Test 4: Multi-type EXISTS' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (p:Person)
    WHERE EXISTS { (p)-[:KNOWS|:LIKES]->(:Person) }
    RETURN p.name AS name
    ORDER BY p.name
') AS r;

-- Test 5: several types in a COUNT subquery.  Alice KNOWS Bob and LIKES
-- Charlie, so the count is 2.
SELECT 'Test 5: Multi-type COUNT' AS test_description;
SELECT r->>'cnt' AS cnt
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})
    RETURN COUNT { (a)-[:KNOWS|:LIKES]->() } AS cnt
') AS r;

-- Test 6: several types in a variable-length relationship.
SELECT 'Test 6: Multi-type VarExpand' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS|:LIKES*1..1]->(b:Person)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- ==============================================================================
-- A pattern comprehension of several hops
-- ==============================================================================

-- Test 7: a pattern comprehension of one hop.
SELECT 'Test 7: Pattern comp 1-hop regression' AS test_description;
SELECT r->>'friends' AS friends
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})
    RETURN [(a)-[:KNOWS]->(b:Person) | b.name] AS friends
') AS r;

-- Test 8: a pattern comprehension of two hops:
-- Alice-[:WORKS_AT]->TechCorp-[:LOCATED_IN]->NYC
SELECT 'Test 8: Pattern comp 2-hop' AS test_description;
SELECT r->>'cities' AS cities
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})
    RETURN [(a)-[:WORKS_AT]->(c:Company)-[:LOCATED_IN]->(city:City) | city.name] AS cities
') AS r;

-- Test 9: a pattern comprehension of two hops through a person:
-- Alice-[:KNOWS]->Bob-[:WORKS_AT]->DataCo
SELECT 'Test 9: Pattern comp 2-hop via person' AS test_description;
SELECT r->>'companies' AS companies
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})
    RETURN [(a)-[:KNOWS]->(b:Person)-[:WORKS_AT]->(c:Company) | c.name] AS companies
') AS r;

-- ==============================================================================
-- An undirected VarExpand and its source node
-- ==============================================================================

-- Test 10: a directed VarExpand reaches Bob at depth 1
-- (Alice-[:KNOWS]->Bob) and Charlie at depth 2 (through Bob).
SELECT 'Test 10: VarExpand directed regression' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS*1..2]->(b:Person)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- Test 11: an undirected VarExpand around a cycle back to its source.
-- The KNOWS edges are Alice->Bob, Bob->Charlie and Charlie->Alice, so
-- undirected, Alice's neighbours at depth 1 are Bob and Charlie.  Alice
-- herself appears, reached around the triangle at depth 3.
SELECT 'Test 11: VarExpand BOTH with cycle' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS*1..3]-(b)
    RETURN DISTINCT b.name AS name
    ORDER BY b.name
') AS r;

-- Test 11b: an undirected VarExpand with an exact bound on a cycle keeps
-- every row.  Under trail semantics (no relationship twice in a path), the
-- two-edge undirected trails from Alice over the KNOWS triangle end at Bob
-- (via Charlie) and Charlie (via Bob): one row each, with no DISTINCT.  A
-- BFS that tracks visited nodes would drop or invent endpoints here.
SELECT 'Test 11b: VarExpand BOTH exact *2..2 multiplicity' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS*2..2]-(b)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- Test 11c: the three-edge undirected trails return to the source both
-- ways around the triangle, so Alice appears exactly twice.
SELECT 'Test 11c: VarExpand BOTH exact *3..3 returns source twice' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS*3..3]-(b)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- Test 11d: with the range *1..3 every endpoint appears exactly twice
-- (each trail has a mirror trail the other way around the cycle).
SELECT 'Test 11d: VarExpand BOTH *1..3 multiplicity' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-[:KNOWS*1..3]-(b)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- ==============================================================================
-- A relationship pattern with no type matches every type
-- ==============================================================================
SELECT 'Test 12: Wildcard edge type' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Person {name: "Alice"})-->(b)
    RETURN b.name AS name
    ORDER BY b.name
') AS r;

-- ==============================================================================
-- Pushing DISTINCT down does not collapse rows by the Expand's destination
-- while the projection still reads the Expand's source
-- ==============================================================================
-- Two friends of p work at the same company.  RETURN DISTINCT f.name
-- yields both friends; pushing DISTINCT down as DISTINCT ON the
-- destination's node_id would keep one arbitrary row per company.
SET client_min_messages TO warning;
SELECT pdb_create_node(310, 'PBDistinct', '{"name": "p"}'::jsonb);
SELECT pdb_create_node(311, 'PBDistinct', '{"name": "f1"}'::jsonb);
SELECT pdb_create_node(312, 'PBDistinct', '{"name": "f2"}'::jsonb);
SELECT pdb_create_node(313, 'PBDistinctCo', '{"name": "co"}'::jsonb);
SELECT pdb_create_edge(310, 311, 'PB_KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(310, 312, 'PB_KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(311, 313, 'PB_WORKS', '{}'::jsonb);
SELECT pdb_create_edge(312, 313, 'PB_WORKS', '{}'::jsonb);
RESET client_min_messages;

SELECT 'Test 13: DISTINCT projects expand source, not destination' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (p:PBDistinct {name: "p"})-[:PB_KNOWS*1..2]-(f)-[:PB_WORKS]->(c)
    RETURN DISTINCT f.name AS name
    ORDER BY name
') AS r;

-- The same shape with a single hop.
SELECT 'Test 13b: single-hop DISTINCT on expand source' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (p:PBDistinct {name: "p"})-[:PB_KNOWS]-(f)-[:PB_WORKS]->(c)
    RETURN DISTINCT f.name AS name
    ORDER BY name
') AS r;

-- A projection of the destination alone, the shape the pushdown is for,
-- still gives one row.
SELECT 'Test 13c: DISTINCT on expand destination still dedups' AS test_description;
SELECT r->>'name' AS name
FROM pdb_cypher('
    MATCH (p:PBDistinct {name: "p"})-[:PB_KNOWS]-(f)-[:PB_WORKS]->(c)
    RETURN DISTINCT c.name AS name
') AS r;

-- ==============================================================================
-- An inline-property MATCH on a value containing a double quote
-- ==============================================================================
-- The executor writes an inline property as a
-- `properties @> '{...}'::jsonb` containment literal.  The value and key
-- are JSON-escaped there: a `"` or `\` spliced in bare would make
-- malformed JSON ({"q":"a "b""}) and an error, and would open a path for
-- injection.  The node matches by its quoted value.
SELECT pdb_create_node(360, 'PBQuote', '{"q": "a \"b\" c"}'::jsonb);
SELECT public.test_store_build();

SELECT 'Test 14: MATCH on a property value containing a double quote' AS test_description;
SELECT r->>'q' AS q
FROM pdb_cypher('MATCH (n:PBQuote {q: "a \"b\" c"}) RETURN n.q AS q') AS r;

-- A backslash in the value survives the containment literal too.
SELECT pdb_create_node(361, 'PBQuote', '{"q": "x\\y"}'::jsonb);
SELECT public.test_store_build();
SELECT 'Test 14b: MATCH on a property value containing a backslash' AS test_description;
SELECT r->>'q' AS q
FROM pdb_cypher('MATCH (n:PBQuote {q: "x\\y"}) RETURN n.q AS q') AS r;

-- ==============================================================================
-- A relationship pattern's per-source sample, -[:T LIMIT n]->, holds on
-- every path: each source yields exactly min(n, degree) rows.  The fast
-- paths that build their own rows (the fused scan and Expand, the fused
-- VarExpand and Expand) decline a sampled hop, so a path that keeps the
-- sample answers it.  Which neighbours
-- are kept is unordered, so only the per-source counts are checked.  A
-- variable-length pattern has no defined sample and is refused.
-- Persons V83P 1..20: person g knows the next 1 + g % 4 persons (mod 20).
-- ==============================================================================
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 983300 + g, 'V83P', ARRAY['V83P'], jsonb_build_object('id', g)
FROM generate_series(1, 20) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 983400 + g * 10 + d, 983300 + g, 983300 + ((g + d - 1) % 20) + 1, 'V83K'
FROM generate_series(1, 20) g, generate_series(1, 1 + g % 4) d;
SELECT public.test_store_build() IS NOT NULL AS v83_built;
RESET client_min_messages;

-- The out-degree of each person.
CREATE TEMP TABLE v83_deg AS
SELECT from_node - 983300 AS id, count(*) AS deg
FROM pdb_edges WHERE edge_type = 'V83K' GROUP BY 1;

CREATE TEMP TABLE v83 (setting text, shape text, got text, want text);
CREATE FUNCTION pg_temp.v83_run(setting text) RETURNS void LANGUAGE plpgsql AS $F$
DECLARE n int;
BEGIN
  FOREACH n IN ARRAY ARRAY[1, 2, 9] LOOP
    -- Rows per source, counted from the rows themselves.
    INSERT INTO v83 SELECT setting, 'rows per source, LIMIT ' || n,
      (SELECT string_agg(id || ':' || c, ',' ORDER BY id) FROM (
         SELECT (r->>'a')::int AS id, count(*) AS c
         FROM pdb_cypher(format('MATCH (a:V83P)-[:V83K LIMIT %s]->(b) RETURN a.id AS a, b.id AS b', n)) r
         GROUP BY 1) x),
      (SELECT string_agg(id || ':' || least(n, deg), ',' ORDER BY id) FROM v83_deg);
    INSERT INTO v83 SELECT setting, 'count, LIMIT ' || n,
      (SELECT r->>'c' FROM pdb_cypher(format('MATCH (a:V83P)-[:V83K LIMIT %s]->(b) RETURN count(*) AS c', n)) r),
      (SELECT sum(least(n, deg))::text FROM v83_deg);
    INSERT INTO v83 SELECT setting, 'grouped count, LIMIT ' || n,
      (SELECT string_agg((r->>'a') || ':' || (r->>'c'), ',' ORDER BY (r->>'a')::int)
       FROM pdb_cypher(format('MATCH (a:V83P)-[:V83K LIMIT %s]->(b) RETURN a.id AS a, count(b) AS c', n)) r),
      (SELECT string_agg(id || ':' || least(n, deg), ',' ORDER BY id) FROM v83_deg);
  END LOOP;
  -- One source, an incoming sample, and count(r).
  INSERT INTO v83 SELECT setting, 'one source',
    (SELECT r->>'c' FROM pdb_cypher('MATCH (a:V83P {id: 4})-[:V83K LIMIT 2]->(b) RETURN count(*) AS c') r),
    (SELECT least(2, deg)::text FROM v83_deg WHERE id = 4);
  INSERT INTO v83 SELECT setting, 'incoming',
    (SELECT r->>'c' FROM pdb_cypher('MATCH (a:V83P {id: 5})<-[:V83K LIMIT 1]-(b) RETURN count(*) AS c') r),
    '1';
  INSERT INTO v83 SELECT setting, 'count(r)',
    (SELECT r->>'c' FROM pdb_cypher('MATCH (a:V83P {id: 4})-[r:V83K LIMIT 2]->(b) RETURN count(r) AS c') r),
    (SELECT least(2, deg)::text FROM v83_deg WHERE id = 4);
  -- A sample at the first hop of a chain: 2 b's, each with all its c's.
  INSERT INTO v83 SELECT setting, 'chain, first hop',
    (SELECT count(*)::text FROM pdb_cypher('MATCH (a:V83P {id: 3})-[:V83K LIMIT 2]->(b)-[:V83K]->(c) RETURN b.id AS b, c.id AS c') r),
    (SELECT (count(*) = 2 AND bool_and(true))::text FROM (SELECT 1) x WHERE false);
  -- A sample in the middle: every b, then 1 c each, then all of that c's
  -- d's.
  INSERT INTO v83 SELECT setting, 'chain, middle hop, per b',
    (SELECT string_agg(b || ':' || c, ',' ORDER BY b) FROM (
       SELECT (r->>'b')::int AS b, count(DISTINCT r->>'c') AS c
       FROM pdb_cypher('MATCH (a:V83P {id: 3})-[:V83K]->(b)-[:V83K LIMIT 1]->(c)-[:V83K]->(d) RETURN b.id AS b, c.id AS c, d.id AS d') r
       GROUP BY 1) x),
    (SELECT string_agg(id || ':1', ',' ORDER BY id) FROM v83_deg
     WHERE id IN (SELECT to_node - 983300 FROM pdb_edges WHERE edge_type = 'V83K' AND from_node = 983303));
END $F$;
DO $D$
BEGIN
  PERFORM pg_temp.v83_run('defaults');
  PERFORM set_config('plexaridb.count_store_paths', 'off', true);
  PERFORM pg_temp.v83_run('count_store_paths off');
  PERFORM set_config('plexaridb.count_store_paths', 'on', true);
  PERFORM set_config('plexaridb.exec_native_chain', 'off', true);
  PERFORM pg_temp.v83_run('exec_native_chain off');
END $D$;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE got IS NOT DISTINCT FROM want) AS matching
FROM v83 WHERE shape <> 'chain, first hop' GROUP BY shape ORDER BY shape COLLATE "C";
SELECT setting, shape, got, want FROM v83
WHERE shape <> 'chain, first hop' AND got IS DISTINCT FROM want ORDER BY setting, shape;
-- The first-hop chain: each of the two sampled b's brings all its c's,
-- so the row count is the sum of two of a's neighbours' degrees.
SELECT setting, got::int BETWEEN (SELECT min(d1.deg) * 2 FROM v83_deg d1
                                  WHERE d1.id IN (SELECT to_node - 983300 FROM pdb_edges
                                                  WHERE edge_type = 'V83K' AND from_node = 983303))
                         AND (SELECT max(d1.deg) * 2 FROM v83_deg d1
                              WHERE d1.id IN (SELECT to_node - 983300 FROM pdb_edges
                                              WHERE edge_type = 'V83K' AND from_node = 983303))
       AS first_hop_sample_in_range
FROM v83 WHERE shape = 'chain, first hop' ORDER BY setting;

-- A variable-length pattern has no defined sample, so it is refused.
SELECT * FROM pdb_cypher('MATCH (a:V83P {id: 1})-[:V83K*1..2 LIMIT 2]->(b) RETURN count(*) AS c');

-- The plan cache keys a statement by its structure; each pair below
-- differs only in one field of the statement, and runs in this one
-- session, the second after the first: each must answer as it would
-- alone, so the key must hold that field.  The chain
-- V83C 1 -> 2 -> 3 -> 4 -> 5 is acyclic.
SET client_min_messages TO warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 983500 + g, 'V83C', ARRAY['V83C'], jsonb_build_object('id', g)
FROM generate_series(1, 5) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 983900 + g, 983500 + g, 983501 + g, 'V83N' FROM generate_series(1, 4) g;
SELECT public.test_store_build() IS NOT NULL AS v83c_built;
RESET client_min_messages;
-- The sample: 1, then 3 (person 3 knows 4).
SELECT r->>'c' AS sample_1 FROM pdb_cypher('MATCH (a:V83P {id: 3})-[:V83K LIMIT 1]->(b) RETURN count(*) AS c') r;
SELECT r->>'c' AS sample_3 FROM pdb_cypher('MATCH (a:V83P {id: 3})-[:V83K LIMIT 3]->(b) RETURN count(*) AS c') r;
-- *2 is exactly two hops (1 path), *2.. two or more (3 paths).
SELECT r->>'c' AS exactly_2 FROM pdb_cypher('MATCH (a:V83C {id: 1})-[:V83N*2]->(b) RETURN count(*) AS c') r;
SELECT r->>'c' AS two_or_more FROM pdb_cypher('MATCH (a:V83C {id: 1})-[:V83N*2..]->(b) RETURN count(*) AS c') r;
-- A GQL inline WHERE: 5, then 15, then no WHERE at all: 20.
SELECT r->>'c' AS inline_le5 FROM pdb_cypher('MATCH (a:V83P WHERE a.id <= 5) RETURN count(*) AS c') r;
SELECT r->>'c' AS inline_gt5 FROM pdb_cypher('MATCH (a:V83P WHERE a.id > 5) RETURN count(*) AS c') r;
SELECT r->>'c' AS no_where FROM pdb_cypher('MATCH (a:V83P) RETURN count(*) AS c') r;
-- OPTIONAL CALL keeps the row an empty CALL drops: 0, then 1.
SELECT r->>'c' AS call_empty FROM pdb_cypher('MATCH (a:V83P {id: 1}) CALL { WITH a MATCH (a)-[:V83NONE]->(x) RETURN x } RETURN count(*) AS c') r;
SELECT r->>'c' AS optional_call FROM pdb_cypher('MATCH (a:V83P {id: 1}) OPTIONAL CALL { WITH a MATCH (a)-[:V83NONE]->(x) RETURN x } RETURN count(*) AS c') r;
-- A label alternative: 20, then 0.
SELECT r->>'c' AS label_or_hit FROM pdb_cypher('MATCH (n) WHERE n:V83Zz|V83P RETURN count(*) AS c') r;
SELECT r->>'c' AS label_or_miss FROM pdb_cypher('MATCH (n) WHERE n:V83Zz|V83Yy RETURN count(*) AS c') r;
-- Two shortest paths run from person 1 to 5 (via 2 and via 3):
-- shortestPath gives 1, allShortestPaths 2, and no wrapper 2.
SELECT r->>'c' AS shortest_path FROM pdb_cypher('MATCH p = shortestPath((a:V83P {id: 1})-[:V83K*]->(b:V83P {id: 5})) RETURN count(*) AS c') r;
SELECT r->>'c' AS all_shortest_paths FROM pdb_cypher('MATCH p = allShortestPaths((a:V83P {id: 1})-[:V83K*]->(b:V83P {id: 5})) RETURN count(*) AS c') r;
SELECT r->>'c' AS plain_path FROM pdb_cypher('MATCH p = (a:V83P {id: 1})-[:V83K*..2]->(b:V83P {id: 5}) RETURN count(*) AS c') r;
-- The GQL path modes the same way: 1, 2, 2.
SELECT r->>'c' AS any_shortest FROM pdb_cypher('MATCH ANY SHORTEST p = (a:V83P {id: 1})-[:V83K*]->(b:V83P {id: 5}) RETURN count(*) AS c') r;
SELECT r->>'c' AS all_shortest FROM pdb_cypher('MATCH ALL SHORTEST p = (a:V83P {id: 1})-[:V83K*]->(b:V83P {id: 5}) RETURN count(*) AS c') r;
SELECT r->>'c' AS no_mode FROM pdb_cypher('MATCH p = (a:V83P {id: 1})-[:V83K*..2]->(b:V83P {id: 5}) RETURN count(*) AS c') r;
-- LOAD CSV's NULL string: "x" without it, null with it.
COPY (VALUES ('a,b'), ('1,x'), ('2,y')) TO '/tmp/plexaridb_null_string.csv';
SELECT r->>'b' AS csv_plain FROM pdb_cypher($$LOAD CSV WITH HEADERS FROM 'file:///tmp/plexaridb_null_string.csv' AS r RETURN r.b AS b ORDER BY r.a$$) r;
SELECT coalesce(r->>'b', 'null') AS csv_null_x FROM pdb_cypher($$LOAD CSV WITH HEADERS FROM 'file:///tmp/plexaridb_null_string.csv' AS r NULL 'x' RETURN r.b AS b ORDER BY r.a$$) r;

SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V83K', 'V83N');
DELETE FROM pdb_nodes WHERE node_type IN ('V83P', 'V83C');
RESET client_min_messages;

-- The fingerprint names a statement's variables from a table of 64.  Past
-- it every further name reads alike, and a structural hit renames only the
-- names the cache entry holds; such a statement is keyed by its own text.
-- Each pair runs in this one session, the second after the first, and the
-- second must answer as it does alone.  n counts the statement's
-- variables: n - 2 V296F fillers, then the two the pair is about.
--   swap:   x and y swapped in RETURN; at 66 both sit past the table.
--   rename: the last variable x renamed z; at 65 it sits past the table,
--           and its column must be named z.k.
-- text_keyed: the first statement's cached key is its own text.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (929601, 'V296F', ARRAY['V296F'], '{"k": 0}'),
    (929602, 'V296X', ARRAY['V296X'], '{"k": 1}'),
    (929603, 'V296Y', ARRAY['V296Y'], '{"k": 2}');

CREATE FUNCTION v296_q(n int, tail text) RETURNS text
LANGUAGE sql AS $$
    SELECT 'MATCH '
        || (SELECT string_agg(format('(v%s:V296F {k: 0})', i), ', ' ORDER BY i)
              FROM generate_series(1, n - 2) i)
        || ', ' || tail
$$;

CREATE FUNCTION v296_pair(a text, b text, OUT after_first text,
                          OUT alone text, OUT text_keyed boolean)
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pdb_cypher_cache_clear();
    PERFORM count(*) FROM pdb_cypher(a);
    SELECT t.fp_text LIKE 'TEXT:%' INTO text_keyed
      FROM pdb_cypher_template_stats() t WHERE t.query_text = a;
    SELECT string_agg(r::text, ',') INTO after_first FROM pdb_cypher(b) r;
    PERFORM pdb_cypher_cache_clear();
    SELECT string_agg(r::text, ',') INTO alone FROM pdb_cypher(b) r;
END
$$;

SELECT p.kind, n, r.after_first, r.alone,
       r.after_first = r.alone AS same, r.text_keyed
FROM (VALUES
        (1, 'swap',
         '(x:V296X), (y:V296Y) RETURN x.k AS a, y.k AS b',
         '(x:V296X), (y:V296Y) RETURN y.k AS a, x.k AS b'),
        (2, 'rename',
         '(y:V296Y), (x:V296X) RETURN x.k',
         '(y:V296Y), (z:V296X) RETURN z.k')) AS p(ord, kind, a, b)
CROSS JOIN unnest(ARRAY[64, 65, 66]) AS n
CROSS JOIN LATERAL v296_pair(v296_q(n, p.a), v296_q(n, p.b)) r
ORDER BY p.ord, n;

DROP FUNCTION v296_pair(text, text);
DROP FUNCTION v296_q(int, text);
SET client_min_messages TO warning;
DELETE FROM pdb_nodes WHERE node_type IN ('V296F', 'V296X', 'V296Y');
RESET client_min_messages;

-- Text from the statement goes into the fingerprint quoted.  Each second
-- statement below holds, in a backtick name or a string, the punctuation
-- that spells out the first statement's key: written bare, the two keyed
-- alike and the second answered with the first's plan -- or with rows
-- where alone it fails (an unknown function, procedure or graph, an
-- undefined variable).  Each pair runs in this one session, the second
-- after the first, and the second must answer as it does alone.
-- shared_key: the two cached keys are equal (null when the second, alone,
-- fails before it is cached).  For SET and REMOVE labels and a hint, a
-- shared key would give no wrong answer; the key is still checked.  The
-- lexer allows only identifier characters in a parameter's name, so a
-- parameter has no pair.
SET client_min_messages TO warning;
SELECT count(*) AS v307_created FROM pdb_cypher($q$
    CREATE (:V307L {a: {b: 7}, `a.b`: 9}),
           (x:V307A:V307B {k: 1})-[:V307T]->(:V307C),
           (x)-[:V307U]->(:V307C)$q$);
RESET client_min_messages;

CREATE FUNCTION v307_run(q text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    answer text;
BEGIN
    SELECT coalesce(string_agg(r::text, ',' ORDER BY r::text), 'no rows')
      INTO answer FROM pdb_cypher(q) r;
    RETURN answer;
EXCEPTION WHEN others THEN
    RETURN 'error';
END
$$;

CREATE FUNCTION v307_pair(a text, b text, OUT after_first text,
                          OUT alone text, OUT shared_key boolean)
LANGUAGE plpgsql AS $$
DECLARE
    key_a text;
BEGIN
    PERFORM pdb_cypher_cache_clear();
    PERFORM v307_run(a);
    SELECT t.fp_text INTO key_a
      FROM pdb_cypher_template_stats() t WHERE t.query_text = a;
    after_first := v307_run(b);
    PERFORM pdb_cypher_cache_clear();
    alone := v307_run(b);
    SELECT t.fp_text = key_a INTO shared_key
      FROM pdb_cypher_template_stats() t WHERE t.query_text = b;
END
$$;

SELECT p.kind, r.after_first, r.alone,
       r.after_first = r.alone AS same, r.shared_key
FROM (VALUES
    (1, 'property name',
     $q$MATCH (n:V307L) RETURN n.a.b AS v$q$,
     $q$MATCH (n:V307L) RETURN n.`a.b` AS v$q$),
    (2, 'string literal',
     $q$RETURN 'x' AS a, 'y' AS z$q$,
     $q$RETURN 'x\' AS a),RI(\'y' AS z$q$),
    (3, 'node labels',
     $q$MATCH (n:V307A:V307B) RETURN count(*) AS c$q$,
     $q$MATCH (n:`V307A:V307B`) RETURN count(*) AS c$q$),
    (4, 'label alternatives',
     $q$MATCH (n:V307A|V307Z) RETURN count(*) AS c$q$,  -- label-absent: a label alternative no node carries
     $q$MATCH (n:`V307A|V307Z`) RETURN count(*) AS c$q$),
    (5, 'relationship types',
     $q$MATCH (a)-[:V307T|V307U]->(b) RETURN count(*) AS c$q$,
     $q$MATCH (a)-[:`V307T:V307U`]->(b) RETURN count(*) AS c$q$),
    (6, 'label check',
     $q$MATCH (n) WHERE n:V307A|V307L RETURN count(*) AS c$q$,
     $q$MATCH (n) WHERE n:`V307A|V307L` RETURN count(*) AS c$q$),
    (7, 'SET labels',
     $q$CREATE (n:V307S) SET n:V307X:V307Y RETURN labels(n) AS l$q$,
     $q$CREATE (n:V307S) SET n:`V307X:V307Y` RETURN labels(n) AS l$q$),
    (8, 'REMOVE labels',
     $q$CREATE (n:V307S:V307X:V307Y) REMOVE n:V307X:V307Y RETURN labels(n) AS l$q$,
     $q$CREATE (n:V307S:V307X:V307Y) REMOVE n:`V307X:V307Y` RETURN labels(n) AS l$q$),
    (9, 'map key',
     $q$RETURN {a: 1, b: 2} AS m$q$,
     $q$RETURN {`a:i1,b`: 2} AS m$q$),
    (10, 'alias',
     $q$RETURN 1 AS a, 2 AS b$q$,
     $q$RETURN 1 AS `a),RI(i2 AS b`$q$),
    (11, 'function name',
     $q$RETURN coalesce(null, 'x') AS v$q$,
     $q$RETURN `coalesce,N`('x') AS v$q$),
    (12, 'procedure name',
     $q$CALL pdb_adamic_adar(1, 2)$q$,
     $q$CALL `pdb_adamic_adar,i1`(2)$q$),
    (13, 'yield items',
     $q$CALL dbms.components() YIELD name, edition RETURN count(name) AS c, count(edition) AS d$q$,
     $q$CALL dbms.components() YIELD `name,edition` RETURN count(`name,edition`) AS c, count(x) AS d$q$),
    (14, 'yield alias',
     $q$CALL dbms.components() YIELD name AS a, edition AS b RETURN count(a) AS c, count(b) AS d$q$,
     $q$CALL dbms.components() YIELD name AS `a,edition>b` RETURN count(`a,edition>b`) AS c, count(b) AS d$q$),
    (15, 'graph name',
     $q$MATCH (n:V307A) IN default WHERE false RETURN count(*) AS c$q$,
     $q$MATCH (n:V307A) IN `default,W:F` RETURN count(*) AS c$q$),
    (16, 'USE graph',
     $q$USE default MATCH (n:V307C) RETURN 1 AS c$q$,
     $q$USE `default);M(P(PP0((_v0:V307C)))` RETURN 1 AS c$q$),
    (17, 'hint',
     $q$MATCH (n:V307A), (m:V307C) USING SCAN n:V307A USING SCAN m:V307C RETURN count(*) AS c$q$,
     $q$MATCH (n:V307A), (m:V307C) USING SCAN n:`V307A,US:m:V307C` RETURN count(*) AS c$q$)
    ) AS p(ord, kind, a, b)
CROSS JOIN LATERAL v307_pair(p.a, p.b) r
ORDER BY p.ord;

DROP FUNCTION v307_pair(text, text);
DROP FUNCTION v307_run(text);
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V307T', 'V307U');
DELETE FROM pdb_nodes WHERE node_type LIKE 'V307%';
RESET client_min_messages;

-- ==============================================================================
-- A label disjunction on any node of a pattern matches every label it names,
-- as the same test written in the WHERE does.  The parser keeps (x:A|B) in
-- the node's OR-groups, not its labels: a hop end, a middle node, a walk's
-- end, a pattern predicate, COUNT {}, a comprehension and shortestPath()
-- each read all of them.  Graph: a:A -> b:B, c:C, d:B:C;  b -> c;  c -> d.
-- (%P matches the node's type, its first label: c, not d.)
-- ==============================================================================
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$CREATE (a:V416A {n: 'a'}), (b:V416B {n: 'b'}), (c:V416C {n: 'c'}), (d:V416B:V416C {n: 'd'}),
  (a)-[:V416R]->(b), (a)-[:V416R]->(c), (a)-[:V416R]->(d), (b)-[:V416R]->(c), (c)-[:V416R]->(d)$q$);
RESET client_min_messages;

CREATE FUNCTION v416_run(q text) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '(none)')
    FROM pdb_cypher(q) r
$$;

CREATE TABLE v416_cases (ord int, kind text, pat text, wh text);
INSERT INTO v416_cases VALUES
 (1, 'end, first group absent',
  $q$MATCH (a:V416A)-[:V416R]->(x:V416Missing|V416B) RETURN count(*) AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416Missing OR x:V416B RETURN count(*) AS c$q$),
 (2, 'end rows',
  $q$MATCH (a:V416A)-[:V416R]->(x:V416B|V416C) RETURN x.n AS n$q$,
  $q$MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416B OR x:V416C RETURN x.n AS n$q$),
 (3, 'end, an AND-group',
  $q$MATCH (a:V416A)-[:V416R]->(x:V416Missing|V416B&V416C) RETURN x.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416Missing OR (x:V416B AND x:V416C) RETURN x.n AS n$q$),
 (4, 'end, a negation',
  $q$MATCH (a:V416A)-[:V416R]->(x:V416Missing|!V416B) RETURN x.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416Missing OR NOT x:V416B RETURN x.n AS n$q$),
 (5, 'end, a type prefix',
  $q$MATCH (a:V416A)-[:V416R]->(x:V416Missing|%V416C) RETURN x.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416C AND NOT x:V416B RETURN x.n AS n$q$),
 (6, 'middle node',
  $q$MATCH (a:V416A)-[:V416R]->(m:V416Missing|V416B)-[:V416R]->(z) RETURN m.n AS m, z.n AS z$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R]->(m)-[:V416R]->(z) WHERE m:V416Missing OR m:V416B RETURN m.n AS m, z.n AS z$q$),
 (7, 'middle node of a named path',
  $q$MATCH p = (a:V416A)-[:V416R]->(m:V416Missing|V416B)-[:V416R]->(z) RETURN length(p) AS l, m.n AS m$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH p = (a:V416A)-[:V416R]->(m)-[:V416R]->(z) WHERE m:V416Missing OR m:V416B RETURN length(p) AS l, m.n AS m$q$),
 (8, 'walk end, distinct count',
  $q$MATCH (a:V416A)-[:V416R*1..2]->(x:V416Missing|V416C) RETURN count(DISTINCT x) AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R*1..2]->(x) WHERE x:V416Missing OR x:V416C RETURN count(DISTINCT x) AS c$q$),
 (9, 'walk end, distinct rows',
  $q$MATCH (a:V416A)-[:V416R*1..2]->(x:V416Missing|V416C) RETURN DISTINCT x.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R*1..2]->(x) WHERE x:V416Missing OR x:V416C RETURN DISTINCT x.n AS n$q$),
 (10, 'incoming end',
  $q$MATCH (b:V416B)<-[:V416R]-(x:V416Missing|V416A) RETURN b.n AS b$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (b:V416B)<-[:V416R]-(x) WHERE x:V416Missing OR x:V416A RETURN b.n AS b$q$),
 (11, 'undirected end',
  $q$MATCH (b:V416B)-[:V416R]-(x:V416Missing|V416C) RETURN b.n AS b, x.n AS x$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (b:V416B)-[:V416R]-(x) WHERE x:V416Missing OR x:V416C RETURN b.n AS b, x.n AS x$q$),
 (12, 'pattern predicate, negated',
  $q$MATCH (s) WHERE (s:V416A OR s:V416B) AND NOT (s)-[:V416R]->(:V416Missing|V416D) RETURN s.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s) WHERE (s:V416A OR s:V416B) AND NOT EXISTS { MATCH (s)-[:V416R]->(t) WHERE t:V416Missing OR t:V416D } RETURN s.n AS n$q$),
 (13, 'pattern predicate',
  $q$MATCH (s) WHERE (s:V416A OR s:V416C) AND (s)-[:V416R]->(:V416Missing|V416B) RETURN s.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s) WHERE (s:V416A OR s:V416C) AND EXISTS { MATCH (s)-[:V416R]->(t) WHERE t:V416Missing OR t:V416B } RETURN s.n AS n$q$),
 (14, 'EXISTS',
  $q$MATCH (s:V416B) WHERE EXISTS { MATCH (s)-[:V416R]->(:V416Missing|V416C) } RETURN s.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s:V416B) WHERE EXISTS { MATCH (s)-[:V416R]->(t) WHERE t:V416Missing OR t:V416C } RETURN s.n AS n$q$),
 (15, 'COUNT',
  $q$MATCH (s:V416A) RETURN COUNT { (s)-[:V416R]->(:V416Missing|V416C) } AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s:V416A) RETURN COUNT { MATCH (s)-[:V416R]->(t) WHERE t:V416Missing OR t:V416C } AS c$q$),
 (16, 'pattern comprehension',
  $q$MATCH (s:V416A) RETURN size([(s)-[:V416R]->(t:V416Missing|V416C) | t.n]) AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s:V416A) RETURN size([(s)-[:V416R]->(t) WHERE (t:V416Missing OR t:V416C) | t.n]) AS c$q$),  -- label-absent: a label alternative no node carries
 (17, 'OPTIONAL MATCH',
  $q$MATCH (s:V416A) OPTIONAL MATCH (s)-[:V416R]->(x:V416Missing|V416B) RETURN count(x) AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s:V416A) OPTIONAL MATCH (s)-[:V416R]->(x) WHERE x:V416Missing OR x:V416B RETURN count(x) AS c$q$),
 (18, 'shortestPath',
  $q$MATCH p = shortestPath((s:V416A)-[:V416R*]->(x:V416Missing|V416B)) RETURN x.n AS n, length(p) AS l$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH p = shortestPath((s:V416A)-[:V416R*]->(x)) WHERE x:V416Missing OR x:V416B RETURN x.n AS n, length(p) AS l$q$),
 (19, 'end bound before',
  $q$MATCH (x:V416C) MATCH (a:V416A)-[:V416R]->(x:V416Missing|V416B) RETURN x.n AS n$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (x:V416C) MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416Missing OR x:V416B RETURN x.n AS n$q$),
 (20, 'anonymous end',
  $q$MATCH (a:V416A)-[:V416R]->(:V416Missing|V416C) RETURN count(*) AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (a:V416A)-[:V416R]->(x) WHERE x:V416Missing OR x:V416C RETURN count(*) AS c$q$),
 (21, 'after a WITH',
  $q$MATCH (s:V416A) WITH s MATCH (s)-[:V416R]->(x:V416Missing|V416B) RETURN count(*) AS c$q$,  -- label-absent: a label alternative no node carries
  $q$MATCH (s:V416A) WITH s MATCH (s)-[:V416R]->(x) WHERE x:V416Missing OR x:V416B RETURN count(*) AS c$q$);

-- with the writes pending in the store's delta
SELECT ord, kind, v416_run(pat) AS pattern_form, v416_run(wh) = v416_run(pat) AS same
FROM v416_cases ORDER BY ord;

-- over a store built from them
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT ord, kind, v416_run(pat) AS pattern_form, v416_run(wh) = v416_run(pat) AS same
FROM v416_cases ORDER BY ord;

-- with column pruning off, its fallback
SET plexaridb.optimizer_column_pruning = off;
SELECT ord, kind, v416_run(pat) AS pattern_form, v416_run(wh) = v416_run(pat) AS same
FROM v416_cases ORDER BY ord;
RESET plexaridb.optimizer_column_pruning;

DROP TABLE v416_cases;
DROP FUNCTION v416_run(text);
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher($q$MATCH (n) WHERE n:V416A OR n:V416B OR n:V416C DETACH DELETE n$q$);
RESET client_min_messages;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
