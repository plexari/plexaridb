-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Variable scoping in list predicates with EXISTS/COUNT subqueries
-- Tests iteration variable visibility inside nested EXISTS/COUNT
-- ============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Start from an empty graph.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- Create test graph: Alice-[KNOWS]->Bob, Alice-[KNOWS]->Carol, Bob-[LIKES]->Carol, Carol-[KNOWS]->Dave
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Person', '{"name": "Dave", "age": 40}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(2, 3, 'LIKES', '{"rating": 5}'::jsonb);
SELECT pdb_create_edge(3, 4, 'KNOWS', '{"since": 2022}'::jsonb);

-- ============================================================================
-- Section 1: any() with EXISTS - iteration variable in pattern position
-- ============================================================================

-- 1a: any() with iteration variable as pattern source (basic correlated EXISTS)
SELECT * FROM pdb_cypher('
MATCH (a:Person {name: "Alice"})-[:KNOWS]->(f:Person)
WITH collect(f) AS friends
RETURN any(fr IN friends WHERE exists { MATCH (fr)-[:LIKES]->() }) AS has_liker
');

-- 1b: any() with iteration variable property in EXISTS WHERE
SELECT * FROM pdb_cypher('
MATCH (a:Person {name: "Alice"})-[:KNOWS]->(f:Person)
WITH collect(f) AS friends
RETURN any(fr IN friends WHERE exists { MATCH (x:Person) WHERE x.name = fr.name }) AS found
');

-- ============================================================================
-- Section 2: Scalar iteration variable in EXISTS WHERE
-- ============================================================================

-- 2a: String scalar - matching names
SELECT * FROM pdb_cypher('
WITH ["Bob", "Carol"] AS names
RETURN any(n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n }) AS found
');

-- 2b: String scalar - non-matching names (the iteration variable is
-- compared, so the answer is false)
SELECT * FROM pdb_cypher('
WITH ["Nobody", "Ghost"] AS names
RETURN any(n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n }) AS found
');

-- 2c: Numeric scalar - matching age
SELECT * FROM pdb_cypher('
WITH [25, 99] AS ages
RETURN any(a IN ages WHERE exists { MATCH (p:Person) WHERE p.age = a }) AS found_age
');

-- 2d: Mixed - some match, some don't (list comprehension with EXISTS filter)
SELECT * FROM pdb_cypher('
WITH ["Alice", "Nobody", "Bob"] AS names
RETURN [n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n } | n] AS found_names
');

-- ============================================================================
-- Section 3: COUNT subquery with iteration variable
-- ============================================================================

-- 3a: COUNT with matching scalar (only the matching names are counted)
SELECT * FROM pdb_cypher('
WITH ["Bob", "Nobody"] AS names
RETURN [n IN names WHERE count { MATCH (p:Person) WHERE p.name = n } > 0 | n] AS found_names
');

-- 3b: COUNT returning actual counts per name
SELECT * FROM pdb_cypher('
WITH ["Alice", "Bob", "Ghost"] AS names
RETURN [n IN names | count { MATCH (p:Person) WHERE p.name = n }] AS counts
');

-- ============================================================================
-- Section 4: all/none/single quantifiers
-- ============================================================================

-- 4a: none() - no non-existent names should match
SELECT * FROM pdb_cypher('
WITH ["Nobody", "Ghost"] AS names
RETURN none(n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n }) AS none_found
');

-- 4b: all() - all names exist
SELECT * FROM pdb_cypher('
WITH ["Alice", "Bob"] AS names
RETURN all(n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n }) AS all_found
');

-- 4c: all() - not all names exist
SELECT * FROM pdb_cypher('
WITH ["Alice", "Nobody"] AS names
RETURN all(n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n }) AS all_found
');

-- 4d: single() - exactly one match
SELECT * FROM pdb_cypher('
WITH ["Bob", "Ghost"] AS names
RETURN single(n IN names WHERE exists { MATCH (p:Person) WHERE p.name = n }) AS exactly_one
');

-- ============================================================================
-- Section 5: reduce() with EXISTS inside CASE
-- ============================================================================

-- 5a: Count matching names using reduce + EXISTS
SELECT * FROM pdb_cypher('
WITH ["Alice", "Nobody", "Bob"] AS names
RETURN reduce(cnt = 0, n IN names |
  CASE WHEN exists { MATCH (p:Person) WHERE p.name = n } THEN cnt + 1 ELSE cnt END
) AS match_count
');

-- ============================================================================
-- Section 6: Multi-hop pattern in EXISTS with label + WHERE
-- ============================================================================

-- 6a: EXISTS with labeled node and property filter (the label is tested
-- in the body's WHERE)
SELECT * FROM pdb_cypher('
WITH ["Alice"] AS names
RETURN any(n IN names WHERE exists {
  MATCH (a:Person)-[:KNOWS]->(b:Person)
  WHERE a.name = n AND b.age > 30
}) AS has_older_friend
');

-- 6b: EXISTS with multi-hop and scalar year correlation
SELECT * FROM pdb_cypher('
WITH [2020, 2021] AS years
RETURN [y IN years WHERE exists {
  MATCH (a:Person)-[r:KNOWS]->(b:Person)
  WHERE r.since = y
} | y] AS active_years
');

-- ============================================================================
-- Section 7: EXISTS with labels renders valid SQL
-- ============================================================================

-- 7a: Simple EXISTS with label
SELECT * FROM pdb_cypher('
MATCH (a:Person {name: "Alice"})
WHERE exists { MATCH (a)-[:KNOWS]->(b:Person) WHERE b.age > 30 }
RETURN a.name
');

-- 7b: NOT EXISTS with labeled nodes
SELECT * FROM pdb_cypher('
MATCH (a:Person {name: "Dave"})
RETURN NOT exists { MATCH (a)-[:KNOWS]->(:Person) } AS is_leaf
');

-- ============================================================================
-- A variable name reused after a WITH that projected it away is a new
-- variable.
-- ============================================================================
-- The variable table is one namespace for the statement, and a
-- projection writes its items into the low slots: after
-- `WITH collect(tag.id) AS tags` the slot for `tag` holds the list.  An
-- executor that inferred "destination already bound" from what the slot
-- holds would answer nothing for a later MATCH ending in (tag:...) (the
-- multi-hop collapse marks every row invalid and emits WHERE FALSE)
-- while the same text with a fresh name answers.  The planner records on
-- each expansion whether its destination was bound when the pattern was
-- planned, and the executor's data-driven tests run only then.
SELECT pdb_cypher('CREATE (c1:V190C {name: ''root''}), (c2:V190C {name: ''sub''})-[:V190SUB]->(c1),
 (t1:V190T {id: 1, name: ''a''})-[:V190TYPE]->(c2), (t2:V190T {id: 2, name: ''b''})-[:V190TYPE]->(c1), (t3:V190T {id: 3, name: ''c''}),
 (p1:V190P {id: 10})-[:V190KNOWS]->(p2:V190P {id: 11}), (p1)-[:V190KNOWS]->(p3:V190P {id: 12}),
 (m1:V190M {id: 100})-[:V190CREATOR]->(p2), (m1)-[:V190REPLY]->(q1:V190Q {id: 200}), (q1)-[:V190HAS]->(t1), (q1)-[:V190HAS]->(t3),
 (m2:V190M {id: 101})-[:V190CREATOR]->(p3), (m2)-[:V190REPLY]->(q2:V190Q {id: 201}), (q2)-[:V190HAS]->(t2),
 (m3:V190M {id: 102})-[:V190CREATOR]->(p3), (m3)-[:V190REPLY]->(q3:V190Q {id: 202}), (q3)-[:V190HAS]->(t3),
 (m1)-[:V190REPLY]->(q4:V190Q {id: 203}), (q4)-[:V190HAS]->(t1)') IS NOT NULL AS v190_fixture;

-- 1. A type-hierarchy walk (tag)-[:TYPE|SUB*0..]->(class) collected
--    into a list, then a five-hop chain ending in the reused name, filtered by the list.
--    Expected: friend 11 / comment 100 / tag 1 twice (comment 100
--    replies to two posts carrying tag 1: two paths) and friend 12 /
--    comment 101 / tag 2.
SELECT * FROM pdb_cypher('MATCH (tag:V190T)-[:V190TYPE|V190SUB*0..]->(base:V190C) WHERE tag.name = $tc OR base.name = $tc
WITH collect(tag.id) AS tags
MATCH (:V190P {id: $pid})-[:V190KNOWS]-(friend:V190P)<-[:V190CREATOR]-(comment:V190M)-[:V190REPLY]->(:V190Q)-[:V190HAS]->(tag:V190T)
WHERE tag.id IN tags
RETURN friend.id AS f, comment.id AS c, tag.id AS t ORDER BY f, c, t', '{"tc": "root", "pid": 10}');

-- 2. The same chain with no filter: every path, the reused name bound
--    to the chain's own tag (five rows), the list carried alongside.
SELECT * FROM pdb_cypher('MATCH (tag:V190T)-[:V190TYPE]->(base:V190C) WHERE base.name = ''root'' WITH collect(tag.id) AS tags
MATCH (:V190P {id: 10})-[:V190KNOWS]-(friend:V190P)<-[:V190CREATOR]-(comment:V190M)-[:V190REPLY]->(:V190Q)-[:V190HAS]->(tag:V190T)
RETURN friend.id AS f, comment.id AS c, tag.id AS t, tags ORDER BY f, c, t');

-- 3. A plain property projected, the name reused in a two-hop pattern
--    (the single-hop path): the reused tag is the pattern's, not the
--    number in its old slot.
SELECT * FROM pdb_cypher('MATCH (tag:V190T {name: ''a''}) WITH tag.id AS wanted
MATCH (q:V190Q)-[:V190HAS]->(tag:V190T) RETURN q.id AS q, tag.id AS t, wanted ORDER BY q, t');

-- 4. Closures still close.  A node carried through the WITH and reused
--    as a destination is a constraint: no (p)-->(x)-->(p) cycle exists
--    (0), the collapse's chain back to the carried comment answers only
--    the two posts that share its tag (a fresh name at the end would
--    also admit the other authors' posts), and a carried node as the far
--    end of a variable-length pattern is honoured.
SELECT count(*) AS closed_cycles FROM pdb_cypher('MATCH (p:V190P {id: 10}) WITH p
MATCH (p)-[:V190KNOWS]->(x:V190P)-[:V190KNOWS]->(p) RETURN x.id');
SELECT * FROM pdb_cypher('MATCH (m:V190M {id: 100}) WITH m
MATCH (m)-[:V190REPLY]->(q:V190Q)-[:V190HAS]->(t:V190T)<-[:V190HAS]-(q2:V190Q)<-[:V190REPLY]-(m)
RETURN q.id AS q, t.id AS t, q2.id AS q2 ORDER BY q');
SELECT * FROM pdb_cypher('MATCH (m:V190M {id: 100}) WITH m
MATCH (m)-[:V190REPLY]->(q:V190Q)-[:V190HAS]->(t:V190T)<-[:V190HAS]-(q2:V190Q)<-[:V190REPLY]-(other:V190M)
RETURN q.id AS q, t.id AS t, q2.id AS q2, other.id AS o ORDER BY q, q2');
SELECT * FROM pdb_cypher('MATCH (p:V190P {id: 10}), (t:V190T {id: 2}) WITH p, t
MATCH (p)-[:V190KNOWS|V190CREATOR|V190REPLY|V190HAS*1..4]-(t) RETURN p.id AS p, t.id AS t');

-- 5. The same closure with the name bound by an earlier MATCH in the
--    same scope (no WITH between).
SELECT * FROM pdb_cypher('MATCH (a:V190M {id: 100})-[:V190REPLY]->(q:V190Q)
MATCH (q)-[:V190HAS]->(t:V190T)<-[:V190HAS]-(q2:V190Q)<-[:V190REPLY]-(a) RETURN q.id AS q, t.id AS t, q2.id AS q2 ORDER BY q');

-- 6. A membership test over a list an earlier clause bound pushes into
--    the chain's last hop when every row of the batch carries the same
--    list: the collapse's statement carries the containment on the final
--    node (logged), and the residual Filter still answers.  Lists that
--    differ from row to row are not pushed (no containment logged) and
--    the Filter alone answers.  The chain starts at the friend so the
--    only expansion is the collapsed one (a plain hop would log its
--    timings).
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT * FROM pdb_cypher('MATCH (tag:V190T)-[:V190TYPE]->(base:V190C) WHERE base.name = ''root'' WITH collect(tag.id) AS tags
MATCH (friend:V190P)<-[:V190CREATOR]-(comment:V190M)-[:V190REPLY]->(:V190Q)-[:V190HAS]->(tag:V190T)
WHERE tag.id IN tags RETURN friend.id AS f, comment.id AS c, tag.id AS t ORDER BY f, c, t');
SELECT * FROM pdb_cypher('UNWIND [[1], [2, 3]] AS tags
MATCH (friend:V190P)<-[:V190CREATOR]-(comment:V190M)-[:V190REPLY]->(:V190Q)-[:V190HAS]->(tag:V190T)
WHERE tag.id IN tags RETURN tags, friend.id AS f, comment.id AS c, tag.id AS t ORDER BY f, c, t');
RESET client_min_messages;
RESET plexaridb.log_expand_sql;

SELECT pdb_cypher('MATCH (n) WHERE n:V190T OR n:V190P OR n:V190C OR n:V190M OR n:V190Q DETACH DELETE n') IS NOT NULL AS v190_cleanup;

-- ============================================================================
-- A WITH's WHERE filters the WITH's output rows: after DISTINCT, after an
-- aggregate, after ORDER BY / SKIP / LIMIT.  It reads each alias as the
-- WITH projected it, and a plain WITH's WHERE may also read a variable
-- the WITH does not project.  With DISTINCT or an aggregate that is an
-- error.  RETURN * lists only what is in scope.
-- ============================================================================
SELECT pdb_cypher('CREATE (p1:V278P {id: 1, name2: ''bob1'', k: 1}), (p2:V278P {id: 2, name2: ''ann2'', k: 2}),
 (p3:V278P {id: 3, name2: ''bob3'', k: 0}), (p4:V278P {id: 4, name2: ''ann4'', k: 1}),
 (p5:V278P {id: 5, name2: ''bob5'', k: 2}), (p6:V278P {id: 6, name2: ''ann6'', k: 0}),
 (p1)-[:V278K]->(p2), (p2)-[:V278K]->(p3), (p4)-[:V278K]->(p5)') IS NOT NULL AS v278_fixture;

-- The sweep: each WHERE form under each WITH shape, against the rows SQL
-- picks from the same data.  `win` is the shape's window over the people
-- by id (ORDER BY / SKIP / LIMIT run before the WHERE); a form that reads
-- `a`, which no shape projects, runs only where it may -- except through
-- an expression the WITH projects (a.name2, a.id), which reads the item.
CREATE TEMP TABLE v278_people AS
SELECT (properties->>'id')::int AS id, properties->>'name2' AS name2,
       (properties->>'k')::int AS k,
       EXISTS (SELECT 1 FROM pdb_edges e WHERE e.from_node = n.node_id AND e.edge_type = 'V278K') AS has_out
FROM pdb_nodes n WHERE node_type = 'V278P';
CREATE TEMP TABLE v278_shape (shape text, with_head text, with_tail text, win int[], narrows bool);
INSERT INTO v278_shape VALUES
 ('plain',           'WITH a.name2 AS name, a.id AS id',                '',                                 '{1,2,3,4,5,6}', false),
 ('order_limit',     'WITH a.name2 AS name, a.id AS id',                'ORDER BY id LIMIT 4',              '{1,2,3,4}',     false),
 ('order_skip',      'WITH a.name2 AS name, a.id AS id',                'ORDER BY id DESC SKIP 1 LIMIT 3',  '{3,4,5}',       false),
 ('order_by_dropped','WITH a.name2 AS name, a.id AS id',                'ORDER BY a.k, id LIMIT 3',         '{3,6,1}',       false),
 ('distinct',        'WITH DISTINCT a.name2 AS name, a.id AS id',       '',                                 '{1,2,3,4,5,6}', true),
 ('distinct_limit',  'WITH DISTINCT a.name2 AS name, a.id AS id',       'ORDER BY id LIMIT 4',              '{1,2,3,4}',     true),
 ('aggregate',       'WITH a.name2 AS name, a.id AS id, count(*) AS c', '',                                 '{1,2,3,4,5,6}', true),
 ('aggregate_limit', 'WITH a.name2 AS name, a.id AS id, count(*) AS c', 'ORDER BY id LIMIT 4',              '{1,2,3,4}',     true);
CREATE TEMP TABLE v278_form (form text, cypher text, reads_dropped bool, sql_pred text);
INSERT INTO v278_form VALUES
 ('param_string_op',   'name STARTS WITH $p',                    false, $$name2 LIKE 'a%'$$),
 ('projected_expr',    'a.name2 STARTS WITH $p AND a.id > 1',    false, $$name2 LIKE 'a%' AND id > 1$$),
 ('fn_of_dropped',     'toString(a.k) = $s',                     true,  $$k = 1$$),
 ('pattern_of_dropped','(a)-[:V278K]->()',                       true,  $$has_out$$),
 ('string_op_and',     'name CONTAINS "n" AND id > 2',           false, $$name2 LIKE '%n%' AND id > 2$$),
 ('or_with_dropped',   'name ENDS WITH "2" OR a.k = 0',          true,  $$name2 LIKE '%2' OR k = 0$$),
 ('or_projected',      'id % 2 = 0 OR name = "bob1"',            false, $$id % 2 = 0 OR name2 = 'bob1'$$),
 ('exists_of_alias',   'EXISTS { MATCH (b:V278P {id: id})-[:V278K]->() }', false, $$has_out$$);
CREATE FUNCTION pg_temp.v278_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r->>'id', ',' ORDER BY (r->>'id')::int), '')
   FROM pdb_cypher(q, '{"p": "a", "s": "1"}') r $$;
CREATE FUNCTION pg_temp.v278_expected(win int[], pred text) RETURNS text LANGUAGE plpgsql AS
$$ DECLARE res text;
BEGIN
  EXECUTE format('SELECT coalesce(string_agg(id::text, '','' ORDER BY id), '''') FROM v278_people WHERE id = ANY($1) AND (%s)', pred)
    INTO res USING win;
  RETURN res;
END $$;
CREATE TEMP TABLE v278_case AS
SELECT s.shape, f.form,
       format('MATCH (a:V278P) %s %s WHERE %s RETURN id', s.with_head, s.with_tail, f.cypher) AS q,
       pg_temp.v278_expected(s.win, f.sql_pred) AS expected
FROM v278_shape s CROSS JOIN v278_form f
WHERE NOT (s.narrows AND f.reads_dropped);
CREATE TEMP TABLE v278_on AS SELECT shape, form, q, expected, pg_temp.v278_rows(q) AS got FROM v278_case;
SET plexaridb.optimizer_predicate_pushdown = off;
CREATE TEMP TABLE v278_off AS SELECT shape, form, q, expected, pg_temp.v278_rows(q) AS got FROM v278_case;
RESET plexaridb.optimizer_predicate_pushdown;
SELECT shape, count(*) AS forms,
       count(*) FILTER (WHERE a.got IS DISTINCT FROM a.expected) AS v278_wrong,
       count(*) FILTER (WHERE b.got IS DISTINCT FROM b.expected) AS v278_wrong_unpushed
FROM v278_on a JOIN v278_off b USING (shape, form, q, expected)
GROUP BY shape ORDER BY shape;
-- every case answers some rows and leaves some out (no trivial agreement)
SELECT count(*) FILTER (WHERE expected = '') AS v278_empty_cases,
       count(*) FILTER (WHERE expected = (SELECT string_agg(x::text, ',' ORDER BY x) FROM unnest(s.win) x)) AS v278_full_cases
FROM v278_case c JOIN v278_shape s USING (shape);

-- With DISTINCT or an aggregate, reading what the WITH does not project
-- is an error, in a property read and in a pattern.
SELECT * FROM pdb_cypher('MATCH (a:V278P) WITH DISTINCT a.k AS k WHERE a.id > 1 RETURN k');
SELECT * FROM pdb_cypher('MATCH (a:V278P) WITH a.k AS k, count(*) AS c WHERE a.id > 1 RETURN k');
SELECT * FROM pdb_cypher('MATCH (a:V278P) WITH DISTINCT a.k AS k WHERE (a)-[:V278K]->() RETURN k');
-- ...but a comprehension's own `a`, and an alias named `a`, are not that a.
SELECT r->>'k' AS v278_local_a FROM pdb_cypher('MATCH (a:V278P) WITH DISTINCT a.k AS k WHERE any(a IN [1, 2] WHERE a = k) RETURN k ORDER BY k') r;
SELECT r->>'a' AS v278_alias_a FROM pdb_cypher('MATCH (a:V278P) WITH DISTINCT a.k AS a WHERE a > 0 RETURN a ORDER BY a') r;

-- The ORDER BY of a RETURN or WITH with DISTINCT or an aggregate sorts the
-- projected rows the same way: reading what the projection does not hold
-- is an error at any depth of the key, in a comprehension, a subquery or
-- an aggregate's argument.
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY a.id');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY COUNT { MATCH (b:V278P) WHERE b.id > a.id }');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY [x IN [a.id] | x][0]');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY sum(a.id)');
SELECT * FROM pdb_cypher('MATCH (a:V278P) WITH a.k AS k, count(*) AS c ORDER BY a.id RETURN k');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN DISTINCT a.k AS k ORDER BY [x IN [a.id] | x][0]');
-- A key holding an aggregate reads, outside the aggregate, only grouping
-- keys projected plainly; a projected compound expression beside it is
-- ambiguous, as the same projected item would be.
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN a.k + a.id, count(*) AS c ORDER BY a.k + a.id + count(*)');
-- What the projection holds stays readable: a projected expression, with
-- or without an alias, a projected variable's properties, an alias in a
-- subquery or a comprehension, a projected aggregate, and a
-- comprehension's own `a`.
SELECT n, (SELECT string_agg(coalesce(r->>'k', r->>'a.k', r->'a'->>'id'), ',' ORDER BY i)
           FROM pdb_cypher(q) WITH ORDINALITY AS t(r, i)) AS sorted
FROM (VALUES
 (1, 'MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY a.k DESC'),
 (2, 'MATCH (a:V278P) RETURN a.k, count(*) AS c ORDER BY a.k DESC'),
 (3, 'MATCH (a:V278P) RETURN a, count(*) AS c ORDER BY a.id DESC'),
 (4, 'MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY COUNT { MATCH (b:V278P) WHERE b.k > k }'),
 (5, 'MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY [x IN [a.k] | -x][0]'),
 (6, 'MATCH (a:V278P) RETURN a.k AS k, sum(a.id) AS s ORDER BY sum(a.id) DESC'),
 (7, 'MATCH (a:V278P) RETURN a.k AS k, count(*) AS c ORDER BY [a IN [k] | -a][0]')) t(n, q)
ORDER BY n;

-- A name a comprehension, a quantifier or a pattern expression binds is
-- in scope only inside that expression, in a sort key as anywhere else,
-- and a name a WITH did not project is out of scope for later clauses:
-- each read below is an undefined variable, not a null.
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS n WITH n ORDER BY [x IN [n] | x][0] RETURN n, x');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS n RETURN n ORDER BY [x IN [n] | x][0], x');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS n WITH n ORDER BY [x IN [n] | x][0] WHERE x > 0 RETURN n');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS n WITH [x IN [n] | x] AS l RETURN l, x');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS n WITH n WHERE any(q IN [n] WHERE q > 0) RETURN n, q');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN [(a)-->(m) | m.k] AS l, m');
SELECT * FROM pdb_cypher('WITH 1 AS a, 2 AS b WITH a RETURN a, b');
-- A later clause or a later expression may bind the name afresh.
SELECT r AS v278_rebound FROM pdb_cypher('UNWIND [1, 2] AS n WITH n ORDER BY [x IN [n] | x][0] UNWIND [5] AS x RETURN n, x ORDER BY n') r;
SELECT r AS v278_rebound_local FROM pdb_cypher('WITH 1 AS x, 2 AS y WITH y RETURN [x IN [y] | x * 10] AS l') r;

-- A subquery's body reads only what it imports.  An importing WITH of a
-- CALL body may not name a variable a WITH dropped, and a body after an
-- aggregate or DISTINCT may not read, or bind afresh, a name the
-- projection hides -- whatever clauses the body ends with -- even when the
-- body never runs (one row to sort).
SELECT * FROM pdb_cypher('WITH 1 AS a, 2 AS b WITH a CALL { WITH b RETURN b AS bb } RETURN a, bb');
SELECT * FROM pdb_cypher('WITH 1 AS a, 2 AS b WITH a, count(*) AS c ORDER BY COLLECT { RETURN b } RETURN a');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN 5 AS c, count(*) AS z ORDER BY COUNT { MATCH (a)-->(m) RETURN m LIMIT 2 }');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN 5 AS c, count(*) AS z ORDER BY COUNT { MATCH (a)-->(m) RETURN m SKIP 1 }');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN 5 AS c, count(*) AS z ORDER BY COLLECT { MATCH (a)-->(m) RETURN m.k ORDER BY m.k }');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN 5 AS c, count(*) AS z ORDER BY COUNT { OPTIONAL MATCH (a)-->(m) RETURN m }');
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN DISTINCT 5 AS c ORDER BY COUNT { MATCH (a)-->(m) RETURN DISTINCT m }');
-- A key equal to the projected subquery reads it; a body naming only its
-- own variables may stand anywhere.
SELECT r AS v278_body_same FROM pdb_cypher('MATCH (a:V278P) RETURN COUNT { MATCH (a)-->(m) RETURN m LIMIT 1 } AS c, count(*) AS z ORDER BY COUNT { MATCH (a)-->(m) RETURN m LIMIT 1 }') r;
SELECT r AS v278_body_own FROM pdb_cypher('WITH 1 AS a, 2 AS b WITH a RETURN a, COLLECT { MATCH (b:V278P) RETURN b.k ORDER BY b.k LIMIT 1 } AS l') r;
-- A name a WITH dropped is bound afresh by a later pattern, of any kind.
SELECT r AS v278_fresh_node FROM pdb_cypher('WITH 1 AS q, 2 AS b WITH q MATCH (b:V278P) RETURN q, b.k AS k ORDER BY k LIMIT 1') r;
SELECT r AS v278_fresh_rel FROM pdb_cypher('UNWIND [1, 2] AS r WITH 1 AS q MATCH (:V278P)-[r]->() RETURN count(r) AS n') r;
SELECT r AS v278_fresh_path FROM pdb_cypher('WITH 1 AS q, 2 AS p WITH q MATCH p = (:V278P)-->() RETURN count(p) AS n') r;
SELECT * FROM pdb_cypher('WITH 1 AS a, 2 AS b MATCH (b) RETURN a');
-- A map projection's variable selector holds the variable under its name.
SELECT r AS v278_map_selector FROM pdb_cypher('MATCH (a:V278P) WITH a, 7 AS sel RETURN a{.k, sel} AS m ORDER BY m.k LIMIT 1') r;
SELECT * FROM pdb_cypher('MATCH (a:V278P) RETURN a{.k, nosuch} AS m');

-- The WHERE reads the value the WITH projected: an alias from rand() is
-- not drawn again (every surviving row passes the test it was kept by).
SELECT r->>'kept_by_test' AS v278_rand_plain
FROM pdb_cypher('UNWIND range(1, 400) AS x WITH x, rand() AS r WHERE r < 0.5 RETURN count(*) = sum(CASE WHEN r < 0.5 THEN 1 ELSE 0 END) AS kept_by_test') r;
SELECT r->>'kept_by_test' AS v278_rand_limit
FROM pdb_cypher('UNWIND range(1, 400) AS x WITH x, rand() AS r ORDER BY x LIMIT 300 WHERE r < 0.5 RETURN count(*) = sum(CASE WHEN r < 0.5 THEN 1 ELSE 0 END) AS kept_by_test') r;
SELECT r->>'kept_by_test' AS v278_rand_dropped
FROM pdb_cypher('MATCH (a:V278P) UNWIND range(1, 50) AS x WITH x, rand() AS r WHERE r < 0.5 AND a.k >= 0 RETURN count(*) = sum(CASE WHEN r < 0.5 THEN 1 ELSE 0 END) AS kept_by_test') r;

-- A variable the WITH drops is out of scope after it, even when the
-- WHERE read it (pushed, or carried for a residual): a later MATCH binds
-- the name afresh.
SELECT r->>'k' AS k, r->>'id' AS id
FROM pdb_cypher('MATCH (a:V278P {id: 1}) WITH a.k AS k WHERE a.id = 1 MATCH (a:V278P {id: 2}) RETURN k, a.id AS id') r;
SELECT r->>'k' AS k, r->>'id' AS id
FROM pdb_cypher('MATCH (a:V278P {id: 1}) WITH a.k AS k WHERE toString(a.id) = "1" MATCH (a:V278P {id: 2}) RETURN k, a.id AS id') r;

-- RETURN * lists what is in scope: not what a WITH dropped (read by its
-- WHERE or not), nor an expression's locals; a name bound again is back.
CREATE FUNCTION pg_temp.v278_cols(q text) RETURNS text LANGUAGE sql AS
$$ SELECT string_agg(DISTINCT k, ',' ORDER BY k) FROM pdb_cypher(q) r, jsonb_object_keys(r) k $$;
SELECT q AS v278_star_query, pg_temp.v278_cols(q) AS columns FROM (VALUES
 (1, 'MATCH (a:V278P {id: 1}) WITH a.name2 AS name RETURN *'),
 (2, 'MATCH (a:V278P {id: 1}) WITH a.name2 AS name WHERE a.k = 1 RETURN *'),
 (3, 'MATCH (a:V278P {id: 1}) WITH a, 1 AS one WITH one RETURN *'),
 (4, 'MATCH (a:V278P {id: 1}) WITH a.k AS k MATCH (a:V278P {id: 2}) RETURN *'),
 (5, 'MATCH (a:V278P {id: 1}) WITH * RETURN *'),
 (6, 'MATCH (a:V278P {id: 1}) WITH [x IN [1, 2] | x] AS l RETURN *'),
 (7, 'MATCH (a:V278P {id: 3}) WHERE NOT EXISTS { MATCH (a)-[:V278K]->(b) } RETURN *'),
 (8, 'MATCH (a:V278P {id: 1}) WITH a, [(a)-[:V278K]->(c) | c.id] AS cs RETURN *'),
 (9, 'UNWIND [1] AS u WITH u AS v UNWIND [2] AS w RETURN *'),
 (10, 'MATCH (a:V278P {id: 1}) FOREACH (x IN [] | SET a.k = x) RETURN *')) t(n, q)
ORDER BY n;

-- A subquery's inner query is planned again for each outer row, in memory
-- freed after it; the names the planner gives anonymous pattern elements,
-- and RETURN *'s scope list, live with the statement's memory, so the
-- outer query never reads a freed name.
SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int) AS v278_subquery_identity_with
FROM pdb_cypher('MATCH (n:V278P) WHERE exists { MATCH (n)-->(m) WITH m RETURN true } RETURN n.id AS id') r;
SELECT string_agg(r->>'id', ',' ORDER BY (r->>'id')::int) AS v278_subquery_return_star
FROM pdb_cypher('MATCH (n:V278P) WHERE exists { MATCH (n)-->(m) WITH m.k AS q RETURN * } RETURN n.id AS id') r;

DROP TABLE v278_people, v278_shape, v278_form, v278_case, v278_on, v278_off;
SELECT pdb_cypher('MATCH (n:V278P) DETACH DELETE n') IS NOT NULL AS v278_cleanup;

-- ============================================================================
-- A predicate is placed only where every name it reads means what it means
-- where it was written.  A WITH ends the scope of what it does not hand on
-- unchanged: a name it drops may be bound again by a later clause, and a
-- name it renames (`WITH b AS a`) is another value above it.  A WHERE on
-- the new binding, a sort key, a hint or a vector search must not reach
-- the earlier binding below the WITH (there it would filter the old rows,
-- and, taken off the Filter, leave the new binding unfiltered).
-- ============================================================================
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:V288P {id: i, k: i * 10})') IS NOT NULL AS v288_people;
SELECT pdb_cypher('MATCH (a:V288P) WHERE a.id > 1 SET a.tag = ''t''') IS NOT NULL AS v288_tags;
SELECT pdb_cypher('MATCH (a:V288P), (b:V288P) WHERE b.id = a.id + 1 CREATE (a)-[:V288R {w: a.id}]->(b)') IS NOT NULL AS v288_chain;
SELECT pdb_cypher('UNWIND range(1, 5) AS i CREATE (:V288S {id: i})-[:V288T]->(:V288S {id: 100 - i * 7 % 5})') IS NOT NULL AS v288_pairs;
SELECT pdb_cypher('CREATE (:V288Q {id: 1, j: 1, k: 2}), (:V288Q {id: 2, j: 1, k: 1}), (:V288Q {id: 3, j: 2, k: 2})') IS NOT NULL AS v288_q;

-- The sweep: each shape as written, and with the re-bound (or renamed)
-- name spelled freshly -- the same query by the scoping rules -- against
-- the rows it should answer, under predicate pushdown and the Filter
-- pushdown through a Project, each on and off.  Cartesian reordering stays
-- off: when it puts a re-binding side first, the row merge reads the
-- WITH's item from the slot the two bindings share, which is the slot
-- model, not where a predicate is placed.  OPTIONAL MATCH re-binding is
-- left out for the same reason.
CREATE TEMP TABLE v288_case (shape text, written text, fresh text, expected jsonb);
INSERT INTO v288_case VALUES
 ('node_eq',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a:V288P) WHERE a.id = 2 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (b:V288P) WHERE b.id = 2 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('node_eq_every_k',
  $c$MATCH (a:V288P) WITH a.k AS k MATCH (a:V288P) WHERE a.id = 2 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P) WITH a.k AS k MATCH (b:V288P) WHERE b.id = 2 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}, {"k": 20, "id": 2}, {"k": 30, "id": 2}, {"k": 40, "id": 2}, {"k": 50, "id": 2}, {"k": 60, "id": 2}]'),
 ('node_or',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a:V288P) WHERE a.id = 2 OR a.id = 3 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (b:V288P) WHERE b.id = 2 OR b.id = 3 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}, {"k": 10, "id": 3}]'),
 ('node_in',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a:V288P) WHERE a.id IN [2, 3] RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (b:V288P) WHERE b.id IN [2, 3] RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}, {"k": 10, "id": 3}]'),
 ('node_not_pushable',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a:V288P) WHERE a.id + 0 = 2 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (b:V288P) WHERE b.id + 0 = 2 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('node_label',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a) WHERE a:V288P RETURN count(*) AS n$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (b) WHERE b:V288P RETURN count(*) AS n$c$,
  '[{"n": 6}]'),
 ('relationship',
  $c$MATCH ()-[r:V288R {w: 1}]->() WITH r.w AS w MATCH ()-[r:V288R]->() WHERE r.w = 3 RETURN w, r.w AS rw$c$,
  $c$MATCH ()-[r:V288R {w: 1}]->() WITH r.w AS w MATCH ()-[s:V288R]->() WHERE s.w = 3 RETURN w, s.w AS rw$c$,
  '[{"w": 1, "rw": 3}]'),
 ('expand_then_scan',
  $c$MATCH (:V288P)-[:V288R]->(a:V288P {id: 2}) WITH a.k AS k MATCH (a:V288P)-[:V288R]->(y:V288P) WHERE a.id = 4 RETURN k, a.id AS id, y.id AS y$c$,
  $c$MATCH (:V288P)-[:V288R]->(a:V288P {id: 2}) WITH a.k AS k MATCH (b:V288P)-[:V288R]->(y:V288P) WHERE b.id = 4 RETURN k, b.id AS id, y.id AS y$c$,
  '[{"k": 20, "y": 5, "id": 4}]'),
 ('aggregate_with',
  $c$MATCH (a:V288P) WITH count(*) AS c MATCH (a:V288P) WHERE a.id = 2 RETURN c, a.id AS id$c$,
  $c$MATCH (a:V288P) WITH count(*) AS c MATCH (b:V288P) WHERE b.id = 2 RETURN c, b.id AS id$c$,
  '[{"c": 6, "id": 2}]'),
 ('carried_then_rebound',
  $c$MATCH (a:V288P) WITH a.k AS k WHERE a.id = 1 MATCH (a:V288P) WHERE a.id = 2 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P) WITH a.k AS k WHERE a.id = 1 MATCH (b:V288P) WHERE b.id = 2 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('unwind_between',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k UNWIND [1] AS u MATCH (a:V288P) WHERE a.id = 2 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k UNWIND [1] AS u MATCH (b:V288P) WHERE b.id = 2 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('unwind_rebinds',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k UNWIND [{age: 50}, {age: 30}] AS a MATCH (b:V288P {id: 2}) WHERE a.age > 40 RETURN k, a.age AS age, b.id AS b$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k UNWIND [{age: 50}, {age: 30}] AS m MATCH (b:V288P {id: 2}) WHERE m.age > 40 RETURN k, m.age AS age, b.id AS b$c$,
  '[{"b": 2, "k": 10, "age": 50}]'),
 ('rename_then_match',
  $c$MATCH (a:V288P), (b:V288P {id: 5}) WITH b AS a MATCH (a)-[:V288R]->(c:V288P) WHERE a.id = 5 RETURN a.id AS id, c.id AS c$c$,
  $c$MATCH (a:V288P), (b:V288P {id: 5}) WITH b AS x MATCH (x)-[:V288R]->(c:V288P) WHERE x.id = 5 RETURN x.id AS id, c.id AS c$c$,
  '[{"c": 6, "id": 5}, {"c": 6, "id": 5}, {"c": 6, "id": 5}, {"c": 6, "id": 5}, {"c": 6, "id": 5}, {"c": 6, "id": 5}]'),
 ('rename_with_where',
  $c$MATCH (a:V288P), (b:V288P) WITH b AS a WHERE a.id = 3 RETURN count(*) AS n$c$,
  $c$MATCH (a:V288P), (b:V288P) WITH b AS x WHERE x.id = 3 RETURN count(*) AS n$c$,
  '[{"n": 6}]'),
 ('chained_with_where',
  $c$MATCH (a:V288P), (b:V288P) WITH b AS a WITH a WHERE a.id = 3 RETURN count(*) AS n$c$,
  $c$MATCH (a:V288P), (b:V288P) WITH b AS x WITH x WHERE x.id = 3 RETURN count(*) AS n$c$,
  '[{"n": 6}]'),
 ('chained_with_match',
  $c$MATCH (a:V288P), (b:V288P) WITH b AS a WITH a MATCH (a)-[:V288R]->(c:V288P) WHERE a.id = 3 RETURN count(*) AS n, collect(DISTINCT c.id) AS cs$c$,
  $c$MATCH (a:V288P), (b:V288P) WITH b AS x WITH x MATCH (x)-[:V288R]->(c:V288P) WHERE x.id = 3 RETURN count(*) AS n, collect(DISTINCT c.id) AS cs$c$,
  '[{"n": 6, "cs": [4]}]'),
 ('other_name_kept',
  $c$MATCH (a:V288P {id: 1}), (b:V288P) WITH b MATCH (a:V288P) WHERE a.id = 2 RETURN count(*) AS n, collect(DISTINCT a.id) AS ids$c$,
  $c$MATCH (a:V288P {id: 1}), (b:V288P) WITH b MATCH (x:V288P) WHERE x.id = 2 RETURN count(*) AS n, collect(DISTINCT x.id) AS ids$c$,
  '[{"n": 6, "ids": [2]}]'),
 ('bound_value_rebound',
  $c$UNWIND [1] AS x MATCH (n:V288Q) WHERE n.j = x WITH n UNWIND [2] AS x MATCH (n) WHERE n.k = x RETURN n.id AS id$c$,
  $c$UNWIND [1] AS x MATCH (n:V288Q) WHERE n.j = x WITH n UNWIND [2] AS y MATCH (n) WHERE n.k = y RETURN n.id AS id$c$,
  '[{"id": 1}]'),
 ('path_rebound',
  $c$MATCH (s:V288P {id: 1}) MATCH p = (s)-[:V288R*1..2]->(:V288P) WITH length(p) AS l MATCH p = (:V288P {id: 3})-[:V288R*1..2]->(:V288P) WHERE ALL(x IN nodes(p) WHERE x.id <= 4) RETURN l, length(p) AS m$c$,
  $c$MATCH (s:V288P {id: 1}) MATCH p = (s)-[:V288R*1..2]->(:V288P) WITH length(p) AS l MATCH q = (:V288P {id: 3})-[:V288R*1..2]->(:V288P) WHERE ALL(x IN nodes(q) WHERE x.id <= 4) RETURN l, length(q) AS m$c$,
  '[{"l": 1, "m": 1}, {"l": 2, "m": 1}]'),
 ('hint_rebound',
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a:V288P) USING INDEX a:V288P(tag) WHERE a.id = 2 RETURN k, a.id AS id$c$,
  $c$MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (b:V288P) USING INDEX b:V288P(tag) WHERE b.id = 2 RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('with_limit_where',
  $c$MATCH (a:V288P) WITH a ORDER BY a.id LIMIT 2 WHERE a.id > 1 RETURN a.id AS id$c$,
  $c$MATCH (a:V288P) WITH a AS x ORDER BY x.id LIMIT 2 WHERE x.id > 1 RETURN x.id AS id$c$,
  '[{"id": 2}]'),
 ('keep_aggregate_key',
  $c$MATCH (a:V288P) WITH a, count(*) AS c MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id AS id, b.id AS b, c$c$,
  $c$MATCH (x:V288P) WITH x, count(*) AS c MATCH (x)-[:V288R]->(b:V288P) WHERE x.id = 2 RETURN x.id AS id, b.id AS b, c$c$,
  '[{"b": 3, "c": 1, "id": 2}]'),
 ('keep_distinct',
  $c$MATCH (a:V288P) WITH DISTINCT a MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id AS id, b.id AS b$c$,
  $c$MATCH (x:V288P) WITH DISTINCT x MATCH (x)-[:V288R]->(b:V288P) WHERE x.id = 2 RETURN x.id AS id, b.id AS b$c$,
  '[{"b": 3, "id": 2}]'),
 ('keep_let',
  $c$MATCH (a:V288P) LET z = 1 MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id AS id, b.id AS b, z$c$,
  $c$MATCH (x:V288P) LET z = 1 MATCH (x)-[:V288R]->(b:V288P) WHERE x.id = 2 RETURN x.id AS id, b.id AS b, z$c$,
  '[{"b": 3, "z": 1, "id": 2}]'),
 ('sort_swap',
  $c$MATCH (b:V288S)-[:V288T]->(a:V288S) WITH b AS a, a AS b RETURN a.id AS aid, b.id AS bid ORDER BY a.id DESC LIMIT 2$c$,
  $c$MATCH (b:V288S)-[:V288T]->(a:V288S) WITH b AS x, a AS y RETURN x.id AS aid, y.id AS bid ORDER BY x.id DESC LIMIT 2$c$,
  '[{"aid": 5, "bid": 100}, {"aid": 4, "bid": 97}]'),
 ('sort_rename_expand',
  $c$MATCH (b:V288S)-[:V288T]->(a:V288S) WITH b AS a RETURN a.id AS aid ORDER BY a.id DESC LIMIT 2$c$,
  $c$MATCH (b:V288S)-[:V288T]->(a:V288S) WITH b AS x RETURN x.id AS aid ORDER BY x.id DESC LIMIT 2$c$,
  '[{"aid": 5}, {"aid": 4}]'),
 ('sort_rename_scan',
  $c$MATCH (a:V288P) WITH {id: 100 - a.id} AS a RETURN a.id AS id ORDER BY a.id LIMIT 2$c$,
  $c$MATCH (a:V288P) WITH {id: 100 - a.id} AS m RETURN m.id AS id ORDER BY m.id LIMIT 2$c$,
  '[{"id": 94}, {"id": 95}]'),
 ('key_prune_source',
  $c$MATCH (b:V288S)-[:V288T]->(a:V288S) WITH a AS b, b AS a RETURN b.id AS bid ORDER BY a.id DESC LIMIT 2$c$,
  $c$MATCH (b:V288S)-[:V288T]->(a:V288S) WITH a AS y, b AS x RETURN y.id AS bid ORDER BY x.id DESC LIMIT 2$c$,
  '[{"bid": 100}, {"bid": 97}]'),
 ('key_prune_not_destination',
  $c$MATCH (s:V288S)-[:V288T]->(d:V288S) WITH d AS s, s AS x RETURN x.id AS xid ORDER BY s.id DESC LIMIT 2$c$,
  $c$MATCH (s:V288S)-[:V288T]->(d:V288S) WITH d AS y, s AS x RETURN x.id AS xid ORDER BY y.id DESC LIMIT 2$c$,
  '[{"xid": 5}, {"xid": 3}]');
CREATE FUNCTION pg_temp.v288_rows(q text) RETURNS text LANGUAGE plpgsql AS
$$ DECLARE res text;
BEGIN
  SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text COLLATE "C"), '') INTO res FROM pdb_cypher(q) r;
  RETURN res;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERROR: ' || SQLERRM;
END $$;
CREATE FUNCTION pg_temp.v288_canon(rows jsonb) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(e::text, ' ' ORDER BY e::text COLLATE "C"), '') FROM jsonb_array_elements(rows) e $$;
CREATE TEMP TABLE v288_run (setting text, shape text, written text, fresh text, expected text);
SET plexaridb.opt_cartesian_reorder = off;
INSERT INTO v288_run SELECT 'defaults', shape, pg_temp.v288_rows(written), pg_temp.v288_rows(fresh), pg_temp.v288_canon(expected) FROM v288_case;
SET plexaridb.optimizer_predicate_pushdown = off;
INSERT INTO v288_run SELECT 'pushdown_off', shape, pg_temp.v288_rows(written), pg_temp.v288_rows(fresh), pg_temp.v288_canon(expected) FROM v288_case;
SET plexaridb.optimizer_filter_through_project = off;
INSERT INTO v288_run SELECT 'both_off', shape, pg_temp.v288_rows(written), pg_temp.v288_rows(fresh), pg_temp.v288_canon(expected) FROM v288_case;
RESET plexaridb.optimizer_predicate_pushdown;
INSERT INTO v288_run SELECT 'through_project_off', shape, pg_temp.v288_rows(written), pg_temp.v288_rows(fresh), pg_temp.v288_canon(expected) FROM v288_case;
RESET plexaridb.optimizer_filter_through_project;
RESET plexaridb.opt_cartesian_reorder;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE written IS DISTINCT FROM expected) AS v288_written_wrong,
       count(*) FILTER (WHERE fresh IS DISTINCT FROM expected) AS v288_fresh_wrong
FROM v288_run GROUP BY shape ORDER BY shape;
-- every shape answers rows
SELECT count(*) FILTER (WHERE expected = '') AS v288_empty_cases FROM v288_run;

-- Where the pushdown lands.  Through a WITH that hands the name on (a
-- grouping key, DISTINCT, LET), and a WITH's own WHERE through its alias,
-- the scan below takes the predicate; nothing passes a WITH's LIMIT; in
-- the re-bound case the new scan takes it and the earlier one keeps only
-- its own properties.
CREATE FUNCTION pg_temp.v288_scans(q text) RETURNS text LANGUAGE sql AS
$$ SELECT string_agg(CASE WHEN l LIKE '%[pushdown]%' THEN 'pushed' ELSE 'not pushed' END
                     || CASE WHEN l LIKE '%{props}%' THEN ' (own properties)' ELSE '' END,
                     ', ' ORDER BY l LIKE '%{props}%' DESC)
   FROM regexp_split_to_table(pdb_cypher_explain(q), E'\n') l WHERE l LIKE '%ScanNodes(a:V288P%' $$;
SELECT q AS v288_pushdown_query, pg_temp.v288_scans(q) AS scans FROM (VALUES
 (1, 'MATCH (a:V288P) WITH a MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id, b.id'),
 (2, 'MATCH (a:V288P) WITH a, count(*) AS c MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id, b.id, c'),
 (3, 'MATCH (a:V288P) WITH DISTINCT a MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id, b.id'),
 (4, 'MATCH (a:V288P) LET z = 1 MATCH (a)-[:V288R]->(b:V288P) WHERE a.id = 2 RETURN a.id, b.id, z'),
 (5, 'MATCH (a:V288P) WITH a.k AS k WHERE k = 30 RETURN k'),
 (6, 'MATCH (a:V288P) WITH a.k AS k, count(*) AS c WHERE k = 30 RETURN k, c'),
 (7, 'MATCH (a:V288P) WITH a ORDER BY a.id LIMIT 2 WHERE a.id > 1 RETURN a.id'),
 (8, 'MATCH (a:V288P {id: 1}) WITH a.k AS k MATCH (a:V288P) WHERE a.id = 2 RETURN k, a.id')) t(n, q)
ORDER BY n;

-- The re-bound variable-length relationship is in the next section's
-- sweep, which checks that it does not read the list the earlier binding
-- left in its slot.
DROP TABLE v288_case, v288_run;
SELECT pdb_cypher('MATCH (n) WHERE n:V288P OR n:V288S OR n:V288Q DETACH DELETE n') IS NOT NULL AS v288_cleanup;

-- ============================================================================
-- A WITH seals the scope it ends.  Every variable slot that is not a name
-- the WITH hands on is null after the WITH's last step: the WITH's Project
-- writes its items into the low slots, an aggregate's fast paths do the
-- same,
-- and a variable the WITH drops keeps the value the clauses below gave it.
-- A later clause that binds a dropped name again must find nothing there:
-- an OPTIONAL MATCH that finds nothing must answer null, a Cartesian
-- product must merge the same rows whichever side the reorder puts first,
-- and a variable-length relationship or path bound again must start
-- empty.  Each shape answers as the same query with the name spelled
-- freshly, with the Cartesian reorder on and off.
-- ============================================================================
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:V292P {id: i, k: i * 10})') IS NOT NULL AS v292_people;
SELECT pdb_cypher('MATCH (a:V292P), (b:V292P) WHERE b.id = a.id + 1 CREATE (a)-[:V292R {w: a.id}]->(b)') IS NOT NULL AS v292_chain;
SELECT pdb_cypher('CREATE (al:V292A {name: ''Alice''})-[:V292K]->(:V292A {name: ''Bob''}), (al)-[:V292W]->(:V292C {name: ''Acme''})') IS NOT NULL AS v292_alice;

CREATE TEMP TABLE v292_case (shape text, written text, fresh text, expected jsonb);
INSERT INTO v292_case VALUES
 ('optional_no_match',
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k OPTIONAL MATCH (a:V292P {id: 99}) RETURN k, a$c$,
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k OPTIONAL MATCH (b:V292P {id: 99}) RETURN k, b AS a$c$,
  '[{"a": null, "k": 10}]'),
 ('optional_match',
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k OPTIONAL MATCH (a:V292P {id: 2}) RETURN k, a.id AS id$c$,
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k OPTIONAL MATCH (b:V292P {id: 2}) RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('optional_hash_match',
  $c$MATCH (a:V292P)-[:V292R]->(x:V292P) WHERE a.id <= 2 WITH x OPTIONAL MATCH (x)-[:V292R]->(a:V292P) RETURN x.id AS x, a.id AS a$c$,
  $c$MATCH (a:V292P)-[:V292R]->(x:V292P) WHERE a.id <= 2 WITH x OPTIONAL MATCH (x)-[:V292R]->(b:V292P) RETURN x.id AS x, b.id AS a$c$,
  '[{"a": 3, "x": 2}, {"a": 4, "x": 3}]'),
 ('optional_hash_no_match',
  $c$MATCH (a:V292P)-[:V292R]->(x:V292P) WHERE a.id >= 4 WITH x OPTIONAL MATCH (x)-[:V292R]->(a:V292P) RETURN x.id AS x, a.id AS a$c$,
  $c$MATCH (a:V292P)-[:V292R]->(x:V292P) WHERE a.id >= 4 WITH x OPTIONAL MATCH (x)-[:V292R]->(b:V292P) RETURN x.id AS x, b.id AS a$c$,
  '[{"a": 6, "x": 5}, {"a": null, "x": 6}]'),
 ('optional_nested_loop',
  $c$MATCH (a:V292P)-[:V292R]->(x:V292P) WHERE a.id >= 4 WITH x, a.k AS k OPTIONAL MATCH (x)-[:V292R]->(a:V292P) RETURN x.id AS x, k, a.id AS a$c$,
  $c$MATCH (a:V292P)-[:V292R]->(x:V292P) WHERE a.id >= 4 WITH x, a.k AS k OPTIONAL MATCH (x)-[:V292R]->(b:V292P) RETURN x.id AS x, k, b.id AS a$c$,
  '[{"a": 6, "k": 40, "x": 5}, {"a": null, "k": 50, "x": 6}]'),
 ('cartesian_project',
  $c$MATCH (a:V292P) WITH a.k AS k MATCH (a:V292P {id: 2}) RETURN k, a.id AS id$c$,
  $c$MATCH (a:V292P) WITH a.k AS k MATCH (b:V292P {id: 2}) RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}, {"k": 20, "id": 2}, {"k": 30, "id": 2}, {"k": 40, "id": 2}, {"k": 50, "id": 2}, {"k": 60, "id": 2}]'),
 ('cartesian_project_no_match',
  $c$MATCH (a:V292P) WITH a.k AS k MATCH (a:V292P {id: 99}) RETURN k, a.id AS id$c$,
  $c$MATCH (a:V292P) WITH a.k AS k MATCH (b:V292P {id: 99}) RETURN k, b.id AS id$c$,
  '[]'),
 ('cartesian_aggregate',
  $c$MATCH (a:V292P) WITH count(*) AS c MATCH (a:V292P) WHERE a.id = 2 RETURN c, a.id AS id$c$,
  $c$MATCH (a:V292P) WITH count(*) AS c MATCH (b:V292P) WHERE b.id = 2 RETURN c, b.id AS id$c$,
  '[{"c": 6, "id": 2}]'),
 ('aggregate_key_slot',
  $c$MATCH (a:V292P) WITH a.k % 20 AS g, count(*) AS c MATCH (a:V292P {id: 1}) RETURN g, c, a.id AS id$c$,
  $c$MATCH (a:V292P) WITH a.k % 20 AS g, count(*) AS c MATCH (b:V292P {id: 1}) RETURN g, c, b.id AS id$c$,
  '[{"c": 3, "g": 0, "id": 1}, {"c": 3, "g": 10, "id": 1}]'),
 ('aggregate_degree',
  $c$MATCH (a:V292P)-[:V292R]->(b) WITH a, count(b) AS d MATCH (b:V292P {id: 1}) RETURN a.id AS a, d, b.id AS b$c$,
  $c$MATCH (a:V292P)-[:V292R]->(b) WITH a, count(b) AS d MATCH (x:V292P {id: 1}) RETURN a.id AS a, d, x.id AS b$c$,
  '[{"a": 1, "b": 1, "d": 1}, {"a": 2, "b": 1, "d": 1}, {"a": 3, "b": 1, "d": 1}, {"a": 4, "b": 1, "d": 1}, {"a": 5, "b": 1, "d": 1}]'),
 ('varlen_after_item',
  $c$MATCH (:V292P {id: 1})-[r:V292R*1..2]->() WITH size(r) AS s MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN s, size(r) AS m$c$,
  $c$MATCH (:V292P {id: 1})-[r:V292R*1..2]->() WITH size(r) AS s MATCH (:V292P {id: 3})-[q:V292R*1..2]->() RETURN s, size(q) AS m$c$,
  '[{"m": 1, "s": 1}, {"m": 1, "s": 2}, {"m": 2, "s": 1}, {"m": 2, "s": 2}]'),
 ('varlen_after_identity',
  $c$MATCH (:V292P {id: 1})-[r:V292R*1..2]->(y) WITH y MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN y.id AS y, size(r) AS m$c$,
  $c$MATCH (:V292P {id: 1})-[r:V292R*1..2]->(y) WITH y MATCH (:V292P {id: 3})-[q:V292R*1..2]->() RETURN y.id AS y, size(q) AS m$c$,
  '[{"m": 1, "y": 2}, {"m": 1, "y": 3}, {"m": 2, "y": 2}, {"m": 2, "y": 3}]'),
 ('varlen_declared_late',
  $c$MATCH (s:V292P {id: 1}) MATCH (s)-[r:V292R*1..2]->() WITH size(r) AS z MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN z, size(r) AS m$c$,
  $c$MATCH (s:V292P {id: 1}) MATCH (s)-[r:V292R*1..2]->() WITH size(r) AS z MATCH (:V292P {id: 3})-[q:V292R*1..2]->() RETURN z, size(q) AS m$c$,
  '[{"m": 1, "z": 1}, {"m": 1, "z": 2}, {"m": 2, "z": 1}, {"m": 2, "z": 2}]'),
 ('varlen_kept',
  $c$MATCH (:V292P {id: 1})-[r:V292R*1..2]->() WITH r MATCH ()-[r*]->() RETURN size(r) AS m$c$,
  $c$MATCH (:V292P {id: 1})-[r:V292R*1..2]->() WITH r AS q MATCH ()-[q*]->() RETURN size(q) AS m$c$,
  '[{"m": 1}, {"m": 2}]'),
 ('path_after_item',
  $c$MATCH p = (:V292P {id: 1})-[:V292R*1..2]->(:V292P) WITH length(p) AS l MATCH p = (:V292P {id: 3})-[:V292R*1..2]->(:V292P) WHERE ALL(x IN nodes(p) WHERE x.id <= 4) RETURN l, length(p) AS m$c$,
  $c$MATCH p = (:V292P {id: 1})-[:V292R*1..2]->(:V292P) WITH length(p) AS l MATCH q = (:V292P {id: 3})-[:V292R*1..2]->(:V292P) WHERE ALL(x IN nodes(q) WHERE x.id <= 4) RETURN l, length(q) AS m$c$,
  '[{"l": 1, "m": 1}, {"l": 2, "m": 1}]'),
 ('path_declared_late',
  $c$MATCH (s:V292P {id: 1}) MATCH p = (s)-[:V292R*1..2]->(:V292P) WITH length(p) AS l MATCH p = (:V292P {id: 3})-[:V292R*1..2]->(:V292P) WHERE ALL(x IN nodes(p) WHERE x.id <= 4) RETURN l, length(p) AS m$c$,
  $c$MATCH (s:V292P {id: 1}) MATCH p = (s)-[:V292R*1..2]->(:V292P) WITH length(p) AS l MATCH q = (:V292P {id: 3})-[:V292R*1..2]->(:V292P) WHERE ALL(x IN nodes(q) WHERE x.id <= 4) RETURN l, length(q) AS m$c$,
  '[{"l": 1, "m": 1}, {"l": 2, "m": 1}]'),
 ('path_kept',
  $c$MATCH p = (:V292P {id: 1})-[:V292R*1..2]->() WITH p RETURN length(p) AS l$c$,
  $c$MATCH p = (:V292P {id: 1})-[:V292R*1..2]->() WITH p AS q RETURN length(q) AS l$c$,
  '[{"l": 1}, {"l": 2}]'),
 ('top_distinct',
  $c$MATCH (a:V292P) WITH DISTINCT a.k % 20 AS g OPTIONAL MATCH (a:V292P {id: 99}) RETURN g, a$c$,
  $c$MATCH (a:V292P) WITH DISTINCT a.k % 20 AS g OPTIONAL MATCH (b:V292P {id: 99}) RETURN g, b AS a$c$,
  '[{"a": null, "g": 0}, {"a": null, "g": 10}]'),
 ('top_sort_skip_limit',
  $c$MATCH (a:V292P) WITH a.k AS k ORDER BY k DESC SKIP 1 LIMIT 2 OPTIONAL MATCH (a:V292P {id: 99}) RETURN k, a$c$,
  $c$MATCH (a:V292P) WITH a.k AS k ORDER BY k DESC SKIP 1 LIMIT 2 OPTIONAL MATCH (b:V292P {id: 99}) RETURN k, b AS a$c$,
  '[{"a": null, "k": 40}, {"a": null, "k": 50}]'),
 ('top_where_pushed',
  $c$MATCH (a:V292P) WITH a.k AS k WHERE k = 30 OPTIONAL MATCH (a:V292P {id: 99}) RETURN k, a$c$,
  $c$MATCH (a:V292P) WITH a.k AS k WHERE k = 30 OPTIONAL MATCH (b:V292P {id: 99}) RETURN k, b AS a$c$,
  '[{"a": null, "k": 30}]'),
 ('top_where_residual',
  $c$MATCH (a:V292P) WITH a.k AS k WHERE k + 0 = 30 OPTIONAL MATCH (a:V292P {id: 99}) RETURN k, a$c$,
  $c$MATCH (a:V292P) WITH a.k AS k WHERE k + 0 = 30 OPTIONAL MATCH (b:V292P {id: 99}) RETURN k, b AS a$c$,
  '[{"a": null, "k": 30}]'),
 ('top_where_reset',
  $c$MATCH (a:V292P) WITH a.k AS k WHERE a.id + 0 = 3 OPTIONAL MATCH (a:V292P {id: 99}) RETURN k, a$c$,
  $c$MATCH (a:V292P) WITH a.k AS k WHERE a.id + 0 = 3 OPTIONAL MATCH (b:V292P {id: 99}) RETURN k, b AS a$c$,
  '[{"a": null, "k": 30}]'),
 ('top_aggregate',
  $c$MATCH (a:V292P) WITH count(*) AS c OPTIONAL MATCH (a:V292P {id: 99}) RETURN c, a$c$,
  $c$MATCH (a:V292P) WITH count(*) AS c OPTIONAL MATCH (b:V292P {id: 99}) RETURN c, b AS a$c$,
  '[{"a": null, "c": 6}]'),
 ('identity_over_filter',
  $c$MATCH (a:V292P)-[:V292R]->(b) WHERE b.id > 4 WITH b OPTIONAL MATCH (a:V292P {id: 99}) RETURN b.id AS b, a$c$,
  $c$MATCH (a:V292P)-[:V292R]->(b) WHERE b.id > 4 WITH b OPTIONAL MATCH (x:V292P {id: 99}) RETURN b.id AS b, x AS a$c$,
  '[{"a": null, "b": 5}, {"a": null, "b": 6}]'),
 ('identity_over_optional',
  $c$MATCH (x:V292P {id: 6}) OPTIONAL MATCH (x)-[:V292R]->(a) WITH x MATCH (a:V292P {id: 2}) RETURN x.id AS x, a.id AS a$c$,
  $c$MATCH (x:V292P {id: 6}) OPTIONAL MATCH (x)-[:V292R]->(a) WITH x MATCH (b:V292P {id: 2}) RETURN x.id AS x, b.id AS a$c$,
  '[{"a": 2, "x": 6}]'),
 ('identity_over_cartesian',
  $c$MATCH (a:V292P {id: 1}), (b:V292P {id: 2}) WITH b MATCH (a:V292P {id: 3}) RETURN b.id AS b, a.id AS a$c$,
  $c$MATCH (a:V292P {id: 1}), (b:V292P {id: 2}) WITH b MATCH (c:V292P {id: 3}) RETURN b.id AS b, c.id AS a$c$,
  '[{"a": 3, "b": 2}]'),
 ('identity_over_call',
  $c$CALL { MATCH (z:V292P {id: 1}) RETURN z AS a, z.k AS k } WITH k MATCH (a:V292P {id: 2}) RETURN k, a.id AS aid$c$,
  $c$CALL { MATCH (z:V292P {id: 1}) RETURN z AS a, z.k AS k } WITH k MATCH (b:V292P {id: 2}) RETURN k, b.id AS aid$c$,
  '[{"k": 10, "aid": 2}]'),
 ('identity_over_foreach',
  $c$MATCH (a:V292P {id: 1}), (b:V292P {id: 2}) FOREACH (x IN [1] | SET b.f = x) WITH b MATCH (a:V292P {id: 3}) RETURN b.id AS bid, a.id AS aid$c$,
  $c$MATCH (a:V292P {id: 1}), (b:V292P {id: 2}) FOREACH (x IN [1] | SET b.f = x) WITH b MATCH (c:V292P {id: 3}) RETURN b.id AS bid, c.id AS aid$c$,
  '[{"aid": 3, "bid": 2}]'),
 ('call_import',
  $c$MATCH (a:V292P {id: 1}) CALL { WITH a MATCH (a)-[:V292R]->(b) WITH b MATCH (a:V292P {id: 4}) RETURN a.id AS ia } RETURN a.id AS a, ia$c$,
  $c$MATCH (a:V292P {id: 1}) CALL { WITH a MATCH (a)-[:V292R]->(b) WITH b MATCH (c:V292P {id: 4}) RETURN c.id AS ia } RETURN a.id AS a, ia$c$,
  '[{"a": 1, "ia": 4}]'),
 ('correlated_cartesian',
  $c$MATCH (a:V292P {id: 2}) WITH a.k AS k MATCH (a:V292P {k: k}) RETURN k, a.id AS id$c$,
  $c$MATCH (a:V292P {id: 2}) WITH a.k AS k MATCH (b:V292P {k: k}) RETURN k, b.id AS id$c$,
  '[{"k": 20, "id": 2}]'),
 ('union_branches',
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k OPTIONAL MATCH (a:V292P {id: 99}) RETURN k, a.id AS a UNION ALL MATCH (a:V292P {id: 2}) WITH a.k AS k OPTIONAL MATCH (a:V292P {id: 3}) RETURN k, a.id AS a$c$,
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k OPTIONAL MATCH (b:V292P {id: 99}) RETURN k, b.id AS a UNION ALL MATCH (a:V292P {id: 2}) WITH a.k AS k OPTIONAL MATCH (b:V292P {id: 3}) RETURN k, b.id AS a$c$,
  '[{"a": null, "k": 10}, {"a": 3, "k": 20}]'),
 ('window_over_order',
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k MATCH (a:V292P) WITH k, a ORDER BY a.id DESC RETURN k, a.id AS id, row_number() AS rn$c$,
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k MATCH (b:V292P) WITH k, b ORDER BY b.id DESC RETURN k, b.id AS id, row_number() AS rn$c$,
  '[{"k": 10, "id": 6, "rn": 1}, {"k": 10, "id": 5, "rn": 2}, {"k": 10, "id": 4, "rn": 3}, {"k": 10, "id": 3, "rn": 4}, {"k": 10, "id": 2, "rn": 5}, {"k": 10, "id": 1, "rn": 6}]'),
 ('dead_items',
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k, a.id AS unused MATCH (a:V292P {id: 2}) RETURN k, a.id AS id$c$,
  $c$MATCH (a:V292P {id: 1}) WITH a.k AS k, a.id AS unused MATCH (b:V292P {id: 2}) RETURN k, b.id AS id$c$,
  '[{"k": 10, "id": 2}]'),
 ('two_optionals',
  $c$MATCH (p:V292A {name: 'Alice'}) OPTIONAL MATCH (p)-[:V292K]->(friend) WITH p, friend OPTIONAL MATCH (p)-[:V292W]->(company) RETURN p.name AS pn, friend.name AS fn, company.name AS cn$c$,
  $c$MATCH (q:V292A {name: 'Alice'}) OPTIONAL MATCH (q)-[:V292K]->(friend) WITH q, friend OPTIONAL MATCH (q)-[:V292W]->(company) RETURN q.name AS pn, friend.name AS fn, company.name AS cn$c$,
  '[{"cn": "Acme", "fn": "Bob", "pn": "Alice"}]');
CREATE FUNCTION pg_temp.v292_rows(q text) RETURNS text LANGUAGE plpgsql AS
$$ DECLARE res text;
BEGIN
  SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text COLLATE "C"), '') INTO res FROM pdb_cypher(q) r;
  RETURN res;
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERROR: ' || SQLERRM;
END $$;
CREATE FUNCTION pg_temp.v292_canon(rows jsonb) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(e::text, ' ' ORDER BY e::text COLLATE "C"), '') FROM jsonb_array_elements(rows) e $$;
CREATE TEMP TABLE v292_run (setting text, shape text, written text, fresh text, expected text);
INSERT INTO v292_run SELECT 'reorder', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(fresh), pg_temp.v292_canon(expected) FROM v292_case;
SET plexaridb.opt_cartesian_reorder = off;
INSERT INTO v292_run SELECT 'no_reorder', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(fresh), pg_temp.v292_canon(expected) FROM v292_case;
RESET plexaridb.opt_cartesian_reorder;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE written IS DISTINCT FROM expected) AS v292_written_wrong,
       count(*) FILTER (WHERE fresh IS DISTINCT FROM expected) AS v292_fresh_wrong
FROM v292_run GROUP BY shape ORDER BY shape;
-- what a wrong shape answered, if any
SELECT setting, shape, written, fresh FROM v292_run WHERE written IS DISTINCT FROM expected OR fresh IS DISTINCT FROM expected ORDER BY shape, setting;

-- The CREATE chain of 16 clauses or more runs unrolled, outside the
-- dispatcher's exits; an identity WITH over it still seals the scope.
SELECT pg_temp.v292_rows($c$CREATE (a:V292T {i: 1}) CREATE (b:V292T {i: 2}) CREATE (c:V292T {i: 3}) CREATE (d:V292T {i: 4})
 CREATE (e:V292T {i: 5}) CREATE (f:V292T {i: 6}) CREATE (g:V292T {i: 7}) CREATE (h:V292T {i: 8}) CREATE (i:V292T {i: 9})
 CREATE (j:V292T {i: 10}) CREATE (k:V292T {i: 11}) CREATE (l:V292T {i: 12}) CREATE (m:V292T {i: 13}) CREATE (n:V292T {i: 14})
 CREATE (o:V292T {i: 15}) CREATE (q:V292T {i: 16}) CREATE (r:V292T {i: 17})
 WITH b MATCH (a:V292T {i: 3}) RETURN b.i AS b, a.i AS a$c$) AS v292_create_chain;
SELECT pdb_cypher('MATCH (n:V292T) DETACH DELETE n') IS NOT NULL AS v292_create_cleanup;

-- PROFILE runs the dispatcher's profiling exit: the variable-length
-- pattern bound again answers its four rows there too.
SELECT substring(r->>'profile' from '\(([0-9]+) rows') AS v292_profile_rows
FROM pdb_cypher($c$PROFILE MATCH (:V292P {id: 1})-[r:V292R*1..2]->() WITH size(r) AS s MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN s, size(r) AS m$c$) r;

-- An identity WITH whose dropped names nothing above names loses its
-- Project; one whose dropped name is bound again keeps it --
-- also when the WITH's top is a WHERE's Filter above that Project.
CREATE FUNCTION pg_temp.v292_projects(q text) RETURNS bigint LANGUAGE sql AS
$$ SELECT count(*) FROM regexp_split_to_table(pdb_cypher_explain(q), E'\n') l WHERE l ~ '^\s*Project\(' $$;
SELECT q AS v292_identity_query, pg_temp.v292_projects(q) AS projects FROM (VALUES
 (1, 'MATCH (a:V292P)-[:V292R]->(b) WITH b MATCH (b)-[:V292R]->(c) RETURN c.id'),
 (2, 'MATCH (:V292P {id: 1})-[r:V292R*1..2]->(y) WITH y MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN y.id, size(r)'),
 (3, 'MATCH (:V292P {id: 1})-[r:V292R*1..2]->(y) WITH y WHERE y.k > 10 OR y.id = 99 MATCH (y)-[:V292R]->(z) RETURN z.id'),
 (4, 'MATCH (:V292P {id: 1})-[r:V292R*1..2]->(y) WITH y WHERE y.k > 10 OR y.id = 99 MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN y.id, size(r)')) t(n, q)
ORDER BY n;
SELECT pg_temp.v292_rows('MATCH (:V292P {id: 1})-[r:V292R*1..2]->(y) WITH y WHERE y.k > 10 OR y.id = 99 MATCH (:V292P {id: 3})-[r:V292R*1..2]->() RETURN y.id AS y, size(r) AS n') AS v292_filter_top_rebound;

-- RETURN * lists the WITH's names and the name bound again.
SELECT string_agg(DISTINCT k, ',' ORDER BY k) AS v292_star_columns
FROM pdb_cypher('MATCH (a:V292P {id: 1}) WITH a.k AS k MATCH (a:V292P {id: 2}) RETURN *') r, jsonb_object_keys(r) k;

-- `WITH *, x AS y`: the star's names and the item (Neo4j answers id 1, y 10).
SELECT pg_temp.v292_rows('MATCH (a:V292P {id: 1}) WITH *, a.k AS y RETURN a.id AS id, y') AS v292_with_star_extra;

-- Subquery bodies with a WITH of their own: the outer name stays in
-- scope through it (the outer scope is the body's base layer, as in
-- Neo4j), so the body's MATCH or OPTIONAL MATCH of it reads the outer
-- node -- the OPTIONAL MATCH that does not match keeps it bound.  The
-- outer node is 1, so a MATCH of it as {id: 3} matches nothing (false,
-- as Neo4j answers; a fresh `a` would find node 3).
SELECT n AS v292_subquery, pg_temp.v292_rows(q) AS answers FROM (VALUES
 (1, 'MATCH (a:V292P {id: 1}) RETURN EXISTS { MATCH (a)-[:V292R]->(b) WITH b MATCH (a:V292P {id: 3}) RETURN a } AS e'),
 (2, 'MATCH (a:V292P {id: 1}) RETURN COLLECT { MATCH (a)-[:V292R]->(b) WITH b MATCH (a:V292P) WHERE a.id > 4 RETURN a.id } AS ids'),
 (3, 'MATCH (a:V292P {id: 1}) RETURN EXISTS { MATCH (a)-[:V292R]->(b) WITH b WHERE a.id = 1 RETURN b } AS e'),
 (4, 'MATCH (a:V292P {id: 1}) RETURN COLLECT { MATCH (a)-[:V292R]->(b) WITH b.k AS bk OPTIONAL MATCH (a:V292P {id: 99}) RETURN a.id } AS l')) t(n, q)
ORDER BY n;

-- The fused aggregate fast paths (each answers a whole MATCH ... WITH ...
-- aggregate shape at once; pdb_count_store_hits() and pdb_fof_meet_hits()
-- count their answers) read a
-- WITH's chain of operators without building its rows and decide what is
-- bound from the plan: with a name bound again after their WITH they answer
-- as the general executor does (plexaridb.count_store_paths off) and as
-- the query with a fresh name does.
SELECT pdb_cypher('CREATE (a:V292FP {id: 1}), (b:V292FP {id: 2}), (c:V292FP {id: 3}), (p1:V292FG {n: 1}), (p2:V292FG {n: 2}), (p3:V292FG {n: 3}),
 (tt:V292FT {name: ''TT''}), (g1:V292FT {name: ''G1''}), (g2:V292FT {name: ''G2''}),
 (a)-[:V292FK]->(b), (b)-[:V292FK]->(c), (p1)-[:V292FC]->(b), (p2)-[:V292FC]->(c), (p3)-[:V292FC]->(a),
 (p1)-[:V292FH]->(tt), (p1)-[:V292FH]->(g1), (p2)-[:V292FH]->(tt), (p2)-[:V292FH]->(g1), (p2)-[:V292FH]->(g2),
 (p3)-[:V292FH]->(tt), (p3)-[:V292FH]->(g2)') IS NOT NULL AS v292_cotag_fixture;
SELECT pdb_cypher('CREATE (s:V292SP {id: 1}), (m1:V292SM {x: 3}), (m2:V292SM {x: 7}), (m3:V292SM {x: 9}), (g1:V292SG {name: ''g1''}), (g2:V292SG {name: ''g2''}),
 (s)-[:V292ST1]->(m1), (s)-[:V292ST1]->(m2), (s)-[:V292ST1]->(m3),
 (m1)-[:V292ST2]->(g1), (m2)-[:V292ST2]->(g1), (m2)-[:V292ST2]->(g2), (m3)-[:V292ST2]->(g2)') IS NOT NULL AS v292_pairs_fixture;
SELECT pdb_cypher('CREATE (p:V292MP {id: 1, fn: ''A'', ln: ''a''}), (f1:V292MP {id: 2, fn: ''B'', ln: ''b''}), (x:V292MP {id: 3, fn: ''C'', ln: ''c''}),
 (y:V292MP {id: 4, fn: ''D'', ln: ''d''}), (t1:V292MT {name: ''t1''}), (t2:V292MT {name: ''t2''}),
 (p)-[:V292MK]->(f1), (f1)-[:V292MK]->(x), (f1)-[:V292MK]->(y),
 (p)-[:V292MI]->(t1), (p)-[:V292MI]->(t2), (x)-[:V292MI]->(t1), (x)-[:V292MI]->(t2), (y)-[:V292MI]->(t2)') IS NOT NULL AS v292_meet_fixture;
SELECT pdb_store_register_hot_property('x', 'V292SM') IS NULL AS v292_hot_x;
SELECT pdb_store_register_hot_property('id', 'V292MP') IS NULL AS v292_hot_id;
SELECT public.test_store_build() IS NOT NULL AS v292_built;
CREATE TEMP TABLE v292_tier (tier text, written text, fresh text, expected jsonb);
INSERT INTO v292_tier VALUES
 ('frontier_cotag',
  $c$MATCH (p:V292FP {id: 1})-[:V292FK*1..2]-(f:V292FP)<-[:V292FC]-(post:V292FG)-[:V292FH]->(t:V292FT {name: 'TT'}) WITH DISTINCT post MATCH (post)-[:V292FH]->(t:V292FT) WHERE t.name <> 'TT' RETURN t.name AS tagName, count(post) AS postCount$c$,
  $c$MATCH (p:V292FP {id: 1})-[:V292FK*1..2]-(f:V292FP)<-[:V292FC]-(post:V292FG)-[:V292FH]->(t:V292FT {name: 'TT'}) WITH DISTINCT post MATCH (post)-[:V292FH]->(other:V292FT) WHERE other.name <> 'TT' RETURN other.name AS tagName, count(post) AS postCount$c$,
  '[{"tagName": "G1", "postCount": 2}, {"tagName": "G2", "postCount": 1}]'),
 ('pair_case_sums',
  $c$MATCH (g:V292SP) WITH g AS s MATCH (s)-[:V292ST1]->(m:V292SM)-[:V292ST2]->(g:V292SG) WITH DISTINCT g, m WITH g, CASE WHEN m.x >= 5 THEN 1 ELSE 0 END AS c WITH g, sum(c) AS n RETURN g.name AS g, n$c$,
  $c$MATCH (z:V292SP) WITH z AS s MATCH (s)-[:V292ST1]->(m:V292SM)-[:V292ST2]->(g:V292SG) WITH DISTINCT g, m WITH g, CASE WHEN m.x >= 5 THEN 1 ELSE 0 END AS c WITH g, sum(c) AS n RETURN g.name AS g, n$c$,
  '[{"g": "g1", "n": 1}, {"g": "g2", "n": 2}]'),
 ('fof_meet',
  $c$MATCH (p:V292MP {id: 1})-[:V292MK]-(t:V292MP)-[:V292MK]-(fof:V292MP) WHERE fof.id <> 1 AND NOT (p)-[:V292MK]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:V292MI]->(t:V292MT)<-[:V292MI]-(p) RETURN fof.id AS id, fof.fn AS fn, fof.ln AS ln, count(t) AS score ORDER BY score DESC, id ASC LIMIT 10$c$,
  $c$MATCH (p:V292MP {id: 1})-[:V292MK]-(mid:V292MP)-[:V292MK]-(fof:V292MP) WHERE fof.id <> 1 AND NOT (p)-[:V292MK]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:V292MI]->(t:V292MT)<-[:V292MI]-(p) RETURN fof.id AS id, fof.fn AS fn, fof.ln AS ln, count(t) AS score ORDER BY score DESC, id ASC LIMIT 10$c$,
  '[{"fn": "C", "id": 3, "ln": "c", "score": 2}, {"fn": "D", "id": 4, "ln": "d", "score": 1}]');
-- each fast path answers its query, the re-bound one and the fresh one
CREATE FUNCTION pg_temp.v292_tier_fired(q text) RETURNS bool LANGUAGE plpgsql AS
$$ BEGIN
  PERFORM pdb_gai_stats_reset();
  PERFORM count(*) FROM pdb_cypher(q);
  RETURN pdb_count_store_hits() > 0 OR pdb_fof_meet_hits() > 0;
END $$;
SELECT tier, pg_temp.v292_tier_fired(written) AS v292_written_fired,
       pg_temp.v292_tier_fired(fresh) AS v292_fresh_fired
FROM v292_tier ORDER BY tier;
CREATE TEMP TABLE v292_tier_run (setting text, tier text, written text, fresh text, expected text);
INSERT INTO v292_tier_run SELECT 'tiers', tier, pg_temp.v292_rows(written), pg_temp.v292_rows(fresh), pg_temp.v292_canon(expected) FROM v292_tier;
SET plexaridb.count_store_paths = off;
INSERT INTO v292_tier_run SELECT 'row_path', tier, pg_temp.v292_rows(written), pg_temp.v292_rows(fresh), pg_temp.v292_canon(expected) FROM v292_tier;
RESET plexaridb.count_store_paths;
SELECT tier, count(*) AS settings,
       count(*) FILTER (WHERE written IS DISTINCT FROM expected) AS v292_tier_written_wrong,
       count(*) FILTER (WHERE fresh IS DISTINCT FROM expected) AS v292_tier_fresh_wrong
FROM v292_tier_run GROUP BY tier ORDER BY tier;
SELECT setting, tier, written FROM v292_tier_run WHERE written IS DISTINCT FROM expected ORDER BY tier, setting;

DROP TABLE v292_case, v292_run, v292_tier, v292_tier_run;
SELECT pdb_cypher('MATCH (n) WHERE n:V292P OR n:V292A OR n:V292C OR n:V292FP OR n:V292FG OR n:V292FT OR n:V292SP OR n:V292SM OR n:V292SG OR n:V292MP OR n:V292MT DETACH DELETE n') IS NOT NULL AS v292_cleanup;

-- ============================================================================
-- A value a crossed WITH projects reaches the result.  The property-pruning
-- passes walk down from an Expand through WITH Projects to the operator
-- that binds a variable, and decide its properties are unread only when no
-- plan step above that operator reads them, including a WITH between that
-- reads m.k or renames m; otherwise the value would come back null.  Each shape
-- runs at the defaults and with each pruning pass off, against the same
-- query with the WITH removed or its names made distinct.
-- ============================================================================
SELECT pdb_cypher('UNWIND range(1, 6) AS i CREATE (:V293P {id: i, k: i * 10})') IS NOT NULL AS v293_people;
SELECT pdb_cypher('MATCH (a:V293P) WHERE a.id > 1 SET a.tag = ''t''') IS NOT NULL AS v293_tags;
SELECT pdb_cypher('MATCH (a:V293P), (b:V293P) WHERE b.id = a.id + 1 CREATE (a)-[:V293R {w: a.id}]->(b)') IS NOT NULL AS v293_chain;
CREATE TEMP TABLE v293_case (shape text, written text, plain text, expected jsonb);
INSERT INTO v293_case VALUES
 ('skip_dst_item',
  $c$MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m, m.k AS n MATCH (m)-[:V293R]->(t:V293P) RETURN n, t.id AS t$c$,
  $c$MATCH (s:V293P)-[:V293R]->(m:V293P)-[:V293R]->(t:V293P) RETURN m.k AS n, t.id AS t$c$,
  '[{"n": 20, "t": 3}, {"n": 30, "t": 4}, {"n": 40, "t": 5}, {"n": 50, "t": 6}]'),
 ('skip_dst_rename',
  $c$MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m AS z MATCH (z)-[:V293R]->(t:V293P) RETURN z.id AS z, t.id AS t$c$,
  $c$MATCH (s:V293P)-[:V293R]->(z:V293P)-[:V293R]->(t:V293P) RETURN z.id AS z, t.id AS t$c$,
  '[{"t": 3, "z": 2}, {"t": 4, "z": 3}, {"t": 5, "z": 4}, {"t": 6, "z": 5}]'),
 ('skip_dst_rename_twice',
  $c$MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m AS z WITH z AS y MATCH (y)-[:V293R]->(t:V293P) RETURN y.k AS k, t.id AS t$c$,
  $c$MATCH (s:V293P)-[:V293R]->(y:V293P)-[:V293R]->(t:V293P) RETURN y.k AS k, t.id AS t$c$,
  '[{"k": 20, "t": 3}, {"k": 30, "t": 4}, {"k": 40, "t": 5}, {"k": 50, "t": 6}]'),
 ('skip_dst_where_reset',
  $c$MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m WHERE s.k > 10 MATCH (m)-[:V293R]->(t:V293P) RETURN m.k AS k, t.id AS t$c$,
  $c$MATCH (s:V293P)-[:V293R]->(m:V293P)-[:V293R]->(t:V293P) WHERE s.k > 10 RETURN m.k AS k, t.id AS t$c$,
  '[{"k": 30, "t": 4}, {"k": 40, "t": 5}, {"k": 50, "t": 6}]'),
 ('column_prune_rename',
  $c$MATCH (a:V293P)-[:V293R]->(x:V293P) WITH x AS a, a.k AS s MATCH (a)-[:V293R]->(b:V293P) RETURN s, b.id AS b$c$,
  $c$MATCH (a0:V293P)-[:V293R]->(x:V293P) WITH x AS a, a0.k AS s MATCH (a)-[:V293R]->(b:V293P) RETURN s, b.id AS b$c$,
  '[{"b": 3, "s": 10}, {"b": 4, "s": 20}, {"b": 5, "s": 30}, {"b": 6, "s": 40}]'),
 ('kept_source_rename',
  $c$MATCH (a:V293P)-[:V293R]->(x:V293P) WITH x AS a MATCH (a)-[:V293R]-(b:V293P {tag: 't'}) RETURN a.id AS a, b.id AS b$c$,
  $c$MATCH (a0:V293P)-[:V293R]->(x:V293P) WITH x AS a MATCH (a)-[:V293R]-(b:V293P {tag: 't'}) RETURN a.id AS a, b.id AS b$c$,
  '[{"a": 2, "b": 3}, {"a": 3, "b": 2}, {"a": 3, "b": 4}, {"a": 4, "b": 3}, {"a": 4, "b": 5}, {"a": 5, "b": 4}, {"a": 5, "b": 6}, {"a": 6, "b": 5}]');
CREATE TEMP TABLE v293_run (setting text, shape text, written text, plain text, expected text);
INSERT INTO v293_run SELECT 'defaults', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain), pg_temp.v292_canon(expected) FROM v293_case;
SET plexaridb.optimizer_skip_dst_props = off;
INSERT INTO v293_run SELECT 'skip_dst_props_off', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain), pg_temp.v292_canon(expected) FROM v293_case;
RESET plexaridb.optimizer_skip_dst_props;
SET plexaridb.optimizer_column_pruning = off;
INSERT INTO v293_run SELECT 'column_pruning_off', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain), pg_temp.v292_canon(expected) FROM v293_case;
RESET plexaridb.optimizer_column_pruning;
SET plexaridb.opt_cross_project_pruning = off;
INSERT INTO v293_run SELECT 'cross_project_off', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain), pg_temp.v292_canon(expected) FROM v293_case;
RESET plexaridb.opt_cross_project_pruning;
SET plexaridb.opt_dead_variable_elim = off;
INSERT INTO v293_run SELECT 'dead_variable_off', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain), pg_temp.v292_canon(expected) FROM v293_case;
RESET plexaridb.opt_dead_variable_elim;
SELECT shape, count(*) AS settings,
       count(*) FILTER (WHERE written IS DISTINCT FROM expected) AS v293_written_wrong,
       count(*) FILTER (WHERE plain IS DISTINCT FROM expected) AS v293_plain_wrong
FROM v293_run GROUP BY shape ORDER BY shape;
-- what a wrong shape answered, if any
SELECT setting, shape, written FROM v293_run WHERE written IS DISTINCT FROM expected ORDER BY shape, setting;

-- The passes still prune where nothing reads the value: a WITH that hands
-- m on, or renames it, with only t read above.
CREATE FUNCTION pg_temp.v293_skips(q text) RETURNS bigint LANGUAGE sql AS
$$ SELECT count(*) FROM regexp_split_to_table(pdb_cypher_explain(q), E'\n') l WHERE l ~ 'skip-dst-props' $$;
SELECT q AS v293_pruned_query, pg_temp.v293_skips(q) AS skips FROM (VALUES
 (1, 'MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m MATCH (m)-[:V293R]->(t:V293P) RETURN t.id'),
 (2, 'MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m AS z MATCH (z)-[:V293R]->(t:V293P) RETURN t.id'),
 (3, 'MATCH (s:V293P)-[:V293R]->(m:V293P) WITH m, m.k AS n MATCH (m)-[:V293R]->(t:V293P) RETURN n, t.id')) t(n, q)
ORDER BY n;

-- The fused aggregate fast paths read a WITH's chain of operators and match
-- names across it: a WITH that renames into the name the fast path expects,
-- or swaps two, is another binding, so the fast path declines (returns no
-- answer) and the general executor answers.
SELECT pdb_cypher('CREATE (a:V293FP {id: 1}), (b:V293FP {id: 2}), (c:V293FP {id: 3}), (p1:V293FG {n: 1}), (p2:V293FG {n: 2}), (p3:V293FG {n: 3}),
 (tt:V293FT {name: ''TT''}), (g1:V293FT {name: ''G1''}), (g2:V293FT {name: ''G2''}),
 (a)-[:V293FK]->(b), (b)-[:V293FK]->(c), (p1)-[:V293FC]->(b), (p2)-[:V293FC]->(c), (p3)-[:V293FC]->(a),
 (p1)-[:V293FH]->(tt), (p1)-[:V293FH]->(g1), (p2)-[:V293FH]->(tt), (p2)-[:V293FH]->(g1), (p2)-[:V293FH]->(g2),
 (p3)-[:V293FH]->(tt), (p3)-[:V293FH]->(g2), (b)-[:V293FH]->(g2)') IS NOT NULL AS v293_cotag_fixture;
SELECT pdb_cypher('CREATE (p:V293MP {id: 1, fn: ''A'', ln: ''a''}), (f1:V293MP {id: 2, fn: ''B'', ln: ''b''}), (x:V293MP {id: 3, fn: ''C'', ln: ''c''}),
 (y:V293MP {id: 4, fn: ''D'', ln: ''d''}), (t1:V293MT {name: ''t1''}), (t2:V293MT {name: ''t2''}), (t3:V293MT {name: ''t3''}),
 (p)-[:V293MK]->(f1), (f1)-[:V293MK]->(x), (f1)-[:V293MK]->(y),
 (p)-[:V293MI]->(t1), (p)-[:V293MI]->(t2), (x)-[:V293MI]->(t1), (x)-[:V293MI]->(t2), (y)-[:V293MI]->(t2), (x)-[:V293MI]->(t3)') IS NOT NULL AS v293_meet_fixture;
-- the latest per group: likers of person 0's messages; a like's cd and a
-- message's cd2 order the messages differently
SELECT pdb_cypher('CREATE (:V293LP {id: 0})') IS NOT NULL AS v293_latest_person;
SELECT pdb_cypher('UNWIND range(1, 6) AS i MATCH (p:V293LP {id: 0}) CREATE (:V293LM {id: 100 + i, cd2: (i * 37) % 11})-[:V293LC]->(p)') IS NOT NULL AS v293_latest_messages;
SELECT pdb_cypher('UNWIND range(1, 5) AS j CREATE (:V293LP {id: j})') IS NOT NULL AS v293_latest_likers;
SELECT pdb_cypher('MATCH (l:V293LP), (m:V293LM) WHERE l.id > 0 AND (l.id + m.id) % 3 <> 0 CREATE (l)-[:V293LL {cd: (l.id * 13 + m.id * 7) % 23}]->(m)') IS NOT NULL AS v293_latest_likes;
SELECT pdb_store_register_hot_property('id', 'V293MP') IS NULL AS v293_hot_id;
SELECT public.test_store_build() IS NOT NULL AS v293_built;
CREATE TEMP TABLE v293_tier (tier text, written text, fires bool, expected jsonb);
INSERT INTO v293_tier VALUES
 ('cotag_identity',
  $c$MATCH (p:V293FP {id: 1})-[:V293FK*1..2]-(f:V293FP)<-[:V293FC]-(post:V293FG)-[:V293FH]->(t:V293FT {name: 'TT'}) WITH DISTINCT post MATCH (post)-[:V293FH]->(t:V293FT) WHERE t.name <> 'TT' RETURN t.name AS tagName, count(post) AS postCount$c$,
  true, '[{"tagName": "G1", "postCount": 2}, {"tagName": "G2", "postCount": 1}]'),
 ('cotag_renamed_into',
  $c$MATCH (p:V293FP {id: 1})-[:V293FK*1..2]-(f:V293FP)<-[:V293FC]-(post:V293FG)-[:V293FH]->(t:V293FT {name: 'TT'}) WITH DISTINCT f AS post MATCH (post)-[:V293FH]->(t:V293FT) WHERE t.name <> 'TT' RETURN t.name AS tagName, count(post) AS postCount$c$,
  false, '[{"tagName": "G2", "postCount": 1}]'),
 ('meet_identity',
  $c$MATCH (p:V293MP {id: 1})-[:V293MK]-(t:V293MP)-[:V293MK]-(fof:V293MP) WHERE fof.id <> 1 AND NOT (p)-[:V293MK]-(fof) WITH DISTINCT p, fof MATCH (fof)-[:V293MI]->(t:V293MT)<-[:V293MI]-(p) RETURN fof.id AS id, fof.fn AS fn, fof.ln AS ln, count(t) AS score ORDER BY score DESC, id ASC LIMIT 10$c$,
  true, '[{"fn": "C", "id": 3, "ln": "c", "score": 2}, {"fn": "D", "id": 4, "ln": "d", "score": 1}]'),
 ('meet_swapped',
  $c$MATCH (p:V293MP {id: 1})-[:V293MK]-(t:V293MP)-[:V293MK]-(fof:V293MP) WHERE fof.id <> 1 AND NOT (p)-[:V293MK]-(fof) WITH DISTINCT p AS fof, fof AS p MATCH (fof)-[:V293MI]->(t:V293MT)<-[:V293MI]-(p) RETURN fof.id AS id, fof.fn AS fn, fof.ln AS ln, count(t) AS score ORDER BY score DESC, id ASC LIMIT 10$c$,
  false, '[{"fn": "A", "id": 1, "ln": "a", "score": 3}]'),
 ('meet_duplicated',
  $c$MATCH (p:V293MP {id: 1})-[:V293MK]-(t:V293MP)-[:V293MK]-(fof:V293MP) WHERE fof.id <> 1 AND NOT (p)-[:V293MK]-(fof) WITH DISTINCT p, p AS fof MATCH (fof)-[:V293MI]->(t:V293MT)<-[:V293MI]-(p) RETURN fof.id AS id, fof.fn AS fn, fof.ln AS ln, count(t) AS score ORDER BY score DESC, id ASC LIMIT 10$c$,
  false, '[]');
CREATE FUNCTION pg_temp.v293_tier_fired(q text) RETURNS bool LANGUAGE plpgsql AS
$$ BEGIN
  PERFORM pdb_gai_stats_reset();
  PERFORM count(*) FROM pdb_cypher(q);
  RETURN pdb_count_store_hits() > 0 OR pdb_fof_meet_hits() > 0;
END $$;
SELECT tier, fires AS v293_should_fire, pg_temp.v293_tier_fired(written) AS v293_fired,
       pg_temp.v292_rows(written) = pg_temp.v292_canon(expected) AS v293_tiers_right
FROM v293_tier ORDER BY tier;
SET plexaridb.count_store_paths = off;
SELECT tier, pg_temp.v292_rows(written) = pg_temp.v292_canon(expected) AS v293_row_path_right
FROM v293_tier ORDER BY tier;
RESET plexaridb.count_store_paths;

-- The latest-per-group selection resolves a key's alias through the
-- WITHs above the chain; one that aliases the name again shadows the
-- earlier alias, and the items of one WITH read the names before it.
-- Rows with the selection on and off, against the same query with the
-- names made distinct.
SET plexaridb.exec_native_chain = on;
SET plexaridb.expand_csr_topology = on;
CREATE TEMP TABLE v293_latest (shape text, written text, plain text);
INSERT INTO v293_latest VALUES
 ('realiased',
  $c$MATCH (person:V293LP {id: 0})<-[:V293LC]-(message)<-[like:V293LL]-(liker:V293LP) WITH liker, message, like.cd AS t, person WITH liker, message, message.cd2 AS t, person WITH liker, message, t AS u, person ORDER BY u DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, t: u})) AS ll, person RETURN liker.id AS pid, ll.t AS lt, ll.msg.id AS mid ORDER BY lt DESC, toInteger(pid) ASC LIMIT 2$c$,
  $c$MATCH (person:V293LP {id: 0})<-[:V293LC]-(message)<-[like:V293LL]-(liker:V293LP) WITH liker, message, like.cd AS t0, person WITH liker, message, message.cd2 AS t, person WITH liker, message, t AS u, person ORDER BY u DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, t: u})) AS ll, person RETURN liker.id AS pid, ll.t AS lt, ll.msg.id AS mid ORDER BY lt DESC, toInteger(pid) ASC LIMIT 2$c$),
 ('sibling_alias',
  $c$MATCH (person:V293LP {id: 0})<-[:V293LC]-(message)<-[like:V293LL]-(liker:V293LP) WITH liker, message, message.cd2 AS t, like.cd AS t2, person WITH liker, message, t2 AS t, t AS u, person ORDER BY u DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, t: u})) AS ll, person RETURN liker.id AS pid, ll.t AS lt, ll.msg.id AS mid ORDER BY lt DESC, toInteger(pid) ASC LIMIT 2$c$,
  $c$MATCH (person:V293LP {id: 0})<-[:V293LC]-(message)<-[like:V293LL]-(liker:V293LP) WITH liker, message, message.cd2 AS t, like.cd AS t2, person WITH liker, message, t2 AS t3, t AS u, person ORDER BY u DESC, toInteger(message.id) ASC WITH liker, head(collect({msg: message, t: u})) AS ll, person RETURN liker.id AS pid, ll.t AS lt, ll.msg.id AS mid ORDER BY lt DESC, toInteger(pid) ASC LIMIT 2$c$);
