-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

-- ============================================================================
-- Resource limits that stop a denial of service
-- Tests the guards that refuse a statement before it exhausts memory, the
-- stack or the backend: list and result-row limits, parser depth limits,
-- the memory budget, and caps that refuse rather than truncate.  Each limit
-- is a plexaridb.* setting.
-- ============================================================================

-- Start from an empty graph.
SELECT pdb_cypher('MATCH (n) DETACH DELETE n', NULL);

-- ============================================================================
-- Section 1: range() size guard
-- ============================================================================

-- 1a: range() within limit should succeed
SET plexaridb.cypher_max_list_size = 100;
SELECT pdb_cypher('RETURN size(range(0, 50))', NULL);

-- 1b: range() exceeding limit should error
SET plexaridb.cypher_max_list_size = 100;
SELECT pdb_cypher('RETURN range(0, 200)', NULL);

-- 1c: range() with step within limit
SET plexaridb.cypher_max_list_size = 100;
SELECT pdb_cypher('RETURN size(range(0, 1000, 100))', NULL);

-- 1d: range() with a negative step exceeding the limit (101 elements > 100)
SET plexaridb.cypher_max_list_size = 100;
SELECT pdb_cypher('RETURN size(range(100, 0, -1))', NULL);

-- 1e: the same range under a limit of 50
SET plexaridb.cypher_max_list_size = 50;
SELECT pdb_cypher('RETURN range(100, 0, -1)', NULL);

-- 1f: range() disabled guard (0 = no limit)
SET plexaridb.cypher_max_list_size = 0;
SELECT pdb_cypher('RETURN size(range(0, 999))', NULL);

-- ============================================================================
-- Section 2: List comprehension size guard
-- ============================================================================

-- 2a: list comp within limit
SET plexaridb.cypher_max_list_size = 20;
SELECT pdb_cypher('WITH [1,2,3,4,5] AS list RETURN [x IN list | x * 2]', NULL);

-- 2b: list comp exceeding limit
SET plexaridb.cypher_max_list_size = 3;
SELECT pdb_cypher('WITH [1,2,3,4,5,6,7,8,9,10] AS list RETURN [x IN list | x]', NULL);

-- 2c: list comp with WHERE filter stays within limit
SET plexaridb.cypher_max_list_size = 5;
SELECT pdb_cypher('WITH [1,2,3,4,5,6,7,8,9,10] AS list RETURN [x IN list WHERE x <= 3 | x]', NULL);

-- ============================================================================
-- Section 3: UNWIND row explosion guard
-- ============================================================================

-- 3a: single UNWIND within limit
SET plexaridb.cypher_max_result_rows = 100;
SET plexaridb.cypher_max_list_size = 1000000;
SELECT count(*) FROM (SELECT pdb_cypher('UNWIND range(1, 50) AS x RETURN x', NULL)) AS t;

-- 3b: single UNWIND exceeding limit
SET plexaridb.cypher_max_result_rows = 10;
SELECT pdb_cypher('UNWIND range(1, 50) AS x RETURN x', NULL);

-- 3c: double UNWIND Cartesian product exceeding limit
SET plexaridb.cypher_max_result_rows = 100;
SELECT pdb_cypher('UNWIND range(1, 20) AS x UNWIND range(1, 20) AS y RETURN x, y', NULL);

-- 3d: UNWIND with CREATE exceeding limit
SET plexaridb.cypher_max_result_rows = 5;
SELECT pdb_cypher('UNWIND range(1, 10) AS x CREATE (n:Test {val: x})', NULL);

-- The failed CREATE rolled back; delete any Test node all the same.
SET plexaridb.cypher_max_result_rows = 1000000;
SELECT pdb_cypher('MATCH (n:Test) DETACH DELETE n', NULL);

-- ============================================================================
-- Section 4: the limits are settings
-- ============================================================================

-- 4a: Show defaults
RESET plexaridb.cypher_max_list_size;
RESET plexaridb.cypher_max_result_rows;
SHOW plexaridb.cypher_max_list_size;
SHOW plexaridb.cypher_max_result_rows;

-- 4b: Set and use custom limits
SET plexaridb.cypher_max_list_size = 500;
SET plexaridb.cypher_max_result_rows = 500;
SELECT pdb_cypher('RETURN size(range(0, 499))', NULL);

-- 4c: Custom limit triggers error
SET plexaridb.cypher_max_list_size = 500;
SELECT pdb_cypher('RETURN range(0, 500)', NULL);

-- ============================================================================
-- Section 5: ordinary queries run under the default limits
-- ============================================================================

RESET plexaridb.cypher_max_list_size;
RESET plexaridb.cypher_max_result_rows;

-- These succeed under the defaults: ten million list elements and a
-- hundred million result rows (Section 4a shows them).
SELECT pdb_cypher('RETURN range(0, 10)', NULL);
SELECT pdb_cypher('RETURN [x IN range(0, 100) WHERE x % 2 = 0 | x]', NULL);
SELECT count(*) FROM (SELECT pdb_cypher('UNWIND range(1, 100) AS x RETURN x', NULL)) AS t;

-- ============================================================================
-- Section 6: the error messages name the size and the limit
-- ============================================================================

-- 6a: range error message includes actual size and limit
SET plexaridb.cypher_max_list_size = 10;
SELECT pdb_cypher('RETURN range(0, 20)', NULL);

-- 6b: row limit error message includes limit
SET plexaridb.cypher_max_result_rows = 5;
SET plexaridb.cypher_max_list_size = 1000000;
SELECT pdb_cypher('UNWIND range(1, 100) AS x RETURN x', NULL);

-- Reset to defaults
RESET plexaridb.cypher_max_list_size;
RESET plexaridb.cypher_max_result_rows;

-- ============================================================================
-- Section 7: inputs that hang or exhaust memory in other graph databases
-- ============================================================================

-- replace() with an empty search string (Memgraph issues 1822 and 2840)
SELECT pdb_cypher('RETURN replace("banana", "na", "xy")');
SELECT pdb_cypher('RETURN replace("", "x", "y")');

-- replace("", "", "") returns rather than looping forever (Memgraph issue
-- 2840).
SELECT pdb_cypher('RETURN replace("", "", "") AS val');
SELECT pdb_cypher('RETURN replace("hello", "", "x") AS val');

-- A range() past the list limit is refused before it is built.
SET plexaridb.cypher_max_list_size = 100000;
SELECT pdb_cypher('RETURN range(0, 1000001)');
RESET plexaridb.cypher_max_list_size;

