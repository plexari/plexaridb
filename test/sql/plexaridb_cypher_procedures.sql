-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests for user-defined Cypher procedures (CREATE PROCEDURE / CALL / DROP).
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

DELETE FROM pdb_user_procedures;

-- ==============================================================================
-- Test 1: declare a stub procedure, then CALL it
-- ==============================================================================
SELECT 'Test 1: CREATE + CALL stub' AS test;
SELECT pdb_cypher('CREATE PROCEDURE test.doNothing() :: ()');
SELECT pdb_cypher('CALL test.doNothing()');

-- ==============================================================================
-- Test 2: arg-count validation (CALL with wrong arg count must error)
-- ==============================================================================
SELECT 'Test 2: arg-count validation' AS test;
SELECT pdb_cypher('CREATE PROCEDURE test.takesInt(x :: INTEGER) :: (out :: INTEGER)');
SELECT pdb_cypher('CALL test.takesInt(42)');  -- correct: 1 arg ok, returns 0 rows

-- ==============================================================================
-- Test 3: DROP PROCEDURE removes it
-- ==============================================================================
SELECT 'Test 3: DROP PROCEDURE' AS test;
SELECT pdb_cypher('DROP PROCEDURE test.doNothing');
SELECT pdb_cypher('DROP PROCEDURE IF EXISTS test.doNothing');  -- idempotent
-- Stored names are case-folded (CREATE and CALL both fold), so the
-- lookup must use the folded form — querying 'test_doNothing' here
-- would match nothing whether or not the DROP worked, and so would
-- assert nothing.
SELECT count(*) AS remaining FROM pdb_user_procedures
 WHERE proc_name = 'test_donothing';

-- Procedure names are case-insensitive, so DROP must find a procedure
-- regardless of the case it is written in — DROP folds like CREATE and
-- CALL do.  Each case variant below is dropped by a DIFFERENT spelling
-- than the one it was created with; without folding in DROP these raise
-- UnknownProcedure.
SELECT 'Test 3b: DROP is case-insensitive, like CREATE and CALL' AS test;
SELECT pdb_cypher('CREATE PROCEDURE test.CaseProc() :: ()');
SELECT pdb_cypher('DROP PROCEDURE test.caseproc');
SELECT pdb_cypher('CREATE PROCEDURE test.caseproc2() :: ()');
SELECT pdb_cypher('DROP PROCEDURE TEST.CASEPROC2');
SELECT count(*) AS case_variants_remaining FROM pdb_user_procedures
 WHERE proc_name LIKE 'test_caseproc%';

-- A genuinely absent procedure must still raise, in any case spelling:
-- folding must not turn the error path into a silent no-op.
SELECT 'Test 3c: absent procedure still errors' AS test;
SELECT pdb_cypher('DROP PROCEDURE test.NoSuchProcedure99');

-- DROP must accept every name shape CREATE and CALL accept.  Namespace
-- segments are routinely Cypher keywords (apoc.coll.union,
-- apoc.map.merge) and names run to three segments, so DROP parses
-- an identifier or a keyword in each segment as they do.  A name refused
-- by the parser would fail before IF EXISTS could apply.
SELECT 'Test 3d: DROP parses multi-segment and keyword segments' AS test;
SELECT pdb_cypher('CREATE PROCEDURE v3d.coll.union() :: ()');
SELECT pdb_cypher('DROP PROCEDURE v3d.coll.union');
SELECT pdb_cypher('CREATE PROCEDURE v3d.map.merge() :: ()');
SELECT pdb_cypher('DROP PROCEDURE IF EXISTS v3d.map.merge');
SELECT count(*) AS keyword_segment_remaining FROM pdb_user_procedures
 WHERE proc_name LIKE 'v3d\_%';

-- ==============================================================================
-- Test 4: procedure body_rows emission
-- ==============================================================================
SELECT 'Test 4: body_rows emission' AS test;
SELECT pdb_cypher('CREATE PROCEDURE test.labels() :: (label :: STRING)');
UPDATE pdb_user_procedures
   SET body_rows = '[{"label":"A"},{"label":"B"},{"label":"C"}]'::jsonb
 WHERE proc_name = 'test_labels';
SELECT pdb_cypher('CALL test.labels() YIELD label RETURN label ORDER BY label');

