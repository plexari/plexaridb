-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The not-equal (<>) predicate pushed into the generated SQL returns
-- Cypher's answer, whatever the properties hold.
--
-- Verifies:
--   1. NEQ with missing properties returns correct results (null <> val = null)
--   2. NEQ correctly uses ->> text extraction (not @> containment)
--   3. NEQ with numeric, string, boolean properties
--   4. NEQ on Expand destinations
--   5. NEQ combined with OR
--   6. NEQ combined with AND
--   7. NEQ with NULL property values (explicit null vs missing key)

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Setup: nodes with various property presence patterns
SELECT pdb_cypher('CREATE (:Neq {name: "Alice", age: 30, active: true, city: "Amsterdam"})');
SELECT pdb_cypher('CREATE (:Neq {name: "Bob", age: 25, active: false, city: "Berlin"})');
SELECT pdb_cypher('CREATE (:Neq {name: "Charlie", age: 35, active: true})');
SELECT pdb_cypher('CREATE (:Neq {age: 28, active: false})');
SELECT pdb_cypher('CREATE (:Neq {name: "Eve", age: 40})');

-- Edges
SELECT pdb_cypher('MATCH (a:Neq {name: "Alice"}), (b:Neq {name: "Bob"}) CREATE (a)-[:NEQ_K]->(b)');
SELECT pdb_cypher('MATCH (a:Neq {name: "Alice"}), (c:Neq {name: "Charlie"}) CREATE (a)-[:NEQ_K]->(c)');
SELECT pdb_cypher('MATCH (a:Neq {name: "Alice"}), (e:Neq {name: "Eve"}) CREATE (a)-[:NEQ_K]->(e)');

-- ====================================================================
-- Test 1: NEQ string — missing property excluded (null <> 'val' = null)
-- Expected: Bob, Charlie, Eve (NOT the node with no name)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.name <> "Alice"
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 2: NEQ numeric — all nodes have age, so all non-30 included
-- ====================================================================
SELECT result->>'age' AS age
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.age <> 30
    RETURN n.age AS age
    ORDER BY n.age
') AS result
ORDER BY (result->>'age')::int;

-- ====================================================================
-- Test 3: NEQ on missing city — missing property excluded
-- Expected: Berlin only (Amsterdam excluded by NEQ, others have no city)
-- ====================================================================
SELECT result->>'name' AS name, result->>'city' AS city
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.city <> "Amsterdam"
    RETURN n.name AS name, n.city AS city
') AS result;

-- ====================================================================
-- Test 4: NEQ on Expand destination
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (a:Neq {name: "Alice"})-[:NEQ_K]->(b:Neq)
    WHERE b.name <> "Bob"
    RETURN b.name AS name
    ORDER BY b.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 5: NEQ combined with OR — different branches
-- name <> 'Alice' OR age > 35
-- ====================================================================
SELECT result->>'name' AS name, result->>'age' AS age
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.name <> "Alice" OR n.age > 35
    RETURN n.name AS name, n.age AS age
    ORDER BY n.age
') AS result
ORDER BY (result->>'age')::int;

-- ====================================================================
-- Test 6: NEQ combined with AND
-- name <> 'Alice' AND age > 30
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.name <> "Alice" AND n.age > 30
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 7: Double NEQ — both pushed
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.name <> "Alice" AND n.name <> "Bob"
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 8: NEQ with boolean (active <> true)
-- Expected: Bob and the unnamed node (both have active false, and
-- false <> true is true), not the nodes with no active property
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Neq)
    WHERE n.active <> true
    RETURN n.name AS name
    ORDER BY n.name
') AS result
ORDER BY result->>'name';

-- Cleanup
SELECT pdb_cypher('MATCH (n:Neq) DETACH DELETE n');