-- isNaN() recognizes 0.0/0.0.
SELECT pdb_cypher('RETURN isNaN(0.0/0.0) AS nan_check');

-- Nested list comprehensions return.
SELECT pdb_cypher('WITH [1,2,3] AS a RETURN [x IN [y IN a WHERE y > 1] WHERE x < 3] AS nested');
SELECT pdb_cypher('WITH [1,2,3,4,5] AS nums RETURN [x IN [y IN nums WHERE y > 2 | y * 2] WHERE x < 10] AS doubled');

-- collect() over a few rows (Memgraph issue 3506).
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x RETURN collect(x)');
SELECT pdb_cypher('UNWIND ["a", "b", "c"] AS x RETURN collect(x)');

-- A WHERE followed by a subquery body is a parse error.
SELECT pdb_cypher('MATCH (n:T1240) WHERE { MATCH (m) RETURN m } RETURN n');  -- label-absent: a parse error, never run

-- ============================================================================
-- Section 8: Parser stack-depth guards
--
-- The parser recurses once per unary + or -, per NOT and per opening
-- parenthesis.  A chain of + or - or of NOT is capped at 256 and refused
-- as too deep; each of those parser functions, and the one for a
-- parenthesis, also calls check_stack_depth(), so a long chain raises an
-- ERROR instead of crashing the backend with a stack overflow.
--
-- Short chains parse.  Chains of 10,000 are past every cap and past the
-- stack-depth limit on every supported build (the exact threshold depends
-- on max_stack_depth, 2MB by default, and on the size of each frame).
-- ============================================================================

-- (a) Small chains parse fine
SELECT pdb_cypher('RETURN ' || repeat('+', 8) || '1') IS NOT NULL AS plus_small_ok;
SELECT pdb_cypher('RETURN ' || repeat('-', 8) || '1') IS NOT NULL AS minus_small_ok;
SELECT pdb_cypher('RETURN ' || repeat('NOT ', 8) || 'true') IS NOT NULL AS not_small_ok;

-- (b) Huge chains: each must raise an error, not crash.  The error text is
-- not captured (the stack-depth HINT embeds max_stack_depth, which varies);
-- the query after the block runs, which shows the backend survived.
DO $$ BEGIN
    BEGIN PERFORM pdb_cypher('RETURN ' || repeat('+', 10000) || '1');
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM pdb_cypher('RETURN ' || repeat('-', 10000) || '1');
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM pdb_cypher('RETURN ' || repeat('NOT ', 10000) || 'true');
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM pdb_cypher('RETURN ' || repeat('(', 10000) || '1' || repeat(')', 10000));
    EXCEPTION WHEN OTHERS THEN NULL; END;
    -- a WITH's WHERE of 50,000 chained ORs: the planner's rewrites walk
    -- it, one for a WITH DISTINCT and one for a plain WITH
    BEGIN PERFORM pdb_cypher('UNWIND [1] AS x WITH DISTINCT x AS k WHERE k = $p'
                             || repeat(' OR k = $p', 50000) || ' RETURN k', '{"p": 1}');
    EXCEPTION WHEN OTHERS THEN NULL; END;
    BEGIN PERFORM pdb_cypher('UNWIND [1] AS x WITH x AS k WHERE k = $p'
                             || repeat(' OR k = $p', 50000) || ' RETURN k', '{"p": 1}');
    EXCEPTION WHEN OTHERS THEN NULL; END;
END $$;

-- The backend survived the stack-depth attempts.
SELECT pdb_cypher('RETURN 1 + 1 AS post_dos') IS NOT NULL AS backend_alive_after_stack_chains;

-- (c) A chain of 50,000 ORs straight after RETURN.  The parser builds an
-- OR chain in a loop, so nothing stops it there; the walk that computes
-- the statement's plan-cache key then recurses once per OR.  It must stop
-- at the stack-depth limit with SQLSTATE 54001, or finish: either is
-- acceptable, a crash is not.  The NOTICE prints true when the outcome is
-- one of the two.
DO $$
DECLARE outcome text := 'ran';
BEGIN
    BEGIN PERFORM pdb_cypher('RETURN $p' || repeat(' OR $p', 50000) || ' AS r', '{"p": true}');
    EXCEPTION WHEN OTHERS THEN outcome := SQLSTATE; END;
    RAISE NOTICE 'deep OR chain after RETURN, error or result: %', outcome IN ('ran', '54001');
END $$;
SELECT pdb_cypher('RETURN 2 AS post_or_chain') IS NOT NULL AS backend_alive_after_or_chain;

-- (d) A long chain of OR, AND or + in each place a statement can hold an
-- expression.  Every recursive walk the parser, the planner and the
-- executor make over a statement checks the stack depth: each statement
-- below runs at 1,000 terms, and at 50,000 stops with SQLSTATE 54001
-- instead of overflowing the stack, and the backend survives.  Two nodes give ORDER BY rows to compare and the
-- subqueries a node to start from.
SELECT pdb_cypher('CREATE (:V604Deep {k: 1}), (:V604Deep {k: 2})') IS NOT NULL AS v604_nodes;

