-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- COLLECT {} subquery expression tests
-- Verifies: COLLECT {} parsing, evaluation, nested WITH/CALL {} scope handling,
--           multi-label patterns, CONTAINS with multi-label, collect() function compat

-- Cleanup any leftover data
SELECT pdb_cypher('MATCH (n:CSPerson) DETACH DELETE n');

-- Setup test graph
SELECT pdb_cypher('CREATE (a:CSPerson {name: "Alice", age: 30})');
SELECT pdb_cypher('CREATE (b:CSPerson {name: "Bob", age: 25})');
SELECT pdb_cypher('CREATE (c:CSPerson {name: "Charlie", age: 35})');
SELECT pdb_cypher('MATCH (a:CSPerson {name: "Alice"}), (b:CSPerson {name: "Bob"}) CREATE (a)-[:KNOWS]->(b)');
SELECT pdb_cypher('MATCH (a:CSPerson {name: "Alice"}), (c:CSPerson {name: "Charlie"}) CREATE (a)-[:KNOWS]->(c)');
SELECT pdb_cypher('MATCH (b:CSPerson {name: "Bob"}), (c:CSPerson {name: "Charlie"}) CREATE (b)-[:FRIENDS_WITH]->(c)');
-- Multi-label node for label filtering tests
SELECT pdb_cypher('CREATE (m:CSPerson:CSEmployee:CSManager {name: "Diana", age: 40})');

-- Test 1: Basic COLLECT {} — collect all person names
SELECT pdb_cypher('RETURN COLLECT { MATCH (n:CSPerson) RETURN n.name ORDER BY n.name } AS names');

-- Test 2: COLLECT {} with WHERE filter
SELECT pdb_cypher('RETURN COLLECT { MATCH (n:CSPerson) WHERE n.age > 28 RETURN n.name ORDER BY n.name } AS older');

-- Test 3: Empty COLLECT {} result
SELECT pdb_cypher('RETURN COLLECT { MATCH (n:NoSuchLabel) RETURN n.name } AS empty');  -- label-absent: COLLECT over a label no node carries

-- Test 4: Correlated COLLECT — reference outer variable
SELECT pdb_cypher('MATCH (p:CSPerson {name: "Alice"}) RETURN p.name, COLLECT { MATCH (p)-[:KNOWS]->(f) RETURN f.name } AS friends');

-- Test 5: COLLECT {} with nested WITH (scope chain validation)
SELECT pdb_cypher('RETURN COLLECT { MATCH (n:CSPerson) WITH n WHERE n.age >= 30 RETURN n.name ORDER BY n.name } AS older_with');

-- Test 6: COLLECT {} with nested CALL {} + WITH import (the shape of Neo4j
-- issue 13650)
SELECT pdb_cypher('MATCH (p:CSPerson {name: "Alice"}) RETURN COLLECT { MATCH (p)-[:KNOWS]->(f) CALL { WITH f RETURN f.name AS fname } RETURN fname } AS friend_names');

-- Test 7: COLLECT {} with UNWIND inside
SELECT pdb_cypher('RETURN COLLECT { UNWIND [1, 2, 3] AS x RETURN x * 10 } AS tens');

-- Test 8: the collect() aggregate is unaffected by the COLLECT {} syntax
SELECT pdb_cypher('MATCH (n:CSPerson) RETURN collect(n.name) AS names');

-- Test 9: Multi-label pattern match (3 labels)
SELECT pdb_cypher('MATCH (n:CSPerson:CSEmployee:CSManager) RETURN n.name');

-- Test 10: CONTAINS with multi-label
SELECT pdb_cypher('MATCH (n:CSPerson) WHERE n.name CONTAINS "li" RETURN n.name ORDER BY n.name');

-- Test 11: COLLECT {} in WHERE clause (pattern predicate)
SELECT pdb_cypher('MATCH (p:CSPerson) WHERE size(COLLECT { MATCH (p)-[:KNOWS]->(f) RETURN f }) > 0 RETURN p.name');

-- Cleanup test graph
SELECT pdb_cypher('MATCH (n:CSPerson) DETACH DELETE n');

