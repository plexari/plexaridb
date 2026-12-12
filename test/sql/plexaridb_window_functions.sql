-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Window functions (row_number, rank, dense_rank)

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;

SELECT pdb_create_node(1, 'WF', '{"name": "Alice", "score": 90}'::jsonb);
SELECT pdb_create_node(2, 'WF', '{"name": "Bob", "score": 80}'::jsonb);
SELECT pdb_create_node(3, 'WF', '{"name": "Charlie", "score": 90}'::jsonb);
SELECT pdb_create_node(4, 'WF', '{"name": "Diana", "score": 70}'::jsonb);
SELECT pdb_create_node(5, 'WF', '{"name": "Eve", "score": 80}'::jsonb);

-- row_number: sequential 1..N
SELECT * FROM pdb_cypher('MATCH (p:WF) RETURN p.name AS name, row_number() AS rn ORDER BY p.name', NULL);

-- The fixture holds TWO tie groups (Alice/Charlie at 90, Bob/Eve at 80),
-- so `ORDER BY p.score DESC` alone leaves the order WITHIN each group
-- undefined: rewriting a tied row (any UPDATE, or reuse of freed heap
-- space) moves it in the heap and swaps the pair.
--
-- The obvious remedy -- adding `, p.name` to the Cypher ORDER BY -- is
-- WRONG here.  Bare rank()/dense_rank() take no OVER clause, so they
-- derive their window from the statement's ORDER BY; adding a tiebreaker
-- changes the WINDOW, and the ranks legitimately become 1,2,3,4,5 with
-- no ties left at all.  The assertions below are precisely about tie
-- handling ("ties get same rank"), so that fix would leave them green,
-- stable, and vacuous.
--
-- Instead the Cypher ORDER BY is left alone (preserving the tie groups
-- under test) and the ROW ORDER of the output is made deterministic in
-- SQL, outside the query.  Sorting on the rank first keeps the reported
-- shape -- ties adjacent, gaps visible -- while `name` settles the order
-- inside each tie group.
--
-- rank: ties get same rank, gaps after
SELECT x AS pdb_cypher FROM (
  SELECT pdb_cypher('MATCH (p:WF) RETURN p.name AS name, p.score AS score, rank() AS r ORDER BY p.score DESC', NULL) AS x
) s ORDER BY (x->>'r')::int, x->>'name';

-- dense_rank: ties get same rank, no gaps
SELECT x AS pdb_cypher FROM (
  SELECT pdb_cypher('MATCH (p:WF) RETURN p.name AS name, p.score AS score, dense_rank() AS dr ORDER BY p.score DESC', NULL) AS x
) s ORDER BY (x->>'dr')::int, x->>'name';

-- All three together.  row_number() is positional, so it is NOT stable
-- within a tie group by construction; assert the tie-sensitive columns
-- and the identity, and leave rn out of the projection rather than
-- pinning a number that is legitimately arbitrary.
SELECT x->>'name' AS name, x->>'score' AS score, x->>'r' AS r, x->>'dr' AS dr
FROM (
  SELECT pdb_cypher('MATCH (p:WF) RETURN p.name AS name, p.score AS score, row_number() AS rn, rank() AS r, dense_rank() AS dr ORDER BY p.score DESC', NULL) AS x
) s ORDER BY (x->>'r')::int, x->>'name';

-- Without ORDER BY: window functions return null.  The assertion is that
-- `rn` is null -- adding an ORDER BY would destroy the very condition
-- under test, so the ASSERTION is made order-independent instead: count
-- the rows and confirm every one has a null rn.  Selecting the rows
-- directly would pin two arbitrary names into the baseline, and the
-- returned pair's order flips after a row rewrite.
SELECT count(*) AS rows_returned,
       count(*) FILTER (WHERE x->'rn' = 'null'::jsonb) AS null_rn
FROM (SELECT pdb_cypher('MATCH (p:WF) RETURN p.name AS name, row_number() AS rn LIMIT 2', NULL) AS x) s;

-- Single row: all return 1
SELECT * FROM pdb_cypher('MATCH (p:WF {name: "Alice"}) RETURN p.name AS name, row_number() AS rn, rank() AS r, dense_rank() AS dr ORDER BY p.name', NULL);

-- Nested parameter access
SELECT * FROM pdb_cypher('RETURN $customer.custNo AS r', '{"customer": {"custNo": 42}}'::jsonb);

-- Window values propagate through Project → Project chains, so a WITH
-- that introduces aliases between the Sort and the row_number() usage
-- still sees the correct rank; a WITH Project that consumed
-- window_values would leave the downstream RETURN Project reading null.
--
-- Sorts on `score`.  A key no node in the fixture has (`p.age`, say)
-- ties every row on null, so the ranking follows whatever order the
-- heap returns and the baseline is arbitrary.
-- `score` exists and keeps the tie groups, which is what makes the
-- propagated rank worth asserting; output order is settled in SQL for
-- the same reason as above.
SELECT x AS pdb_cypher FROM (
  SELECT pdb_cypher('MATCH (p:WF) WITH p.name AS name, p.score AS score ORDER BY score RETURN name, rank() AS rk', NULL) AS x
) s ORDER BY (x->>'rk')::int, x->>'name';