CREATE FUNCTION pg_temp.v604_outcome(q text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pdb_cypher(q, '{"p": 1, "b": true}'::jsonb);
    RETURN 'ran';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE;
END $$;

-- Each row is a statement: its text before the chain, the repeated term,
-- and its text after the chain.
CREATE TEMP TABLE v604_family (family text, head text, term text, tail text);
INSERT INTO v604_family VALUES
    ('MATCH WHERE, OR',      'MATCH (n:V604Deep) WHERE n.k = $p', ' OR n.k = $p', ' RETURN n.k'),
    ('MATCH WHERE, AND',     'MATCH (n:V604Deep) WHERE n.k < 9', ' AND n.k < 9', ' RETURN n.k'),
    ('WITH WHERE',           'MATCH (n:V604Deep) WITH n WHERE n.k = $p', ' OR n.k = $p', ' RETURN n.k'),
    ('WITH DISTINCT WHERE',  'UNWIND [1] AS x WITH DISTINCT x AS k WHERE k = $p', ' OR k = $p', ' RETURN k'),
    ('RETURN',               'MATCH (n:V604Deep) RETURN n.k', ' + n.k', ' AS r'),
    ('RETURN, no alias',     'RETURN $p', ' + $p', ''),
    ('SET',                  'MATCH (n:V604Deep) SET n.v = n.k', ' + n.k', ' RETURN n.v'),
    ('MERGE ON MATCH SET',   'MERGE (n:V604Deep {k: 1}) ON MATCH SET n.v = n.k', ' + n.k', ' RETURN n.v'),
    ('ORDER BY',             'MATCH (n:V604Deep) RETURN n.k ORDER BY n.k', ' + n.k', ''),
    ('list literal',         'RETURN [$p', ' + $p', '] AS r'),
    ('map literal',          'RETURN {a: $p', ' + $p', '} AS r'),
    ('list comprehension',   'RETURN [x IN [1, 2] WHERE x = $p', ' OR x = $p', '] AS r'),
    ('CASE',                 'MATCH (n:V604Deep) RETURN CASE WHEN n.k = $p', ' OR n.k = $p', ' THEN 1 ELSE 0 END AS r'),
    ('pattern property map', 'MATCH (n:V604Deep {k: $p', ' + 0', '}) RETURN n.k'),
    ('EXISTS subquery',      'MATCH (n:V604Deep) WHERE EXISTS { MATCH (n)-->(m) WHERE m.k = $p', ' OR m.k = $p', ' } RETURN n.k'),
    ('COUNT subquery',       'MATCH (n:V604Deep) RETURN COUNT { MATCH (n)-->(m) WHERE m.k = $p', ' OR m.k = $p', ' } AS c'),
    ('EXPLAIN',              'EXPLAIN MATCH (n:V604Deep) WHERE n.k = $p', ' OR n.k = $p', ' RETURN n.k'),
    ('PROFILE',              'PROFILE MATCH (n:V604Deep) WHERE n.k = $p', ' OR n.k = $p', ' RETURN n.k');

SELECT family,
       pg_temp.v604_outcome(head || repeat(term, 1000) || tail) AS at_1000,
       pg_temp.v604_outcome(head || repeat(term, 50000) || tail) AS at_50000
FROM v604_family
ORDER BY family;

SELECT pdb_cypher('RETURN 3 AS post_families') IS NOT NULL AS backend_alive_after_families;

-- (e) A long chain of clauses.  The planner and its rewrites walk the
-- plan once per operator, so a statement of many clauses is as deep as it
-- is long; each walk checks the stack depth and keeps its frame small.
-- Each statement runs at 1,000 clauses and stops with SQLSTATE 54001 at
-- 50,000.  Before the plan walks checked their depth, each of these
-- crashed the backend instead.
CREATE TEMP TABLE v604_clauses (chain text, head text, term text, tail text);
INSERT INTO v604_clauses VALUES
    ('WITH',          'WITH 1 AS x', ' WITH x', ' RETURN x'),
    ('WITH DISTINCT', 'MATCH (n:V604Deep)-->(m)', ' WITH DISTINCT n, m', ' RETURN count(*)'),
    ('CREATE',        'CREATE (:V604Made)', ' CREATE (:V604Made)', ''),
    ('SET',           'MATCH (n:V604Deep)', ' SET n.v = 1', ' RETURN n.k'),
    ('UNION ALL',     'RETURN 1 AS x', ' UNION ALL RETURN 1 AS x', '');

SELECT chain,
       pg_temp.v604_outcome(head || repeat(term, 1000) || tail) AS at_1000,
       pg_temp.v604_outcome(head || repeat(term, 50000) || tail) AS at_50000
FROM v604_clauses
ORDER BY chain;

SELECT pdb_cypher('RETURN 4 AS post_clauses') IS NOT NULL AS backend_alive_after_clauses;

-- (f) A chain of a million OR terms in WHERE, in RETURN and in SET.  The
-- walks that visit an expression through a callback, one call per child,
-- check the stack depth as the direct walks do; whichever walk reaches the
-- limit first, each statement stops with SQLSTATE 54001 in about a second
-- and the backend survives.
CREATE TEMP TABLE v604_or_chains (place text, head text, tail text);
INSERT INTO v604_or_chains VALUES
    ('WHERE',  'MATCH (n:V604Deep) WHERE n.k = 0',      ' RETURN n.k'),
    ('RETURN', 'MATCH (n:V604Deep) RETURN n.k = 0',     ' AS r'),
    ('SET',    'MATCH (n:V604Deep) SET n.b = n.k = 0',  ' RETURN n.k');

SELECT place,
       pg_temp.v604_outcome(head || repeat(' OR n.k = 0', 1000000) || tail)
           AS at_1000000
FROM v604_or_chains
ORDER BY place;

SELECT pdb_cypher('RETURN 5 AS post_or_chains') IS NOT NULL AS backend_alive_after_or_chains;

-- (g) A list nested many levels deep, passed as a parameter, through the
-- aggregates that walk a value: sum and avg, and collect and count with
-- DISTINCT, which compare values by a canonical form built one level at a
-- time.  At 1,000 levels each runs, and DISTINCT sees the two copies of the
-- list as one value; at 20,000 levels each stops with SQLSTATE 54001.
CREATE FUNCTION pg_temp.v604_nested(q text, levels int) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pdb_cypher(q, jsonb_build_object('v',
        (repeat('[', levels) || '1' || repeat(']', levels))::jsonb));
    RETURN 'ran';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE;
END $$;

CREATE TEMP TABLE v604_nested_aggs (agg text);
INSERT INTO v604_nested_aggs VALUES
    ('sum(v)'), ('avg(v)'), ('collect(DISTINCT v)'), ('count(DISTINCT v)');

SELECT agg,
       pg_temp.v604_nested('UNWIND [$v, $v] AS v RETURN ' || agg || ' AS r', 1000) AS at_1000,
       pg_temp.v604_nested('UNWIND [$v, $v] AS v RETURN ' || agg || ' AS r', 20000) AS at_20000
FROM v604_nested_aggs
ORDER BY agg;

SELECT pdb_cypher('UNWIND [$v, $v] AS v RETURN count(DISTINCT v) AS c',
                  jsonb_build_object('v', (repeat('[', 1000) || '1' || repeat(']', 1000))::jsonb))
       AS distinct_copies_at_1000;

SELECT pdb_cypher('RETURN 6 AS post_nested') IS NOT NULL AS backend_alive_after_nested;
SELECT pdb_cypher('MATCH (n:V604Made) DETACH DELETE n') IS NOT NULL AS v604_made_gone;
SELECT pdb_cypher('MATCH (n:V604Deep) DETACH DELETE n') IS NOT NULL AS v604_gone;

-- ============================================================================
-- Section 9: Clause-nesting guard (CALL {} subqueries)
--
-- `CALL { CALL { CALL { ... } } }` recurses through
-- parse_clause -> parse_call -> parse_query -> parse_clause.
-- The parser counts the nesting and refuses past 64 levels
-- (CYP_MAX_CLAUSE_DEPTH).
-- ============================================================================

-- Small CALL nest works
SELECT pdb_cypher('CALL { RETURN 1 }') IS NOT NULL AS call_1_ok;
SELECT pdb_cypher('CALL { CALL { CALL { RETURN 1 } } }') IS NOT NULL AS call_3_ok;

-- A nest of 200 raises an error and does not crash the backend.
DO $$ BEGIN
    BEGIN PERFORM pdb_cypher(
        repeat('CALL { ', 200) || 'RETURN 1' || repeat(' }', 200));
    EXCEPTION WHEN OTHERS THEN NULL; END;
END $$;
SELECT pdb_cypher('RETURN 1 AS still_alive') IS NOT NULL AS backend_alive_after_call_nest;

-- ============================================================================
-- Section 10: Result materialization honors the configured limits
--
-- The executor's array of result rows may grow past MaxAllocSize
-- (cypher_rs_reserve allocates it as a huge allocation), so only
-- plexaridb.cypher_max_result_rows and plexaridb.max_memory_mb bound a
-- runaway result.  These check that the row limit raises the extension's
-- error when an Expand reads its rows through SPI (it sizes the array
-- from SPI_processed at once, unlike UNWIND, which grows it row by row),
-- and that the top-k path, which keeps only the best rows for an ORDER BY
-- with a LIMIT, returns the right rows.
-- ============================================================================
SELECT pdb_cypher('CREATE (a:V60Hub {id: 606000})') IS NOT NULL AS v60_hub;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (a:V60Hub {id: 606000}) CREATE (a)-[:V60E]->(:V60Leaf {id: %s, val: %s})', 606100 + i, i), NULL)
  FROM generate_series(1, 30) i) t;