-- ============================================================================
-- A subquery body reads its imports whatever its first clause: UNWIND,
-- WITH, RETURN, CALL, a MATCH whose start is not an import, a UNION.
-- Each COLLECT { body } is compared, per outer key x, with the same body
-- inlined as a continuation of the outer query (values as a sorted
-- multiset, a key with no rows as []); the MATCH-first bodies are also
-- run as an EXISTS body with a WITH (which is planned as a subquery
-- rather than checked as a single pattern) against "the inlined body has
-- a row".
-- ============================================================================
SELECT pdb_cypher('CREATE (a:V299T {id: 1, k: 1}), (b:V299T {id: 2, k: 2}), (c:V299T {id: 3, k: 2}),
 (d:V299T {id: 4, k: 3}), (a)-[:V299R]->(b), (a)-[:V299R]->(c), (b)-[:V299R]->(d)') IS NOT NULL AS v299_fixture;

-- outer: the clauses before RETURN, yielding a unique key x and the
-- imports; body: the COLLECT body; inline: the body as a continuation,
-- returning x and v; exists_body: the same rows as an EXISTS body
CREATE TEMP TABLE v299_case (name text, outer_q text, body text, inline_q text, exists_body text);
INSERT INTO v299_case VALUES
 ('unwind', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y',
  'UNWIND [0, 1, 2, 3] AS x UNWIND range(1, x) AS y RETURN x, y AS v', NULL),
 ('with_then_unwind', 'UNWIND [0, 1, 2, 3] AS x', 'WITH x UNWIND range(1, x) AS y RETURN y',
  'UNWIND [0, 1, 2, 3] AS x UNWIND range(1, x) AS y RETURN x, y AS v', NULL),
 ('unwind_where_import', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, 5) AS y WITH y WHERE y <= x RETURN y',
  'UNWIND [0, 1, 2, 3] AS x UNWIND range(1, 5) AS y WITH x, y WHERE y <= x RETURN x, y AS v', NULL),
 ('with_expr', 'UNWIND [0, 1, 2, 3] AS x', 'WITH x * 10 AS z RETURN z',
  'UNWIND [0, 1, 2, 3] AS x RETURN x, x * 10 AS v', NULL),
 ('return_only', 'UNWIND [0, 1, 2, 3] AS x', 'RETURN x * 10 AS z',
  'UNWIND [0, 1, 2, 3] AS x RETURN x, x * 10 AS v', NULL),
 ('aggregate', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN sum(y) AS s',
  'UNWIND [0, 1, 2, 3] AS x OPTIONAL MATCH (n:V299None) WITH x UNWIND range(1, x) AS y RETURN x, sum(y) AS v // -- label-absent: an OPTIONAL MATCH that finds nothing
   UNION ALL UNWIND [0] AS x RETURN x, 0 AS v', NULL),
 ('union', 'UNWIND [0, 1, 2, 3] AS x', 'UNWIND range(1, x) AS y RETURN y UNION ALL RETURN x * 100 AS y',
  'UNWIND [0, 1, 2, 3] AS x UNWIND range(1, x) AS y RETURN x, y AS v UNION ALL UNWIND [0, 1, 2, 3] AS x RETURN x, x * 100 AS v', NULL),
 ('call_import', 'UNWIND [0, 1, 2, 3] AS x', 'CALL { WITH x UNWIND range(1, x) AS y RETURN y } RETURN y',
  'UNWIND [0, 1, 2, 3] AS x UNWIND range(1, x) AS y RETURN x, y AS v', NULL),
 ('call_second_import', 'UNWIND [0, 1, 2, 3] AS x WITH x, x * 100 AS w', 'CALL { WITH w RETURN w + 1 AS z } RETURN z',
  'UNWIND [0, 1, 2, 3] AS x RETURN x, x * 100 + 1 AS v', NULL),
 ('match_where_import', 'UNWIND [0, 1, 2, 3] AS x', 'MATCH (m:V299T) WHERE m.k = x RETURN m.id',
  'UNWIND [0, 1, 2, 3] AS x MATCH (m:V299T) WHERE m.k = x RETURN x, m.id AS v', 'MATCH (m:V299T) WHERE m.k = x WITH m RETURN m.id'),
 ('match_props_import', 'UNWIND [0, 1, 2, 3] AS x', 'MATCH (m:V299T {k: x}) RETURN m.id',
  'UNWIND [0, 1, 2, 3] AS x MATCH (m:V299T {k: x}) RETURN x, m.id AS v', 'MATCH (m:V299T {k: x}) WITH m RETURN m.id'),
 ('match_return_import', 'UNWIND [0, 1, 2, 3] AS x', 'MATCH (m:V299T {k: 2}) RETURN x * 10 + m.id AS z',
  'UNWIND [0, 1, 2, 3] AS x MATCH (m:V299T {k: 2}) RETURN x, x * 10 + m.id AS v', 'MATCH (m:V299T {k: 2}) WITH m, x RETURN x * 10 + m.id AS z'),
 ('match_end_import', 'MATCH (t:V299T) WITH t, t.id AS x', 'MATCH (s:V299T)-[:V299R]->(t) RETURN s.id',
  'MATCH (t:V299T) MATCH (s:V299T)-[:V299R]->(t) RETURN t.id AS x, s.id AS v', 'MATCH (s:V299T)-[:V299R]->(t) WITH s RETURN s.id'),
 ('match_start_import', 'MATCH (t:V299T) WITH t, t.id AS x', 'MATCH (t)-[:V299R]->(u) WITH u WHERE u.k >= 2 RETURN u.id',
  'MATCH (t:V299T) MATCH (t)-[:V299R]->(u) WITH t, u WHERE u.k >= 2 RETURN t.id AS x, u.id AS v', 'MATCH (t)-[:V299R]->(u) WITH u WHERE u.k >= 2 RETURN u.id');

-- per key, the sorted values: "x:[v,...]"
CREATE FUNCTION pg_temp.v299_lists(rows_q text, keys_q text) RETURNS text LANGUAGE sql AS
$$ SELECT string_agg(x || ':' || coalesce(vs, '[]'), ' ' ORDER BY x)
   FROM (SELECT (r->>'x')::int AS x FROM pdb_cypher(keys_q) r) k
   LEFT JOIN (SELECT (r->>'x')::int AS xx,
                     '[' || string_agg(r->>'v', ',' ORDER BY (r->>'v')::int) || ']' AS vs
              FROM pdb_cypher(rows_q) r GROUP BY 1) v ON v.xx = k.x $$;
CREATE FUNCTION pg_temp.v299_collected(q text) RETURNS text LANGUAGE sql AS
$$ SELECT string_agg(x || ':' || coalesce(vs, '[]'), ' ' ORDER BY x)
   FROM (SELECT (r->>'x')::int AS x,
                (SELECT '[' || string_agg(e, ',' ORDER BY e::int) || ']'
                 FROM jsonb_array_elements_text(r->'k') e) AS vs
         FROM pdb_cypher(q) r) t $$;

CREATE TEMP TABLE v299_run AS
SELECT name, exists_body IS NOT NULL AS as_exists,
       pg_temp.v299_collected(outer_q || ' RETURN x, COLLECT { ' || body || ' } AS k') AS got,
       pg_temp.v299_lists(inline_q, outer_q || ' RETURN x') AS expected,
       CASE WHEN exists_body IS NOT NULL THEN
         (SELECT string_agg((r->>'x') || ':' || (r->>'k'), ' ' ORDER BY (r->>'x')::int)
          FROM pdb_cypher(outer_q || ' RETURN x, EXISTS { ' || exists_body || ' } AS k') r) END AS got_exists
FROM v299_case;
SELECT name, got IS NOT DISTINCT FROM expected AS v299_collect_agrees,
       CASE WHEN as_exists THEN got_exists IS NOT DISTINCT FROM
         (SELECT string_agg(split_part(e, ':', 1) || ':' || (split_part(e, ':', 2) <> '[]')::text, ' ')
          FROM unnest(string_to_array(expected, ' ')) e) END AS v299_exists_agrees
FROM v299_run ORDER BY name;
SELECT name, expected, got FROM v299_run WHERE got IS DISTINCT FROM expected ORDER BY name;
-- the import is what varies the answers: no case is the same for every key
SELECT count(*) FILTER (WHERE (SELECT count(DISTINCT split_part(e, ':', 2)) FROM unnest(string_to_array(expected, ' ')) e) < 2) AS v299_constant_cases
FROM v299_run;

-- an UNWIND-first body whose range depends on the import x, and a CALL
-- body without the import declared in its WITH, which Cypher refuses
SELECT r::text AS v299_finding FROM pdb_cypher('UNWIND [1, 2, 3] AS x RETURN x, COLLECT { UNWIND range(1, x) AS y RETURN y } AS k') r;
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x RETURN x, COLLECT { CALL { UNWIND range(1, x) AS y RETURN y } RETURN y } AS k');

DROP TABLE v299_case, v299_run;
SELECT pdb_cypher('MATCH (n:V299T) DETACH DELETE n') IS NOT NULL AS v299_cleanup;

-- ============================================================================
-- A COLLECT body reads only and ends in a RETURN of one column, as Neo4j 5
-- requires at compile time: one column answers (a UNION of one-column
-- parts too); two columns, RETURN * (even over one name), a body ending
-- in WITH or FINISH, and parts of different widths are refused -- with
-- no outer row as well; an updating clause anywhere in the body is
-- refused and nothing is written.
-- ============================================================================
SELECT pdb_cypher('CREATE (:V301P {k: 1})-[:V301R]->(:V301P {k: 2})') IS NOT NULL AS v301_fixture;

-- one column answers
SELECT r::text AS v301_one_column FROM pdb_cypher('MATCH (a:V301P {k: 1}) RETURN
  COLLECT { MATCH (a)-->(b) RETURN b.k } AS plain,
  COLLECT { UNWIND [3, 1, 3] AS y RETURN DISTINCT y ORDER BY y } AS distinct_ordered,
  COLLECT { UNWIND range(1, 5) AS y RETURN y ORDER BY y DESC LIMIT 2 } AS limited,
  COLLECT { RETURN 1 AS v UNION RETURN 2 AS v } AS union_one_column,
  COLLECT { CALL { WITH a RETURN a.k * 10 AS t } RETURN t } AS call_one_column') r;

-- the wrong width is refused (Neo4j: "A Collect Expression must end with
-- a single return column"; parts of different widths: the UNION error)
SELECT * FROM pdb_cypher('RETURN COLLECT { RETURN 1 AS a, 2 AS b } AS k');
SELECT * FROM pdb_cypher('MATCH (a:V301P {k: 1}) RETURN COLLECT { MATCH (a)-->(b) RETURN b.k AS bk, count(*) AS c } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { WITH 1 AS a, 2 AS b RETURN * } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { WITH 1 AS a RETURN * } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { RETURN 1 AS a UNION RETURN 1 AS a, 2 AS b } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { RETURN 1 AS a, 2 AS b UNION RETURN 1 AS a, 2 AS b } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { UNWIND [1, 2] AS y WITH y WHERE y > 1 } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { UNWIND [1] AS y FINISH } AS k');
-- refused at compile time: no outer row reaches the body
SELECT * FROM pdb_cypher('MATCH (n:V301None) RETURN COLLECT { RETURN 1 AS a, 2 AS b } AS k');  -- label-absent: COLLECT over a label no node carries

-- an updating clause is refused, nested CALL bodies included
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x RETURN x, COLLECT { CREATE (n:V301P {k: x}) RETURN n.k } AS k');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x RETURN x, COLLECT { MERGE (n:V301P {k: x + 10}) RETURN n.k } AS k');
SELECT * FROM pdb_cypher('MATCH (a:V301P {k: 1}) RETURN COLLECT { MATCH (a)-->(b) SET b.k = 99 RETURN b.k } AS k');
SELECT * FROM pdb_cypher('MATCH (a:V301P {k: 1}) RETURN COLLECT { MATCH (a)-[r]->(b) DELETE r RETURN 1 } AS k');
SELECT * FROM pdb_cypher('MATCH (a:V301P {k: 1}) RETURN COLLECT { MATCH (a)-->(b) REMOVE b.k RETURN 1 } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { UNWIND [1] AS y FOREACH (i IN [1] | CREATE (:V301P {k: 50})) RETURN y } AS k');
SELECT * FROM pdb_cypher('RETURN COLLECT { CALL { CREATE (n:V301P {k: 60}) RETURN n } RETURN n.k } AS k');
-- nothing was written: two nodes, their values, their relationship
SELECT count(*) AS v301_nodes, string_agg(properties->>'k', ',' ORDER BY properties->>'k') AS v301_values
FROM pdb_nodes WHERE node_type = 'V301P';
SELECT count(*) AS v301_relationships FROM pdb_edges WHERE edge_type = 'V301R';

SELECT pdb_cypher('MATCH (n:V301P) DETACH DELETE n') IS NOT NULL AS v301_cleanup;
