-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- OR predicates pushed into the SQL of Expand and ScanNodes answer exactly
-- what the Filter would: no row dropped, none added.  Other graph engines
-- have shipped OR evaluation that dropped rows (JanusGraph among them).
--
-- Checks:
--   1. OR predicates referencing the same variable are pushed into SQL
--   2. Results are correct (no dropped rows, no extra rows)
--   3. OR with _id produces correct results
--   4. OR with different variables stays in Filter (correct behavior)
--   5. OR combined with AND works correctly
--   6. Triple/nested OR works
--   7. OR with string ops (STARTS WITH, CONTAINS, etc.)

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup: create a small social graph
SELECT pdb_cypher('CREATE (a:OrPd {name: "Alice", age: 30, city: "Amsterdam", email: "alice@test.com"})');
SELECT pdb_cypher('CREATE (b:OrPd {name: "Bob", age: 25, city: "Berlin"})');
SELECT pdb_cypher('CREATE (c:OrPd {name: "Charlie", age: 35, city: "Chicago", email: "charlie@test.com"})');
SELECT pdb_cypher('CREATE (d:OrPd {name: "Diana", age: 28, city: "Dublin"})');
SELECT pdb_cypher('CREATE (e:OrPd {name: "Eve", age: 40, city: "Edinburgh", email: "eve@test.com"})');

-- Edges: Alice knows everyone
SELECT pdb_cypher('MATCH (a:OrPd {name: "Alice"}), (b:OrPd {name: "Bob"}) CREATE (a)-[:OR_KNOWS]->(b)');
SELECT pdb_cypher('MATCH (a:OrPd {name: "Alice"}), (c:OrPd {name: "Charlie"}) CREATE (a)-[:OR_KNOWS]->(c)');
SELECT pdb_cypher('MATCH (a:OrPd {name: "Alice"}), (d:OrPd {name: "Diana"}) CREATE (a)-[:OR_KNOWS]->(d)');
SELECT pdb_cypher('MATCH (a:OrPd {name: "Alice"}), (e:OrPd {name: "Eve"}) CREATE (a)-[:OR_KNOWS]->(e)');

-- Bob knows Charlie and Diana
SELECT pdb_cypher('MATCH (b:OrPd {name: "Bob"}), (c:OrPd {name: "Charlie"}) CREATE (b)-[:OR_KNOWS]->(c)');
SELECT pdb_cypher('MATCH (b:OrPd {name: "Bob"}), (d:OrPd {name: "Diana"}) CREATE (b)-[:OR_KNOWS]->(d)');

-- ====================================================================
-- Test 1: Basic OR on ScanNodes (same var, two equality comparisons)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE n.age = 25 OR n.age = 40
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 2: OR on Expand dst_var
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:OrPd {name: "Alice"})-[:OR_KNOWS]->(b:OrPd)
    WHERE b.age = 25 OR b.age = 35
    RETURN b.name AS name
    ORDER BY b.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 3: OR with mixed operators (equality + inequality)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE n.name = "Alice" OR n.age > 35
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 4: OR with string operations (STARTS WITH + CONTAINS)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE n.name STARTS WITH "Al" OR n.name CONTAINS "li"
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 5: Triple OR (nested left-associative)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE n.name = "Alice" OR n.name = "Bob" OR n.name = "Eve"
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 6: OR combined with AND — (age=25 OR age=35) AND city starts B
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE (n.age = 25 OR n.age = 35) AND n.city STARTS WITH "B"
    RETURN n.name AS name
') AS result;

-- ====================================================================
-- Test 7: OR where no match — empty result
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE n.age = 99 OR n.age = 100
    RETURN n.name AS name
') AS result;

-- ====================================================================
-- Test 8: OR with different variables — NOT pushed, stays in Filter
-- The results are the same.
-- ====================================================================
SELECT result->>'aname' AS aname, result->>'bname' AS bname
FROM pdb_cypher('
    MATCH (a:OrPd)-[:OR_KNOWS]->(b:OrPd)
    WHERE a.name = "Alice" OR b.name = "Charlie"
    RETURN a.name AS aname, b.name AS bname
    ORDER BY b.name
') AS result
ORDER BY result->>'bname';

-- ====================================================================
-- Test 9: OR with string ops on Expand destination
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:OrPd {name: "Alice"})-[:OR_KNOWS]->(b:OrPd)
    WHERE b.name ENDS WITH "ob" OR b.name STARTS WITH "Ev"
    RETURN b.name AS name
    ORDER BY b.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 10: OR on scan with IS NULL (name matches OR property missing)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:OrPd)
    WHERE n.name = "Alice" OR n.email IS NULL
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- Cleanup
SELECT pdb_cypher('MATCH (n:OrPd) DETACH DELETE n');