-- 10a: expand exceeding the row limit refuses with the extension's error
SET plexaridb.cypher_max_result_rows = 10;
SELECT pdb_cypher('MATCH (a:V60Hub)-[:V60E]->(b) RETURN b.id', NULL);

-- 10b: raise the limit, the same expand completes
SET plexaridb.cypher_max_result_rows = 1000000;
SELECT count(*) FROM (SELECT pdb_cypher('MATCH (a:V60Hub)-[:V60E]->(b) RETURN b.id', NULL)) t;

-- 10c: top-k shrink (ORDER BY + LIMIT with k*4 < N) emits the right rows
SELECT pdb_cypher('MATCH (a:V60Hub)-[:V60E]->(b) RETURN b.val AS v ORDER BY v LIMIT 3', NULL);

-- 10d: the memory budget is never off.  max_memory_mb = 0 (the default)
-- derives a budget from the machine, as its documentation says, so the
-- test checks the floor, not the value.  An explicit setting takes effect
-- at once.
RESET plexaridb.max_memory_mb;
SELECT pdb_memory_budget_mb() >= 512 AS auto_budget_present;
SET plexaridb.max_memory_mb = 1234;
SELECT pdb_memory_budget_mb() AS explicit_budget;
RESET plexaridb.max_memory_mb;

-- 10e: the memory-byte guard refuses with the extension's error, not the
-- allocator's and not the OOM killer's.  Budget forced tiny; the message
-- embeds run-dependent MB numbers, so the assertion is the SQLSTATE.
SET plexaridb.max_memory_mb = 8;
DO $$
BEGIN
    PERFORM pdb_cypher('UNWIND range(1, 400000) AS x RETURN x + 1', NULL);
    RAISE NOTICE 'membudget: query unexpectedly fit in 8MB';
EXCEPTION WHEN program_limit_exceeded THEN
    RAISE NOTICE 'membudget: refused cleanly (program_limit_exceeded)';
END $$;
RESET plexaridb.max_memory_mb;
SELECT pdb_cypher('RETURN 1 AS alive_after_budget_refusal', NULL);

-- 10f: the aggregation loops enforce the same budget: a query can stay
-- under budget while it expands and then grow without bound while
-- count(DISTINCT) accumulates its values, so that loop is guarded too.
SET plexaridb.max_memory_mb = 8;
DO $$
BEGIN
    PERFORM pdb_cypher('UNWIND range(1, 400000) AS x WITH x % 1000 AS g, x RETURN g, count(DISTINCT x)', NULL);
    RAISE NOTICE 'aggbudget: query unexpectedly fit in 8MB';
EXCEPTION WHEN program_limit_exceeded THEN
    RAISE NOTICE 'aggbudget: refused cleanly (program_limit_exceeded)';
END $$;
RESET plexaridb.max_memory_mb;
SELECT pdb_cypher('RETURN 1 AS alive_after_agg_refusal', NULL);

RESET plexaridb.cypher_max_result_rows;
SELECT pdb_cypher('MATCH (n:V60Hub) DETACH DELETE n', NULL) IS NOT NULL AS v60_hub_gone;
SELECT pdb_cypher('MATCH (n:V60Leaf) DETACH DELETE n', NULL) IS NOT NULL AS v60_leaves_gone;

-- ============================================================================
-- Section 11: caps refuse instead of silently truncating.
--
-- A node with 20 relationships under cypher_supernode_degree_cap = 10
-- must not return 10 rows and no error, whether the Expand's SQL runs as a
-- cached prepared plan or is built each time.  A cap that would truncate
-- refuses and names the setting; its hint points at the CSR (compressed
-- sparse row) fast path, plexaridb.expand_csr_topology, which reads the
-- whole run from the store and needs no cap.  Queries under the cap are
-- unaffected.  The message holds no number but the cap itself, so the
-- ERROR lines are compared verbatim.
-- ============================================================================
SELECT pdb_cypher('CREATE (s:V65S {name:"hub"})') IS NOT NULL AS v65_hub;
SELECT count(*) FROM (
  SELECT pdb_cypher(format('MATCH (s:V65S) CREATE (s)-[:V65_E]->(:V65T {n: %s})', i), NULL)
  FROM generate_series(1, 20) i) t;
SELECT public.test_store_build() IS NOT NULL AS v65_built;
SET plexaridb.expand_csr_topology = off;
-- With plexaridb.gai_dst_label on, the GAI (graph adjacency index) Expand
-- checks the destination label from the store and answers the hop exactly
-- with no SQL (11f); off, the SQL path and its cap run.
SET plexaridb.gai_dst_label = off;