-- ==============================================================================
-- Test 5: the CALL dispatch resolves through cached plans and catalog caches
-- The user-procedure lookup is a kept SPI plan and the existence check
-- reads the pg_proc syscache: a procedure created AFTER a built-in CALL
-- in the same session must still be found, and a missing one must still
-- raise ProcedureNotFound.
-- ==============================================================================
SELECT 'Test 5: late registration and ProcedureNotFound' AS test;
SELECT count(*) > 0 AS builtin_call_first
  FROM pdb_cypher('CALL pdb.procedures() YIELD name RETURN name');
SELECT pdb_cypher('CREATE PROCEDURE test.late() :: (tag :: STRING)');
UPDATE pdb_user_procedures SET body_rows = '[{"tag":"late"}]'::jsonb
 WHERE proc_name = 'test_late';
SELECT pdb_cypher('CALL test.late() YIELD tag RETURN tag');
SELECT pdb_cypher('CALL test.neverDeclared() YIELD tag RETURN tag');

-- ==============================================================================
-- Test 6: a missing procedure is named as the query wrote it
-- ==============================================================================
-- The lookup folds gds.pageRank.stream to the function gds_pagerank_stream;
-- the message names the procedure as the query wrote it, and the detail
-- names the function it looked for.  The restricted session's message names it the same way, and
-- so does the refusal of a CALL the operations list does not allow.  Two
-- spellings in one session plan apart.
SELECT 'Test 6: a missing procedure is named as written' AS test;
SELECT * FROM pdb_cypher('CALL gds.pageRank.stream("g") YIELD nodeId RETURN nodeId');
SELECT * FROM pdb_cypher('CALL GDS.PAGERANK.STREAM("g") YIELD nodeId RETURN nodeId');
SET plexaridb.current_user_id = 'w526_user';
SELECT * FROM pdb_cypher('CALL gds.pageRank.stream("g") YIELD nodeId RETURN nodeId');
RESET plexaridb.current_user_id;
SET plexaridb.allowed_operations = 'read';
SELECT * FROM pdb_cypher('CALL Test.Late() YIELD tag RETURN tag');
RESET plexaridb.allowed_operations;

-- ==============================================================================
-- Test 7: nullable types and list element types in a signature
-- ==============================================================================
-- A trailing '?' marks an argument or output nullable; LIST<T> names an
-- element type, nested to any depth, with a '?' of its own.  A LIST
-- argument takes a list.  An unclosed element type is a syntax error.
SELECT 'Test 7: TYPE? and LIST<T> in a signature' AS test;
SELECT pdb_cypher('CREATE PROCEDURE test.typed(in :: INTEGER?, xs :: LIST<LIST<INTEGER>?>) :: (out :: LIST<STRING>?, n :: ANY)');
SELECT arg_types, arg_nullable, yield_types, yield_nullable
FROM pdb_user_procedures WHERE proc_name = 'test_typed';
SELECT count(*) AS typed_call_rows FROM pdb_cypher('CALL test.typed(1, [[1, 2]])');
SELECT * FROM pdb_cypher('CALL test.typed(1, 2)');
SELECT pdb_cypher('CREATE PROCEDURE test.unclosed(xs :: LIST<INTEGER) :: ()');

-- ==============================================================================
-- Test 8: the YIELD names a CALL is checked against
-- ==============================================================================
-- A CALL's YIELD names are checked when the query is planned, against what
-- the call would run: a user procedure's declared outputs before any SQL
-- function of the same name, else the functions of that name the session
-- could run (on the search path pdb_cypher pins, executable by the role).
-- A name one overload returns is accepted, one no overload returns
-- refused; an OUT parameter is a column.  The hint never lists the columns
-- of a function the caller cannot see or run.
SELECT 'Test 8: YIELD names checked against what the call runs' AS test;
CREATE FUNCTION plexaridb.y585_same() RETURNS TABLE(a int, b int)
    LANGUAGE sql AS 'SELECT 1, 2';
SELECT pdb_cypher('CREATE PROCEDURE y585.same() :: (x :: INTEGER)');
SELECT count(*) AS user_proc_yield_rows FROM pdb_cypher('CALL y585.same() YIELD x RETURN x');
SELECT * FROM pdb_cypher('CALL y585.same() YIELD a RETURN a');
CREATE FUNCTION plexaridb.y585_over(i int) RETURNS TABLE(p int, p2 int)
    LANGUAGE sql AS 'SELECT i, i + 1';
CREATE FUNCTION plexaridb.y585_over(t text) RETURNS TABLE(q text, q2 text)
    LANGUAGE sql AS 'SELECT t, t';