CREATE TEMP TABLE v293_latest_run (setting text, shape text, written text, plain text);
INSERT INTO v293_latest_run SELECT 'selection_on', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain) FROM v293_latest;
SET plexaridb.native_chain_latest_prune = off;
INSERT INTO v293_latest_run SELECT 'selection_off', shape, pg_temp.v292_rows(written), pg_temp.v292_rows(plain) FROM v293_latest;
RESET plexaridb.native_chain_latest_prune;
SELECT setting, shape, written = plain AS v293_latest_same, written FROM v293_latest_run ORDER BY shape, setting;
-- the re-aliased shape is still selected
SELECT count(*) AS v293_latest_marked FROM v293_latest, regexp_split_to_table(pdb_cypher_explain(written), E'\n') l
 WHERE shape = 'realiased' AND l ~ 'latest-per-group';
RESET plexaridb.exec_native_chain;
RESET plexaridb.expand_csr_topology;

DROP TABLE v293_case, v293_run, v293_tier, v293_latest, v293_latest_run;
SELECT pdb_cypher('MATCH (n) WHERE n:V293P OR n:V293FP OR n:V293FG OR n:V293FT OR n:V293MP OR n:V293MT OR n:V293LP OR n:V293LM DETACH DELETE n') IS NOT NULL AS v293_cleanup;