-- 11a: the cached prepared plan for one source node refuses past the cap
SET plexaridb.cypher_supernode_degree_cap = 10;
SELECT count(*) FROM pdb_cypher(format('MATCH (s)-[:V65_E]->(t:V65T) WHERE id(s) = %s RETURN t.n AS x', (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V65S'])));

-- 11b: with the plan cache off, the SQL built each time refuses the same way
SET plexaridb.expand_plan_cache_size = 0;
SELECT count(*) FROM pdb_cypher(format('MATCH (s)-[:V65_E]->(t:V65T) WHERE id(s) = %s RETURN t.n AS x', (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V65S'])));
RESET plexaridb.expand_plan_cache_size;

-- 11c: at or under the cap: exact, no error
SET plexaridb.cypher_supernode_degree_cap = 20;
SELECT count(*) AS exact_at_cap FROM pdb_cypher(format('MATCH (s)-[:V65_E]->(t:V65T) WHERE id(s) = %s RETURN t.n AS x', (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V65S'])));
RESET plexaridb.cypher_supernode_degree_cap;

-- 11d: the CSR fast path the hint names returns all 20 rows
SET plexaridb.cypher_supernode_degree_cap = 10;
SET plexaridb.expand_csr_topology = on;
SELECT count(*) AS tier_uncapped FROM pdb_cypher(format('MATCH (s)-[:V65_E]->(t:V65T) WHERE id(s) = %s RETURN t.n AS x', (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V65S'])));
RESET plexaridb.cypher_supernode_degree_cap;

-- 11f: so does the GAI Expand with the destination label check: it reads
--      the hop from the store and reaches no cap
SET plexaridb.cypher_supernode_degree_cap = 10;
SET plexaridb.expand_csr_topology = off;
RESET plexaridb.gai_dst_label;
SELECT pdb_gai_stats_hits() AS v65_g0 \gset
SELECT count(*) AS gai_uncapped FROM pdb_cypher(format('MATCH (s)-[:V65_E]->(t:V65T) WHERE id(s) = %s RETURN t.n AS x', (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['V65S'])));
SELECT pdb_gai_stats_hits() - :v65_g0 AS gai_uncapped_hits;
RESET plexaridb.cypher_supernode_degree_cap;

-- 11e: shortestPath() called as a function refuses at the visited-node
--      cap rather than warning and answering: the target is an isolated
--      node, so a search abandoned after visiting 2 of the 21 reachable
--      nodes would report "no path" as though the answer were exact.
--      (The MATCH-pattern form plans as a VarExpand, visits all 21 nodes,
--      and its empty answer is exact, so it reaches no cap.)
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('CREATE (x:V65X {name:"island"})') IS NOT NULL AS v65_island;
SET plexaridb.cypher_max_visited_nodes = 2;
SELECT pdb_cypher('MATCH (s:V65S), (x:V65X) RETURN shortestPath(s, x) AS sp');
RESET plexaridb.cypher_max_visited_nodes;
SELECT pdb_cypher('MATCH (n:V65X) DETACH DELETE n') IS NOT NULL AS v65_island_gone;

-- Cleanup (scoped)
RESET plexaridb.expand_csr_topology;
-- 11g: a labelled scan and its hop run as one SQL statement, capped at a
-- hundred times the setting.  Past that, where the store can serve the
-- hop, the statement steps aside and a tier that reads the store returns
-- every row.  130 sources with two relationships each: 260 rows are past
-- the statement's cap of 100, and past the 130 the SQL tier that fetches
-- per source would allow (one a source), so an answer is the store's.
-- PostgreSQL's count of the relationships, and of their distinct ends, is
-- the reference.  With the store's topology off no such tier exists and
-- the refusal stands, at the statement's cap.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9650000 + g, 'V65A', ARRAY['V65A'], jsonb_build_object('n', g) FROM generate_series(1, 130) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9650200 + g, 'V65B', ARRAY['V65B'], jsonb_build_object('n', g) FROM generate_series(1, 150) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9650400 + g, 9650000 + g, 9650201 + g % 150, 'V65_F' FROM generate_series(1, 130) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT 9650600 + g, 9650000 + g, 9650201 + (g + 75) % 150, 'V65_F' FROM generate_series(1, 130) g;
SELECT public.test_store_build() IS NOT NULL AS v65_fused_built;
SET plexaridb.cypher_supernode_degree_cap = 1;
SELECT count(*) AS fused_past_cap, count(*) = (SELECT count(*) FROM pdb_edges WHERE edge_type = 'V65_F') AS as_postgres
  FROM pdb_cypher('MATCH (a:V65A)-[:V65_F]->(b:V65B) RETURN id(b) AS x');
SELECT count(*) AS fused_distinct, count(*) = (SELECT count(DISTINCT to_node) FROM pdb_edges WHERE edge_type = 'V65_F') AS as_postgres
  FROM pdb_cypher('MATCH (a:V65A)-[:V65_F]->(b:V65B) RETURN DISTINCT id(b) AS x');
-- The tier that answers is bounded as every statement is: each row it adds
-- counts against the result-row limit.  200 admits the 130 scanned nodes
-- and not the 260 rows of the hop, so the refusal is the hop's.
SET plexaridb.cypher_max_result_rows = 200;
SELECT count(*) FROM pdb_cypher('MATCH (a:V65A)-[:V65_F]->(b:V65B) RETURN id(b) AS x');
RESET plexaridb.cypher_max_result_rows;
SET plexaridb.expand_csr_topology = off;
SELECT count(*) FROM pdb_cypher('MATCH (a:V65A)-[:V65_F]->(b:V65B) RETURN id(b) AS x');
RESET plexaridb.expand_csr_topology;
RESET plexaridb.cypher_supernode_degree_cap;
DELETE FROM pdb_edges WHERE edge_type = 'V65_F';
DELETE FROM pdb_nodes WHERE node_type IN ('V65A', 'V65B');
SELECT pdb_cypher('MATCH (n:V65S) DETACH DELETE n') IS NOT NULL AS v65_s_gone;
SELECT pdb_cypher('MATCH (n:V65T) DETACH DELETE n') IS NOT NULL AS v65_t_gone;
SELECT public.test_store_build() IS NOT NULL AS v65_rebuild_attempted;

-- ============================================================================
-- Section 12: BFS fetch budgets refuse only when a budget binds
--
-- The breadth-first search fetches each level through SPI, and the row
-- count it asks for comes from the tightest constraint: a safety budget
-- (derived from the visited-node, frontier-size or degree cap) or the
-- query's LIMIT.  A fetch bound by a budget that comes back full looks the
-- same as a complete one, and every row after it would be an answer over
-- a silent subset, so such a fetch asks for budget + 1 rows and refuses
-- when it gets them.  A fetch bound by LIMIT may fill up, since the query
-- asked for no more.  The search does not use a single SQL statement with
-- a LIMIT on each hop, since that LIMIT cannot tell it truncated.
--
-- The level-by-level search keeps one path per node, so only a shortest
-- path selector runs it; ANY SHORTEST is the shape these budgets are
-- checked on.  A match without a selector walks every path one at a time,
-- and that search is guarded by its own budget of neighbour fetches (12d).
--
-- Setup: a V64Hub node with 1100 V64E relationships, past the per-level
-- budget of 1000, and 50 more under one leaf.  The relationship property
-- {w: 1} in the pattern makes the path-at-a-time search fetch neighbours
-- through SPI whatever the store holds.
-- ============================================================================
SELECT pdb_cypher('CREATE (a:V64Hub {id: 640000})') IS NOT NULL AS v64_hub;
SELECT pdb_cypher('MATCH (a:V64Hub {id: 640000}) UNWIND range(1, 1100) AS i CREATE (a)-[:V64E {w: 1}]->(:V64Leaf {id: 640000 + i})') IS NOT NULL AS v64_leaves;
SELECT pdb_cypher('MATCH (l:V64Leaf {id: 640001}) UNWIND range(1, 50) AS i CREATE (l)-[:V64E {w: 1}]->(:V64Deep {id: 642000 + i})') IS NOT NULL AS v64_deep;

-- 12a: budget-bound fetch overflows -> refusal naming the deriving GUC
--      (cap 500 -> per-level budget 1000 < 1100 rows at depth 1)
SET plexaridb.cypher_supernode_degree_cap = 500;
SELECT pdb_cypher('MATCH p = ANY SHORTEST (a:V64Hub {id: 640000})-[:V64E*1..2 {w: 1}]->(b) RETURN count(b) AS n');
SELECT pdb_cypher('MATCH p = ANY SHORTEST (a:V64Hub {id: 640000})-[:V64E*1..2]->(b) RETURN count(b) AS n');

-- 12b: under the same cap, the query's LIMIT bounds the fetch instead: a
--      full fetch is the bounded read the query asked for, and nothing is
--      refused.  A refusal on every full fetch would get this case wrong.
SELECT pdb_cypher('MATCH p = ANY SHORTEST (a:V64Hub {id: 640000})-[:V64E*1..1 {w: 1}]->(b) WITH b LIMIT 5 RETURN count(b) AS n');

-- 12c: room under the budget -> exact answer across both levels
SET plexaridb.cypher_supernode_degree_cap = 5000;
SELECT pdb_cypher('MATCH p = ANY SHORTEST (a:V64Hub {id: 640000})-[:V64E*1..2 {w: 1}]->(b) RETURN count(b) AS n');

-- 12d: without a selector the path-at-a-time search reads each node's
--      neighbours whole, so the degree cap that refuses the level search
--      leaves it exact (1150).  Its budget is the count of neighbour
--      fetches (plexaridb.cypher_dfs_spi_max_calls): the walk needs 1101,
--      so under a budget of 100 it refuses rather than answer over the
--      nodes it reached; 0 lifts the budget.
SET plexaridb.cypher_supernode_degree_cap = 500;
SELECT pdb_cypher('MATCH (a:V64Hub {id: 640000})-[:V64E*1..2 {w: 1}]->(b) RETURN count(b) AS n');
SELECT pdb_cypher('MATCH (a:V64Hub {id: 640000})-[:V64E*1..2]->(b) RETURN count(b) AS n');
SET plexaridb.cypher_dfs_spi_max_calls = 100;
SELECT pdb_cypher('MATCH (a:V64Hub {id: 640000})-[:V64E*1..2 {w: 1}]->(b) RETURN count(b) AS n');
SET plexaridb.cypher_dfs_spi_max_calls = 0;
SELECT pdb_cypher('MATCH (a:V64Hub {id: 640000})-[:V64E*1..2 {w: 1}]->(b) RETURN count(b) AS n');
RESET plexaridb.cypher_dfs_spi_max_calls;
RESET plexaridb.cypher_supernode_degree_cap;

-- Cleanup (scoped)
SELECT pdb_cypher('MATCH (n:V64Deep) DETACH DELETE n') IS NOT NULL AS v64_deep_gone;
SELECT pdb_cypher('MATCH (n:V64Leaf) DETACH DELETE n') IS NOT NULL AS v64_leaves_gone;
SELECT pdb_cypher('MATCH (n:V64Hub) DETACH DELETE n') IS NOT NULL AS v64_hub_gone;

-- ============================================================================
-- Section 13: a failed parse or plan reports its message intact
--
-- The parser and the planner write their error message into the
-- temporary context they are given, and the caller deletes that context
-- before it raises the error.  The message is copied into the caller's
-- context first; a copy made while the temporary context was still
-- current was freed with it.  A small statement's message survived in
-- the context's first block, which PostgreSQL keeps for reuse, but a
-- statement large enough to need more blocks had its message returned
-- to malloc: the error printed freed memory, and the nested EXISTS
-- below crashed the backend.  Each statement here is large, so its
-- message lands past the first block.
-- ============================================================================
CREATE FUNCTION pg_temp.v635_error(q text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE q;
    RETURN 'ran';
EXCEPTION WHEN OTHERS THEN
    -- The parser's message goes on to print the statement's line: keep
    -- its first line.
    RETURN SQLSTATE || ' ' || split_part(SQLERRM, E'\n', 1);
END $$;

-- The crash reproduction: eighteen nested EXISTS around a syntax error.
SELECT pg_temp.v635_error($q$SELECT pdb_cypher('MATCH (n) WHERE ' || repeat('EXISTS { MATCH (n)-->(m) WHERE ', 18) || 'EXISTS { returnMATCH (n)-->(m) WHERE true }' || repeat(' }', 18) || ' RETURN n')$q$) AS nested_exists;

-- A parse error after a 20,000-element list, through each entry point
-- that parses, and a plan error after the same list.
SELECT entry, pg_temp.v635_error(stmt) AS outcome
FROM (VALUES
    ('pdb_cypher parse',  $q$SELECT pdb_cypher('RETURN [' || repeat('1, ', 20000) || '(')$q$),
    ('pdb_cypher plan',   $q$SELECT pdb_cypher('WITH [' || repeat('1, ', 20000) || '1] AS l RETURN zz')$q$),
    ('profile parse',     $q$SELECT * FROM pdb_cypher_profile('RETURN [' || repeat('1, ', 20000) || '(', '{}')$q$),
    ('profile plan',      $q$SELECT * FROM pdb_cypher_profile('WITH [' || repeat('1, ', 20000) || '1] AS l RETURN zz', '{}')$q$),
    ('labels parse',      $q$SELECT pdb_cypher_labels('RETURN [' || repeat('1, ', 20000) || '(')$q$)
) AS t(entry, stmt)
ORDER BY entry;

-- pdb_cypher_parse_check returns the message as its result.
SELECT split_part(pdb_cypher_parse_check('RETURN [' || repeat('1, ', 20000) || '('), E'\n', 1) AS parse_check;

-- A user-defined function whose stored body does not parse: the message
-- is read when the function is called.  A dotted name reaches the
-- function registry at run time.
INSERT INTO pdb_cypher_udfs (func_name, body, param_count)
VALUES ('v635.bad', '[' || repeat('1, ', 20000) || '1 +', 0);
SELECT pg_temp.v635_error($q$SELECT pdb_cypher('RETURN v635.bad() AS r')$q$) AS udf_body;
DELETE FROM pdb_cypher_udfs WHERE func_name = 'v635.bad';

-- A COLLECT subquery's rows live in the context its body is planned in,
-- and the list it returns points into them until it is flattened into
-- one value; it is flattened before that context is deleted.  20,000
-- strings, and 2,000 maps, read back intact.
SELECT pdb_cypher('CREATE (:V635Collect {k: 1})') IS NOT NULL AS v635_node;
SELECT jsonb_array_length(r -> 'c') AS strings, r -> 'c' ->> 0 AS first, r -> 'c' ->> 19999 AS last
FROM (SELECT pdb_cypher('MATCH (n:V635Collect) RETURN COLLECT { UNWIND range(1, 20000) AS i RETURN ''item-'' + toString(i) } AS c') AS r) s;
SELECT jsonb_array_length(r -> 'c') AS maps, r -> 'c' -> 1999 AS last
FROM (SELECT pdb_cypher('MATCH (n:V635Collect) RETURN COLLECT { UNWIND range(1, 2000) AS i RETURN {k: i, s: ''v'' + toString(i)} } AS c') AS r) s;
SELECT pdb_cypher('MATCH (n:V635Collect) DETACH DELETE n') IS NOT NULL AS v635_gone;

SELECT pdb_cypher('RETURN 7 AS post_parse_errors') IS NOT NULL AS backend_alive_after_parse_errors;

-- ============================================================================
-- Section 14: a failed statement frees its plan context
--
-- A statement is parsed and planned in a context of its own, which the
-- plan cache keeps only when it stores the plan.  The context belongs to
-- the call until then, so an error part way -- here stack depth
-- exceeded, raised while the parser builds a long OR chain -- frees it
-- with the call.  PostgreSQL's pg_backend_memory_contexts counts the
-- plan contexts this backend holds before and after twenty such
-- failures; none is left behind.
-- ============================================================================
CREATE FUNCTION pg_temp.v639_fail(n int, q text) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    failed int := 0;
BEGIN
    FOR i IN 1..n LOOP
        BEGIN
            -- A different alias each time: no statement is the same text.
            PERFORM pdb_cypher(replace(q, '@', i::text));
        EXCEPTION WHEN OTHERS THEN
            -- Counted only for the error this test is about.
            IF SQLSTATE = '54001' THEN
                failed := failed + 1;
            END IF;
        END;
    END LOOP;
    RETURN failed;
END $$;

CREATE TEMP TABLE v639_before AS
SELECT count(*) AS contexts FROM pg_backend_memory_contexts WHERE name = 'CypherPlanCache';

SELECT pg_temp.v639_fail(20, 'RETURN 1' || repeat(' OR 1', 60000) || ' AS r@') AS failed_54001;

SELECT (SELECT count(*) FROM pg_backend_memory_contexts WHERE name = 'CypherPlanCache')
       - (SELECT contexts FROM v639_before) AS plan_contexts_left;

-- ============================================================================
-- Section 15: parse time grows with the statement, not exponentially
--
-- Where a construct reads two ways the parser tries one and, if that
-- fails, the other: a subquery body as MATCH clauses or a full query, a
-- parenthesis as a pattern or an expression.  Each way was read from the
-- start, so a choice nested inside a trial was tried once per enclosing
-- trial, and a short statement nesting such constructs 30 deep would
-- parse for longer than the universe has existed.  Now the full query
-- goes on from the MATCH clauses already read, and a parenthesis keeps
-- the reading decided for it.  Each shape below, 30 deep, parses (or
-- fails with its syntax error) in milliseconds; the bound asserted is
-- loose, so a loaded host does not fail it.  Bodies nested 100 deep
-- parse: MATCH clauses read before the rest of a body do not count
-- toward the clause nesting limit of 64; the stack depth check bounds
-- them.
-- ============================================================================
CREATE FUNCTION pg_temp.v636_parse(q text, OUT result text, OUT fast boolean)
LANGUAGE plpgsql AS $$
DECLARE
    t0 timestamptz := clock_timestamp();
BEGIN
    result := split_part(coalesce(pdb_cypher_parse_check(q), 'no result'), ' at line', 1);
    fast := clock_timestamp() - t0 < interval '5 seconds';
END $$;

SELECT shape, (pg_temp.v636_parse(q)).*
FROM (VALUES
    ('exists, error innermost',
     'MATCH (n) WHERE ' || repeat('EXISTS { MATCH (n)-->(m) WHERE ', 30)
     || 'EXISTS { returnMATCH (n)-->(m) WHERE true }' || repeat(' }', 30) || ' RETURN n'),
    ('exists, WITH after MATCH',
     'MATCH (n) WHERE ' || repeat('EXISTS { MATCH (n)-->(m) WHERE ', 30)
     || 'true' || repeat(' WITH m RETURN m }', 30) || ' RETURN n'),
    ('count, WITH after MATCH',
     'MATCH (n) WHERE ' || repeat('COUNT { MATCH (n)-->(m) WHERE ', 30)
     || 'true' || repeat(' WITH m RETURN m } > 0', 30) || ' RETURN n'),
    ('parentheses and maps, unclosed',
     'RETURN ' || repeat('(({a:', 30) || '1'),
    ('parentheses and maps, closed',
     'RETURN ' || repeat('(({a:', 30) || '1' || repeat('}))', 30) || ' AS r'),
    ('size of parentheses, unclosed',
     'RETURN ' || repeat('size(({a:', 30) || '1'),
    ('match-only bodies 100 deep',
     'MATCH (n) WHERE ' || repeat('EXISTS { MATCH (n)-->(m) WHERE ', 100)
     || 'true' || repeat(' }', 100) || ' RETURN n'),
    ('bodies with WITH 70 deep (held a backend uncancellable)',
     'MATCH (n) WHERE ' || repeat('EXISTS { MATCH (n)-->(m) WHERE ', 70)
     || 'true' || repeat(' WITH m RETURN m }', 70) || ' RETURN n'),
    ('bodies with WITH 100 deep',
     'MATCH (n) WHERE ' || repeat('EXISTS { MATCH (n)-->(m) WHERE ', 100)
     || 'true' || repeat(' WITH m RETURN m }', 100) || ' RETURN n'),
    ('patterns in maps, 30 deep',
     'RETURN ' || repeat('({a: ({a: ', 30) || '1' || repeat('})-->(w)})', 30))
) AS shapes(shape, q);

-- ============================================================================
-- Section 16: planning time grows with the statement, and can be cancelled
--
-- An OPTIONAL MATCH's pattern is planned on the input it shares with the
-- Optional, so the plan is a graph: a pass that followed both children
-- read the input once per path, and k OPTIONAL MATCHes in a row planned
-- in 4^k steps (twenty took seconds, a hundred never finished).  Each
-- pass now visits a node once.  A chain of WITH ... WHERE clauses and a
-- long pattern grow quadratically at most.  The bound asserted is loose,
-- so a loaded host does not fail it.  The shapes match no node, so what
-- is timed is planning.
--
-- The planner checks for interrupts at every node it visits, so
-- statement_timeout ends a statement that plans for long.
-- ============================================================================
CREATE FUNCTION pg_temp.v632_plan(q text, OUT rows bigint, OUT fast boolean)
LANGUAGE plpgsql AS $$
DECLARE
    t0 timestamptz := clock_timestamp();
BEGIN
    SELECT count(*) INTO rows FROM pdb_cypher(q);
    fast := clock_timestamp() - t0 < interval '30 seconds';
END $$;

SELECT shape, (pg_temp.v632_plan(q)).*
FROM (VALUES
    ('3,000 OPTIONAL MATCHes on one input',
     'MATCH (n:V632None) '  -- label-absent: no node matches, so what is timed is planning
     || (SELECT string_agg('OPTIONAL MATCH (n)-->(m' || i || ') ', '') FROM generate_series(1, 3000) i)
     || 'RETURN n'),
    ('3,000 WITH ... WHERE clauses',
     'MATCH (n:V632None) ' || repeat('WITH n WHERE n.k > 0 ', 3000) || 'RETURN n'),  -- label-absent: no node matches, so what is timed is planning
    ('a pattern of 1,000 hops, every end read',
     'MATCH (a:V632None)'  -- label-absent: no node matches, so what is timed is planning
     || (SELECT string_agg('-->(b' || i || ')', '') FROM generate_series(1, 1000) i)
     || ' RETURN '
     || (SELECT string_agg('b' || i || '.x', ', ') FROM generate_series(1, 1000) i))
) AS shapes(shape, q);

-- A statement that would plan for many seconds ends at its timeout, soon
-- after it: before, the timeout was only noticed once planning ended.
CREATE TEMP TABLE v632_t0 AS SELECT clock_timestamp() AS t0;
SET statement_timeout = '300ms';
SELECT count(*) FROM pdb_cypher(
    'MATCH (n:V632None) ' || repeat('WITH n WHERE n.k > 0 ', 8000) || 'RETURN n');  -- label-absent: no node matches; the timeout ends the planning
RESET statement_timeout;
SELECT clock_timestamp() - t0 < interval '10 seconds' AS v632_cancelled_promptly FROM v632_t0;

-- EXPLAIN prints the plan graph with each node once: a node with more than
-- one reader is labelled "#k" where it is printed, and each later reader
-- prints "-> #k".  Printed as a tree, a chain of k OPTIONAL MATCHes printed
-- about 2^k nodes.  A chain of 1,000 prints a few lines per clause, every
-- reference names a label printed above it, and it prints quickly.
CREATE TEMP TABLE v660_t0 AS SELECT clock_timestamp() AS t0;
WITH plan AS (
    SELECT pdb_cypher_explain(
        'MATCH (n:V660None) '  -- label-absent: no node matches; only the plan is printed
        || (SELECT string_agg('OPTIONAL MATCH (n)-->(m' || i || ') ', '') FROM generate_series(1, 1000) i)
        || 'RETURN n') AS t),
lines AS (SELECT l FROM plan, regexp_split_to_table(plan.t, E'\n') AS l),
labels AS (SELECT (regexp_match(l, '^ *#([0-9]+) '))[1] AS k FROM lines),
refs AS (SELECT (regexp_match(l, '^ *-> #([0-9]+)$'))[1] AS k FROM lines)
SELECT (SELECT count(*) FROM lines) BETWEEN 1000 AND 5000 AS v660_lines_linear,
       (SELECT count(*) FROM refs WHERE k IS NOT NULL) >= 1000 AS v660_readers_refer,
       NOT EXISTS (SELECT 1 FROM refs WHERE k IS NOT NULL
                   AND k NOT IN (SELECT k FROM labels WHERE k IS NOT NULL)) AS v660_refs_resolve,
       (SELECT count(*) = count(DISTINCT k) FROM labels WHERE k IS NOT NULL) AS v660_labels_once,
       (SELECT clock_timestamp() - t0 < interval '30 seconds' FROM v660_t0) AS v660_fast;

-- Two OPTIONAL MATCHes on one input: the input and the inner Optional are
-- each printed once, and referred to once by their second reader.
-- The row estimates are left out: they follow the statistics, not the plan's shape.
SELECT regexp_replace(l, ' \[est-rows=[0-9]+\]', '') AS v660_two_optional_line
FROM regexp_split_to_table(pdb_cypher_explain(
    'MATCH (a:V660None) OPTIONAL MATCH (a)-->(b) OPTIONAL MATCH (a)-->(c) RETURN a, b, c'),  -- label-absent: only the plan is printed
    E'\n') AS l
WHERE l ~ '#';
