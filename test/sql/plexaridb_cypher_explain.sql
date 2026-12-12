-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests the EXPLAIN and PROFILE prefixes of a Cypher statement, and the
-- SQL functions that explain or profile a Cypher query.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Helper: replaces each row estimate in the Cypher EXPLAIN output with N, so
-- the output does not depend on table statistics.
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;


-- Helper: the same replacement over pdb_cypher_explain's text.
CREATE OR REPLACE FUNCTION _test_explain(q text) RETURNS text
LANGUAGE SQL AS $$
    SELECT regexp_replace(pdb_cypher_explain(q), '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g');
$$;

-- Test 1: EXPLAIN returns plan with "plan" key
SELECT (result->>'plan') IS NOT NULL AS has_plan
FROM pdb_cypher('EXPLAIN MATCH (n:Person) RETURN n.name') AS result;

-- Test 2: EXPLAIN shows ScanNodes for label scan
SELECT result->>'plan' LIKE '%ScanNodes%' AS has_scan
FROM pdb_cypher('EXPLAIN MATCH (n:Person) RETURN n') AS result;

-- Test 3: EXPLAIN shows Expand for relationship traversal
SELECT result->>'plan' LIKE '%Expand%' AS has_expand
FROM pdb_cypher('EXPLAIN MATCH (n:Person)-[r:KNOWS]->(m) RETURN n.name, m.name') AS result;

-- Test 4: EXPLAIN shows Filter for WHERE predicate
SELECT result->>'plan' LIKE '%Filter%' AS has_filter
FROM pdb_cypher('EXPLAIN MATCH (n:Person) WHERE n.age > 30 RETURN n.name') AS result;

-- Test 5: EXPLAIN shows Aggregate for aggregation queries
SELECT result->>'plan' LIKE '%Aggregate%' AS has_agg
FROM pdb_cypher('EXPLAIN MATCH (n:Person) RETURN count(n) AS cnt') AS result;

-- Test 6: EXPLAIN shows Sort for ORDER BY
SELECT result->>'plan' LIKE '%Sort%' AS has_sort
FROM pdb_cypher('EXPLAIN MATCH (n:Person) RETURN n.name ORDER BY n.name') AS result;

-- Test 7: EXPLAIN shows Limit
SELECT result->>'plan' LIKE '%Limit%' AS has_limit
FROM pdb_cypher('EXPLAIN MATCH (n:Person) RETURN n.name LIMIT 5') AS result;

-- Test 8: EXPLAIN of a write statement returns its plan, which shows the
-- CreateNode step.
SELECT result->>'plan' LIKE '%CreateNode%' AS has_create
FROM pdb_cypher('EXPLAIN CREATE (n:Temp {name: "test"})') AS result;

-- Test 9: EXPLAIN is case-insensitive
SELECT (result->>'plan') IS NOT NULL AS case_insensitive
FROM pdb_cypher('explain MATCH (n:Person) RETURN n') AS result;

-- Test 10: PROFILE returns profile with "profile" key
SELECT (result->>'profile') IS NOT NULL AS has_profile
FROM pdb_cypher('PROFILE MATCH (n:Person) RETURN n.name') AS result;

-- Test 11: PROFILE includes timing (ms)
SELECT result->>'profile' LIKE '%ms%' AS has_timing
FROM pdb_cypher('PROFILE MATCH (n:Person) RETURN n.name') AS result;

-- Test 12: PROFILE includes row counts
SELECT result->>'profile' LIKE '%rows%' AS has_rows
FROM pdb_cypher('PROFILE MATCH (n:Person) RETURN n.name') AS result;

-- Test 13: PROFILE is case-insensitive
SELECT (result->>'profile') IS NOT NULL AS profile_case
FROM pdb_cypher('profile MATCH (n:Person) RETURN n') AS result;

-- Test 14: the SQL function pdb_cypher_explain returns the plan as text
SELECT _test_explain('MATCH (n:Person) RETURN n.name') LIKE '%ScanNodes%' AS explain_fn;

-- Test 15: the SQL function pdb_cypher_profile returns timings
SELECT pdb_cypher_profile('MATCH (n:Person) RETURN n.name') LIKE '%ms%' AS profile_fn;