-- A subquery expression's body (EXISTS, COUNT, COLLECT) sees the outer
-- names in scope where it stands through every clause of its own: a WITH,
-- an aggregating or DISTINCT WITH, a WITH's ORDER BY and LIMIT.  A body
-- WITH alias, RETURN alias or UNWIND variable that names one of them is
-- an error, unless it hands the name on unchanged; an outer name a WITH
-- already dropped is not in scope there and may be bound again.  Each
-- query's rows, as a set, against Neo4j 5.26's answer to the same query.
CREATE FUNCTION pg_temp.w320_rows(q text) RETURNS jsonb LANGUAGE plpgsql AS
$$ DECLARE res jsonb;
BEGIN
  SELECT coalesce(jsonb_agg(r ORDER BY r::text COLLATE "C"), '[]'::jsonb) INTO res FROM pdb_cypher(q) r;
  RETURN res;
EXCEPTION WHEN OTHERS THEN
  RETURN '"error"'::jsonb;
END $$;
CREATE FUNCTION pg_temp.w320_set(j jsonb) RETURNS jsonb LANGUAGE sql AS
$$ SELECT CASE WHEN jsonb_typeof(j) = 'array'
               THEN (SELECT coalesce(jsonb_agg(e ORDER BY e::text COLLATE "C"), '[]'::jsonb) FROM jsonb_array_elements(j) e)
               ELSE j END $$;