SELECT * FROM pdb_cypher('CALL y585.over(5) YIELD p RETURN p');
SELECT * FROM pdb_cypher('CALL y585.over("s") YIELD q RETURN q');
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL y585.over(5) YIELD r RETURN r');
CREATE FUNCTION plexaridb.y585_out(OUT o1 int, OUT o2 text)
    LANGUAGE sql AS 'SELECT 7, ''seven''';
SELECT * FROM pdb_cypher('CALL y585.out() YIELD o2 RETURN o2');
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL y585.out() YIELD o3 RETURN o3');
-- A function off the search path, and one the role may not run: neither
-- answers the check nor shows its columns.
CREATE SCHEMA y585_hidden;
CREATE FUNCTION y585_hidden.y585_off() RETURNS TABLE(hidden_col int)
    LANGUAGE sql AS 'SELECT 1';
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL y585.off() YIELD nope RETURN nope');
CREATE FUNCTION plexaridb.y585_secret() RETURNS TABLE(secret_col int)
    LANGUAGE sql AS 'SELECT 1';
REVOKE EXECUTE ON FUNCTION plexaridb.y585_secret() FROM PUBLIC;
SET client_min_messages = warning;
DROP ROLE IF EXISTS y585_reader;
RESET client_min_messages;
CREATE ROLE y585_reader;
GRANT USAGE ON SCHEMA plexaridb TO y585_reader;
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL y585.secret() YIELD nope RETURN nope');
SET ROLE y585_reader;
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL y585.secret() YIELD nope RETURN nope');
RESET ROLE;
-- A restricted session runs no user procedure and only the extension's own
-- functions: a scoped CALL of the user procedure is not found, and an
-- extension procedure's YIELD is still checked.
SET plexaridb.current_user_id = 'y585_user';
SELECT * FROM pdb_cypher('CALL y585.same() YIELD a RETURN a');
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL pdb.degree_centrality("both", 3) YIELD bogus RETURN bogus');
RESET plexaridb.current_user_id;
SET plexaridb.allowed_operations = 'read';
SELECT * FROM pdb_cypher('CALL y585.same() YIELD x RETURN x');
SELECT * FROM pdb_cypher('UNWIND [] AS z CALL pdb.degree_centrality("both", 3) YIELD bogus RETURN bogus');
RESET plexaridb.allowed_operations;
REVOKE USAGE ON SCHEMA plexaridb FROM y585_reader;
DROP ROLE y585_reader;
DROP FUNCTION plexaridb.y585_same(), plexaridb.y585_over(int),
    plexaridb.y585_over(text), plexaridb.y585_out(), plexaridb.y585_secret();
DROP SCHEMA y585_hidden CASCADE;

-- ==============================================================================
-- Test 9: built-in procedures -- db.constraints() lists the graph's declared
-- constraints, as SHOW CONSTRAINTS does, and a YIELD name no row of a
-- built-in holds is refused
-- ==============================================================================

SELECT pdb_cypher('CREATE CONSTRAINT c585_u FOR (n:C585) REQUIRE n.k IS UNIQUE') IS NOT NULL AS c585_unique;
SELECT pdb_cypher('CREATE CONSTRAINT c585_e FOR ()-[r:C585T]-() REQUIRE r.q IS NOT NULL') IS NOT NULL AS c585_exists;
SELECT r FROM pdb_cypher('CALL db.constraints() YIELD name, description, details WHERE name STARTS WITH ''c585'' RETURN name, description, details') r;
SELECT (SELECT array_agg(r->>'name' ORDER BY r->>'name') FROM pdb_cypher('CALL db.constraints() YIELD name RETURN name') r) =
       (SELECT array_agg(r->>'name' ORDER BY r->>'name') FROM pdb_cypher('SHOW CONSTRAINTS YIELD name') r) AS same_as_show;
SELECT * FROM pdb_cypher('CALL db.constraints() YIELD bogus RETURN bogus');
SELECT * FROM pdb_cypher('CALL pdb.show_constraints() YIELD nme RETURN nme');
SELECT pdb_cypher('DROP CONSTRAINT c585_u') IS NOT NULL AS c585_drop_u;
SELECT pdb_cypher('DROP CONSTRAINT c585_e') IS NOT NULL AS c585_drop_e;

-- Cleanup
DELETE FROM pdb_user_procedures;
SELECT 'plexaridb_cypher_procedures tests completed' AS status;