-- Window functions above a WITH's Skip, Limit, Filter or Distinct.  A
-- window function numbers the rows its own projection receives, in the
-- order the nearest ORDER BY established; the nodes between that Sort and
-- the projection carry the numbers on (if one dropped them, every row
-- would read null).
-- Each shape against SQL's row_number(), rank() and dense_rank() over the
-- same rows.  W319 holds scores 95, 90, 90, 85, 80, 70: the row_number
-- shapes break the tie by name (rank follows the whole ORDER BY), the rank
-- shapes keep it and are compared per name.
SELECT pdb_cypher('UNWIND [[''c'',95],[''a'',90],[''e'',90],[''f'',85],[''b'',80],[''d'',70]] AS r CREATE (:W319 {name: r[0], s: r[1]})', NULL) IS NOT NULL AS w319_fixture;
CREATE TEMP TABLE w319_src AS
SELECT properties->>'name' AS name, (properties->>'s')::int AS s FROM pdb_nodes WHERE 'W319' = ANY(node_labels);
CREATE TEMP TABLE w319_case (n int, shape text, cypher text, rows_sql text, ties bool);
INSERT INTO w319_case VALUES
 (1, 'sort', 'WITH p ORDER BY p.s DESC, p.name', 'ORDER BY s DESC, name', false),
 (2, 'limit', 'WITH p ORDER BY p.s DESC, p.name LIMIT 3', 'ORDER BY s DESC, name LIMIT 3', false),
 (3, 'skip', 'WITH p ORDER BY p.s DESC, p.name SKIP 2', 'ORDER BY s DESC, name OFFSET 2', false),
 (4, 'skip limit', 'WITH p ORDER BY p.s DESC, p.name SKIP 1 LIMIT 3', 'ORDER BY s DESC, name OFFSET 1 LIMIT 3', false),
 (5, 'distinct', 'WITH DISTINCT p ORDER BY p.s DESC, p.name', 'ORDER BY s DESC, name', false),
 (6, 'where pushed', 'WITH p ORDER BY p.s DESC, p.name WHERE p.s > 75', 'WHERE s > 75 ORDER BY s DESC, name', false),
 (7, 'where residual', 'WITH p ORDER BY p.s DESC, p.name WHERE p.s % 10 = 0 OR rand() < 0', 'WHERE s % 10 = 0 ORDER BY s DESC, name', false),
 (8, 'limit then with', 'WITH p ORDER BY p.s DESC, p.name LIMIT 4 WITH p', 'ORDER BY s DESC, name LIMIT 4', false),
 (9, 'skip limit ties', 'WITH p ORDER BY p.s DESC SKIP 1 LIMIT 4', 'ORDER BY s DESC, name OFFSET 1 LIMIT 4', true),
 (10, 'limit ties', 'WITH p ORDER BY p.s DESC LIMIT 4', 'ORDER BY s DESC, name LIMIT 4', true),
 (11, 'aggregate limit', 'WITH p, count(*) AS c ORDER BY p.s DESC, p.name LIMIT 3', 'ORDER BY s DESC, name LIMIT 3', false);
CREATE FUNCTION pg_temp.w319_cypher(c text, ties bool) RETURNS text LANGUAGE plpgsql AS $F$
DECLARE r text;
BEGIN
  SELECT string_agg((x->>'n') || ':' || CASE WHEN ties THEN '' ELSE coalesce(x->>'rn', 'null') || '/' END
                    || coalesce(x->>'r', 'null') || '/' || coalesce(x->>'d', 'null'), ' '
                    ORDER BY CASE WHEN ties THEN x->>'n' ELSE lpad(o::text, 4, '0') END)
    INTO r
    FROM pdb_cypher('MATCH (p:W319) ' || c || ' RETURN p.name AS n, row_number() AS rn, rank() AS r, dense_rank() AS d', NULL)
         WITH ORDINALITY t(x, o);
  RETURN coalesce(r, '(none)');
END $F$;
CREATE FUNCTION pg_temp.w319_sql(rows_sql text, ties bool) RETURNS text LANGUAGE plpgsql AS $F$
DECLARE r text;
BEGIN
  EXECUTE format($Q$
    SELECT string_agg(name || ':' || CASE WHEN %2$L THEN '' ELSE rn::text || '/' END || rk || '/' || dr, ' '
                      ORDER BY CASE WHEN %2$L THEN name ELSE lpad(rn::text, 4, '0') END)
    FROM (SELECT name, row_number() OVER (ORDER BY s DESC, name) AS rn,
                 rank() OVER (ORDER BY s DESC%3$s) AS rk, dense_rank() OVER (ORDER BY s DESC%3$s) AS dr
            FROM (SELECT name, s FROM w319_src %1$s) q) z$Q$,
    rows_sql, ties, CASE WHEN ties THEN '' ELSE ', name' END) INTO r;
  RETURN coalesce(r, '(none)');
END $F$;
SELECT n, shape, pg_temp.w319_cypher(cypher, ties) = pg_temp.w319_sql(rows_sql, ties) AS w319_matches,
       pg_temp.w319_cypher(cypher, ties) AS numbered
FROM w319_case ORDER BY n;
-- the same with predicate pushdown off: a WITH's WHERE numbers alike
SET plexaridb.optimizer_predicate_pushdown = off;
SELECT n, shape, pg_temp.w319_cypher(cypher, ties) = pg_temp.w319_sql(rows_sql, ties) AS w319_matches_pushdown_off
FROM w319_case WHERE shape LIKE 'where%' ORDER BY n;
RESET plexaridb.optimizer_predicate_pushdown;
-- a projection that holds the ORDER BY numbers before its own SKIP and
-- LIMIT, as SQL does: rows 2 and 3 of the order
SELECT string_agg((x->>'n') || ':' || (x->>'rn'), ' ' ORDER BY o) AS w319_return_skip_limit
FROM pdb_cypher('MATCH (p:W319) RETURN p.name AS n, row_number() AS rn ORDER BY p.s DESC, p.name SKIP 1 LIMIT 2', NULL) WITH ORDINALITY t(x, o);
DROP TABLE w319_case, w319_src;

-- Cleanup