CREATE TEMP TABLE w320_case (n int, q text, neo4j jsonb);
INSERT INTO w320_case VALUES
 (1, $c$UNWIND [0,1,2] AS x RETURN x, COUNT { WITH 1 AS k UNWIND range(1, x) AS y RETURN y } AS c$c$,
     '[{"x": 0, "c": 0}, {"x": 1, "c": 1}, {"x": 2, "c": 2}]'),
 (2, $c$UNWIND [0,1,2] AS x RETURN x, EXISTS { WITH 1 AS k UNWIND range(1, x) AS y RETURN y } AS e$c$,
     '[{"x": 0, "e": false}, {"x": 1, "e": true}, {"x": 2, "e": true}]'),
 (3, $c$UNWIND [0,1,2] AS x RETURN x, COLLECT { WITH 1 AS k UNWIND range(1, x) AS y RETURN y } AS l$c$,
     '[{"x": 0, "l": []}, {"x": 1, "l": [1]}, {"x": 2, "l": [1, 2]}]'),
 (4, $c$UNWIND [1,2,3] AS x RETURN x, COUNT { WITH 10 AS k UNWIND [1,2,3] AS y WITH y WHERE y < x RETURN y } AS c$c$,
     '[{"x": 1, "c": 0}, {"x": 2, "c": 1}, {"x": 3, "c": 2}]'),
 (5, $c$UNWIND [1,2] AS x RETURN x, COLLECT { WITH 5 AS k RETURN x + k AS z } AS l$c$,
     '[{"x": 1, "l": [6]}, {"x": 2, "l": [7]}]'),
 (6, $c$UNWIND [1,2] AS x RETURN x, COUNT { WITH 1 AS k UNWIND [1,2] AS y WITH y WHERE EXISTS { WITH 2 AS j WITH j WHERE y = x RETURN j } RETURN y } AS c$c$,
     '[{"x": 1, "c": 1}, {"x": 2, "c": 1}]'),
 (7, $c$UNWIND [1,2] AS x WITH x WHERE COUNT { WITH 1 AS k UNWIND range(1, x) AS y RETURN y } > 1 RETURN x$c$,
     '[{"x": 2}]'),
 (8, $c$UNWIND [1,2] AS x RETURN x, COUNT { WITH x AS x2 UNWIND range(1, x) AS y RETURN y } AS c$c$,
     '[{"x": 1, "c": 1}, {"x": 2, "c": 2}]'),
 (9, $c$UNWIND [1,2] AS x RETURN x, COUNT { WITH 1 AS k ORDER BY k LIMIT 1 UNWIND range(1, x) AS y RETURN y } AS c$c$,
     '[{"x": 1, "c": 1}, {"x": 2, "c": 2}]'),
 (10, $c$UNWIND [1,2] AS x RETURN x, COUNT { WITH DISTINCT 1 AS k UNWIND range(1, x) AS y RETURN y } AS c$c$,
     '[{"x": 1, "c": 1}, {"x": 2, "c": 2}]'),
 (11, $c$UNWIND [1,2] AS x RETURN x, COUNT { WITH count(*) AS k UNWIND range(1, x) AS y RETURN y } AS c$c$,
     '[{"x": 1, "c": 1}, {"x": 2, "c": 2}]'),
 (12, $c$UNWIND [1,2] AS x RETURN x, COLLECT { WITH 1 AS k WITH k RETURN x AS z } AS l$c$,
     '[{"x": 1, "l": [1]}, {"x": 2, "l": [2]}]'),
 (13, $c$UNWIND [1] AS x RETURN COUNT { WITH x AS x RETURN x } AS c$c$, '[{"c": 1}]'),
 (14, $c$UNWIND [1] AS x RETURN COUNT { WITH x RETURN x } AS c$c$, '[{"c": 1}]'),
 (15, $c$UNWIND [1] AS x RETURN COLLECT { RETURN x AS x } AS l$c$, '[{"l": [1]}]'),
 (16, $c$UNWIND [1] AS x WITH x, 2 AS gone WITH x RETURN COUNT { WITH 3 AS gone RETURN gone } AS c$c$, '[{"c": 1}]'),
 (17, $c$WITH 1 AS a WITH 2 AS b RETURN EXISTS { UNWIND [3] AS a RETURN a } AS e, b$c$, '[{"e": true, "b": 2}]'),
 (18, $c$UNWIND [1] AS x RETURN COUNT { WITH 1 AS x RETURN x } AS c$c$, '"error"'),
 (19, $c$UNWIND [1] AS x RETURN COUNT { UNWIND [1] AS x RETURN x } AS c$c$, '"error"'),
 (20, $c$UNWIND [1] AS x RETURN COLLECT { WITH 2 AS k RETURN k AS x } AS c$c$, '"error"'),
 (21, $c$UNWIND [1] AS x RETURN COUNT { RETURN 2 AS x } AS c$c$, '"error"'),
 (22, $c$UNWIND [1] AS x RETURN COUNT { WITH x + 1 AS x RETURN x } AS c$c$, '"error"'),
 (23, $c$UNWIND [1] AS x RETURN COUNT { UNWIND [x] AS x RETURN x } AS c$c$, '"error"'),
 (24, $c$UNWIND [1] AS x RETURN COUNT { WITH 1 AS k RETURN k UNION WITH 2 AS x RETURN x AS k } AS c$c$, '"error"');