-- ====================================================================
-- An OR Filter under a LIMIT
-- A Filter that knows the LIMIT above it (its limit_hint) stops evaluating
-- once enough rows have matched; the rows are still the right ones.
-- ====================================================================

-- Setup: Or671 people
SELECT pdb_cypher('CREATE (:Or671 {name: "Alice", age: 30, city: "NYC"})');
SELECT pdb_cypher('CREATE (:Or671 {name: "Bob", age: 25, city: "LA"})');
SELECT pdb_cypher('CREATE (:Or671 {name: "Charlie", age: 35, city: "Chicago"})');
SELECT pdb_cypher('CREATE (:Or671 {name: "Diana", age: 28, city: "SF"})');
SELECT pdb_cypher('CREATE (:Or671 {name: "Eve", age: 40, city: "NYC"})');

-- OR with LIMIT: correctness
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (n:Or671)
    WHERE n.city = "NYC" OR n.city = "LA"
    RETURN n.name LIMIT 2
') AS result;

-- EXPLAIN shows plan with OR predicates
SELECT result->>'plan' LIKE '%Filter%' AS has_filter
FROM pdb_cypher('
    EXPLAIN MATCH (n:Or671) WHERE n.city = "NYC" OR n.city = "LA" RETURN n.name LIMIT 2
') AS result;

-- OR with equality correctness (no LIMIT)
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Or671) WHERE n.city = "NYC" OR n.city = "LA" RETURN n.name AS name ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- Cleanup: the Or671 nodes
SELECT pdb_cypher('MATCH (n:Or671) DELETE n');

-- ====================================================================
-- An OR of equalities pushed into the SQL
-- Each equality branch is written as JSON containment (@>) rather than a
-- ->> comparison, so a GIN index can answer the OR through a BitmapOr.
-- The test checks the rows and that the plan shows the pushdown.
-- ====================================================================

-- Setup: Or677 people
SELECT pdb_cypher('CREATE (:Or677 {name: "Alice", dept: "Eng"})');
SELECT pdb_cypher('CREATE (:Or677 {name: "Bob", dept: "Sales"})');
SELECT pdb_cypher('CREATE (:Or677 {name: "Charlie", dept: "Eng"})');
SELECT pdb_cypher('CREATE (:Or677 {name: "Diana", dept: "HR"})');

-- OR equality correctness
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Or677) WHERE n.dept = "Eng" OR n.dept = "HR" RETURN n.name AS name ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- Triple OR
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Or677)
    WHERE n.dept = "Eng" OR n.dept = "Sales" OR n.dept = "HR"
    RETURN n.name AS name ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- EXPLAIN shows pushdown for OR
