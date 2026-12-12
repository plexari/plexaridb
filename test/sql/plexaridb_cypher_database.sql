-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests the Cypher administration commands CREATE DATABASE, DROP DATABASE and
-- SHOW DATABASES.  A Cypher database is a named graph: the commands create,
-- drop and list the graphs that pdb_create_graph and pdb_drop_graph manage.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- SHOW DATABASES lists the named graphs
-- ==============================================================================

-- The result has a databases list, with at least one entry.
SELECT (pdb_cypher('SHOW DATABASES'))::jsonb ? 'databases' AS has_databases_key;

SELECT jsonb_array_length((pdb_cypher('SHOW DATABASES'))::jsonb->'databases') >= 1 AS has_default;

-- The graph named default is in the list.
SELECT (pdb_cypher('SHOW DATABASES'))::jsonb->'databases' @> '[{"name": "default"}]'::jsonb AS has_default_db;

-- ==============================================================================
-- CREATE DATABASE
-- ==============================================================================

-- Create a new graph namespace
SELECT (pdb_cypher('CREATE DATABASE db1753test'))::jsonb->>'database_created' AS created;

-- Verify it appears in SHOW DATABASES
SELECT (pdb_cypher('SHOW DATABASES'))::jsonb->'databases' @> '[{"name": "db1753test"}]'::jsonb AS db_visible;

-- ==============================================================================
-- DROP DATABASE
-- ==============================================================================

-- Drop the test database
SELECT (pdb_cypher('DROP DATABASE db1753test'))::jsonb->>'database_dropped' AS dropped;

-- Verify it's gone
SELECT NOT (x.dbs @> '[{"name": "db1753test"}]'::jsonb) AS db_gone
FROM (SELECT (pdb_cypher('SHOW DATABASES'))::jsonb->'databases' AS dbs) x;

-- ==============================================================================
-- DROP DATABASE IF EXISTS
-- ==============================================================================

-- Dropping a graph that does not exist, with IF EXISTS, raises no error.
SELECT (pdb_cypher('DROP DATABASE IF EXISTS db1753nonexistent'))::jsonb->>'database_dropped' AS safe_drop;

-- ==============================================================================
-- CREATE DATABASE name IF NOT EXISTS (Neo4j 5): the first call creates, the
-- second reports the graph that is there; without the clause a second CREATE
-- still fails, in the same session (the plan cache keys on the clause)
-- ==============================================================================

SELECT r::jsonb->>'database_created' AS created
  FROM pdb_cypher('CREATE DATABASE v521db IF NOT EXISTS') r;
SELECT r::jsonb->>'database_created' AS created_again,
       (r::jsonb->>'graph_id')::int = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v521db') AS same_graph
  FROM pdb_cypher('CREATE DATABASE v521db IF NOT EXISTS') r;
SELECT count(*) FROM pdb_cypher('CREATE DATABASE v521db');
SELECT count(*) AS v521db_rows FROM pdb_graphs WHERE graph_name = 'v521db';
-- IF NOT without EXISTS is a syntax error, not a create
SELECT count(*) FROM pdb_cypher('CREATE DATABASE v521x IF NOT');
SELECT count(*) AS v521x_rows FROM pdb_graphs WHERE graph_name = 'v521x';
SELECT r::jsonb->>'database_dropped' AS dropped
  FROM pdb_cypher('DROP DATABASE v521db IF EXISTS') r;

-- ==============================================================================
-- SHOW DATABASE, the singular form, returns the same list
-- ==============================================================================

SELECT (pdb_cypher('SHOW DATABASE'))::jsonb ? 'databases' AS singular_works;