SELECT n AS w320_case, pg_temp.w320_rows(q) = pg_temp.w320_set(neo4j) AS w320_as_neo4j
FROM w320_case ORDER BY n;

-- The same over graph data: the outer node stays the body's through a
-- WITH, an aggregating WITH and a WHERE that reads it.
SELECT pdb_cypher('CREATE (a:W320 {name: ''a''})-[:W320R]->(:W320 {name: ''x''}), (a)-[:W320R]->(:W320 {name: ''y''}), (:W320 {name: ''b''})') IS NOT NULL AS w320_fixture;
SELECT n AS w320_graph, pg_temp.w320_rows(q) AS answers FROM (VALUES
 (1, 'MATCH (n:W320) RETURN n.name AS name, COUNT { WITH 1 AS k MATCH (n)-->() } AS c'),
 (2, 'MATCH (n:W320) RETURN n.name AS name, EXISTS { WITH 1 AS k MATCH (n)-->() } AS e'),
 (3, 'MATCH (n:W320) RETURN n.name AS name, COLLECT { WITH 1 AS k MATCH (n)-->(m) RETURN m.name ORDER BY m.name } AS l'),
 (4, 'MATCH (n:W320) RETURN n.name AS name, COUNT { WITH count(*) AS k MATCH (n)-->() } AS c'),
 (5, 'MATCH (n:W320) RETURN n.name AS name, COUNT { MATCH (m:W320) WITH m WHERE m.name < n.name RETURN m } AS c'),
 (6, 'MATCH (n:W320) WITH n.name AS name RETURN name, COUNT { MATCH (n:W320)-->() } AS c')) t(n, q)
