-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher behaviour at the edges of correct input: MERGE ON CREATE and
-- ON MATCH, PROFILE, the plan cache's statistics and clearing, the query
-- timeout setting, refusal of missing parameters, WHERE pushdown into
-- ScanNodes and what EXPLAIN shows of it, errors for unknown functions,
-- arithmetic corner cases, and statement text that must reach SQL only
-- as a quoted literal.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: replace EXPLAIN's estimated row counts, which vary, with N.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

-- ==============================================================================
-- Setup: Create a small test graph
-- ==============================================================================
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(4, 'Company', '{"name": "Acme"}'::jsonb);
SELECT pdb_create_node(5, 'City', '{"name": "London"}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(1, 4, 'WORKS_AT', '{"workFrom": 2018}'::jsonb);
SELECT pdb_create_edge(2, 4, 'WORKS_AT', '{"workFrom": 2012}'::jsonb);
SELECT pdb_create_edge(1, 5, 'IS_LOCATED_IN', '{}'::jsonb);

-- ==============================================================================
-- 1. MERGE ON CREATE SET (new node)
-- ==============================================================================
SELECT 'Test: MERGE ON CREATE SET new node' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Robot {name: ''R2D2''}) ON CREATE SET n.status = ''activated'' RETURN n.name, n.status'
);

-- Verify the node was created with ON CREATE properties
SELECT properties->>'name' as name, properties->>'status' as status
FROM pdb_nodes WHERE node_type = 'Robot';

-- ==============================================================================
-- 2. MERGE ON MATCH SET (existing node)
-- ==============================================================================
SELECT 'Test: MERGE ON MATCH SET existing node' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Robot {name: ''R2D2''}) ON MATCH SET n.status = ''updated'' RETURN n.name, n.status'
);

-- Verify ON MATCH fired (not ON CREATE)
SELECT properties->>'name' as name, properties->>'status' as status
FROM pdb_nodes WHERE node_type = 'Robot';

-- ==============================================================================
-- 3. MERGE with both ON CREATE and ON MATCH (existing → ON MATCH fires)
-- ==============================================================================
SELECT 'Test: MERGE both clauses, existing node' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Robot {name: ''R2D2''}) ON CREATE SET n.version = 1 ON MATCH SET n.version = 2 RETURN n.name, n.version'
);

-- Verify ON MATCH fired → version=2
SELECT properties->>'name' as name, properties->>'version' as version
FROM pdb_nodes WHERE node_type = 'Robot';

-- ==============================================================================
-- 4. MERGE with both ON CREATE and ON MATCH (new → ON CREATE fires)
-- ==============================================================================
SELECT 'Test: MERGE both clauses, new node' as test_description;

SELECT * FROM pdb_cypher(
    'MERGE (n:Robot {name: ''C3PO''}) ON CREATE SET n.version = 1, n.lang = ''protocol'' ON MATCH SET n.version = 99 RETURN n.name, n.version, n.lang'
);

-- Verify ON CREATE fired → version=1, lang=protocol
SELECT properties->>'name' as name, properties->>'version' as version, properties->>'lang' as lang
FROM pdb_nodes WHERE node_type = 'Robot' AND properties->>'name' = 'C3PO';

-- ==============================================================================
-- 5. MERGE ON CREATE SET with no ON MATCH (existing → no-op SET)
-- ==============================================================================
SELECT 'Test: MERGE ON CREATE only, existing node' as test_description;

-- R2D2 exists, ON CREATE should NOT fire
SELECT * FROM pdb_cypher(
    'MERGE (n:Robot {name: ''R2D2''}) ON CREATE SET n.ignored = ''yes'' RETURN n.name'
);

-- Verify no 'ignored' property was added
SELECT properties->>'name' as name, properties ? 'ignored' as has_ignored
FROM pdb_nodes WHERE node_type = 'Robot' AND properties->>'name' = 'R2D2';

-- ==============================================================================
-- 6. Cache Stats
-- ==============================================================================
SELECT 'Test: Cache stats - clear and verify' as test_description;

SELECT pdb_cypher_cache_clear();

-- Run a query to populate cache
SELECT count(*) FROM pdb_cypher('MATCH (n:Person) RETURN n.name');

-- The statistics show 1 miss and 0 hits.
SELECT pdb_cypher_cache_stats();

-- The same query again hits the cache.
SELECT count(*) FROM pdb_cypher('MATCH (n:Person) RETURN n.name');

-- The statistics show 1 hit and 1 miss.
SELECT pdb_cypher_cache_stats();

-- ==============================================================================
-- 7. Cache Clear
-- ==============================================================================
SELECT 'Test: Cache clear resets stats' as test_description;

SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher_cache_stats();

-- ==============================================================================
-- 8. PROFILE
-- ==============================================================================
SELECT 'Test: PROFILE basic query' as test_description;

-- PROFILE returns a text plan with timings.
SELECT length(pdb_cypher_profile('MATCH (n:Person) RETURN n.name')) > 0 as has_profile;

-- Profile with relationship traversal
SELECT 'Test: PROFILE multi-hop' as test_description;
SELECT length(pdb_cypher_profile(
    'MATCH (a:Person {name: ''Alice''})-[:KNOWS]->(b:Person) RETURN b.name'
)) > 0 as has_profile;

-- Profile with params
SELECT 'Test: PROFILE with params' as test_description;
SELECT length(pdb_cypher_profile(
    'MATCH (n:Person) WHERE n.name = $name RETURN n.name',
    '{"name": "Alice"}'::jsonb
)) > 0 as has_profile;

-- ==============================================================================
-- 9. Parameter Validation
-- ==============================================================================
SELECT 'Test: Parameter validation - missing params' as test_description;

-- A statement that reads $name with no parameters supplied raises an error.
DO $$
BEGIN
    PERFORM pdb_cypher('MATCH (n) WHERE n.name = $name RETURN n');
    RAISE NOTICE 'ERROR: should have raised an error';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Caught expected error: %', SQLERRM;
END;
$$;

-- A statement that reads $name with parameters lacking that key raises an
-- error.
SELECT 'Test: Parameter validation - missing key' as test_description;
DO $$
BEGIN
    PERFORM pdb_cypher('MATCH (n) WHERE n.name = $name RETURN n', '{"other": "value"}'::jsonb);
    RAISE NOTICE 'ERROR: should have raised an error';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Caught expected error: %', SQLERRM;
END;
$$;

-- With the parameter supplied, the statement runs.
SELECT 'Test: Parameter validation - valid params' as test_description;
SELECT count(*) FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = $name RETURN n.name',
    '{"name": "Alice"}'::jsonb
);

-- A statement that names a parameter the caller did not supply is refused
-- before anything runs: whatever the data, whether or not anything
-- evaluates the parameter, before any write, and whether or not the plan
-- is cached.  The error names each missing parameter once, in the order
-- the statement names them.  A null value is a value.  EXPLAIN runs
-- nothing and is not refused; PROFILE runs the statement and is.
SELECT 'Test: Parameter validation - refused before anything runs' as test_description;

-- Runs q through fn and answers 'ran', or the error's state, message
-- and detail.
CREATE FUNCTION pg_temp.v306_run(q text, p jsonb, fn text DEFAULT 'pdb_cypher')
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    n   bigint;
    msg text;
    det text;