SELECT result->>'plan' LIKE '%pushdown%' AS has_pushdown
FROM pdb_cypher('
    EXPLAIN MATCH (n:Or677) WHERE n.dept = "Eng" OR n.dept = "HR" RETURN n.name
') AS result;

-- Cleanup: the Or677 nodes
SELECT pdb_cypher('MATCH (n:Or677) DELETE n');

-- ====================================================================
-- An OR is pushed whole or not at all.  Every leaf form the OR
-- recognizer admits -- the reversed ones (`3 IN n.tags`, `3 = n.k`)
-- included -- sits in an OR with an always-false branch, an always-true
-- branch and a second membership leaf, over a scan and over an expand,
-- and answers what it answers with predicate pushdown off.  An OR whose
-- leaf the SQL renderer cannot write stays whole in the Filter: rendering
-- `A OR B` as `A`, or as nothing, after stripping the OR from the Filter
-- would drop rows.
-- W273O/W273H/W273E and the 92731xx ids are this section's.
-- ====================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (9273101, 'W273O', ARRAY['W273O'], '{"id": 1, "k": 1, "tags": [1, 2], "s": "abc", "m": 1}'),
 (9273102, 'W273O', ARRAY['W273O'], '{"id": 2, "k": 2, "tags": [3], "s": "xbz"}'),
 (9273103, 'W273O', ARRAY['W273O'], '{"id": 3, "k": 3, "tags": [3, 6], "s": "az", "m": null}'),
 (9273104, 'W273O', ARRAY['W273O'], '{"id": 4, "k": 4, "tags": [], "s": "b"}'),
 (9273105, 'W273O', ARRAY['W273O'], '{"id": 5, "k": 3, "s": "zz"}'),
 (9273106, 'W273O', ARRAY['W273O'], '{"id": 6, "tags": [6], "s": "a"}'),
 (9273107, 'W273O', ARRAY['W273O'], '{"id": 7, "k": 5, "tags": [3, 4], "m": 2}'),
 (9273108, 'W273O', ARRAY['W273O'], '{"id": 8, "k": "3", "tags": ["3"], "s": "ABC"}'),
 (9273150, 'W273H', ARRAY['W273H'], '{"id": 50}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 9273160 + g, 9273150, 9273100 + g, 'W273E', '{}' FROM generate_series(1, 8) g;
CREATE TEMP TABLE w273_leaf (l int, leaf text);
INSERT INTO w273_leaf VALUES
 (1, 'n.k = 3'), (2, 'n.k <> 3'), (3, 'n.k < 3'), (4, 'n.k > 3'),
 (5, 'n.k IN [1, 4]'), (6, '3 IN n.tags'), (7, '3 = n.k'), (8, '3 <> n.k'),
 (9, 'n.s STARTS WITH "a"'), (10, 'n.s ENDS WITH "z"'), (11, 'n.s CONTAINS "b"'),
 (12, 'n.s =~ "a.*"'), (13, 'n.m IS NULL'), (14, 'n.m IS NOT NULL'),
 (15, 'n.k = $p'), (16, 'n.s STARTS WITH $q');
CREATE TEMP TABLE w273_or (shape text, other text, q text);
INSERT INTO w273_or
SELECT sh.shape, o.other,
       format('%s WHERE (%s) OR %s RETURN n.id AS id ORDER BY id', sh.m, l.leaf, o.expr)
FROM w273_leaf l,
     (VALUES ('scan', 'MATCH (n:W273O)'), ('expand', 'MATCH (h:W273H)-[:W273E]->(n:W273O)')) sh(shape, m),
     (VALUES ('false', 'n.id = 999'), ('true', 'n.id >= 0'), ('in', '6 IN n.tags')) o(other, expr);
CREATE FUNCTION pg_temp.w273_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r->>'id', ',' ORDER BY o), '') FROM pdb_cypher(q, '{"p": 3, "q": "a"}') WITH ORDINALITY AS t(r, o) $$;
CREATE TEMP TABLE w273_or_on AS SELECT shape, other, q, pg_temp.w273_rows(q) AS r FROM w273_or;
SET plexaridb.optimizer_predicate_pushdown = off;
CREATE TEMP TABLE w273_or_off AS SELECT shape, other, q, pg_temp.w273_rows(q) AS r FROM w273_or;
RESET plexaridb.optimizer_predicate_pushdown;
SELECT a.shape, a.other, count(*) AS checked,
       count(*) FILTER (WHERE a.r IS DISTINCT FROM b.r) AS w273_or_mismatches
FROM w273_or_on a JOIN w273_or_off b USING (shape, other, q)
GROUP BY a.shape, a.other ORDER BY a.shape, a.other;
-- a membership leaf beside an equality, and two memberships
SELECT r AS w273_or_in_eq FROM pdb_cypher('MATCH (n:W273O) WHERE n.s = "zz" OR 6 IN n.tags RETURN n.id AS id ORDER BY id') r;
SELECT count(*) AS w273_or_two_in
FROM pdb_cypher('MATCH (h:W273H)-[:W273E]->(n:W273O) WHERE (7 IN n.tags) OR (15 IN n.tags) RETURN n.id AS id') r;
-- a WITH's WHERE: its OR reads n, which the WITH drops and carries for
-- it; the pushed OR stays in the Filter as its check, as everywhere else
SELECT r AS w273_with_or
FROM pdb_cypher('MATCH (n:W273O) WITH n.k AS k, n.id AS id WHERE k = 1 OR 6 IN n.tags RETURN id ORDER BY id') r;
SET plexaridb.optimizer_predicate_pushdown = off;
SELECT r AS w273_with_or_unpushed
FROM pdb_cypher('MATCH (n:W273O) WITH n.k AS k, n.id AS id WHERE k = 1 OR 6 IN n.tags RETURN id ORDER BY id') r;
RESET plexaridb.optimizer_predicate_pushdown;
DROP TABLE w273_leaf, w273_or, w273_or_on, w273_or_off;
DELETE FROM pdb_edges WHERE edge_type = 'W273E';
DELETE FROM pdb_nodes WHERE node_type IN ('W273O', 'W273H');