-- ==============================================================================
-- An administration or schema command is the whole statement
-- ==============================================================================
-- Alone, each command is accepted (it may still fail when it runs, as
-- CREATE INDEX on nodes does in store mode).  With a clause after it, a
-- clause before it, in a UNION or inside a subquery, it is refused at
-- parse time, as Neo4j refuses it, so no part of the statement runs: a
-- refused CREATE DATABASE ... RETURN 1 creates no graph, and a refused
-- MATCH ... DROP INDEX drops nothing.  A USE alone before a command is
-- accepted, as in Neo4j 5, and names the graph the command runs in; the
-- database commands refuse a USE, since none of them runs inside a graph.  The
-- `parser` column says "accepted", "refused: " with the error message up
-- to its position, or "parse error" for any other parse error.
CREATE FUNCTION v314_parse(q text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM count(*) FROM pdb_cypher(q);
    RETURN 'accepted';
EXCEPTION WHEN others THEN
    IF SQLERRM LIKE '%is a statement on its own%'
       OR SQLERRM LIKE '%must be the whole statement%'
       OR SQLERRM LIKE '%the USE clause does not apply%' THEN
        RETURN 'refused: '
            || split_part(replace(SQLERRM, 'Cypher parse error: ', ''),
                          ' at line', 1);
    END IF;
    IF SQLERRM LIKE 'Cypher parse error:%' THEN
        RETURN 'parse error';
    END IF;
    RETURN 'accepted';
END
$$;

SET client_min_messages TO error;
SELECT ord, q, v314_parse(q) AS parser
FROM (VALUES
    -- alone
    (1,  $q$SHOW INDEXES$q$),
    (2,  $q$SHOW INDEXES YIELD name$q$),
    (3,  $q$SHOW CONSTRAINTS$q$),
    (4,  $q$SHOW FUNCTIONS$q$),
    (5,  $q$SHOW PROCEDURES$q$),
    (6,  $q$SHOW SETTINGS$q$),
    (7,  $q$SHOW DATABASES;$q$),
    (8,  $q$SHOW TRANSACTIONS$q$),
    (9,  $q$TERMINATE TRANSACTIONS 999996$q$),
    (10, $q$ANALYZE GRAPH$q$),
    (11, $q$CREATE DATABASE v314a$q$),
    (12, $q$DROP DATABASE IF EXISTS v314none$q$),
    (13, $q$CREATE CONSTRAINT v314c FOR (n:V314C) REQUIRE n.p IS NOT NULL$q$),
    (14, $q$DROP CONSTRAINT IF EXISTS v314none$q$),
    (15, $q$CREATE INDEX FOR (n:V314I) ON (n.p)$q$),
    (16, $q$DROP INDEX v314none IF EXISTS$q$),
    (17, $q$CREATE PROCEDURE v314.p() :: ()$q$),
    (18, $q$DROP PROCEDURE v314.none$q$),
    -- IF EXISTS after the name, where Neo4j 5 puts it
    (19, $q$DROP DATABASE v314none IF EXISTS$q$),
    (20, $q$DROP CONSTRAINT v314none IF EXISTS$q$),
    -- a clause after it: refused
    (21, $q$CREATE DATABASE v314b RETURN 1 AS x$q$),
    (22, $q$CREATE CONSTRAINT v314d FOR (n:V314C) REQUIRE n.q IS NOT NULL RETURN 1 AS x$q$),
    (23, $q$CREATE PROCEDURE v314.q() :: () RETURN 1 AS x$q$),
    (24, $q$DROP INDEX v314none IF EXISTS RETURN 1 AS x$q$),
    (25, $q$SHOW INDEXES RETURN 1 AS x$q$),
    -- SHOW ... YIELD ... RETURN is one statement, as in Neo4j 5: accepted
    (26, $q$SHOW INDEXES YIELD name RETURN name$q$),
    -- and SHOW ... WHERE, of every SHOW kind: accepted
    (27, $q$SHOW DATABASES WHERE name = 'default'$q$),
    -- more clauses after a command: refused
    (28, $q$ANALYZE GRAPH RETURN 1 AS x$q$),
    (29, $q$TERMINATE TRANSACTIONS 999996 RETURN 1 AS x$q$),
    (30, $q$CREATE INDEX FOR (n:V314I) ON (n.p) CREATE INDEX FOR (n:V314J) ON (n.p)$q$),
    -- a clause before it: refused; a USE alone before it: accepted, except
    -- before a database command
    (31, $q$MATCH (n) CREATE DATABASE v314e$q$),
    (32, $q$UNWIND [1] AS i CREATE DATABASE v314f$q$),
    (33, $q$MATCH (n) DROP INDEX v314none IF EXISTS$q$),
    (34, $q$MATCH (n) SHOW INDEXES$q$),
    (35, $q$USE default SHOW INDEXES$q$),
    (36, $q$USE default CREATE DATABASE v314g$q$),
    (37, $q$USE default SHOW DATABASES$q$),
    (38, $q$USE default SHOW CONSTRAINTS YIELD name$q$),
    (39, $q$USE default TERMINATE TRANSACTIONS 999996$q$),
    (40, $q$USE default MATCH (n) DROP INDEX v314none IF EXISTS$q$),
    -- in a UNION: refused
    (41, $q$RETURN 1 AS x UNION SHOW INDEXES$q$),
    (42, $q$RETURN 1 AS x UNION CREATE DATABASE v314h$q$),
    (43, $q$SHOW INDEXES UNION RETURN 1 AS x$q$),
    -- inside a subquery: refused
    (51, $q$CALL { CREATE DATABASE v314i } RETURN 1 AS x$q$),
    (52, $q$FOREACH (i IN [1] | CREATE DATABASE v314j)$q$),
    (53, $q$MATCH (n) WHERE EXISTS { MATCH (m) WITH m SHOW INDEXES } RETURN n$q$),
    (54, $q$RETURN COLLECT { DROP INDEX v314none IF EXISTS } AS c$q$)
    ) AS t(ord, q)
ORDER BY ord;
RESET client_min_messages;

-- What the accepted commands made exists; nothing a refused one named does.
SELECT x.dbs @> '[{"name": "v314a"}]'::jsonb AS v314a_created,
       (SELECT count(*) FROM jsonb_array_elements(x.dbs) d
         WHERE d->>'name' IN ('v314b', 'v314e', 'v314f', 'v314g',
                              'v314h', 'v314i', 'v314j')) AS refused_created
FROM (SELECT (pdb_cypher('SHOW DATABASES'))::jsonb->'databases' AS dbs) x;
SELECT c @> '[{"constraint_name": "v314c"}]'::jsonb AS v314c_created,
       NOT c @> '[{"constraint_name": "v314d"}]'::jsonb AS v314d_absent
FROM (SELECT (r::jsonb)->'constraints' AS c
        FROM pdb_cypher('SHOW CONSTRAINTS') r) s;
CREATE FUNCTION v314_runs(q text) RETURNS boolean
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM count(*) FROM pdb_cypher(q);
    RETURN true;
EXCEPTION WHEN others THEN
    RETURN false;
END
$$;
SELECT v314_runs('CALL v314.p()') AS v314p_created,
       NOT v314_runs('CALL v314.q()') AS v314q_absent;

SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('DROP PROCEDURE v314.p');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT v314c');
SELECT count(*) FROM pdb_cypher('DROP DATABASE v314a');
RESET client_min_messages;
DROP FUNCTION v314_runs(text);
DROP FUNCTION v314_parse(text);

-- ==============================================================================
-- A USE before a schema command names the graph it acts on
-- ==============================================================================
-- Constraints are a graph's own: one created under USE is the named
-- graph's, read and dropped there, and the default graph's SHOW does not
-- list it.  USE of a graph that does not exist refuses the command.
SET client_min_messages TO warning;
SELECT count(*) FROM pdb_cypher('CREATE DATABASE v316g');
SELECT count(*) FROM pdb_cypher('USE v316g CREATE CONSTRAINT v316c FOR (n:V316N) REQUIRE n.p IS NOT NULL');
SELECT (r::jsonb)->'constraints' @> '[{"constraint_name": "v316c"}]' AS in_v316g
  FROM pdb_cypher('USE v316g SHOW CONSTRAINTS') r;
SELECT (r::jsonb)->'constraints' @> '[{"constraint_name": "v316c"}]' AS in_default
  FROM pdb_cypher('SHOW CONSTRAINTS') r;
SELECT r::jsonb AS yielded
  FROM pdb_cypher('USE v316g SHOW CONSTRAINTS YIELD name, type WHERE name = ''v316c''') r;
SELECT r::jsonb AS dropped FROM pdb_cypher('USE v316g DROP CONSTRAINT v316c IF EXISTS') r;
SELECT r::jsonb AS dropped_again FROM pdb_cypher('USE v316g DROP CONSTRAINT v316c IF EXISTS') r;
SELECT count(*) FROM pdb_cypher('USE v316none SHOW CONSTRAINTS');
SELECT count(*) FROM pdb_cypher('DROP DATABASE v316g IF EXISTS');
SELECT count(*) AS v316g_left FROM pdb_graphs WHERE graph_name = 'v316g';
RESET client_min_messages;

-- ==============================================================================
-- Every database command returns the rows its executor builds
-- ==============================================================================
-- One row per command, named by its plan node (scripts/check-command-results.sh
-- holds every command to a row here): the rows the statement returns and
-- the keys of the first (or its JSON type, when it is not an object).  A command whose executor builds a status row
-- returns it; one that builds none returns none.
CREATE FUNCTION w633_rows(q text, OUT n bigint, OUT keys text)
LANGUAGE plpgsql AS $$
BEGIN
    SELECT count(*), min(k) INTO n, keys
      FROM (SELECT CASE jsonb_typeof(r::jsonb)
                   WHEN 'object' THEN (SELECT string_agg(key, ',' ORDER BY key)
                                         FROM jsonb_object_keys(r::jsonb) key)
                   ELSE jsonb_typeof(r::jsonb) END AS k
              FROM pdb_cypher(q) r) s;
END
$$;
SET client_min_messages TO warning;
SELECT plan_node, r.n AS rows, r.keys
FROM (VALUES
    (1,  'CreateDatabase',        $q$CREATE DATABASE w633g$q$),
    (2,  'ShowDatabases',         $q$SHOW DATABASES$q$),
    (3,  'CreateConstraint',      $q$CREATE CONSTRAINT w633c FOR (n:W633N) REQUIRE n.p IS NOT NULL$q$),
    (4,  'ShowConstraints',       $q$SHOW CONSTRAINTS$q$),
    (5,  'DropConstraint',        $q$DROP CONSTRAINT w633c$q$),
    (6,  'CreateIndex',           $q$CREATE INDEX w633i FOR (n:W633N) ON (n.p)$q$),
    (7,  'ShowIndexes',           $q$SHOW INDEXES$q$),
    (8,  'DropIndex',             $q$DROP INDEX w633i IF EXISTS$q$),
    (9,  'CreateProcedure',       $q$CREATE PROCEDURE w633.p() :: ()$q$),
    (10, 'ShowProcedures',        $q$SHOW PROCEDURES$q$),
    (11, 'DropProcedure',         $q$DROP PROCEDURE w633.p$q$),
    (12, 'ShowFunctions',         $q$SHOW FUNCTIONS$q$),
    (13, 'ShowSettings',          $q$SHOW SETTINGS$q$),
    (14, 'ShowTransactions',      $q$SHOW TRANSACTIONS$q$),
    (15, 'TerminateTransactions', $q$TERMINATE TRANSACTIONS 999996$q$),
    (16, 'AnalyzeGraph',          $q$ANALYZE GRAPH$q$),
    (17, 'Call',                  $q$CALL db.ping()$q$),
    (18, 'DropDatabase',          $q$DROP DATABASE w633g$q$)
    ) AS t(ord, plan_node, q),
    LATERAL w633_rows(q) r
ORDER BY ord;
RESET client_min_messages;
DROP FUNCTION w633_rows(text);