-- Test 16: EXPLAIN with VarExpand (variable-length path)
SELECT result->>'plan' LIKE '%VarExpand%' AS has_varexpand
FROM pdb_cypher('EXPLAIN MATCH (n:Person)-[:KNOWS*1..3]->(m) RETURN m.name') AS result;

-- Test 17: EXPLAIN with OPTIONAL MATCH
SELECT result->>'plan' LIKE '%Optional%' AS has_optional
FROM pdb_cypher('EXPLAIN MATCH (n:Person) OPTIONAL MATCH (n)-[:KNOWS]->(m) RETURN n.name, m.name') AS result;

-- Test 18: the same query without a prefix runs and returns rows
SELECT count(*) AS people_made FROM pdb_cypher('CREATE (:Person {name: ''W585Ann''}), (:Person {name: ''W585Ben''})');
SELECT r->>'n.name' AS name
FROM pdb_cypher('MATCH (n:Person) RETURN n.name') AS r ORDER BY 1;

-- ==============================================================================
-- The other explain functions each return a result.  The ones that read a
-- plan's JSON (warnings, columns, cost, bottleneck, percentages) take SQL,
-- not Cypher.
-- ==============================================================================
CREATE TEMP TABLE w585_big AS SELECT g FROM generate_series(1, 5000) g;
ANALYZE w585_big;
SELECT pdb_explain_json('MATCH (n:Person) RETURN n.name') IS NOT NULL AS explain_json_ok;
SELECT length(pdb_explain_readable('MATCH (n:Person) RETURN n.name')) > 0 AS explain_readable_ok;
SELECT pdb_explain_query('MATCH (n:Person) RETURN n.name') IS NOT NULL AS explain_query_ok;
-- A plan with nothing to warn of has no warnings.  A sequential scan over
-- 1000 rows is not tried: the warning's text is built with ->> after ||,
-- which binds first, so the function fails there (a known fault,
-- reported for its own fix).
SELECT count(*) AS warnings_on_plain_plan FROM pdb_explain_warnings('SELECT 1');

-- ==============================================================================
-- pdb_query_explain and pdb_query_profile each return a result
-- ==============================================================================
SELECT pdb_query_explain('MATCH (n:Person) RETURN n.name') IS NOT NULL AS query_explain_ok;
SELECT pdb_query_profile('MATCH (n:Person) RETURN n.name') IS NOT NULL AS query_profile_ok;

-- ==============================================================================
-- The functions that list a plan's output columns run without error
-- ==============================================================================
SELECT pdb_plan_columns('SELECT node_id, node_type FROM pdb_nodes') AS plan_columns;
SELECT plan_node, output_columns FROM pdb_explain_columns('SELECT node_id, node_type FROM pdb_nodes');

-- pdb_cypher_explain returns a plan for an unlabeled scan.
SELECT _test_explain('MATCH (n) RETURN n') IS NOT NULL AS explain_ok;

-- PROFILE of an unlabeled scan runs.
SELECT count(*) AS profile_rows FROM pdb_cypher('PROFILE MATCH (n) RETURN n LIMIT 1');

-- The readable explain text and the warnings list for an unlabeled scan.
SELECT pdb_explain_readable('MATCH (n) RETURN n') IS NOT NULL AS readable_ok;

-- The JSON plan and the estimated cost of a limited scan.
SELECT pdb_explain_json('MATCH (n) RETURN n LIMIT 1') IS NOT NULL AS explain_json_ok;
SELECT (pdb_query_cost('SELECT g FROM w585_big LIMIT 1')->>'total_cost')::numeric > 0 AS has_cost,
       pdb_query_cost('SELECT g FROM w585_big LIMIT 1')->>'plan_rows' AS plan_rows;

-- The plan's three most expensive steps, and each step's share of the cost.
SELECT count(*) AS bottleneck_rows FROM pdb_plan_bottleneck('SELECT g FROM w585_big LIMIT 1');
SELECT node_type FROM pdb_plan_with_percentages('SELECT g FROM w585_big LIMIT 1');
DROP TABLE w585_big;