ORDER BY n;

-- What a FOREACH binds stays inside it: a later clause that names the
-- same variable binds it afresh, through WITH * too (Neo4j accepts these
-- queries; WITH is required between FOREACH and MATCH).
SELECT n AS w320_foreach, pg_temp.w320_rows(q) AS answers FROM (VALUES
 (1, 'FOREACH (x IN [1,2] | CREATE (n:W320F {v: x})) WITH * MATCH (n:W320F) RETURN n.v AS v'),
 (2, 'FOREACH (x IN [3,4] | MERGE (n:W320G {v: x})) WITH * MATCH (n:W320G) RETURN n.v AS v'),
 (3, 'UNWIND [1] AS i FOREACH (x IN [1,2] | CREATE (n:W320H {v: x})) WITH * MATCH (n:W320H) RETURN i, n.v AS v'),
 (4, 'FOREACH (x IN [1,2] | CREATE (:W320J {v: x})) WITH * UNWIND [7,8] AS x RETURN x')) t(n, q)
ORDER BY n;
DROP TABLE w320_case;
SELECT pdb_cypher('MATCH (n) WHERE n:W320 OR n:W320F OR n:W320G OR n:W320H OR n:W320J DETACH DELETE n') IS NOT NULL AS w320_cleanup;

-- Cleanup
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
