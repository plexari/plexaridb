-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- WHERE clause correctness: a count pushed into SQL keeps the inline
-- properties of each pattern, and a CALL subquery whose WHERE is false
-- yields no rows.  Several queries come from reports against other engines
-- (Memgraph issue 3043, Neo4j issue 13730).

-- ============================================================================
-- Setup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

SELECT pdb_cypher('CREATE (a:Person {name: "Alice", age: 30}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:Person {name: "Bob", age: 25}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:Person {name: "Charlie", age: 35}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:Company {name: "Acme", size: 100}) RETURN d.name');

SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (b:Person {name: "Bob"}) CREATE (a)-[:KNOWS {since: 2020, weight: 5}]->(b) RETURN a.name');
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (c:Person {name: "Charlie"}) CREATE (b)-[:KNOWS {since: 2020, weight: 5}]->(c) RETURN b.name');
SELECT pdb_cypher('MATCH (a:Person {name: "Alice"}), (d:Company {name: "Acme"}) CREATE (a)-[:WORKS_AT {since: 2019}]->(d) RETURN a.name');
SELECT pdb_cypher('MATCH (b:Person {name: "Bob"}), (d:Company {name: "Acme"}) CREATE (b)-[:WORKS_AT {since: 2021}]->(d) RETURN b.name');

-- ============================================================================
-- Section 1: Aggregate pushdown with inline property filters on dst node
-- count(*) over several MATCH clauses applies the destination node's
-- inline properties, so it does not count rows they exclude
-- ============================================================================

-- Single MATCH with dst property: should be 1 (only Bob->Charlie)
SELECT pdb_cypher('
  MATCH (a:Person)-[r:KNOWS]->(b:Person {name: "Charlie"})
  RETURN count(*)
');

-- Multi-MATCH with dst property on second MATCH: should be 2 (2 KNOWS × 1 filtered = 2)
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person {name: "Charlie"})
  RETURN count(*)
');

-- Both matches filtered to 1 row each: should be 1 (1 × 1 = 1)
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person {name: "Charlie"})
  RETURN count(*)
');

-- Both dst nodes filtered: should be 1 (1 × 1 = 1)
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person {name: "Bob"})
  MATCH (c:Person)-[r2:KNOWS]->(d:Person {name: "Charlie"})
  RETURN count(*)
');

-- No filters (cross product): should be 4 (2 × 2 = 4)
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person)
  RETURN count(*)
');

-- ============================================================================
-- Section 2: Tautological WHERE clauses should not change results
-- A WHERE that is always true leaves the rows as they are (Memgraph issue 3043)
-- ============================================================================

-- Without WHERE: 4
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person)
  RETURN count(*)
');

-- WHERE true: still 4
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person)
  WHERE true
  RETURN count(*)
');

-- Tautological: r.since = r.since: still 4
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person)
  WHERE r1.since = r1.since
  RETURN count(*)
');

-- Cross-match tautology (both edges have since=2020): still 4
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person)
  WHERE r1.since = r2.since
  RETURN count(*)
');

-- ============================================================================
-- Section 3: Aggregate pushdown with mixed edge types
-- ============================================================================

-- KNOWS × WORKS_AT: should be 4 (2 × 2 = 4)
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:WORKS_AT]->(d:Company)
  RETURN count(*)
');

-- KNOWS × WORKS_AT filtered to Acme: still 4 (2 × 2 = 4, all WORKS_AT go to Acme)
SELECT pdb_cypher('
  MATCH (a:Person)-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:WORKS_AT]->(d:Company {name: "Acme"})
  RETURN count(*)
');

-- ============================================================================
-- Section 4: count(*) consistent with actual row count
-- ============================================================================

-- Verify count matches actual rows for filtered multi-MATCH
SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person {name: "Charlie"})
  RETURN a.name, b.name, c.name, d.name
');

SELECT pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[r1:KNOWS]->(b:Person)
  MATCH (c:Person)-[r2:KNOWS]->(d:Person {name: "Charlie"})
  RETURN count(*)
');

-- ============================================================================
-- Section 5: CALL subquery with WHERE false
-- A nested CALL with WITH ... WHERE false yields no rows (Neo4j issue 13730)
-- ============================================================================

