-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension (skip if already loaded by shared_preload_libraries)
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- pdb_cypher_lint() is defined by the utilities module, not by the
-- extension's own SQL; register the C function if the session lacks it
DO $$ BEGIN
    PERFORM 1 FROM pg_proc WHERE proname = 'pdb_cypher_lint';
    IF NOT FOUND THEN
        EXECUTE 'CREATE FUNCTION pdb_cypher_lint(query TEXT) RETURNS JSONB AS ''plexaridb'', ''pdb_cypher_lint'' LANGUAGE C STRICT';
    END IF;
END $$;

-- ==============================================================================
-- Cypher Linter / Static Type Checker
-- ==============================================================================
-- Tests pdb_cypher_lint() which validates and lints Cypher queries without
-- executing them. Returns JSONB with errors, warnings, variables, query_type.
-- ==============================================================================

-- ==============================================================================
-- Test 1: Valid simple read query — no errors, no warnings expected
-- ==============================================================================
SELECT 'Test 1: Valid read query with WHERE' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'error_count')::int AS errors,
       result->>'query_type' AS query_type
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) WHERE n.age > 30 RETURN n.name') AS result) t;

-- ==============================================================================
-- Test 2: Syntax error — missing RETURN
-- ==============================================================================
SELECT 'Test 2: Syntax error detection' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'error_count')::int AS errors,
       jsonb_array_length(result->'errors') AS error_details
FROM (SELECT pdb_cypher_lint('MATCH (n:Person WHERE n.age') AS result) t;

-- ==============================================================================
-- Test 3: Semantic error — undefined variable
-- ==============================================================================
SELECT 'Test 3: Undefined variable detection' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'error_count')::int AS errors
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) RETURN m.name') AS result) t;

-- ==============================================================================
-- Test 4: W001 — Unbounded variable-length path
-- ==============================================================================
SELECT 'Test 4: W001 unbounded var-length path' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'warning_count')::int AS warnings,
       result->'warnings'->0->>'rule' AS first_rule
FROM (SELECT pdb_cypher_lint('MATCH (a)-[*]->(b) WHERE a.name = ''Alice'' RETURN b') AS result) t;

-- ==============================================================================
-- Test 5: W002 — Cartesian product (disconnected patterns)
-- ==============================================================================
SELECT 'Test 5: W002 cartesian product' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'warning_count')::int AS warnings,
       EXISTS (
           SELECT 1 FROM jsonb_array_elements(result->'warnings') w
           WHERE w->>'rule' = 'W002'
       ) AS has_w002
FROM (SELECT pdb_cypher_lint('MATCH (a:Person), (b:Movie) WHERE a.name = ''Alice'' RETURN a, b') AS result) t;  -- label-absent: linted, never run

-- ==============================================================================
-- Test 6: W003 — MATCH without WHERE (full scan)
-- ==============================================================================
SELECT 'Test 6: W003 full scan warning' AS test;
SELECT (result->>'valid')::boolean AS valid,
       EXISTS (
           SELECT 1 FROM jsonb_array_elements(result->'warnings') w
           WHERE w->>'rule' = 'W003'
       ) AS has_w003
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) RETURN n') AS result) t;

-- ==============================================================================
-- Test 7: W004 — DELETE without DETACH
-- ==============================================================================
SELECT 'Test 7: W004 delete without detach' AS test;
SELECT (result->>'valid')::boolean AS valid,
       result->>'query_type' AS query_type,
       EXISTS (
           SELECT 1 FROM jsonb_array_elements(result->'warnings') w
           WHERE w->>'rule' = 'W004'
       ) AS has_w004
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) WHERE n.name = ''Alice'' DELETE n') AS result) t;

-- ==============================================================================
-- Test 8: W005 — RETURN * warning
-- ==============================================================================
SELECT 'Test 8: W005 RETURN * warning' AS test;
SELECT (result->>'valid')::boolean AS valid,
       EXISTS (
           SELECT 1 FROM jsonb_array_elements(result->'warnings') w
           WHERE w->>'rule' = 'W005'
       ) AS has_w005
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) WHERE n.age > 18 RETURN *') AS result) t;