-- ============================================================================
-- Pushed comparisons across value types.
-- In the four forms below the comparison is pushed into the generated
-- SQL and no Filter checks the rows again, so the SQL's answer is the
-- query's answer.  The truth table of the expression evaluator prints
-- first; every set of kept rows below must agree with it.  The values are
-- the number 1, the number 999, the string "str", the string "999" (whose
-- text form equals the number's), the boolean true, a missing key and a
-- JSON null.
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'W104K';
DELETE FROM pdb_nodes WHERE node_type = 'W104P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (974001, 'W104P', ARRAY['W104P'], '{"v": 1}'),
 (974002, 'W104P', ARRAY['W104P'], '{"v": 999}'),
 (974003, 'W104P', ARRAY['W104P'], '{"v": "str"}'),
 (974004, 'W104P', ARRAY['W104P'], '{}'),
 (974005, 'W104P', ARRAY['W104P'], '{"v": true}'),
 (974006, 'W104P', ARRAY['W104P'], '{"v": null}'),
 (974007, 'W104P', ARRAY['W104P'], '{"v": "999"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
 (974101, 974001, 974002, 'W104K', '{"w": 999}'),
 (974102, 974001, 974003, 'W104K', '{"w": "str"}'),
 (974103, 974001, 974004, 'W104K', '{}'),
 (974104, 974001, 974005, 'W104K', '{"w": true}'),
 (974105, 974001, 974006, 'W104K', '{"w": null}'),
 (974106, 974001, 974007, 'W104K', '{"w": "999"}');
SELECT public.test_store_build() AS w104_built;
SET plexaridb.expand_csr_topology = on;
-- The expression evaluator's truth table, which every set below must obey.
SELECT pdb_cypher('RETURN 1 <> 999 AS a, ''str'' <> 999 AS b, true <> 999 AS c, null <> 999 AS d, ''999'' <> 999 AS e');
SELECT pdb_cypher('RETURN 999 < ''zzz'' AS a, ''str'' < ''zzz'' AS b, true < ''zzz'' AS c, ''999'' < ''zzz'' AS d');
SELECT pdb_cypher('RETURN 999 <> ''999'' AS a, ''999'' <> ''999'' AS b, 1 = 1.0 AS c, true <> true AS d, 1 <> true AS e');
-- S1: a WHERE on the scanned label
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (n:W104P) WHERE n.v <> 999 RETURN id(n) AS i ORDER BY i') r;
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (n:W104P) WHERE n.v = 999 RETURN id(n) AS i ORDER BY i') r;
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (n:W104P) WHERE n.v < ''zzz'' RETURN id(n) AS i ORDER BY i') r;
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (n:W104P) WHERE n.v <> ''999'' RETURN id(n) AS i ORDER BY i') r;
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (n:W104P) WHERE n.v <> true RETURN id(n) AS i ORDER BY i') r;
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (n:W104P) WHERE n.v > 5 RETURN id(n) AS i ORDER BY i') r;
-- S2: a WHERE on the destination of one hop
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (p:W104P {v: 1})-[:W104K]->(m) WHERE m.v <> 999 RETURN id(m) AS i ORDER BY i') r;
-- S3: a WHERE on the relationship
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (p:W104P {v: 1})-[r:W104K]->(m) WHERE r.w <> 999 RETURN id(m) AS i ORDER BY i') r;
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (p:W104P {v: 1})-[r:W104K]->(m) WHERE r.w < ''zzz'' RETURN id(m) AS i ORDER BY i') r;
-- S4: a WHERE on the destination of a variable-length expand, which is
-- applied to each step's new nodes; its pushed <> keeps the rows whose
-- value has another type too
SELECT r->>'i' AS keep FROM pdb_cypher('MATCH (p:W104P {v: 1})-[:W104K*1..2]-(f:W104P) WHERE f.v <> 999 RETURN id(f) AS i ORDER BY i') r;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W104K';
DELETE FROM pdb_nodes WHERE node_type = 'W104P';
SELECT public.test_store_build() IS NOT NULL AS w104_cleanup_rebuild;

-- ============================================================================
-- String predicates and IN lists compare types exactly.  The ->> operator
-- turns numbers, booleans and containers into text, so a LIKE or ~ over
-- it without a type check would let 123 match STARTS WITH '1', true match
-- 'tr%', and [1,2] match CONTAINS '2' and =~ '1.*'.  Every answer below
-- matches Neo4j: in WHERE the string predicates exclude every non-string,
-- and IN keeps typed equality (the number 5 equals 5.0; '5' does not; a
-- null element adds nothing; a nested-list element matches a list value).
-- Two differences from Neo4j: `123 =~ ...` outside WHERE is a type error
-- in Neo4j and null here (in WHERE both drop the row), and toString of a
-- container is an error in Neo4j and returns its text here.
--   The values of p: 5.0 | 5 | '5' | 123 | true | [1,2] | 'abc' | absent.
-- ============================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W109P';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (969001,'W109P',ARRAY['W109P'],'{"id": 1, "p": 5.0}'),
 (969002,'W109P',ARRAY['W109P'],'{"id": 2, "p": 5}'),
 (969003,'W109P',ARRAY['W109P'],'{"id": 3, "p": "5"}'),
 (969004,'W109P',ARRAY['W109P'],'{"id": 4, "p": 123}'),
 (969005,'W109P',ARRAY['W109P'],'{"id": 5, "p": true}'),
 (969006,'W109P',ARRAY['W109P'],'{"id": 6, "p": [1, 2]}'),
 (969007,'W109P',ARRAY['W109P'],'{"id": 7, "p": "abc"}'),
 (969008,'W109P',ARRAY['W109P'],'{"id": 8}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (969101, 969007, 969004, 'W109K'), (969102, 969007, 969001, 'W109K');
SELECT public.test_store_build() AS w109_built;
-- String predicates over mixed types exclude every non-string (Neo4j
-- returns []).
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p STARTS WITH ''1'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p ENDS WITH ''3'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p CONTAINS ''2'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p =~ ''1.*'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p STARTS WITH ''tr'' RETURN collect(n.id) AS ids');
-- Strings still match, and LIKE's metacharacters % and _ match literally.
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p STARTS WITH ''a'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p CONTAINS ''%'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p CONTAINS ''_'' RETURN collect(n.id) AS ids');
-- A function on the left side: the Filter decides it, whatever the scan's
-- SQL narrowed.  toLower and toUpper match no row here but the string's;
-- toString raises Cypher's type error on the list, as it does wherever it
-- is evaluated.
SELECT pdb_cypher('MATCH (n:W109P) WHERE toLower(n.p) STARTS WITH ''a'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE toUpper(n.p) STARTS WITH ''A'' RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE toString(n.p) STARTS WITH ''1'' RETURN collect(n.id) AS ids');
-- The same predicates in a WHERE on the destination of a hop.
SELECT pdb_cypher('MATCH (a:W109P {id: 7})-[:W109K]->(m) WHERE m.p STARTS WITH ''1'' RETURN collect(m.id) AS ids');
SELECT pdb_cypher('MATCH (a:W109P {id: 7})-[:W109K]->(m) WHERE m.p IS NOT NULL RETURN collect(m.id) AS ids');
-- The same predicate inside an EXISTS subquery.
SELECT pdb_cypher('MATCH (n:W109P) WHERE EXISTS { MATCH (n)-[:W109K]->(m) WHERE m.p STARTS WITH ''1'' } RETURN collect(n.id) AS ids');
-- The expression evaluator: =~ on a non-string returns null, like
-- STARTS WITH, ENDS WITH and CONTAINS.
SELECT pdb_cypher('RETURN 123 =~ ''1.*'' AS a, ''123'' =~ ''1.*'' AS b, true =~ ''tr.*'' AS c');
SELECT pdb_cypher('RETURN size([x IN [123, ''1a''] WHERE x =~ ''1.*'']) AS n');
-- IN: typed equality, a null element, a nested-list element, an all-null
-- list, an empty list, and n._id IN a list with non-integer elements.
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p IN [5] RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p IN [''5''] RETURN collect(n.id) AS ids');
-- The ids are sorted in the outer SELECT: collect() carries no order, and
-- an ORDER BY inside the Cypher would change the plan this file tests.
SELECT jsonb_set(x, '{ids}',
                 (SELECT COALESCE(jsonb_agg(v ORDER BY v), '[]'::jsonb)
                    FROM jsonb_array_elements(x->'ids') v)) AS pdb_cypher
  FROM pdb_cypher('MATCH (n:W109P) WHERE n.p IN [[1,2], 123] RETURN collect(n.id) AS ids') AS x;
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p IN [5, null] RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p IN [null] RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n.p IN [] RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n._id IN [969001, ''zzz''] RETURN collect(n.id) AS ids');
SELECT pdb_cypher('MATCH (n:W109P) WHERE n._id IN [''zzz''] RETURN collect(n.id) AS ids');
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type = 'W109K';
DELETE FROM pdb_nodes WHERE node_type = 'W109P';
SELECT public.test_store_build() IS NOT NULL AS w109_cleanup_rebuild;