-- Single-level CALL with WHERE false: 0 rows
SELECT pdb_cypher('
  MATCH (a:Person)
  CALL {
    WITH a
    WITH a WHERE false
    RETURN 1 AS v
  }
  RETURN a.name, v
');

-- Nested CALL with WHERE false: 0 rows (WHERE false blocks everything)
SELECT pdb_cypher('
  MATCH (s:Person)
  CALL {
    WITH s
    WITH s WHERE false
    CALL {
      MATCH (a:Person)-[:KNOWS]->(b:Person)
      RETURN count(*) AS c
    }
    RETURN 1 AS v
  }
  RETURN s.name
');

-- ============================================================================
-- Section 6: CALL subquery WHERE true/false edge cases
-- ============================================================================

-- Standalone CALL (no preceding clauses): should execute once
SELECT pdb_cypher('CALL { RETURN 42 AS v } RETURN v');

-- Standalone CALL with MATCH: should work normally
SELECT pdb_cypher('CALL { MATCH (n:Person) RETURN count(*) AS c } RETURN c');

-- CALL with WHERE true: should pass through all rows
SELECT pdb_cypher('
  MATCH (a:Person)
  CALL {
    WITH a
    WITH a WHERE true
    RETURN a.name AS name
  }
  RETURN name ORDER BY name
');

-- CALL with WHERE filtering (not false, but partial): should filter correctly
SELECT pdb_cypher('
  MATCH (a:Person)
  CALL {
    WITH a
    WITH a WHERE a.age > 28
    RETURN a.name AS name
  }
  RETURN name ORDER BY name
');

-- ============================================================================
-- Section 7: Numeric inline property filter in count pushdown
-- ============================================================================

-- Filter on numeric property
SELECT pdb_cypher('
  MATCH (a:Person)-[:KNOWS]->(b:Person {age: 25})
  RETURN count(*)
');
-- Expected: 1 (only Alice->Bob where Bob has age 25)

-- Filter on numeric property in multi-MATCH
SELECT pdb_cypher('
  MATCH (a:Person)-[:KNOWS]->(b:Person {age: 25})
  MATCH (c:Person)-[:KNOWS]->(d:Person {age: 35})
  RETURN count(*)
');
-- Expected: 1 (1 × 1 = 1)

-- ============================================================================
-- A list or map value compares by equality wherever it is given: an inline
-- map's value (literal, parameter or variable) and a WHERE parameter
-- ============================================================================
-- JSON containment (`@>`) would read a list as a set and a map as a subset,
-- so an inline {k: $k} with $k = [3, 1] would match k = [1, 2, 3]; the
-- comparison is equality instead, on a node scan, an expand's destination
-- and relationship, and a comprehension.  A WHERE n.k = $k pushed into the
-- SQL compares the whole list too, not its first element, since the Filter
-- above the scan can only drop rows, never restore one the SQL missed.
-- Every answer below is what the same statement with an equality
-- (n.k = [3, 1]) answers.
--
-- n: 1 k [1, 2, 3] m {a: 1, b: 2}
--    2 k [3, 1]    m {a: 1}
--    3 k [[1, 2], [3]] m {a: {x: 1, y: 2}}
--    4 k [[1, 2]]  m {a: {x: 1}}
--    5 k 3         m 1
--    6 k [1, null]
-- A V375H hub reaches each by an R375 relationship carrying the node's k.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9375001, 'V375', ARRAY['V375'], '{"n": 1, "k": [1, 2, 3], "m": {"a": 1, "b": 2}}'),
    (9375002, 'V375', ARRAY['V375'], '{"n": 2, "k": [3, 1], "m": {"a": 1}}'),
    (9375003, 'V375', ARRAY['V375'], '{"n": 3, "k": [[1, 2], [3]], "m": {"a": {"x": 1, "y": 2}}}'),
    (9375004, 'V375', ARRAY['V375'], '{"n": 4, "k": [[1, 2]], "m": {"a": {"x": 1}}}'),
    (9375005, 'V375', ARRAY['V375'], '{"n": 5, "k": 3, "m": 1}'),
    (9375006, 'V375', ARRAY['V375'], '{"n": 6, "k": [1, null]}'),
    (9375000, 'V375H', ARRAY['V375H'], '{"n": 0}');
SELECT count(pdb_create_edge(9375000, node_id, 'R375',
                             jsonb_build_object('k', properties->'k', 'n', properties->'n')))
       AS v375_edges
FROM pdb_nodes WHERE node_type = 'V375';

CREATE TEMP TABLE v375_q (id int PRIMARY KEY, q text, p jsonb);
INSERT INTO v375_q VALUES
    -- the node scan, a parameter
    (1,  'MATCH (n:V375 {k: $k}) RETURN n.n AS n', '{"k": [3, 1]}'),
    (2,  'MATCH (n:V375 {k: $k}) RETURN n.n AS n', '{"k": [1, 2, 3]}'),
    (3,  'MATCH (n:V375 {k: $k}) RETURN n.n AS n', '{"k": [1, 3]}'),
    (4,  'MATCH (n:V375 {k: $k}) RETURN n.n AS n', '{"k": [[1, 2]]}'),
    (5,  'MATCH (n:V375 {m: $m}) RETURN n.n AS n', '{"m": {"a": 1}}'),
    (6,  'MATCH (n:V375 {m: $m}) RETURN n.n AS n', '{"m": {"a": {"x": 1}}}'),
    (7,  'MATCH (n:V375 {k: $k, n: $n}) RETURN n.n AS n', '{"k": [3, 1], "n": 2}'),
    (8,  'MATCH (n:V375 {k: $k}) RETURN n.n AS n', '{"k": [1, null]}'),
    -- the node scan, a variable
    (9,  'WITH $k AS l MATCH (n:V375 {k: l}) RETURN n.n AS n', '{"k": [3, 1]}'),
    (10, 'UNWIND [[3, 1], [1, 3], [[1, 2]]] AS l MATCH (n:V375 {k: l}) RETURN n.n AS n', NULL),
    -- an expand's destination, its relationship, a variable-length end
    (11, 'MATCH (:V375H)-[:R375]->(n {k: $k}) RETURN n.n AS n', '{"k": [3, 1]}'),
    (12, 'MATCH (:V375H)-[:R375]->(n:V375 {m: $m}) RETURN n.n AS n', '{"m": {"a": 1}}'),
    (13, 'MATCH (:V375H)-[:R375]-(n {k: $k}) RETURN n.n AS n', '{"k": [3, 1]}'),
    (14, 'MATCH (:V375H)-[r:R375 {k: $k}]->(n) RETURN n.n AS n', '{"k": [3, 1]}'),
    (15, 'MATCH (:V375H)-[:R375*1..2]->(n {k: $k}) RETURN n.n AS n', '{"k": [3, 1]}'),
    (16, 'MATCH (:V375H)-[:R375*1..1 {k: $k}]->(n) RETURN n.n AS n', '{"k": [3, 1]}'),
    (17, 'MATCH p = shortestPath((:V375H)-[:R375*]->(n:V375 {k: $k})) RETURN n.n AS n', '{"k": [3, 1]}'),
    (18, 'WITH $k AS l MATCH (:V375H)-[:R375]->(n {k: l}) RETURN n.n AS n', '{"k": [3, 1]}'),
    -- counts
    (19, 'MATCH (n:V375 {k: $k}) RETURN count(*) AS c', '{"k": [3, 1]}'),
    (20, 'MATCH (:V375H)-[:R375]->(n {k: $k}) RETURN count(n) AS c', '{"k": [3, 1]}'),
    -- COUNT { }, a pattern comprehension (a literal map is not peeled here)
    (21, 'MATCH (h:V375H) RETURN COUNT { (h)-[:R375]->(:V375 {k: $k}) } AS c', '{"k": [3, 1]}'),
    (22, 'MATCH (h:V375H) RETURN COUNT { (h)-[:R375]->(:V375 {k: [1, 3]}) } AS c', NULL),
    (23, 'MATCH (h:V375H) RETURN COUNT { (h)-[:R375]->(:V375 {m: {a: 1}}) } AS c', NULL),
    (24, 'MATCH (h:V375H) RETURN [(h)-[:R375]->(n:V375 {k: $k}) | n.n] AS ns', '{"k": [3, 1]}'),
    (25, 'MATCH (h:V375H) RETURN [(h)-[:R375]->(n:V375 {m: {a: 1}}) | n.n] AS ns', NULL),
    -- a WHERE parameter
    (26, 'MATCH (n:V375) WHERE n.k = $k RETURN n.n AS n', '{"k": [3, 1]}'),
    (27, 'MATCH (n:V375) WHERE n.m = $m RETURN n.n AS n', '{"m": {"a": 1}}'),
    (28, 'MATCH (n:V375) WHERE n.k <> $k RETURN n.n AS n', '{"k": [3, 1]}'),
    (29, 'MATCH (:V375H)-[:R375]->(n) WHERE n.k = $k RETURN n.n AS n', '{"k": [3, 1]}'),
    (30, 'MATCH (:V375H)-[r:R375]->(n) WHERE r.k = $k RETURN n.n AS n', '{"k": [3, 1]}'),
    (31, 'MATCH (n:V375) WHERE n.k = $k OR n.n = 4 RETURN n.n AS n', '{"k": [3, 1]}'),
    (32, 'MATCH (n:V375) WHERE n.n = $v RETURN count(*) AS c', '{"v": [2]}'),
    (33, 'MATCH (n:V375) WHERE n.k IN $ks RETURN n.n AS n', '{"ks": [[3, 1], [1, 3]]}'),
    -- a subquery's WHERE over an outer list or map
    (34, 'WITH $k AS l MATCH (h:V375H) RETURN COUNT { MATCH (h)-[:R375]->(m) WHERE m.k = l } AS c', '{"k": [3, 1]}'),
    (35, 'MATCH (x:V375 {n: 2}), (h:V375H) RETURN COUNT { MATCH (h)-[:R375]->(m) WHERE m.k = x.k } AS c', NULL),
    (36, 'MATCH (x:V375 {n: 2}), (h:V375H) RETURN COUNT { MATCH (h)-[:R375]->(m) WHERE m.m = x.m } AS c', NULL),
    -- the same comparisons spelled as literals, which compare exactly
    (37, 'MATCH (n:V375 {k: [3, 1]}) RETURN n.n AS n', NULL),
    (38, 'MATCH (n:V375) WHERE n.k = [3, 1] RETURN n.n AS n', NULL),
    (39, 'MATCH (n:V375 {k: [1, null]}) RETURN n.n AS n', NULL);

CREATE FUNCTION pg_temp.v375_run() RETURNS TABLE (id int, answer text)
LANGUAGE sql AS $$
    SELECT q.id,
           (SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-')
            FROM pdb_cypher(q.q, q.p) AS r)
    FROM v375_q q ORDER BY q.id
$$;

-- Before the store is built.
CREATE TEMP TABLE v375_delta AS SELECT * FROM pg_temp.v375_run();
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
CREATE TEMP TABLE v375_def AS SELECT * FROM pg_temp.v375_run();
SELECT * FROM v375_def ORDER BY id;
SELECT d.id, d.answer AS built, x.answer AS delta
FROM v375_def d JOIN v375_delta x USING (id) WHERE d.answer IS DISTINCT FROM x.answer;

-- The fast paths that read the store, switched off: the same answers.
SET plexaridb.expand_csr_topology = off;
SET plexaridb.exec_native_chain = off;
SET plexaridb.scan_hot_id_probe = off;
SET plexaridb.scan_probe = off;
SET plexaridb.subq_meet_probe = off;
SET plexaridb.subq_degree_probe = off;
SET plexaridb.count_store_paths = off;
SET plexaridb.varexpand_csr_friends = off;
SELECT d.id, d.answer AS defaults, f.answer AS fallback
FROM v375_def d JOIN pg_temp.v375_run() f USING (id) WHERE d.answer IS DISTINCT FROM f.answer;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.exec_native_chain;
RESET plexaridb.scan_hot_id_probe;
RESET plexaridb.scan_probe;
RESET plexaridb.subq_meet_probe;
RESET plexaridb.subq_degree_probe;
RESET plexaridb.count_store_paths;
RESET plexaridb.varexpand_csr_friends;

-- The planner's: literals kept, nothing pushed, no correlated anchor.
SET plexaridb.cypher_lit_normalize = off;
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.plan_correlated_anchor = off;
SET plexaridb.optimizer_index_filter_pushdown = off;
SET plexaridb.scan_bound_where = off;
SET plexaridb.optimizer_skip_dst_props = off;
SELECT d.id, d.answer AS defaults, f.answer AS fallback
FROM v375_def d JOIN pg_temp.v375_run() f USING (id) WHERE d.answer IS DISTINCT FROM f.answer;
RESET plexaridb.cypher_lit_normalize;
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.plan_correlated_anchor;
RESET plexaridb.optimizer_index_filter_pushdown;
RESET plexaridb.scan_bound_where;
RESET plexaridb.optimizer_skip_dst_props;

-- MERGE compares a list exactly: it finds node 2, creating nothing.
SELECT * FROM pdb_cypher('MERGE (n:V375 {k: $k}) RETURN n.n AS n', '{"k": [3, 1]}');
SELECT count(*) AS v375_nodes FROM pdb_nodes WHERE node_type = 'V375';

-- ============================================================================
-- An inline null the statement supplies matches nothing; a key that reads a
-- variable keeps its rows
-- ============================================================================
-- {k: null}, or {k: $v} with $v null, is Cypher's n.k = null: no row, on
-- a node scan and on an expand's destination and relationship alike, and
-- a node storing a JSON null does not match it either.  A key that reads a
-- variable is not such a null: the map is evaluated without a row where it
-- is written, so it keeps its rows.
--
-- n: 1 k 1, 2 k null (a JSON null), 3 no k.  A V375NH hub reaches each by
-- an R375N relationship carrying the same k.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9375101, 'V375N', ARRAY['V375N'], '{"n": 1, "k": 1}'),
    (9375102, 'V375N', ARRAY['V375N'], '{"n": 2, "k": null}'),
    (9375103, 'V375N', ARRAY['V375N'], '{"n": 3}'),
    (9375100, 'V375NH', ARRAY['V375NH'], '{"n": 0}');
SELECT count(pdb_create_edge(9375100, node_id, 'R375N',
                             CASE WHEN properties ? 'k'
                                  THEN jsonb_build_object('k', properties->'k')
                                  ELSE '{}'::jsonb END))
       AS v375n_edges
FROM pdb_nodes WHERE node_type = 'V375N';

CREATE TEMP TABLE v375n_q (id int PRIMARY KEY, q text, p jsonb);
INSERT INTO v375n_q VALUES
    -- a null the statement supplies: no row anywhere
    (1,  'MATCH (n:V375N {k: $v}) RETURN n.n AS n', '{"v": null}'),
    (2,  'MATCH (n:V375N {k: null}) RETURN n.n AS n', NULL),
    (3,  'MATCH (n:V375N {k: $v, n: 2}) RETURN n.n AS n', '{"v": null}'),
    (4,  'MATCH (:V375NH)-[:R375N]->(n {k: $v}) RETURN n.n AS n', '{"v": null}'),
    (5,  'MATCH (:V375NH)-[:R375N]->(n:V375N {k: null}) RETURN n.n AS n', NULL),
    (6,  'MATCH (:V375NH)-[r:R375N {k: $v}]->(n) RETURN n.n AS n', '{"v": null}'),
    (7,  'MATCH (:V375NH)-[r:R375N {k: null}]->(n) RETURN n.n AS n', NULL),
    (8,  'MATCH (:V375NH)-[:R375N*1..1]->(n {k: $v}) RETURN n.n AS n', '{"v": null}'),
    (9,  'MATCH (:V375NH)-[:R375N*1..1 {k: $v}]->(n) RETURN n.n AS n', '{"v": null}'),
    (10, 'MATCH (:V375NH)-[:R375N]->(n {k: $v}) RETURN count(n) AS c', '{"v": null}'),
    (11, 'MATCH (h:V375NH) RETURN COUNT { (h)-[:R375N]->(:V375N {k: $v}) } AS c', '{"v": null}'),
    (12, 'MATCH (h:V375NH) RETURN COUNT { (h)-[:R375N]->(:V375N {k: null}) } AS c', NULL),
    (13, 'MATCH (h:V375NH) RETURN [(h)-[:R375N]->(n:V375N {k: $v}) | n.n] AS ns', '{"v": null}'),
    (14, 'MATCH p = shortestPath((:V375NH)-[:R375N*]->(n:V375N {k: $v})) RETURN n.n AS n', '{"v": null}'),
    -- a key that reads a variable: its rows kept when the value is not null
    (15, 'MATCH (x:V375N {n: 1}) MATCH (:V375NH)-[:R375N]->(n {k: x.k}) RETURN n.n AS n', NULL),
    (16, 'MATCH (x:V375N {n: 1}) MATCH (:V375NH)-[r:R375N {k: x.k}]->(n) RETURN n.n AS n', NULL),
    (17, 'MATCH (x:V375N {n: 1}) MATCH (:V375NH)-[:R375N]->(:V375N {k: x.k}) RETURN count(*) AS c', NULL),
    (18, 'MATCH (x:V375N {n: 1}) MATCH (:V375NH)-[:R375N*1..1]->(n {k: x.k}) RETURN n.n AS n', NULL),
    (19, 'MATCH (x:V375N {n: 1}), (h:V375NH) RETURN [(h)-[:R375N]->(n {k: x.k}) | n.n] AS ns', NULL),
    (20, 'WITH 1 AS v MATCH (:V375NH)-[:R375N]->(n {k: v}) RETURN n.n AS n', NULL),
    (21, 'WITH 1 AS v MATCH (n:V375N {k: v}) RETURN n.n AS n', NULL),
    (22, 'UNWIND [1, null] AS v MATCH (:V375NH)-[:R375N]->(n {k: v}) RETURN v, n.n AS n', NULL),
    -- ... and none when it reads a null
    (23, 'MATCH (x:V375N {n: 3}) MATCH (:V375NH)-[:R375N]->(n {k: x.k}) RETURN n.n AS n', NULL),
    (24, 'MATCH (x:V375N {n: 3}), (h:V375NH) RETURN [(h)-[:R375N]->(n {k: x.k}) | n.n] AS ns', NULL);

CREATE FUNCTION pg_temp.v375n_run() RETURNS TABLE (id int, answer text)
LANGUAGE sql AS $$
    SELECT q.id,
           (SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-')
            FROM pdb_cypher(q.q, q.p) AS r)
    FROM v375n_q q ORDER BY q.id
$$;

-- Before the store is built, and after.
CREATE TEMP TABLE v375n_delta AS SELECT * FROM pg_temp.v375n_run();
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
CREATE TEMP TABLE v375n_def AS SELECT * FROM pg_temp.v375n_run();
SELECT * FROM v375n_def ORDER BY id;
SELECT d.id, d.answer AS built, x.answer AS delta
FROM v375n_def d JOIN v375n_delta x USING (id) WHERE d.answer IS DISTINCT FROM x.answer;

-- The fast paths that read the store and the planner's rewrites, switched
-- off: the same answers.
SET plexaridb.expand_csr_topology = off;
SET plexaridb.exec_native_chain = off;
SET plexaridb.scan_hot_id_probe = off;
SET plexaridb.scan_probe = off;
SET plexaridb.subq_meet_probe = off;
SET plexaridb.subq_degree_probe = off;
SET plexaridb.count_store_paths = off;
SET plexaridb.varexpand_csr_friends = off;
SET plexaridb.cypher_lit_normalize = off;
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.plan_correlated_anchor = off;
SET plexaridb.optimizer_index_filter_pushdown = off;
SET plexaridb.scan_bound_where = off;
SET plexaridb.optimizer_skip_dst_props = off;
SELECT d.id, d.answer AS defaults, f.answer AS fallback
FROM v375n_def d JOIN pg_temp.v375n_run() f USING (id) WHERE d.answer IS DISTINCT FROM f.answer;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.exec_native_chain;
RESET plexaridb.scan_hot_id_probe;
RESET plexaridb.scan_probe;
RESET plexaridb.subq_meet_probe;
RESET plexaridb.subq_degree_probe;
RESET plexaridb.count_store_paths;
RESET plexaridb.varexpand_csr_friends;
RESET plexaridb.cypher_lit_normalize;
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.plan_correlated_anchor;
RESET plexaridb.optimizer_index_filter_pushdown;
RESET plexaridb.scan_bound_where;
RESET plexaridb.optimizer_skip_dst_props;

-- ============================================================================
-- An undirected hop filters the end it reached
-- ============================================================================
-- An undirected expand emits an edge whose two ends are both sources in
-- both directions, and tests the destination's labels and inline map on
-- the far end of each direction.  Choosing one end for every row (for
-- example CASE WHEN e.from_node IN (sources) THEN e.to_node ELSE
-- e.from_node END) would test only to_node for such an edge:
-- MATCH (a:P381)-[:K381]-(n {id: 1}) must answer (2,1) and (4,1), not
-- (1,4) and (4,1).
--
-- P381: 1 {m: {a: 1}, k: [1, 2]}, 2 {m: {a: 1, b: 0}}, 3 {m: {a: 1}},
--       4, 5 {k: [1, 2]}; K381 edges 4->1, 1->2, 3->4, 2->3, 5->2 and a
--       self-loop 5->5.
-- X381 (id 1) -K381B-> Y381 (id 2).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9381001, 'P381', ARRAY['P381'], '{"id": 1, "m": {"a": 1}, "k": [1, 2]}'),
    (9381002, 'P381', ARRAY['P381'], '{"id": 2, "m": {"a": 1, "b": 0}}'),
    (9381003, 'P381', ARRAY['P381'], '{"id": 3, "m": {"a": 1}}'),
    (9381004, 'P381', ARRAY['P381'], '{"id": 4}'),
    (9381005, 'P381', ARRAY['P381'], '{"id": 5, "k": [1, 2]}'),
    (9381011, 'X381', ARRAY['X381'], '{"id": 1}'),
    (9381012, 'Y381', ARRAY['Y381'], '{"id": 2}');
SELECT count(pdb_create_edge(s, d, t, '{}'::jsonb)) AS v381_edges
FROM (VALUES (9381004, 9381001, 'K381'), (9381001, 9381002, 'K381'),
             (9381003, 9381004, 'K381'), (9381002, 9381003, 'K381'),
             (9381005, 9381002, 'K381'), (9381005, 9381005, 'K381'),
             (9381011, 9381012, 'K381B')) AS x(s, d, t);

CREATE TEMP TABLE v381_q (id int PRIMARY KEY, q text, p jsonb);
INSERT INTO v381_q VALUES
    -- a scalar map, literal and parameter, with and without a label
    (1,  'MATCH (a:P381)-[:K381]-(n {id: 1}) RETURN a.id AS a, n.id AS n', NULL),
    (2,  'MATCH (a:P381)-[:K381]-(n {id: $v}) RETURN a.id AS a, n.id AS n', '{"v": 1}'),
    (3,  'MATCH (a:P381)-[:K381]-(n:P381 {id: 1}) RETURN a.id AS a, n.id AS n', NULL),
    (4,  'MATCH (a)-[:K381]-(n:P381 {id: 1}) RETURN a.id AS a, n.id AS n', NULL),
    (5,  'MATCH (a:P381)-[:K381]-(n) WHERE n.id = 1 RETURN a.id AS a, n.id AS n', NULL),
    -- a map and a list, literal and parameter
    (6,  'MATCH (a:P381)-[:K381]-(n {m: {a: 1}}) RETURN a.id AS a, n.id AS n', NULL),
    (7,  'MATCH (a:P381)-[:K381]-(n {m: $m}) RETURN a.id AS a, n.id AS n', '{"m": {"a": 1}}'),
    (8,  'MATCH (a:P381)-[:K381]-(n {k: $k}) RETURN a.id AS a, n.id AS n', '{"k": [1, 2]}'),
    -- the self-loop: once, its far end itself
    (9,  'MATCH (a:P381)-[:K381]-(n:P381 {id: 5}) RETURN a.id AS a, n.id AS n', NULL),
    (10, 'MATCH (a:P381 {id: 5})-[:K381]-(n) RETURN a.id AS a, n.id AS n', NULL),
    -- counts, every pair, an anchored source, the relationship and the path
    (11, 'MATCH (a:P381)-[:K381]-(n {id: 1}) RETURN count(*) AS c', NULL),
    (12, 'MATCH (a:P381)-[:K381]-(n) RETURN count(*) AS c', NULL),
    (13, 'MATCH (a:P381)-[:K381]-(n) RETURN a.id AS a, n.id AS n', NULL),
    (14, 'MATCH (a:P381 {id: 2})-[:K381]-(n {id: 1}) RETURN a.id AS a, n.id AS n', NULL),
    (15, 'MATCH (a:P381)-[r:K381]-(n {id: 1}) RETURN a.id AS a, n.id AS n, startNode(r).id AS s', NULL),
    (16, 'MATCH p = (a:P381)-[:K381]-(n {id: 1}) RETURN a.id AS a, length(p) AS l, [x IN nodes(p) | x.id] AS ids', NULL),
    -- the destination returned whole
    (17, 'MATCH (a:P381)-[:K381]-(n {id: 1}) RETURN a.id AS a, n.m AS m, n.k AS k', NULL),
    -- two undirected hops, and the second graph's labels
    (18, 'MATCH (a:P381 {id: 4})-[:K381]-(b)-[:K381]-(c {id: 2}) RETURN b.id AS b, c.id AS c', NULL),
    (19, 'MATCH (a)-[:K381B]-(n:Y381) RETURN a.id AS a, n.id AS n', NULL),
    (20, 'MATCH (a)-[:K381B]-(n:X381) RETURN a.id AS a, n.id AS n', NULL),
    (21, 'MATCH (a)-[:K381B]-(n {id: 2}) RETURN a.id AS a, n.id AS n', NULL),
    (22, 'MATCH (a)-[:K381B]-(n:Y381) WHERE n.id = 2 RETURN a.id AS a, n.id AS n', NULL);

CREATE FUNCTION pg_temp.v381_run() RETURNS TABLE (id int, answer text)
LANGUAGE sql AS $$
    SELECT q.id,
           (SELECT coalesce(string_agg(r::text, ' ' ORDER BY r::text), '-')
            FROM pdb_cypher(q.q, q.p) AS r)
    FROM v381_q q ORDER BY q.id
$$;

-- Before the store is built, and after.
CREATE TEMP TABLE v381_delta AS SELECT * FROM pg_temp.v381_run();
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
CREATE TEMP TABLE v381_def AS SELECT * FROM pg_temp.v381_run();
SELECT * FROM v381_def ORDER BY id;
SELECT d.id, d.answer AS built, x.answer AS delta
FROM v381_def d JOIN v381_delta x USING (id) WHERE d.answer IS DISTINCT FROM x.answer;

-- The fast paths that read the store switched off, then the expand forced
-- to its literal SQL, then the planner's rewrites switched off: the same
-- answers.
SET plexaridb.expand_csr_topology = off;
SET plexaridb.exec_native_chain = off;
SET plexaridb.scan_hot_id_probe = off;
SET plexaridb.scan_probe = off;
SET plexaridb.count_store_paths = off;
SELECT d.id, d.answer AS defaults, f.answer AS fallback
FROM v381_def d JOIN pg_temp.v381_run() f USING (id) WHERE d.answer IS DISTINCT FROM f.answer;
SET plexaridb.expand_force_path = 'dynamic';
SELECT d.id, d.answer AS defaults, f.answer AS fallback
FROM v381_def d JOIN pg_temp.v381_run() f USING (id) WHERE d.answer IS DISTINCT FROM f.answer;
RESET plexaridb.expand_force_path;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.exec_native_chain;
RESET plexaridb.scan_hot_id_probe;
RESET plexaridb.scan_probe;
RESET plexaridb.count_store_paths;
SET plexaridb.cypher_lit_normalize = off;
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.optimizer_skip_dst_props = off;
SET plexaridb.opt_path_inversion = off;
SELECT d.id, d.answer AS defaults, f.answer AS fallback
FROM v381_def d JOIN pg_temp.v381_run() f USING (id) WHERE d.answer IS DISTINCT FROM f.answer;
RESET plexaridb.cypher_lit_normalize;
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.optimizer_skip_dst_props;
RESET plexaridb.opt_path_inversion;

-- ============================================================================
-- A value that is not a boolean is no predicate, on every path
-- ============================================================================
-- A predicate is a boolean or null.  Anything else -- the string "true",
-- a number, a list, a map -- is Cypher's type error (42804), the one NOT,
-- AND, OR and XOR raise for such an operand; null drops the row.  Every
-- position holds to this: a MATCH's WHERE and its NOT, OR and XOR, EXISTS,
-- COUNT, comprehensions, list quantifiers and CASE WHEN, none of which may
-- read a value by truthiness ("true", 1 or [1] as true, 0 as false).
--
-- One A -> M pair per value, each under labels of its own, and each
-- position run against each value: the answer, or the SQLSTATE.
-- one A -> M pair per value, each under its own labels
CREATE TEMP TABLE v386_v (k int PRIMARY KEY, name text, props jsonb);
INSERT INTO v386_v VALUES
    (1, 'str_true', '{"b": "true"}'), (2, 'bool_true', '{"b": true}'), (3, 'bool_false', '{"b": false}'),
    (4, 'int_1', '{"b": 1}'), (5, 'int_0', '{"b": 0}'), (6, 'list', '{"b": [1]}'),
    (7, 'map', '{"b": {"a": 1}}'), (8, 'json_null', '{"b": null}'), (9, 'missing', '{}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9386000 + k * 2, 'V386A' || k, ARRAY['V386A' || k], '{"i": 1}' FROM v386_v
UNION ALL
SELECT 9386001 + k * 2, 'V386M' || k, ARRAY['V386M' || k], props || '{"i": 2}' FROM v386_v;
SELECT count(pdb_create_edge(9386000 + k * 2, 9386001 + k * 2, 'V386R', '{}'::jsonb)) AS v386_edges FROM v386_v;

CREATE TEMP TABLE v386_p (id int PRIMARY KEY, pos text, q text);
INSERT INTO v386_p VALUES
    (1,  'WHERE',            'MATCH (a:A)-[:V386R]->(m) WHERE m.b RETURN m.i AS i'),
    (2,  'WHERE NOT',        'MATCH (a:A)-[:V386R]->(m) WHERE NOT m.b RETURN m.i AS i'),
    (3,  'AND',              'MATCH (a:A)-[:V386R]->(m) WHERE m.b AND true RETURN m.i AS i'),
    (4,  'OR',               'MATCH (a:A)-[:V386R]->(m) WHERE m.b OR false RETURN m.i AS i'),
    (5,  'XOR',              'MATCH (a:A)-[:V386R]->(m) WHERE m.b XOR false RETURN m.i AS i'),
    (6,  'scan WHERE',       'MATCH (m:M) WHERE m.b RETURN m.i AS i'),
    (7,  'scan WHERE NOT',   'MATCH (m:M) WHERE NOT m.b RETURN m.i AS i'),
    (8,  'EXISTS',           'MATCH (a:A) RETURN EXISTS { MATCH (a)-[:V386R]->(m) WHERE m.b } AS e'),
    (9,  'EXISTS NOT',       'MATCH (a:A) RETURN EXISTS { MATCH (a)-[:V386R]->(m) WHERE NOT m.b } AS e'),
    (10, 'COUNT',            'MATCH (a:A) RETURN COUNT { (a)-[:V386R]->(m) WHERE m.b } AS c'),
    (11, 'comprehension',    'MATCH (a:A) RETURN [(a)-[:V386R]->(m) WHERE m.b | m.i] AS l'),
    (12, 'any()',            'MATCH (m:M) RETURN any(x IN [m.b] WHERE x) AS r'),
    (13, 'list WHERE',       'MATCH (m:M) RETURN [x IN [m.b] WHERE x | 1] AS l'),
    (14, 'CASE WHEN',        'MATCH (m:M) RETURN CASE WHEN m.b THEN 1 ELSE 0 END AS r'),
    (15, 'WITH WHERE',       'MATCH (m:M) WITH m WHERE m.b RETURN m.i AS i'),
    (16, 'OPTIONAL WHERE',   'MATCH (a:A) OPTIONAL MATCH (a)-[:V386R]->(m) WHERE m.b RETURN m.i AS i'),
    (17, 'var-length all()', 'MATCH p = (a:A)-[:V386R*1..1]->(m) WHERE all(n IN nodes(p)[1..] WHERE n.b) RETURN m.i AS i'),
    (18, 'm.b = true',       'MATCH (m:M) WHERE m.b = true RETURN m.i AS i'),
    (19, 'undirected WHERE', 'MATCH (a:A)-[:V386R]-(m) WHERE m.b RETURN m.i AS i'),
    (20, 'shortest WHERE',   'MATCH p = shortestPath((a:A)-[:V386R*1..2]->(m:M)) WHERE m.b RETURN m.i AS i');

CREATE FUNCTION pg_temp.v386_one(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(x::text, ' ' ORDER BY x::text) INTO r FROM pdb_cypher(q) x;
    RETURN coalesce(r, '-');
EXCEPTION WHEN OTHERS THEN
    RETURN 'ERR ' || SQLSTATE;
END $$;

CREATE FUNCTION pg_temp.v386_run() RETURNS TABLE (id int, pos text, k int, name text, answer text)
LANGUAGE sql AS $$
    SELECT p.id, p.pos, v.k, v.name,
           pg_temp.v386_one(replace(replace(p.q, '(a:A)', format('(a:V386A%s)', v.k)),
                            '(m:M)', format('(m:V386M%s)', v.k)))
    FROM v386_p p CROSS JOIN v386_v v
$$;

-- Before the store is built, and after: every non-boolean raises 42804;
-- a boolean answers as itself; null and missing drop the row (EXISTS
-- false, COUNT 0, any() null, a comprehension [], CASE takes ELSE), as
-- Neo4j 5.26 answers.
CREATE TEMP TABLE v386_delta AS SELECT * FROM pg_temp.v386_run();
DO $$ BEGIN PERFORM public.test_store_build(); END $$;
CREATE TEMP TABLE v386_r AS SELECT * FROM pg_temp.v386_run();
SELECT pos, string_agg(name || '=' || answer, '  ' ORDER BY k) AS answers
FROM v386_r GROUP BY id, pos ORDER BY id;
SELECT r.pos, r.name, r.answer AS built, d.answer AS delta
FROM v386_r r JOIN v386_delta d USING (id, k) WHERE r.answer IS DISTINCT FROM d.answer;

-- The fast paths that read the store switched off, then the predicates
-- kept out of the SQL: the same answers.
SET plexaridb.expand_csr_topology = off;
SET plexaridb.exec_native_chain = off;
SET plexaridb.count_store_paths = off;
SELECT r.pos, r.name, r.answer AS defaults, f.answer AS fallback
FROM v386_r r JOIN pg_temp.v386_run() f USING (id, k) WHERE r.answer IS DISTINCT FROM f.answer;
RESET plexaridb.expand_csr_topology;
RESET plexaridb.exec_native_chain;
RESET plexaridb.count_store_paths;
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.optimizer_index_filter_pushdown = off;
SELECT r.pos, r.name, r.answer AS defaults, f.answer AS fallback
FROM v386_r r JOIN pg_temp.v386_run() f USING (id, k) WHERE r.answer IS DISTINCT FROM f.answer;
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.optimizer_index_filter_pushdown;

-- The type error's text.
SELECT pdb_cypher('MATCH (m:V386M1) WHERE m.b RETURN m.i AS i');  -- label-absent: the label is written computed, as 'V386M' || k

-- ============================================================================
-- A closing pattern predicate holds on every path.  The planner folds
-- WHERE (a)-->(c) on (a)-->(b)-->(c) into the chain's top hop, and every
-- way of running that hop applies it: an untyped hop, a scope, and the
-- multi-hop collapse switched off answer no row without an a-c
-- relationship.  Each shape is compared with the same triples joined in
-- SQL, at the defaults and with the collapse off, unscoped and under each
-- scope kind.  The section's nodes carry V390 labels.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9390000 + i, CASE WHEN i = 4 THEN 'V390X' ELSE 'V390' END,
       ARRAY[CASE WHEN i = 4 THEN 'V390X' ELSE 'V390' END],
       jsonb_build_object('i', i, 'k', i, 'tenant_id', 'v390')
FROM generate_series(1, 5) AS i;
-- V390Q: 1->2, 2->3, 1->3, 2->4, 3->4; V390P: 5->1, 1->4.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9390100 + n, 9390000 + a, 9390000 + b, t, jsonb_build_object('w', n)
FROM (VALUES (1, 1, 2, 'V390Q'), (2, 2, 3, 'V390Q'), (3, 1, 3, 'V390Q'), (4, 2, 4, 'V390Q'),
             (5, 3, 4, 'V390Q'), (6, 5, 1, 'V390P'), (7, 1, 4, 'V390P')) AS e(n, a, b, t);

-- The triples (a, b, c) of a two-hop path from a V390 node whose hops and
-- closing relationship are of the given types (NULL: any), with the
-- closing relationship present -- or, negated, absent.
CREATE FUNCTION pg_temp.v390_ref(types text[], negated boolean) RETURNS text
LANGUAGE sql AS $$
    SELECT coalesce(string_agg(format('%s-%s-%s', a, b, c), ' ' ORDER BY a, b, c), '-')
      FROM (SELECT e1.from_node - 9390000 AS a, e1.to_node - 9390000 AS b,
                   e2.to_node - 9390000 AS c
              FROM pdb_edges e1
              JOIN pdb_edges e2 ON e2.from_node = e1.to_node AND e2.edge_id <> e1.edge_id
              JOIN pdb_nodes n ON n.node_id = e1.from_node AND n.node_labels @> ARRAY['V390']
             WHERE e1.edge_type LIKE 'V390%' AND e2.edge_type LIKE 'V390%'
               AND (types IS NULL OR (e1.edge_type = ANY (types) AND e2.edge_type = ANY (types)))
               AND EXISTS (SELECT 1 FROM pdb_edges e3
                            WHERE e3.from_node = e1.from_node AND e3.to_node = e2.to_node
                              AND e3.edge_type LIKE 'V390%'
                              AND (types IS NULL OR e3.edge_type = ANY (types))) <> negated) t
$$;
CREATE FUNCTION pg_temp.v390_rows(q text) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(string_agg(format('%s-%s-%s', r->>'a', r->>'b', r->>'c'), ' '
                               ORDER BY (r->>'a')::int, (r->>'b')::int, (r->>'c')::int), '-')
      FROM pdb_cypher(q) r
$$;
CREATE TABLE v390_shapes (shape text, q text, typed boolean, negated boolean);
INSERT INTO v390_shapes VALUES
    ('typed', 'MATCH (a:V390)-[:V390Q]->(b)-[:V390Q]->(c) WHERE (a)-[:V390Q]->(c) RETURN a.i AS a, b.i AS b, c.i AS c', true, false),
    ('typed, reversed closure', 'MATCH (a:V390)-[:V390Q]->(b)-[:V390Q]->(c) WHERE (c)<-[:V390Q]-(a) RETURN a.i AS a, b.i AS b, c.i AS c', true, false),
    ('untyped', 'MATCH (a:V390)-->(b)-->(c) WHERE (a)-->(c) RETURN a.i AS a, b.i AS b, c.i AS c', false, false),
    ('typed, NOT', 'MATCH (a:V390)-[:V390Q]->(b)-[:V390Q]->(c) WHERE NOT (a)-[:V390Q]->(c) RETURN a.i AS a, b.i AS b, c.i AS c', true, true),
    ('untyped, NOT', 'MATCH (a:V390)-->(b)-->(c) WHERE NOT (a)-->(c) RETURN a.i AS a, b.i AS b, c.i AS c', false, true);
-- Each scope admits every V390 row but 'types V390Q', which hides the
-- V390P relationships from the hops and from the closing pattern alike.
CREATE FUNCTION pg_temp.v390_scope(scope text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('plexaridb.tenant_id', CASE WHEN scope = 'tenant' THEN 'v390' ELSE '' END, true);
    PERFORM set_config('plexaridb.allowed_labels', CASE WHEN scope = 'labels' THEN 'V390,V390X' ELSE '' END, true);
    PERFORM set_config('plexaridb.allowed_edge_types',
                       CASE scope WHEN 'types' THEN 'V390Q,V390P' WHEN 'types V390Q' THEN 'V390Q' ELSE '' END, true);
    PERFORM set_config('plexaridb.acl_node_predicate',
                       CASE WHEN scope = 'node predicate' THEN $p$(properties->>'k')::int < 100$p$ ELSE '' END, true);
    PERFORM set_config('plexaridb.acl_edge_predicate',
                       CASE WHEN scope = 'edge predicate' THEN $p$(properties->>'w')::int < 100$p$ ELSE '' END, true);
END $$;
CREATE TABLE v390_results AS
SELECT sc.scope, co.collapse, s.shape, NULL::text AS got, NULL::text AS want
  FROM (VALUES ('none'), ('tenant'), ('labels'), ('types'), ('types V390Q'),
               ('node predicate'), ('edge predicate')) AS sc(scope),
       (VALUES ('on'), ('off')) AS co(collapse),
       v390_shapes s
 WHERE false;
DO $$
DECLARE
    sc text;
    co text;
    s record;
BEGIN
    FOREACH sc IN ARRAY ARRAY['none', 'tenant', 'labels', 'types', 'types V390Q',
                              'node predicate', 'edge predicate'] LOOP
        FOREACH co IN ARRAY ARRAY['on', 'off'] LOOP
            PERFORM pg_temp.v390_scope(sc);
            PERFORM set_config('plexaridb.opt_multihop_collapse', co, true);
            FOR s IN SELECT * FROM v390_shapes LOOP
                INSERT INTO v390_results VALUES (sc, co, s.shape, pg_temp.v390_rows(s.q),
                    pg_temp.v390_ref(CASE WHEN s.typed OR sc = 'types V390Q'
                                          THEN ARRAY['V390Q'] END, s.negated));
            END LOOP;
        END LOOP;
    END LOOP;
    PERFORM pg_temp.v390_scope('none');
    PERFORM set_config('plexaridb.opt_multihop_collapse', 'on', true);
END $$;
SELECT count(*) AS v390_checked, count(*) FILTER (WHERE got = want) AS v390_same FROM v390_results;
SELECT scope, collapse, shape, got, want FROM v390_results WHERE got IS DISTINCT FROM want
 ORDER BY 1, 2, 3;
-- The answers themselves, unscoped.
SELECT shape, want FROM v390_results WHERE scope = 'none' AND collapse = 'on' ORDER BY shape;

-- A count of the closed triangles, on each path.
SELECT pdb_cypher('MATCH (a:V390)-->(b)-->(c) WHERE (a)-->(c) RETURN count(*) AS n') AS untyped_count;
SET plexaridb.opt_multihop_collapse = off;
SELECT pdb_cypher('MATCH (a:V390)-[:V390Q]->(b)-[:V390Q]->(c) WHERE (a)-[:V390Q]->(c) RETURN count(*) AS n') AS typed_count_collapse_off;
RESET plexaridb.opt_multihop_collapse;
-- A chain continued by a second MATCH: the first MATCH's closing pattern
-- stays with its own hop (here (1,2,3) -> 4; (1,2,4) has no 1-4 V390Q
-- relationship).
SELECT pdb_cypher('MATCH (a:V390)-[:V390Q]->(b)-[:V390Q]->(c) WHERE (a)-[:V390Q]->(c) MATCH (c)-[:V390Q]->(d) RETURN a.i AS a, b.i AS b, c.i AS c, d.i AS d') AS two_clauses;
-- An untyped hop below a typed pair: the closure joins a and c, not the
-- typed pair's own start (5 has no V390Q relationship to 3 or 4; 1 has
-- one to 3).
SELECT pdb_cypher('MATCH (a:V390)-->(x)-[:V390Q]->(b)-[:V390Q]->(c) WHERE (a)-[:V390Q]->(c) RETURN a.i AS a, x.i AS x, b.i AS b, c.i AS c') AS partial_chain;
-- A NOT EXISTS pattern on one source's hop, in the prepared plan's shape
-- (one source, the relationship and the node read whole, the expand's
-- read of the store's topology off): 2 and 3 both have a V390Q relationship to the V390X
-- node, so no row.
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (a:V390 {i: 1})-[r:V390Q]->(b) WHERE NOT EXISTS { (b)-[:V390Q]->(:V390X) } RETURN b, r') AS anti_join_one_source;
RESET plexaridb.expand_csr_topology;

DROP TABLE v390_results;
DROP TABLE v390_shapes;
DELETE FROM pdb_edges WHERE edge_type IN ('V390Q', 'V390P');
DELETE FROM pdb_nodes WHERE node_type IN ('V390', 'V390X');