-- ==============================================================================
-- Test 9: Write query type detection
-- ==============================================================================
SELECT 'Test 9: Write query type' AS test;
SELECT result->>'query_type' AS query_type
FROM (SELECT pdb_cypher_lint('CREATE (n:Person {name: ''Bob''})') AS result) t;

-- ==============================================================================
-- Test 10: Schema query type detection
-- ==============================================================================
SELECT 'Test 10: Schema query type' AS test;
SELECT result->>'query_type' AS query_type
FROM (SELECT pdb_cypher_lint('CREATE CONSTRAINT ON (n:Person) ASSERT n.email IS UNIQUE') AS result) t;

-- ==============================================================================
-- Test 11: Variable binding output
-- ==============================================================================
SELECT 'Test 11: Variable binding' AS test;
SELECT jsonb_array_length(result->'variables') AS var_count,
       result->'variables'->0->>'name' AS first_var,
       result->'variables'->0->>'kind' AS first_kind
FROM (SELECT pdb_cypher_lint('MATCH (n:Person)-[r:KNOWS]->(m:Person) WHERE n.age > 25 RETURN n, r, m') AS result) t;

-- ==============================================================================
-- Test 12: Clean query — no warnings
-- ==============================================================================
SELECT 'Test 12: Clean query no warnings' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'warning_count')::int AS warnings,
       (result->>'error_count')::int AS errors,
       result->>'query_type' AS query_type
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) WHERE n.age > 30 RETURN n.name LIMIT 10') AS result) t;

-- ==============================================================================
-- Test 13: DETACH DELETE — no W004 warning
-- ==============================================================================
SELECT 'Test 13: DETACH DELETE no warning' AS test;
SELECT EXISTS (
    SELECT 1 FROM jsonb_array_elements(result->'warnings') w
    WHERE w->>'rule' = 'W004'
) AS has_w004
FROM (SELECT pdb_cypher_lint('MATCH (n:Person) WHERE n.name = ''Alice'' DETACH DELETE n') AS result) t;

-- ==============================================================================
-- Test 14: Multiple warnings in one query
-- ==============================================================================
SELECT 'Test 14: Multiple warnings' AS test;
SELECT (result->>'warning_count')::int >= 2 AS has_multiple_warnings
FROM (SELECT pdb_cypher_lint('MATCH (a)-[*]->(b), (c:Movie) RETURN *') AS result) t;  -- label-absent: linted, never run

-- ==============================================================================
-- Test 15: Empty query
-- ==============================================================================
SELECT 'Test 15: Empty query' AS test;
SELECT (result->>'valid')::boolean AS valid,
       (result->>'error_count')::int AS errors
FROM (SELECT pdb_cypher_lint('') AS result) t;

-- query_type classification
SELECT 'Test 16: query_type for CREATE' AS test;
SELECT pdb_cypher_lint('CREATE (n:Person {name: ''Bob''})')::jsonb->>'query_type' AS qtype;

-- query_type for constraint DDL
SELECT 'Test 17: query_type for constraint' AS test;
SELECT pdb_cypher_lint('CREATE CONSTRAINT ON (n:Person) ASSERT n.email IS UNIQUE')::jsonb->>'query_type' AS qtype;

-- variable count
SELECT 'Test 18: variables array populated' AS test;
SELECT jsonb_array_length(pdb_cypher_lint('MATCH (n:Person)-[r:KNOWS]->(m) WHERE n.age > 0 RETURN n, m')::jsonb->'variables') >= 2 AS has_vars;

-- DELETE detection
SELECT 'Test 19: DETACH DELETE lint' AS test;
SELECT (pdb_cypher_lint('MATCH (n:Person) WHERE n.name = ''x'' DETACH DELETE n'))::jsonb->>'valid' AS valid;