BEGIN
    IF fn = 'pdb_cypher_profile' THEN
        PERFORM pdb_cypher_profile(q, p);
    ELSE
        EXECUTE format('SELECT count(*) FROM %s($1, $2)', fn) INTO n USING q, p;
    END IF;
    RETURN 'ran';
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS msg = MESSAGE_TEXT, det = PG_EXCEPTION_DETAIL;
    RETURN SQLSTATE || ' ' || msg || ' / ' || coalesce(det, '');
END $$;

SELECT count(*) FROM pdb_cypher('CREATE (:V306P {k: 1}), (:V306P {k: 2})');

SELECT c.id, c.what, pg_temp.v306_run(c.q, c.p, c.fn) AS outcome
FROM (VALUES
    (1, 'read, no parameters',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', NULL::jsonb, 'pdb_cypher'),
    (2, 'read, empty map',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{}', 'pdb_cypher'),
    (3, 'read, another key only',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{"other": 1}', 'pdb_cypher'),
    (4, 'read, null value',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{"want": null}', 'pdb_cypher'),
    (5, 'read, present',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{"want": 1}', 'pdb_cypher'),
    (6, 'read over a label with no nodes',
        'MATCH (a:V306None) WHERE a.k = $want RETURN a.k', '{}', 'pdb_cypher'),  -- label-absent: a match that finds nothing
    (7, 'a parameter nothing evaluates',
        'WITH 1 AS one WHERE false RETURN $never AS v', NULL, 'pdb_cypher'),
    (8, 'several missing, each named once, in order',
        'MATCH (a:V306P) WHERE a.k = $b OR a.k = $a OR a.k = $b RETURN a.k', '{}', 'pdb_cypher'),
    (9, 'several, one supplied',
        'MATCH (a:V306P) WHERE a.k = $b OR a.k = $a RETURN a.k', '{"a": 1}', 'pdb_cypher'),
    (10, 'a dollar inside a string names no parameter',
        'RETURN ''$x'' AS s', NULL, 'pdb_cypher'),
    (11, 'EXPLAIN runs nothing',
        'EXPLAIN MATCH (a:V306P) WHERE a.k = $want RETURN a.k', NULL, 'pdb_cypher'),
    (12, 'PROFILE runs the statement',
        'PROFILE MATCH (a:V306P) WHERE a.k = $want RETURN a.k', NULL, 'pdb_cypher'),
    (13, 'pdb_cypher_profile, missing',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{}', 'pdb_cypher_profile'),
    (14, 'pdb_cypher_profile, present',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{"want": 1}', 'pdb_cypher_profile'),
    (15, 'Bolt entry, missing',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{}', 'pdb_cypher_bolt'),
    (16, 'Bolt entry, present',
        'MATCH (a:V306P) WHERE a.k = $want RETURN a.k', '{"want": 1}', 'pdb_cypher_bolt'),
    (17, 'nested statement, missing',
        'CALL apoc.cypher.run(''MATCH (a:V306P) WHERE a.k = $want RETURN a.k AS k'', {}) YIELD value RETURN value',
        NULL, 'pdb_cypher'),
    (18, 'nested statement, present',
        'CALL apoc.cypher.run(''MATCH (a:V306P) WHERE a.k = $want RETURN a.k AS k'', {want: 1}) YIELD value RETURN value',
        NULL, 'pdb_cypher'),
    (19, 'SET over a pushed predicate, missing',
        'MATCH (a:V306P) WHERE a.k = $want SET a.flag = true', '{}', 'pdb_cypher'),
    (20, 'SET of a value, missing',
        'MATCH (a:V306P {k: 1}) SET a.f = $f', NULL, 'pdb_cypher'),
    (21, 'REMOVE, missing',
        'MATCH (a:V306P) WHERE a.k = $want REMOVE a.k', NULL, 'pdb_cypher'),
    (22, 'DELETE, missing',
        'MATCH (a:V306P) WHERE a.k = $want DETACH DELETE a', '{}', 'pdb_cypher'),
    (23, 'MERGE, missing',
        'MERGE (a:V306P {k: $x}) RETURN a.k', '{}', 'pdb_cypher'),
    (24, 'CREATE, missing',
        'CREATE (a:V306P {k: $x}) RETURN a.k', '{}', 'pdb_cypher'),
    (25, 'a write before the missing parameter',
        'CREATE (:V306P {k: 9}) WITH 1 AS one MATCH (b:V306P) WHERE b.k = $x RETURN b.k', '{}', 'pdb_cypher'),
    (26, 'a syntax error comes first',
        'MATCH (n) WHERE n.$p = 1 RETURN n', NULL, 'pdb_cypher'),
    (27, 'a parameter as a whole property map',
        'MATCH (n $param) RETURN n', NULL, 'pdb_cypher')
) AS c(id, what, q, p, fn)
ORDER BY c.id;

-- Nothing the refused writes name has changed: two nodes, k 1 and 2,
-- with no flag and no f.
SELECT * FROM pdb_cypher(
    'MATCH (a:V306P) RETURN a.k AS k, a.flag AS flag, a.f AS f ORDER BY k');

-- The plan cache changes nothing: the same text, run with its parameter
-- and then without, then without and then with.
SELECT c.id, pg_temp.v306_run(c.q, c.p) AS outcome
FROM (VALUES
    (1, 'MATCH (a:V306P) WHERE a.k = $cached RETURN a.k', '{"cached": 1}'::jsonb),
    (2, 'MATCH (a:V306P) WHERE a.k = $cached RETURN a.k', NULL),
    (3, 'MATCH (a:V306P) WHERE a.k = $later RETURN a.k', NULL),
    (4, 'MATCH (a:V306P) WHERE a.k = $later RETURN a.k', '{"later": 2}')
) AS c(id, q, p)
ORDER BY c.id;

-- The writes run with the parameter null or present.
SELECT c.id, c.what, pg_temp.v306_run(c.q, c.p) AS outcome
FROM (VALUES
    (1, 'SET over a pushed predicate, null',
        'MATCH (a:V306P) WHERE a.k = $want SET a.flag = true', '{"want": null}'::jsonb),
    (2, 'SET over a pushed predicate, present',
        'MATCH (a:V306P) WHERE a.k = $want SET a.flag = true', '{"want": 1}'),
    (3, 'SET of a value, present',
        'MATCH (a:V306P {k: 2}) SET a.f = $f', '{"f": 5}'),
    (4, 'SET of a value, null',
        'MATCH (a:V306P {k: 1}) SET a.f = $f', '{"f": null}'),
    (5, 'REMOVE, null',
        'MATCH (a:V306P) WHERE a.k = $want REMOVE a.flag', '{"want": null}'),
    (6, 'CREATE, present',
        'CREATE (a:V306P {k: $x}) RETURN a.k', '{"x": 3}'),
    (7, 'CREATE, null',
        'CREATE (a:V306P {k: $x, tag: ''nullk''}) RETURN a.k', '{"x": null}'),
    (8, 'MERGE, present and matching',
        'MERGE (a:V306P {k: $x}) RETURN a.k', '{"x": 3}'),
    (9, 'MERGE, present and new',
        'MERGE (a:V306P {k: $x}) RETURN a.k', '{"x": 4}'),
    (10, 'DELETE, null',
        'MATCH (a:V306P) WHERE a.k = $want DETACH DELETE a', '{"want": null}'),
    (11, 'DELETE, present',
        'MATCH (a:V306P) WHERE a.k = $want DETACH DELETE a', '{"want": 4}')
) AS c(id, what, q, p)
ORDER BY c.id;

-- k 1 flagged, k 2 with f 5, k 3 once, the null-k node without k, no k 4.
SELECT * FROM pdb_cypher(
    'MATCH (a:V306P) RETURN a.k AS k, a.flag AS flag, a.f AS f, a.tag AS tag ORDER BY k');

SELECT count(*) FROM pdb_cypher('MATCH (a:V306P) DETACH DELETE a');

-- ==============================================================================
-- 10. ScanNodes WHERE Pushdown
-- ==============================================================================
SELECT 'Test: ScanNodes WHERE pushdown' as test_description;

-- A property comparison on the scanned node.
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.age > 28 RETURN n.name ORDER BY n.name');

-- A string equality on the scanned node.
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.name = ''Bob'' RETURN n.name, n.age');

-- ==============================================================================
-- 11. Query Timeout GUC
-- ==============================================================================
SELECT 'Test: Query timeout GUC exists' as test_description;

-- The setting exists and can be set.
SHOW plexaridb.cypher_query_timeout_ms;

-- Set it and read it back.
SET plexaridb.cypher_query_timeout_ms = 5000;
SHOW plexaridb.cypher_query_timeout_ms;

-- Set it back to 0, the default.
SET plexaridb.cypher_query_timeout_ms = 0;
SHOW plexaridb.cypher_query_timeout_ms;

-- ==============================================================================
-- 12. EXPLAIN shows pushdown annotations
-- ==============================================================================
SELECT 'Test: EXPLAIN shows pushdown on ScanNodes' as test_description;

-- A ScanNodes with a pushed-down WHERE shows [pushdown].
SELECT _test_explain(
    'MATCH (n:Person) WHERE n.name = ''Alice'' RETURN n.name'
);

SELECT 'Test: EXPLAIN shows pushdown on Expand' as test_description;

-- An Expand with a pushed-down WHERE on the relationship shows [pushdown].
SELECT _test_explain(
    'MATCH (a:Person)-[w:WORKS_AT]->(c:Company) WHERE w.workFrom < 2015 RETURN a.name, c.name'
);

SELECT 'Test: EXPLAIN shows inline props' as test_description;

-- A ScanNodes with a pattern property map shows {props}.
SELECT _test_explain(
    'MATCH (n:Person {name: ''Alice''}) RETURN n'
);

SELECT 'Test: EXPLAIN shows Filter post-scan' as test_description;

-- A range comparison is pushed down too: the plan shows [pushdown] on the
-- ScanNodes and has no Filter.
SELECT _test_explain(
    'MATCH (n:Person) WHERE n.age > 30 RETURN n'
);

-- ==============================================================================
-- 13. EXPLAIN shows how many ON CREATE and ON MATCH items a MERGE has
-- ==============================================================================
SELECT 'Test: EXPLAIN shows ON CREATE/ON MATCH' as test_description;

SELECT _test_explain(
    'MERGE (n:Person {name: ''Alice''}) ON CREATE SET n.x = 1 ON MATCH SET n.y = 2'
);

SELECT _test_explain(
    'MERGE (n:Person {name: ''Alice''}) ON CREATE SET n.x = 1, n.y = 2'
);

-- ==============================================================================
-- 14. An unknown function raises an error
-- ==============================================================================
SELECT 'Test: Unknown function raises ERROR' as test_description;

DO $$
BEGIN
    PERFORM pdb_cypher('MATCH (n) RETURN nonexistent_function(n)');
    RAISE NOTICE 'ERROR: should have raised an error';
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'Caught expected error: %', SQLERRM;
END;
$$;

-- ==============================================================================
-- 15. Arithmetic corner cases, and the security helper functions
-- ==============================================================================

-- An empty string is a property value like any other.
SELECT pdb_cypher('CREATE (n:AposTest {name: ""}) RETURN n.name');

-- Division by zero: a float division returns an infinity (IEEE 754, as in
-- Neo4j), and an integer division or modulo by zero raises an error.
SELECT pdb_cypher('RETURN 1.0 / 0');
SELECT pdb_cypher('RETURN 10 / 0');
SELECT pdb_cypher('RETURN 10 % 0');

-- 0 equals -0.
SELECT pdb_cypher('RETURN 0 = -0');

-- Comparing an integer with a string is false, not an error.
SELECT pdb_cypher('RETURN 1 = "1"');

-- An integer near 10^18 adds exactly.
SELECT pdb_cypher('RETURN 999999999999999999 + 1');

-- Arithmetic and comparison with null give null.
SELECT pdb_cypher('RETURN null + 1');
SELECT pdb_cypher('RETURN null = null');

-- Cleanup AposTest
SELECT pdb_cypher('MATCH (n:AposTest) DETACH DELETE n');

-- The injection detector, string escaping, identifier validation and
-- pdb_safe_cypher run.
SELECT pdb_detect_injection('MATCH (n) RETURN n') AS clean_query;
SELECT pdb_detect_injection('MATCH (n); DROP TABLE users; --') AS injection_detected;
SELECT pdb_escape_string('hello ''world''') AS escaped;
SELECT pdb_validate_identifier('valid_name') AS valid_ident;
SELECT pdb_safe_cypher('RETURN 1 AS n'::text, VARIADIC ARRAY[]::text[]) IS NOT NULL AS safe_ok;

-- pdb_safe_cypher fills the template's own placeholders and nothing else:
-- a value that holds the text of a placeholder stays that text, $12 is the
-- twelfth value and not the first followed by "2", and a placeholder with
-- no value is left alone.  Each built statement returns the values given.
SELECT pdb_safe_cypher('RETURN $1 AS a, $2 AS b', 'holds $2 inside', 'it''s') AS built;
SELECT pdb_cypher(pdb_safe_cypher('RETURN $1 AS a, $2 AS b', 'holds $2 inside', 'it''s')) AS values_back;
SELECT pdb_cypher(pdb_safe_cypher('RETURN $1 AS a, $2 AS b', '$2', ' OR true //')) AS values_back;
SELECT pdb_cypher(pdb_safe_cypher('RETURN $1 AS a, $12 AS l',
    'one', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11', 'twelve')) AS twelfth;
SELECT pdb_safe_cypher('RETURN $1 AS a, $3 AS c, $0 AS z', 'x', NULL) AS unfilled_left;
SELECT pdb_safe_cypher('RETURN $1 AS a, $99999999999999999999 AS big', 'x') AS huge_left;
-- The values are one list numbered from 1: an array of two dimensions, or
-- one whose first index is not 1, is refused, since $n would not name its
-- nth value.
SELECT pdb_safe_cypher('RETURN $1 AS a', VARIADIC ARRAY[['x', 'y']]) AS two_dimensions;
SELECT pdb_safe_cypher('RETURN $1 AS a', VARIADIC '[0:1]={x,y}'::text[]) AS starts_at_zero;

-- A numeric function over a property is evaluated by the Filter, on the
-- rows the scan returns, and answers as Cypher does: a string that is no
-- number makes the predicate null, it does not raise with the value in the
-- message.  Inside a CALL subquery the literal reaches the planner as
-- written, which is where such a predicate used to be cast in SQL.  Under
-- a tenant the other tenant's value is not read at all.
SELECT count(*) AS made FROM pdb_cypher('UNWIND range(1, 5) AS i CREATE (:NumPush {v: i, tenant_id: ''t1''})');
SELECT count(*) AS made FROM pdb_cypher('CREATE (:NumPush {v: ''not-a-number'', tenant_id: ''t2''}), (:NumPush {v: ''42'', tenant_id: ''t2''})');
SELECT count(*) AS made FROM pdb_cypher('MATCH (a:NumPush {v: 1}), (b:NumPush {v: 2}) CREATE (a)-[:NUMPUSH_R {s: 7}]->(b), (b)-[:NUMPUSH_R {s: ''not-a-number''}]->(a)');
SELECT f.fn, r.r AS in_call, p.r AS plain
FROM unnest(ARRAY['toInteger', 'toFloat', 'abs', 'ceil', 'floor', 'round', 'sign']) AS f(fn),
     LATERAL (SELECT string_agg(x::text, ' ' ORDER BY x::text) AS r FROM pdb_cypher(format(
        'CALL { MATCH (n:NumPush) WHERE %s(n.v) > 3 RETURN n } RETURN n.v AS v', f.fn)) x) r,
     LATERAL (SELECT string_agg(x::text, ' ' ORDER BY x::text) AS r FROM pdb_cypher(format(
        'MATCH (n:NumPush) WITH n, %s(n.v) AS c WHERE c > 3 RETURN n.v AS v', f.fn)) x) p
ORDER BY f.fn;
SELECT * FROM pdb_cypher('CALL { MATCH (n:NumPush) WHERE toInteger(n.v) > 3 RETURN n } RETURN count(*) AS c');
SELECT * FROM pdb_cypher('CALL { MATCH ()-[r:NUMPUSH_R]->() WHERE toInteger(r.s) > 3 RETURN r } RETURN count(*) AS c');
SET plexaridb.tenant_id = 't1';
SELECT * FROM pdb_cypher('CALL { MATCH (n:NumPush) WHERE toInteger(n.v) > 3 RETURN n } RETURN count(*) AS c');
SELECT * FROM pdb_cypher('CALL { MATCH (n:NumPush) WHERE toFloat(n.v) > 3 RETURN n } RETURN count(*) AS c');
RESET plexaridb.tenant_id;

-- A function predicate may narrow the scan's SQL, and the Filter still
-- decides it.  Each row asks the same predicate three ways: inside a CALL
-- subquery, where the literal reaches the planner as written; in a plain
-- MATCH; and as a value in RETURN, which no scan's SQL can stand in for,
-- with the true rows picked in SQL.  The answers agree: no predicate is
-- dropped, a value of another type is neither matched nor refused through
-- its text, white space is stripped as Cypher strips it, and the list's
-- size is its element count.
SELECT count(*) AS made FROM pdb_cypher('CREATE (:FnPush {v: ''abc'', k: 1}), (:FnPush {v: ''  ABC'', k: 2}), (:FnPush {v: 123, k: 3}), (:FnPush {v: true, k: 4}), (:FnPush {v: [1, 2, 3], k: 5}), (:FnPush {k: 6}), (:FnPush {v: ''b'', k: 7}), (:FnPush {v: ''ABC\n'', k: 8}), (:FnPush {v: ''\tabc'', k: 9})');
CREATE FUNCTION pg_temp.fnpush_ks(q text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text;
BEGIN
    SELECT coalesce(string_agg(x->>'k', ',' ORDER BY x->>'k'), '') INTO r FROM pdb_cypher(q) x
    WHERE NOT (x ? 'keep') OR x->>'keep' = 'true';
    RETURN r;
EXCEPTION WHEN OTHERS THEN
    RETURN 'raises';
END $f$;
SELECT p.pred,
       pg_temp.fnpush_ks(format('CALL { MATCH (n:FnPush) WHERE %s RETURN n } RETURN n.k AS k', p.pred)) AS in_call,
       pg_temp.fnpush_ks(format('MATCH (n:FnPush) WHERE %s RETURN n.k AS k', p.pred)) AS in_match,
       pg_temp.fnpush_ks(format('MATCH (n:FnPush) RETURN n.k AS k, (%s) AS keep', p.pred)) AS by_value
FROM unnest(ARRAY[
    $p$toUpper(n.v) = 'ABC'$p$,
    $p$toUpper(n.v) = '123'$p$,
    $p$toUpper(n.v) STARTS WITH '1'$p$,
    $p$toLower(n.v) <> 'abc'$p$,
    $p$toLower(n.v) > 'a'$p$,
    $p$trim(n.v) = 'ABC'$p$,
    $p$ltrim(n.v) = 'abc'$p$,
    $p$rtrim(n.v) <> 'ABC'$p$,
    $p$reverse(n.v) <> 'x'$p$,
    $p$toUpper(n.v) =~ 'A.*'$p$,
    $p$toLower(n.v) ENDS WITH 'c'$p$,
    $p$toString(n.v) <> '123'$p$,
    $p$left(n.v, 0) = ''$p$,
    $p$replace(n.v, '', 'x') = 'abc'$p$,
    $p$coalesce(n.v, 'none') <> 'none'$p$,
    $p$toString(n.v) = '123'$p$,
    $p$toString(n.v) = 'true'$p$,
    $p$toString(n.v) CONTAINS 'b'$p$,
    $p$left(n.v, 1) = 'a'$p$,
    $p$right(n.v, 2) = 'bc'$p$,
    $p$substring(n.v, 1) = 'bc'$p$,
    $p$substring(n.v, 1, 1) = 'b'$p$,
    $p$replace(n.v, 'a', 'x') = 'xbc'$p$,
    $p$coalesce(n.v, 'none') = 'none'$p$,
    $p$coalesce(n.v, 0) = 0$p$,
    $p$coalesce(n.v, 0) > 100$p$,
    $p$size(n.v) = 3$p$,
    $p$size(n.v) > 3$p$,
    $p$toUpper(n.v) = 5$p$,
    $p$toInteger(n.v) = 123$p$,
    $p$abs(n.v) > 100$p$
]) WITH ORDINALITY AS p(pred, o)
ORDER BY p.o;
SELECT count(*) AS removed FROM pdb_cypher('MATCH (n) WHERE n:NumPush OR n:FnPush DETACH DELETE n RETURN 1');

-- The list of sensitive (redacted) properties can be read.
SELECT pdb_add_sensitive_property('w585pin') IS NOT NULL AS sensitive_added;
SELECT property_key FROM pdb_list_sensitive_properties() ORDER BY 1;
SELECT pdb_remove_sensitive_property('w585pin') ->> 'action' AS sensitive_removed;

-- The rate limiter's status can be read.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w585_rl_role;
RESET client_min_messages;
CREATE ROLE w585_rl_role;
SELECT pdb_set_rate_limit('w585_rl_role', 7, 30) IS NOT NULL AS rate_limit_set;
SELECT role_name, limit_type, max_count, window_seconds FROM pdb_rate_limit_status() ORDER BY 1, 2;

-- A limit and its logged use name the role by identifier: a renamed role
-- keeps both, a new role created under the old name gets neither, and a
-- limit cannot name a role that does not exist.  The independent signal
-- is the role's identifier in pg_roles.
SELECT (SELECT oid FROM pg_roles WHERE rolname = 'w585_rl_role') AS w643_rl_oid \gset
INSERT INTO pdb_rate_log (role_id, query_type)
SELECT 'w585_rl_role'::regrole, 'cypher' FROM generate_series(1, 7);
SELECT pdb_check_rate_limit('w585_rl_role') ->> 'allowed' AS allowed_at_limit;
ALTER ROLE w585_rl_role RENAME TO w643_rl_renamed;
SELECT (SELECT count(*) FROM pdb_rate_limits WHERE role_id::oid = :w643_rl_oid) AS limit_rows,
       pdb_check_rate_limit('w643_rl_renamed') ->> 'allowed' AS renamed_allowed,
       pdb_check_rate_limit('w643_rl_renamed') ->> 'current_count' AS renamed_count;
CREATE ROLE w585_rl_role;
SELECT pdb_check_rate_limit('w585_rl_role') ->> 'reason' AS new_role_under_old_name;
\set VERBOSITY terse
SELECT pdb_set_rate_limit('w643_rl_nobody', 1, 60);
SELECT pdb_check_rate_limit('w643_rl_nobody');
\set VERBOSITY default
-- A dropped role's limit and log match nothing, and the next write or
-- cleanup sweeps them.
DROP ROLE w643_rl_renamed;
SELECT (SELECT count(*) FROM pdb_rate_limits WHERE role_id::oid = :w643_rl_oid)
     + (SELECT count(*) FROM pdb_rate_log WHERE role_id::oid = :w643_rl_oid) AS rows_left_behind,
       (SELECT count(*) FROM pdb_rate_limit_status() WHERE role_name IS NULL) AS status_rows_without_role;
SELECT (pdb_rate_log_cleanup() ->> 'deleted')::int AS swept;
SELECT (SELECT count(*) FROM pdb_rate_limits WHERE role_id::oid = :w643_rl_oid)
     + (SELECT count(*) FROM pdb_rate_log WHERE role_id::oid = :w643_rl_oid) AS rows_after_sweep;
SELECT _pdb_rate_role_rows_sweep() AS nothing_left_to_sweep,
       _pdb_rate_role_id('*')::oid AS every_role_is_zero,
       _pdb_rate_role_id('w585_rl_role')::oid = (SELECT oid FROM pg_roles WHERE rolname = 'w585_rl_role')
         AS resolves_to_pg_roles;
DROP ROLE w585_rl_role;

-- audit trail: each kind of table audited and written through, its rows
-- read back with the row's key -- the graph's nodes (node_id), its
-- relationships (edge_id, through the edges view and Cypher), a table keyed
-- by another name, and one with no key (row_id NULL).  A trigger enabled in
-- a test is written through in that test.
SELECT pdb_enable_audit('pdb_nodes')->>'success' AS nodes_audited,
       pdb_enable_audit('pdb_edges_topology')->>'success' AS edges_audited;
SELECT count(*) FROM pdb_cypher('CREATE (:W533A {name: ''a''})-[:W533R]->(:W533A {name: ''b''})');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (9533001, 'W533A', ARRAY['W533A'], '{"name": "c"}');
UPDATE pdb_nodes SET properties = '{"name": "c2"}' WHERE node_id = 9533001;
DELETE FROM pdb_nodes WHERE node_id = 9533001;
SELECT l.operation, l.table_name,
       l.row_id = (COALESCE(l.new_data, l.old_data)->>'node_id') AS row_id_is_key
  FROM pdb_audit_log l
 WHERE l.table_name = 'pdb_nodes'
   AND COALESCE(l.new_data, l.old_data)->>'node_type' = 'W533A'
 ORDER BY l.id;
SELECT l.operation, l.table_name,
       l.row_id = (COALESCE(l.new_data, l.old_data)->>'edge_id') AS row_id_is_key
  FROM pdb_audit_log l
 WHERE l.table_name = 'pdb_edges_topology'
 ORDER BY l.id;
CREATE TABLE w533_keyed (account_no INT PRIMARY KEY, v TEXT);
CREATE TABLE w533_unkeyed (v TEXT);
SELECT pdb_enable_audit('w533_keyed')->>'success' AS keyed_audited,
       pdb_enable_audit('w533_unkeyed')->>'success' AS unkeyed_audited;
INSERT INTO w533_keyed VALUES (42, 'x');
UPDATE w533_keyed SET v = 'y';
INSERT INTO w533_unkeyed VALUES ('z');
SELECT operation, table_name, row_id FROM pdb_audit_log
 WHERE table_name IN ('w533_keyed', 'w533_unkeyed') ORDER BY id;
-- The audit log is created on demand.  While it does not exist, a write to an
-- audited table is refused with an error that names the log in the
-- extension's schema: the trigger looks for it nowhere else.
BEGIN;
DROP TABLE plexaridb.pdb_audit_log;
\set VERBOSITY terse
INSERT INTO w533_keyed VALUES (43, 'no log');
\set VERBOSITY default
ROLLBACK;
SELECT count(*) AS rows_kept FROM w533_keyed;
SELECT pdb_disable_audit('pdb_nodes') IS NOT NULL AS audit_disabled,
       pdb_disable_audit('pdb_edges_topology') IS NOT NULL AS edges_disabled;
DROP TABLE w533_keyed, w533_unkeyed;
SELECT jsonb_typeof(pdb_audit_stats()) AS audit_stats_type,
       (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(pdb_audit_stats()) k) AS audit_stats_keys;

-- ==============================================================================
-- 16. SQL composition: statement text reaches SQL as a quoted literal
-- ==============================================================================
-- A name or path the parser took from the statement is a SQL literal, not
-- pasted into one.  A backtick identifier and a run-time subscript value
-- can hold a quote, a semicolon or a dollar-quote tag; each must round-trip
-- verbatim and compose no extra SQL.

-- A database name with a quote, a semicolon and a dollar-quote tag:
-- created and dropped under that exact name, nothing else run.
SELECT (pdb_cypher($q$CREATE DATABASE `v355;a'b$t$c`$q$))::jsonb->>'name' AS created_name;
SELECT (pdb_cypher('SHOW DATABASES'))::jsonb->'databases' @> '[{"name": "v355;a''b$t$c"}]'::jsonb AS db_visible;
SELECT (pdb_cypher($q$DROP DATABASE `v355;a'b$t$c`$q$))::jsonb->>'database_dropped' AS dropped;
SELECT NOT (x.dbs @> '[{"name": "v355;a''b$t$c"}]'::jsonb) AS db_gone
FROM (SELECT (pdb_cypher('SHOW DATABASES'))::jsonb->'databases' AS dbs) x;

-- A nested-path SET whose property names and run-time subscript carry a
-- quote: each path element round-trips as a key verbatim.
SELECT count(*) FROM pdb_cypher('CREATE (:V355S {name: ''n''})');
SELECT * FROM pdb_cypher(
    'MATCH (n:V355S {name: ''n''}) SET n.`a;b''c`.x = 1 RETURN n.`a;b''c` AS v');
SELECT * FROM pdb_cypher(
    'MATCH (n:V355S {name: ''n''}) SET n.m[$k].x = 2 RETURN n.m AS m',
    '{"k": "t$q$u"}');
-- Two prefixes deep, the inner path element quoted.
SELECT * FROM pdb_cypher(
    'MATCH (n:V355S {name: ''n''}) SET n.`p''q`.`r;s`.z = 3 RETURN n.`p''q` AS p');

-- MERGE's ON CREATE / ON MATCH SET with an apostrophe in the key.
SELECT * FROM pdb_cypher(
    'MERGE (n:V355S {name: ''m''}) ON CREATE SET n.`o''k` = 1 RETURN n.`o''k` AS v');
SELECT * FROM pdb_cypher(
    'MERGE (n:V355S {name: ''m''}) ON MATCH SET n.`o''k` = 2 RETURN n.`o''k` AS v');

-- Subquery bodies compare and match strings holding an apostrophe.
SELECT count(*) FROM pdb_cypher('CREATE (:V355S {name: "O''Brien"})');
SELECT * FROM pdb_cypher(
    'MATCH (n:V355S) WHERE EXISTS { MATCH (m:V355S) WHERE m.name = "O''Brien" } '
    'RETURN count(n) > 0 AS found');
SELECT * FROM pdb_cypher(
    'MATCH (n:V355S) WHERE COUNT { MATCH (m:V355S) WHERE m.name CONTAINS "''B" } = 1 '
    'RETURN count(n) > 0 AS found');
SELECT * FROM pdb_cypher('MATCH (n:V355S) DETACH DELETE n');

-- A temporal string holding an apostrophe is an invalid temporal value,
-- refused as one (22007, a datetime format error), not a malformed
-- statement.
SELECT left(pg_temp.v306_run('RETURN date("2020''01") AS d', NULL), 5) AS date_sqlstate;
-- ==============================================================================
-- Caller text reaches these functions' dynamic SQL only bound, quoted or
-- from an allowlist: a value holding a quote or a semicolon is one literal
-- (one name), or it is refused.  V352H/V352T, v352_src and the 9352xxx ids
-- are this section's own.  (The C mapped-graph path's literals come from
-- quote_literal_cstr, held by scripts/check-sql-text-runners.sh.)
-- ==============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9352101, 'V352H', ARRAY['V352H'], '{"it''s; k": 2}'),
    (9352102, 'V352H', ARRAY['V352H'], '{"it''s; k": 1}');
-- a sort key holding a quote and a semicolon is one property name
SELECT node_id, sort_value FROM pdb_sort_nodes('V352H', 'it''s; k', 'ASC');
SELECT node_id FROM pdb_multi_sort_nodes('V352H', '[{"key": "it''s; k", "dir": "asc"}]'::jsonb);
-- a direction or an operation outside the allowlist is refused
SELECT count(*) FROM pdb_keyset_paginate('pdb_nodes', 'node_id', 'ASC; x', NULL, 1);
CREATE TABLE v352_src ("it's; col" text, id int);
INSERT INTO v352_src VALUES ('a', 1);
SELECT pdb_enable_audit('v352_src', 'INSERT; x');
SELECT pdb_enable_audit('v352_src', 'insert,update')->>'success' AS audit_enabled;
-- column names are quoted one by one
SELECT pdb_table_to_nodes('v352_src', 'V352T', 'id', ARRAY['it''s; col', 'id'])->>'imported_nodes' AS imported;
SELECT properties FROM pdb_nodes WHERE node_type = 'V352T';
-- one shell word, whatever it holds
SELECT pdb_shell_quote($w$it's a "word"; x$w$) AS shell_word;
-- The path helpers: a path of two weighted hops (V352W, V352A then V352B)
-- whose edges carry a property key holding a quote and a semicolon, flat
-- and nested.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9352201, 'V352W', ARRAY['V352W'], '{}'),
    (9352202, 'V352W', ARRAY['V352W'], '{}'),
    (9352203, 'V352W', ARRAY['V352W'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight, properties) VALUES
    (9352201, 9352201, 9352202, 'V352A', 2.0, '{"c''o; st": 3, "m": {"c''o; st": 4}}'),
    (9352202, 9352202, 9352203, 'V352B', 2.0, '{"c''o; st": 5, "m": {"c''o; st": 6}}');
-- the shortest-path helper takes only its direction keywords
SELECT string_agg(node_id::text || ':' || distance::text, ' ' ORDER BY step) AS auto_path
FROM pdb_shortest_path_auto(9352201, 9352203, 'outgoing');
SELECT count(*) FROM pdb_shortest_path_auto(9352201, 9352203, 'both; x');
-- a weight path's keys are literals: 3 + 5 flat, 4 + 6 nested
SELECT string_agg(node_id::text || ':' || distance::text, ' ' ORDER BY node_id) AS flat_weights
FROM pdb_dijkstra_jsonb_weight(9352201, 'c''o; st', NULL, 'outgoing')
WHERE node_id BETWEEN 9352201 AND 9352203;
SELECT string_agg(node_id::text || ':' || distance::text, ' ' ORDER BY node_id) AS nested_weights
FROM pdb_dijkstra_jsonb_weight(9352201, 'm.c''o; st', NULL, 'outgoing')
WHERE node_id BETWEEN 9352201 AND 9352203;
-- the turn-cost function is found by its name and called; a name holding a
-- quote and a semicolon is one (quoted) name: the V352A -> V352B turn adds 10
CREATE FUNCTION public."v352 turn'cost; x"(from_type text, to_type text, via bigint)
RETURNS float8 LANGUAGE sql IMMUTABLE
AS $$ SELECT CASE WHEN from_type = 'V352A' AND to_type = 'V352B' THEN 10.0 ELSE 0.0 END $$;
SELECT string_agg(node_id::text || ':' || distance::text, ' ' ORDER BY step) AS turn_path
FROM pdb_dijkstra_turn_cost(9352201, 9352203, 'public."v352 turn''cost; x"', 'outgoing');
-- a name that names no function of (text, text, bigint) is refused
SELECT count(*) FROM pdb_dijkstra_turn_cost(9352201, 9352203, 'public.v352_no_turn_cost', 'outgoing');
-- a CSV import's column names are quoted one by one
CREATE TEMP TABLE v352_csv ("it's; col" text, n int);
COPY (VALUES ('a', 1), ('b', 2)) TO '/tmp/plexaridb_v352_import.csv' WITH (FORMAT csv);
SELECT pdb_import_csv('/tmp/plexaridb_v352_import.csv', 'v352_csv', ',', false, '',
                      ARRAY['it''s; col', 'n'])->>'rows_imported' AS csv_rows;
SELECT * FROM v352_csv ORDER BY n;
-- Cleanup (scoped)
SET client_min_messages = warning;
DROP TABLE v352_src;
DROP TABLE v352_csv;
DROP FUNCTION public."v352 turn'cost; x"(text, text, bigint);
DELETE FROM pdb_edges WHERE edge_type IN ('V352A', 'V352B');
DELETE FROM pdb_nodes WHERE node_type IN ('V352H', 'V352T', 'V352W');
RESET client_min_messages;

-- ==============================================================================
-- LOAD reads a server file only for a role that may read server files
-- ==============================================================================
-- LOAD CSV and LOAD JSONL open a file on the database server, as COPY FROM
-- a file does, and need what it needs: the privileges of
-- pg_read_server_files (a superuser has them).  A role without them is
-- refused before any file is opened (a path that does not exist is refused
-- the same way), whatever allowed_operations says; with them, it loads.
-- In a confined session (a scope setting, or row security confining the
-- role) the statement is a tenant's text: LOAD of a server file is refused
-- whatever the role.  A bare SET ROLE confines nothing: the role loads with
-- its own grant (the identity switch restricts CALL set_config and the
-- admin commands, not LOAD).
COPY (SELECT l FROM (VALUES (1, 'a,b'), (2, '1,2')) v(o, l) ORDER BY o)
    TO '/tmp/plexaridb_v356.csv';
COPY (SELECT '{"a": 7}') TO '/tmp/plexaridb_v356.jsonl';
SET client_min_messages = warning;
DROP ROLE IF EXISTS v356_loader;
RESET client_min_messages;
CREATE ROLE v356_loader;
GRANT USAGE ON SCHEMA plexaridb TO v356_loader;
CREATE TABLE pg_temp.v356_loads (id int, what text, q text);
INSERT INTO pg_temp.v356_loads VALUES
    (1, 'LOAD CSV', $q$LOAD CSV WITH HEADERS FROM 'file:///tmp/plexaridb_v356.csv' AS r RETURN r.a AS a$q$),
    (2, 'LOAD CSV, no such file', $q$LOAD CSV FROM '/tmp/plexaridb_v356_none.csv' AS r RETURN r$q$),
    (3, 'LOAD CSV, a system file', $q$LOAD CSV FROM '/etc/passwd' AS r RETURN r$q$),
    (4, 'LOAD JSONL', $q$LOAD JSONL FROM 'file:///tmp/plexaridb_v356.jsonl' AS r RETURN r.a AS a$q$);
GRANT SELECT ON pg_temp.v356_loads TO v356_loader;
SET ROLE v356_loader;
SELECT id, what, pg_temp.v306_run(q, NULL) AS without_privilege
FROM pg_temp.v356_loads ORDER BY id;
RESET ROLE;
SET plexaridb.allowed_operations = 'read';
SET ROLE v356_loader;
SELECT id, what, pg_temp.v306_run(q, NULL) AS read_only
FROM pg_temp.v356_loads WHERE id IN (1, 4) ORDER BY id;
RESET ROLE;
RESET plexaridb.allowed_operations;
GRANT pg_read_server_files TO v356_loader;
SET ROLE v356_loader;
SELECT r->>'a' AS csv_a FROM pdb_cypher($q$LOAD CSV WITH HEADERS FROM 'file:///tmp/plexaridb_v356.csv' AS r RETURN r.a AS a$q$) r;
SELECT r->>'a' AS jsonl_a FROM pdb_cypher($q$LOAD JSONL FROM 'file:///tmp/plexaridb_v356.jsonl' AS r RETURN r.a AS a$q$) r;
SELECT left(pg_temp.v306_run($q$LOAD CSV FROM '/tmp/plexaridb_v356_none.csv' AS r RETURN r$q$, NULL), 5) AS missing_file_sqlstate;
-- A URL is not fetched: it names no file.
SELECT left(pg_temp.v306_run($q$LOAD CSV FROM 'http://127.0.0.1/plexaridb_v356.csv' AS r RETURN r$q$, NULL), 5) AS url_sqlstate;
RESET ROLE;
SET plexaridb.tenant_id = 'v356t';
SELECT pg_temp.v306_run(q, NULL) AS superuser_under_tenant
FROM pg_temp.v356_loads WHERE id = 1;
SET ROLE v356_loader;
SELECT pg_temp.v306_run(q, NULL) AS privileged_under_tenant
FROM pg_temp.v356_loads WHERE id = 4;
RESET ROLE;
RESET plexaridb.tenant_id;
SET plexaridb.allowed_labels = 'V356';
SELECT pg_temp.v306_run(q, NULL) AS superuser_under_labels
FROM pg_temp.v356_loads WHERE id = 3;
RESET plexaridb.allowed_labels;
REVOKE pg_read_server_files FROM v356_loader;
DROP TABLE pg_temp.v356_loads;
REVOKE USAGE ON SCHEMA plexaridb FROM v356_loader;
DROP ROLE v356_loader;

-- ==============================================================================
-- Values at the ends of their types
-- ==============================================================================
-- A statement may hold any integer, any map and any graph.  Each case below
-- gives a function or a plan a value at the end of its range; it answers as
-- the value's meaning says, or refuses with an error.

-- substring: a length past the end of the string means "to the end", for a
-- length of any size.  PostgreSQL's substr from the same (one-based) start is
-- the reference.
SELECT r->>'a' = substr('hello', 2) AS ascii_rest,
       r->>'b' = substr('héllo wörld', 3) AS multibyte_rest,
       r->>'c' = '' AS empty_from_the_end
FROM pdb_cypher($q$RETURN substring('hello', 1, 9223372036854775807) AS a,
                          substring('héllo wörld', 2, 9223372036854775806) AS b,
                          substring('hello', 5, 9223372036854775807) AS c$q$) r;

-- ORDER BY under a LIMIT far above the row count keeps every row, in order:
-- a count whose fourfold does not fit an int (536870912 and up), and a count
-- that does not fit an int itself.  The DISTINCT form takes another way
-- through the planner and answers the same.
SELECT l AS limit_rows, count(*) AS rows, string_agg(r->>'x', ' ') AS in_order
FROM (VALUES (536870912), (1073741824), (2147483647), (4294967297), (9223372036854775807)) AS v(l),
     LATERAL pdb_cypher(format('UNWIND [3, 1, 2, 5, 4] AS x RETURN x ORDER BY x DESC LIMIT %s', l)) r
GROUP BY l ORDER BY l;
SELECT l AS limit_rows, count(*) AS rows, string_agg(r->>'x', ' ') AS in_order
FROM (VALUES (536870912), (4294967297), (9223372036854775807)) AS v(l),
     LATERAL pdb_cypher(format('UNWIND [3, 1, 2, 3, 1, 2, 5, 4, 4, 5] AS x RETURN DISTINCT x ORDER BY x DESC LIMIT %s', l)) r
GROUP BY l ORDER BY l;
-- The same under an aggregate that is ordered by: every group, not as many
-- as the limit's low 32 bits say.
SELECT l AS limit_rows, count(*) AS groups, string_agg(r->>'x', ' ') AS in_order
FROM (VALUES (4294967297), (4294967298), (9223372036854775807)) AS v(l),
     LATERAL pdb_cypher(format('UNWIND [3, 1, 2, 3, 1, 3] AS x RETURN x, count(*) AS c ORDER BY c DESC LIMIT %s', l)) r
GROUP BY l ORDER BY l;
-- A SKIP past the end of an int skips every row, and one beside a LIMIT at
-- the end of its type keeps the rest.
SELECT count(*) AS rows_after_a_huge_skip
FROM pdb_cypher('UNWIND [3, 1, 2, 5, 4] AS x RETURN x ORDER BY x SKIP 4294967297') r;
SELECT string_agg(r->>'x', ' ') AS rows_after_skip_2
FROM pdb_cypher('UNWIND [3, 1, 2, 5, 4] AS x RETURN x ORDER BY x SKIP 2 LIMIT 9223372036854775807') r;

-- label() of a map that is no node: the first label when it is a string,
-- null when it is anything else.
SELECT pdb_cypher($q$RETURN label(apoc.convert.fromJson('{"_labels":[1]}')) AS number_first,
                           label(apoc.convert.fromJson('{"_labels":["A", 2]}')) AS string_first,
                           label({_labels: [true]}) AS boolean_first$q$) AS label_of_a_map;

-- A date difference between maps built by hand: a month outside 1 to 12 is
-- refused on either side; real dates answer as before (the openCypher TCK's
-- Temporal10 holds the values for real dates).
SELECT pdb_cypher($q$RETURN duration.between({year: 2020, month: -1000000000, day: 5}, {year: 2020, month: 1, day: 1}) AS d$q$);
SELECT pdb_cypher($q$RETURN duration.between({year: 2020, month: 1, day: 5}, {year: 2020, month: 2147483647, day: 1}) AS d$q$);
SELECT pdb_cypher($q$RETURN duration.between({year: 2020, month: 13, day: 1}, {year: 2020, month: 12, day: 20}) AS d$q$);
SELECT pdb_cypher($q$RETURN duration.between(date('2020-01-31'), date('2020-03-01')) AS d$q$) AS real_dates;

-- CALL of a function whose result is of type name: the value is the name.
SELECT pdb_cypher($q$CALL current_database() YIELD d RETURN d$q$)->>'d' = current_database() AS name_result_is_the_name;
SELECT pdb_cypher($q$CALL pg_get_userbyid(10) YIELD u RETURN u$q$)->>'u' = pg_get_userbyid(10)::text AS role_name_is_the_name;

-- The lint's answer for a statement that parses and does not analyze holds
-- the analyzer's message.  The message lives in memory the function frees
-- before it returns; a build that overwrites freed memory (the assertion
-- build) is the one that shows a message read after that.
SELECT l->>'valid' AS valid, l->>'error_count' AS errors,
       l->'errors'->0->>'message' AS message
FROM pdb_cypher_lint('MATCH (n) RETURN m') l;

-- The plan cache's statistics after plans were evicted: the function answers,
-- with the plans still cached.
SELECT pdb_cypher('RETURN 1 AS a') IS NOT NULL AS p1, pdb_cypher('RETURN 2 AS b, 3 AS c') IS NOT NULL AS p2,
       pdb_cypher('RETURN toUpper(''a'') AS u') IS NOT NULL AS p3;
SET plexaridb.cypher_plan_cache_max_mem_kb = 1;
SELECT pdb_cypher('RETURN 5 AS e, 6 AS f') IS NOT NULL AS p4;
SELECT count(*) >= 1 AS answers_after_eviction FROM pdb_cypher_template_stats();
RESET plexaridb.cypher_plan_cache_max_mem_kb;

-- The cases from here on read the graph store, built by the shared helper.
SET client_min_messages = warning;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Shapes an aggregate's store path met with a part missing: a last node
-- with no name, a hop of any type, and a hop of several types.  Each answers as the plain path does
-- (the same statement with the store paths off).
SELECT pdb_cypher($q$CREATE (a:P598 {name: 'a'})-[:KNOWS598]->(b:P598 {name: 'b', x: 2})-[:LIKES598]->(c:P598 {name: 'c', x: 0}),
                            (a)-[:KNOWS598]->(c), (c)-[:LIKES598]->(a), (b)-[:LIKES598]->(a)$q$) IS NOT NULL AS p598_created;
SELECT public.test_store_build() AS p598_built;
CREATE TEMP TABLE p598_q (id int, q text);
INSERT INTO p598_q VALUES
 (1, $q$MATCH (a:P598)-[:KNOWS598]->(b)-[:LIKES598]->() WITH DISTINCT a, b WITH a, CASE WHEN b.x > 1 THEN 1 ELSE 0 END AS v RETURN a.name AS a, sum(v) AS s$q$),
 (2, $q$MATCH (h:P598 {name: 'a'}) MATCH (h)-->(a) MATCH (a)-->(b) RETURN a.name AS name, count(DISTINCT b) AS n ORDER BY name$q$),
 (3, $q$MATCH (h:P598 {name: 'a'}) MATCH (h)-[:KNOWS598]->(a) MATCH (a)-->(b) RETURN a.name AS name, count(DISTINCT b) AS n ORDER BY name$q$),
 (4, $q$MATCH (h:P598 {name: 'a'}) MATCH (h)-[:KNOWS598|LIKES598]->(a) MATCH (a)-[:KNOWS598|LIKES598]->(b) RETURN a.name AS name, count(DISTINCT b) AS n ORDER BY name$q$),
 (5, $q$MATCH (h:P598 {name: 'b'}) MATCH (h)-[:LIKES598]->(a) MATCH (a)-[:KNOWS598|LIKES598]->(b) RETURN a.name AS name, count(DISTINCT b) AS n ORDER BY name$q$);
CREATE TEMP TABLE p598_default AS
SELECT q.id, string_agg(r::text, ' ' ORDER BY r::text) AS answer FROM p598_q q, LATERAL pdb_cypher(q.q) r GROUP BY q.id;
SET plexaridb.count_store_paths = off;
SET plexaridb.gai_hub_aggregate = off;
SELECT d.id, d.answer, d.answer IS NOT DISTINCT FROM p.answer AS same_as_plain_path
FROM p598_default d
JOIN (SELECT q.id, string_agg(r::text, ' ' ORDER BY r::text) AS answer
      FROM p598_q q, LATERAL pdb_cypher(q.q) r GROUP BY q.id) p USING (id)
ORDER BY d.id;
RESET plexaridb.count_store_paths;
RESET plexaridb.gai_hub_aggregate;
DROP TABLE p598_q, p598_default;

-- A pattern comprehension over more paths than a 64-bit count holds is
-- refused: eight hops of 256 parallel relationships each are 256^8 = 2^64
-- paths, and two of them are 256^2 = 65536.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 598100 + i, 'Hop598', ARRAY['Hop598'], jsonb_build_object('i', i) FROM generate_series(0, 8) i;
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT 598100 + h, 598101 + h, 'H598_' || (h + 1) FROM generate_series(0, 7) h, generate_series(1, 256);
SELECT public.test_store_build() AS hop598_built;
SELECT pdb_cypher($q$MATCH (a:Hop598 {i: 0}) RETURN size([(a)-[:H598_1]->()-[:H598_2]->() | 1]) AS two_hops$q$);
-- A relationship type named twice in a pattern is one type: the count of
-- paths and the rows of a variable-length match are those of the type named
-- once.
SELECT pdb_cypher($q$MATCH (a:Hop598 {i: 0}) RETURN size([(a)-[:H598_1|H598_1]->()-[:H598_2|:H598_2|H598_2]->() | 1]) AS two_hops_types_repeated$q$);
SELECT pdb_cypher($q$MATCH (a:Hop598 {i: 6})-[:H598_7|H598_8*1..2]->(b) RETURN count(*) AS paths$q$) AS named_once,
       pdb_cypher($q$MATCH (a:Hop598 {i: 6})-[:H598_7|H598_8|H598_7|H598_8*1..2]->(b) RETURN count(*) AS paths$q$) AS named_twice;
SELECT pdb_cypher($q$MATCH (a:Hop598 {i: 0}) RETURN size([(a)-[:H598_1]->()-[:H598_2]->()-[:H598_3]->()-[:H598_4]->()-[:H598_5]->()-[:H598_6]->()-[:H598_7]->()-[:H598_8]->() | 1]) AS eight_hops$q$);

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_cypher_hardening tests completed' as status;
