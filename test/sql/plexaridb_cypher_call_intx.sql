-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests Cypher CALL { ... } IN TRANSACTIONS: the subquery runs in batches,
-- each batch in its own subtransaction.
-- The tests use the label CIT1751, which no other test uses.

-- Load the extension.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: test data
-- ==============================================================================

SELECT pdb_cypher('UNWIND range(1, 10) AS i CREATE (n:CIT1751 {idx: i, processed: false})');

-- 10 nodes exist.
SELECT (pdb_cypher('MATCH (n:CIT1751) RETURN count(n) AS cnt')::jsonb->>'cnt')::int AS node_count;

-- ==============================================================================
-- CALL IN TRANSACTIONS with the default batch size
-- ==============================================================================

SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.processed = true } IN TRANSACTIONS
  RETURN count(n) AS cnt
');

-- Every node was processed.
SELECT (pdb_cypher('MATCH (n:CIT1751) WHERE n.processed = true RETURN count(n) AS cnt')::jsonb->>'cnt')::int AS processed_count;

-- ==============================================================================
-- CALL IN TRANSACTIONS OF n ROWS
-- ==============================================================================

-- Reset the flag.
SELECT pdb_cypher('MATCH (n:CIT1751) CALL { WITH n SET n.batch_done = false } IN TRANSACTIONS RETURN count(n) AS cnt');

-- Process the nodes in batches of 3.
SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.batch_done = true } IN TRANSACTIONS OF 3 ROWS
  RETURN count(n) AS cnt
');

-- Every node was processed.
SELECT (pdb_cypher('MATCH (n:CIT1751) WHERE n.batch_done = true RETURN count(n) AS cnt')::jsonb->>'cnt')::int AS batch_processed;

-- ==============================================================================
-- ON ERROR CONTINUE
-- ==============================================================================

SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.safe = true } IN TRANSACTIONS OF 5 ROWS ON ERROR CONTINUE
  RETURN count(n) AS cnt
');

-- ==============================================================================
-- ON ERROR BREAK
-- ==============================================================================

SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.brk = true } IN TRANSACTIONS OF 4 ROWS ON ERROR BREAK
  RETURN count(n) AS cnt
');

-- ==============================================================================
-- ON ERROR FAIL (the default)
-- ==============================================================================

SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.fail_test = true } IN TRANSACTIONS OF 5 ROWS ON ERROR FAIL
  RETURN count(n) AS cnt
');

-- ==============================================================================
-- REPORT STATUS
-- ==============================================================================

-- REPORT STATUS AS s binds a status per row (the section at the end runs
-- every mode); a unit subquery keeps each row, with its batch's status.
SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.rpt = true } IN TRANSACTIONS OF 5 ROWS ON ERROR CONTINUE REPORT STATUS AS s
  RETURN count(n) AS cnt, count(DISTINCT s.transactionId) AS batches,
         all(c IN collect(s.committed) WHERE c) AS all_committed
');

-- ==============================================================================
-- Batch size of 1 (one transaction per row)
-- ==============================================================================

SELECT pdb_cypher('
  MATCH (n:CIT1751)
  CALL { WITH n SET n.one_by_one = true } IN TRANSACTIONS OF 1 ROWS
  RETURN count(n) AS cnt
');

SELECT (pdb_cypher('MATCH (n:CIT1751) WHERE n.one_by_one = true RETURN count(n) AS cnt')::jsonb->>'cnt')::int AS one_by_one_count;

-- ==============================================================================
-- Cleanup
-- ==============================================================================

SELECT pdb_cypher('MATCH (n:CIT1751) DETACH DELETE n');

-- ==============================================================================
-- A failed batch leaves the statement as it found it.  Under ON ERROR
-- CONTINUE or BREAK every outer row stays, with the subquery's variables
-- null for a batch that failed or (BREAK) never ran, as in Neo4j; the
-- batch's writes and deletes roll back, and the clauses after the CALL
-- read the statement as the normal exit leaves it.  A failed batch must
-- not crash the backend (test/tap/t/026_call_in_tx_errors.pl covers
-- that), drop its outer rows, or keep a delete that rolled back.  The
-- rows here carry labels starting with CIT374.
-- ==============================================================================

-- The failing row at each position.
SELECT p, string_agg((r->>'x') || '/' || (r->>'y'), ' ' ORDER BY o) AS rows
FROM unnest(ARRAY['[0, 1, 2]', '[1, 0, 2]', '[1, 2, 0]']) AS p,
     LATERAL pdb_cypher(format('UNWIND %s AS x CALL { WITH x CREATE (:CIT374A {v: 10 / x}) } '
                               'IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN x, x * 10 AS y', p))
         WITH ORDINALITY AS t(r, o)
GROUP BY p ORDER BY p;
SELECT (pdb_cypher('MATCH (n:CIT374A) RETURN count(n) AS c')::jsonb->>'c')::int AS committed_a;

-- A returning subquery in batches of n rows: a failed batch's rows are null.
SELECT n, string_agg((r->>'i') || ':' || coalesce(r->>'num', 'null'), ' ' ORDER BY o) AS rows
FROM generate_series(1, 4) AS n,
     LATERAL pdb_cypher(format('UNWIND [1, 2, 0, 4, 5] AS i CALL { WITH i CREATE (c:CIT374B {num: 100 / i}) '
                               'RETURN c.num AS num } IN TRANSACTIONS OF %s ROWS ON ERROR CONTINUE '
                               'RETURN i, num', n))
         WITH ORDINALITY AS t(r, o)
GROUP BY n ORDER BY n;
SELECT (pdb_cypher('MATCH (n:CIT374B) RETURN count(n) AS c')::jsonb->>'c')::int AS committed_b;

-- BREAK: the failed batch and those after it run nothing.
SELECT string_agg((r->>'i') || ':' || coalesce(r->>'num', 'null'), ' ' ORDER BY o) AS break_rows
FROM pdb_cypher('UNWIND [1, 2, 0, 4, 5] AS i CALL { WITH i CREATE (c:CIT374F {num: 100 / i}) '
                'RETURN c.num AS num } IN TRANSACTIONS OF 2 ROWS ON ERROR BREAK RETURN i, num')
     WITH ORDINALITY AS t(r, o);
SELECT (pdb_cypher('MATCH (n:CIT374F) RETURN count(n) AS c')::jsonb->>'c')::int AS committed_f;

-- FAIL raises; the batches are subtransactions of the statement's
-- transaction, which rolls back with them.
SELECT pdb_cypher('UNWIND [1, 0, 2] AS i CALL { WITH i CREATE (:CIT374G {num: 100 / i}) } '
                  'IN TRANSACTIONS OF 1 ROWS ON ERROR FAIL RETURN i');

-- A later MATCH reads the rows the CALL committed.
SELECT r FROM pdb_cypher('UNWIND [1, 0, 2] AS i CALL { WITH i CREATE (c:CIT374C {num: 100 / i}) RETURN c } '
                         'IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE WITH i, c MATCH (d:CIT374C) '
                         'RETURN i, c.num AS num, count(d) AS seen ORDER BY i') r;

-- Two writes in a batch that fails at the second: both roll back.
SELECT r FROM pdb_cypher('UNWIND [1, 0, 2] AS i CALL { WITH i CREATE (:CIT374E {k: i}) '
                         'CREATE (:CIT374E {num: 100 / i}) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE '
                         'WITH count(*) AS n MATCH (e:CIT374E) RETURN n, count(e) AS created') r;

-- A delete the failed batch rolls back: the node is there to read again.
SELECT count(*) FROM pdb_cypher('UNWIND range(1, 6) AS i CREATE (:CIT374D {i: i, d: i % 3})');
SELECT r FROM pdb_cypher('MATCH (u:CIT374D) WITH u, u.d AS d ORDER BY u.i '
                         'CALL { WITH u, d DETACH DELETE u WITH d RETURN 10 / d AS q } '
                         'IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE '
                         'WITH count(*) AS n MATCH (w:CIT374D) WITH n, w ORDER BY w.i '
                         'RETURN n, collect(w.i) AS ids') r;

-- The helpers that answer null for a value they cannot read.
SELECT r FROM pdb_cypher($c$RETURN apoc.text.replace('abcb', 'b', 'x') AS ok,
    apoc.text.replace('abc', '(', 'x') AS bad_pattern,
    apoc.text.regexGroups('a1b2', '[a-z]([0-9])') AS groups,
    apoc.text.regexGroups('abc', '(') AS bad_groups,
    apoc.convert.fromJsonMap('{"a": 1}') AS map,
    apoc.convert.fromJsonMap('{bad') AS bad_json,
    toString(datetime({year: 2020, month: 6, day: 1, timezone: 'Europe/Stockholm'})) AS zoned,
    toString(datetime({year: 2020, month: 6, day: 1, timezone: 'Nowhere/Nope'})) AS unknown_zone$c$) r;

SELECT pdb_cypher('MATCH (n) WHERE any(l IN labels(n) WHERE l STARTS WITH ''CIT374'') DETACH DELETE n');

-- ==============================================================================
-- A unit subquery (its body ends without RETURN, or with FINISH) runs for
-- its effects, and every outer row passes through once, whatever the body
-- produced: a body that matches nothing keeps the row, and one that
-- matches several does not repeat it.  The rows here carry labels starting
-- with CIT376; three nodes have k = 1,
-- one has k = 2, none k = 3.
-- ==============================================================================

SELECT count(*) FROM pdb_cypher('UNWIND [1, 1, 1, 2] AS k CREATE (:CIT376 {k: k})');

SELECT q, count(*) AS rows, string_agg(r->>'x', ',' ORDER BY o) AS xs
FROM unnest(ARRAY[
    'UNWIND [1, 2, 3] AS x CALL { WITH x MATCH (n:CIT376Missing {k: x}) SET n.y = 1 } RETURN x',  -- label-absent: the subquery's MATCH finds nothing
    'UNWIND [1, 2, 3] AS x CALL { WITH x MATCH (n:CIT376 {k: x}) SET n.seen = true } RETURN x',
    'UNWIND [1, 2, 3] AS x CALL { WITH x MATCH (n:CIT376 {k: x}) SET n.f = 1 FINISH } RETURN x',
    'UNWIND [1, 2] AS x CALL { WITH x CALL { WITH x MATCH (n:CIT376Missing) SET n.z = 1 } '  -- label-absent: the subquery's MATCH finds nothing
        || 'MATCH (m:CIT376 {k: x}) SET m.w = 1 } RETURN x']) AS q,
     LATERAL pdb_cypher(q) WITH ORDINALITY AS t(r, o)
GROUP BY q ORDER BY q;

-- IN TRANSACTIONS, in batches of several sizes.
SELECT n, count(*) AS rows
FROM generate_series(1, 3) AS g(i),
     LATERAL (SELECT (ARRAY[1, 2, 5])[i] AS n) s,
     LATERAL pdb_cypher(format('UNWIND [1, 2, 3] AS x CALL { WITH x MATCH (n:CIT376 {k: x}) '
                               'SET n.b = %s } IN TRANSACTIONS OF %s ROWS RETURN x', n, n)) r
GROUP BY n ORDER BY n;

-- With no input, one row, whatever the body produced.
SELECT r FROM pdb_cypher('CALL { MATCH (n:CIT376Missing) SET n.z = 1 } RETURN 1 AS one') r;  -- label-absent: the subquery's MATCH finds nothing
SELECT r FROM pdb_cypher('CALL { MATCH (n:CIT376) SET n.v = 1 } RETURN 1 AS one') r;

-- A returning subquery still answers a row per body row.
SELECT count(*) AS returning_rows
FROM pdb_cypher('UNWIND [1, 2, 3] AS x CALL { WITH x MATCH (n:CIT376 {k: x}) RETURN n.k AS k } RETURN x, k');

-- The subquery's effects ran.
SELECT r FROM pdb_cypher('MATCH (n:CIT376) RETURN count(n) AS nodes, '
                         'sum(CASE WHEN n.seen THEN 1 ELSE 0 END) AS seen, '
                         'sum(CASE WHEN n.v = 1 THEN 1 ELSE 0 END) AS v') r;

SELECT pdb_cypher('MATCH (n:CIT376) DETACH DELETE n');

-- ==============================================================================
-- A privilege refusal or a cancel is never swallowed by ON ERROR
-- ==============================================================================
-- ON ERROR CONTINUE and BREAK skip ordinary errors a batch raises, but an
-- audited ACL (access control list) refusal (42501) and a cancel (57014)
-- surface as themselves in every mode, so the refusal reaches the log and
-- is not wrapped as 40000 under FAIL.  Any other error is skipped
-- (CONTINUE), stops the loop (BREAK) or fails it as 40000 (FAIL).  A
-- batch's commit is a released subtransaction of the statement's own
-- transaction, so a refusal that ends the statement takes every batch's
-- writes with it.
CREATE FUNCTION pg_temp.v384_try(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(x::text, ' ' ORDER BY x::text) INTO r FROM pdb_cypher(q) x;
    RETURN coalesce(r, '-');
EXCEPTION WHEN query_canceled OR OTHERS THEN
    RETURN SQLSTATE || ': ' || SQLERRM;
END $$;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9384001, 'V384A', ARRAY['V384A'], '{"i": 1, "k": 1}'),
    (9384002, 'V384A', ARRAY['V384A'], '{"i": 2, "k": 1}'),
    (9384003, 'V384H', ARRAY['V384H'], '{"i": 3, "k": 3}');
SELECT count(pdb_create_edge(9384001, 9384003, 'V384R', '{}'::jsonb)) AS v384_edges;

-- The audited ACL error, in every mode.
SET plexaridb.acl_node_predicate = $$(properties->>'k')::int <> 3$$;
SET plexaridb.acl_traversal_mode = 'error';
SELECT mode, pg_temp.v384_try(format(
    'MATCH (a:V384A) CALL { WITH a MATCH (a)-[:V384R*1..2]->(b) RETURN count(b) AS c } '
    'IN TRANSACTIONS OF 1 ROWS ON ERROR %s RETURN a.i AS a, c', mode)) AS answer
FROM unnest(ARRAY['CONTINUE', 'BREAK', 'FAIL']) AS mode;
-- A batch that writes before the refused one: its write goes with the
-- statement.  (The node it writes has a k the predicate admits: a write
-- the predicate hides is itself refused.)
SELECT pg_temp.v384_try(
    'MATCH (a:V384A) WITH a ORDER BY a.i DESC '
    'CALL { WITH a CREATE (:V384W {i: a.i, k: 1}) WITH a MATCH (a)-[:V384R*1..2]->(b) RETURN count(b) AS c } '
    'IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN a.i AS a, c') AS answer;
SELECT count(*) AS v384_written FROM pdb_nodes WHERE node_type = 'V384W';
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;

-- A scope refusal: pdb_sql text reading the session's identity under a
-- tenant, in every mode.
SET plexaridb.tenant_id = 't384';
SELECT mode, pg_temp.v384_try(format(
    'UNWIND [1, 2] AS x CALL { WITH x MATCH (n:V384A) WHERE id(n) IN pdb_sql(''SELECT 9384001 WHERE session_user IS NOT NULL'') '
    'RETURN count(n) AS c } IN TRANSACTIONS OF 1 ROWS ON ERROR %s RETURN x, c', mode)) AS answer
FROM unnest(ARRAY['CONTINUE', 'BREAK', 'FAIL']) AS mode;
RESET plexaridb.tenant_id;

-- Any other error: skipped, the loop stopped, or failed as 40000.
SELECT mode, pg_temp.v384_try(format(
    'UNWIND [1, 0, 2] AS x CALL { WITH x CREATE (:V384D {v: 10 / x}) } '
    'IN TRANSACTIONS OF 1 ROWS ON ERROR %s RETURN x', mode)) AS answer
FROM unnest(ARRAY['CONTINUE', 'BREAK', 'FAIL']) AS mode;
SELECT pg_temp.v384_try(
    'UNWIND [1, 0, 2] AS x CALL { WITH x CREATE (:V384E {v: 10 / x}) } '
    'IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE REPORT STATUS AS s '
    'RETURN x, s.committed AS committed, s.errorMessage AS error') AS answer;
SELECT count(*) AS v384_continued FROM pdb_nodes WHERE node_type = 'V384E';

-- apoc.periodic.iterate: a refusal in a batch, or the statement's timeout,
-- ends the loop; another error is counted.
CREATE FUNCTION pg_temp.v384_refuse(x int) RETURNS int LANGUAGE plpgsql AS $$
BEGIN
    IF x = 2 THEN
        RAISE insufficient_privilege USING MESSAGE = 'refused in batch 2';
    END IF;
    RETURN 10 / (x - 3);
END $$;
CREATE FUNCTION pg_temp.v384_periodic(action text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT format('batches %s, errors %s', batches, errors) INTO r
    FROM apoc_periodic_iterate('SELECT x FROM generate_series(1, 4) AS x', action, '{"batchSize": 1}');
    RETURN r;
EXCEPTION WHEN query_canceled OR OTHERS THEN
    RETURN SQLSTATE || ': ' || SQLERRM;
END $$;
SELECT pg_temp.v384_periodic('SELECT pg_temp.v384_refuse($x)') AS refused;
SELECT pg_temp.v384_periodic('SELECT 10 / ($x - 3)') AS counted;
SET statement_timeout = '300ms';
SELECT pg_temp.v384_periodic('SELECT pg_sleep(0.5)') AS timed_out;
RESET statement_timeout;

DELETE FROM pdb_edges WHERE edge_type = 'V384R';
DELETE FROM pdb_nodes WHERE node_type IN ('V384A', 'V384H', 'V384W', 'V384D', 'V384E');

-- ==============================================================================
-- No SQL function swallows a privilege refusal, a cancel or a rollback
-- ==============================================================================
-- Every EXCEPTION block in a function body whose handler is broad (OTHERS,
-- or a class that holds 42501, 57014 or 40xxx) starts with
--   WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
-- so those surface as themselves; any other error keeps its handler.
-- scripts/check-error-swallow.sh holds the SQL tree to it; the
-- query at the end holds the installed functions to it.
CREATE FUNCTION pg_temp.v404_sql(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE 'SELECT string_agg(x::text, '' '' ORDER BY x::text) FROM (' || q || ') x' INTO r;
    RETURN coalesce(r, '-');
EXCEPTION WHEN query_canceled OR OTHERS THEN
    RETURN SQLSTATE || ': ' || SQLERRM;
END $$;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9404001, 'V404A', ARRAY['V404A'], '{"i": 1, "k": 1}'),
    (9404003, 'V404H', ARRAY['V404H'], '{"i": 3, "k": 3}');
SELECT count(pdb_create_edge(9404001, 9404003, 'V404R', '{}'::jsonb)) AS v404_edges;
SELECT count(*) AS v404_log_before FROM pdb_query_log \gset

-- The audited ACL error: apoc.cypher.runMany (from SQL and through CALL),
-- a refused CREATE through it, pdb_merge_batch and pdb_cypher_timed all
-- raise 42501, as pdb_cypher does.
SET plexaridb.acl_node_predicate = $$(properties->>'k')::int <> 3$$;
SET plexaridb.acl_traversal_mode = 'error';
SELECT pg_temp.v404_sql($q$SELECT * FROM pdb_cypher('MATCH (a:V404A)-[:V404R*1..2]->(b) RETURN b')$q$) AS cypher;
SELECT pg_temp.v404_sql($q$SELECT "row" FROM apoc_cypher_runmany('MATCH (a:V404A)-[:V404R*1..2]->(b) RETURN b')$q$) AS runmany;
SELECT pg_temp.v404_sql($q$SELECT * FROM pdb_cypher('CALL apoc.cypher.runMany(''MATCH (a:V404A)-[:V404R*1..2]->(b) RETURN b'', {}) YIELD row RETURN row')$q$) AS runmany_call;
SELECT pg_temp.v404_sql($q$SELECT "row" FROM apoc_cypher_runmany('CREATE (:V404W {k: 3})')$q$) AS runmany_create;
SELECT count(*) AS v404_hidden_written FROM pdb_nodes WHERE node_type = 'V404W';
SELECT pg_temp.v404_sql($q$SELECT pdb_merge_batch('["MATCH (a:V404A)-[:V404R*1..2]->(b) RETURN b"]')$q$) AS merge_batch;
SELECT pg_temp.v404_sql($q$SELECT pdb_cypher_timed('MATCH (a:V404A)-[:V404R*1..2]->(b) RETURN b') ->> 'status'$q$) AS cypher_timed;
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;
-- Another error keeps its handler: runMany yields nothing, the batch and
-- the timed call report it.
SELECT pg_temp.v404_sql($q$SELECT "row" FROM apoc_cypher_runmany('RETURN 1 / 0')$q$) AS runmany_other;
SELECT pg_temp.v404_sql($q$SELECT pdb_merge_batch('["RETURN 1 / 0"]') -> 'failed'$q$) AS merge_batch_other;
SELECT pg_temp.v404_sql($q$SELECT pdb_cypher_timed('RETURN 1 / 0') ->> 'status'$q$) AS cypher_timed_other;
-- The refusal leaves no log row; the other error leaves one.
SELECT count(*) - :v404_log_before AS v404_log_rows FROM pdb_query_log;

-- The statement's timeout: pdb_cypher_timed raises 57014 instead of
-- answering timed_out.  Its own p_timeout_ms does not bound the call; when
-- set, it only raises a warning.
SET statement_timeout = '300ms';
SELECT pg_temp.v404_sql($q$SELECT pdb_cypher_timed('UNWIND range(1, 9000000) AS x WITH x WHERE x % 7 = 0 RETURN count(x)') ->> 'status'$q$) AS cypher_timed_timeout;
SET statement_timeout = '300ms';
SELECT pg_temp.v404_sql($q$SELECT "row" FROM apoc_cypher_runmany('UNWIND range(1, 9000000) AS x WITH x WHERE x % 7 = 0 RETURN count(x)')$q$) AS runmany_timeout;
SET statement_timeout = '300ms';
SELECT pg_temp.v404_sql($q$SELECT pdb_merge_batch('["UNWIND range(1, 9000000) AS x WITH x WHERE x % 7 = 0 RETURN count(x)"]')$q$) AS merge_batch_timeout;
RESET statement_timeout;
SELECT count(*) AS v404_timed_out_rows FROM pdb_query_log WHERE status = 'timed_out';
SELECT pdb_cypher_timed('RETURN 1', 1000, 5000) ->> 'status' AS timed_with_timeout_arg;

-- Other function shapes, each under a refusal raised inside it.  A function
-- that returns a result JSON: pdb_bulk_execute reports 1 / 0 in its result
-- and raises the refusal.
SELECT result FROM pdb_bulk_execute(ARRAY['SELECT 1 / 0']);
SELECT pg_temp.v404_sql($q$SELECT row_count FROM pdb_bulk_execute(ARRAY['SELECT 1',
    'DO $x$ BEGIN RAISE insufficient_privilege USING MESSAGE = ''refused inside''; END $x$'])$q$) AS bulk_execute;
-- A function that warns and goes on: pdb_cleanup_temp_graphs drops an
-- orphaned temporary graph, which the tenant guard refuses: the refusal
-- ends the call and the orphan stays listed.
SELECT pdb_create_graph('v404tmp') IS NOT NULL AS v404_graph;
INSERT INTO pdb_temp_graphs (graph_id, graph_name, session_id)
    SELECT graph_id, 'v404tmp', 'v404-no-session' FROM pdb_graphs WHERE graph_name = 'v404tmp';
SET plexaridb.tenant_id = 't404';
SELECT pg_temp.v404_sql('SELECT pdb_cleanup_temp_graphs()') AS cleanup_temp_graphs;
RESET plexaridb.tenant_id;
SELECT count(*) AS v404_orphan_listed FROM pdb_temp_graphs WHERE graph_name = 'v404tmp';
DELETE FROM pdb_temp_graphs WHERE graph_name = 'v404tmp';
SELECT pdb_drop_graph('v404tmp') IS NOT NULL AS v404_graph_dropped;
-- Forgetting a live session does not orphan its temporary graphs: cleanup
-- drops a graph only once the backend that created it has exited too.
SELECT _pdb_session_connect('v91-live', '', '');
SELECT graph_name FROM pdb_create_temp_graph('v91tmp');
SELECT _pdb_session_forget('v91-live');
SELECT pdb_cleanup_temp_graphs() AS cleaned_while_backend_runs;
SELECT count(*) AS v91_kept FROM pdb_temp_graphs WHERE session_id = 'v91-live';
UPDATE pdb_temp_graphs SET backend_pid = 0 WHERE session_id = 'v91-live';
SELECT pdb_cleanup_temp_graphs() AS cleaned_after_backend_exits;
SELECT count(*) AS v91_kept FROM pdb_temp_graphs WHERE session_id = 'v91-live';
SELECT count(*) AS v91_graph_left FROM pdb_graphs WHERE graph_name = '_temp_v91-live_v91tmp';
-- Dropping one early, and the disconnect hook, drop the graph: the
-- registry row goes with it.
SELECT _pdb_session_connect('v91-end', '', '');
SELECT graph_name FROM pdb_create_temp_graph('early');
SELECT pdb_drop_temp_graph('early') AS dropped_early;
SELECT graph_name FROM pdb_create_temp_graph('at_end');
SELECT _pdb_session_disconnect('v91-end') AS hooks_run;
SELECT _pdb_session_forget('v91-end');
SELECT count(*) AS v91_graphs_left FROM pdb_graphs WHERE graph_name LIKE '\_temp\_v91-end\_%';
SELECT count(*) AS v91_listed FROM pdb_temp_graphs WHERE session_id = 'v91-end';
RESET pdb.session_id;
-- A function that wraps errors: pdb_import_nodes_csv reports a COPY error
-- in its own message (P0001), but a role that may not read server files
-- gets 42501.
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_v404;
RESET client_min_messages;
CREATE ROLE pdb_test_v404;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_v404;
SET ROLE pdb_test_v404;
SELECT pg_temp.v404_sql($q$SELECT imported_count FROM plexaridb.pdb_import_nodes_csv('/nonexistent/v404.csv', 'V404I')$q$) AS import_nodes_csv;
RESET ROLE;
SELECT pg_temp.v404_sql($q$SELECT imported_count FROM pdb_import_nodes_csv('/nonexistent/v404.csv', 'V404I')$q$) AS import_nodes_csv_other;
-- The mapped graph trigger removal: an unowned source table aborts the
-- removal (a dropped source table is skipped: the drop removed its OID,
-- so it is not counted).
CREATE TABLE public.v404_src (id int PRIMARY KEY, name text);
CREATE TABLE public.v404_gone (id int PRIMARY KEY);
INSERT INTO pdb_graphs (graph_name) VALUES ('v404ag');
INSERT INTO pdb_mapped_graph_mappings (graph_id, graph_name, mapping_type, source_schema, source_table, source_oid)
    SELECT graph_id, 'v404ag', 'node', 'public', t, ('public.' || t)::regclass::oid
      FROM pdb_graphs, unnest(ARRAY['v404_src', 'v404_gone']) t
     WHERE graph_name = 'v404ag';
DROP TABLE public.v404_gone;
-- The role owns the graph, not the table: the graph's check passes and the
-- table's refuses.
INSERT INTO pdb_mapped_graph_owner (graph_id, owner_oid, owner_name)
    SELECT graph_id, 'pdb_test_v404'::regrole::oid, 'pdb_test_v404' FROM pdb_graphs WHERE graph_name = 'v404ag';
CREATE FUNCTION pg_temp.v404_noop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$;
DO $$ BEGIN
    EXECUTE format('CREATE TRIGGER %I AFTER INSERT ON public.v404_src FOR EACH STATEMENT EXECUTE FUNCTION pg_temp.v404_noop()',
                   '_pdb_vchange_' || (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v404ag') || '_public_v404_src_ins');
END $$;
GRANT SELECT ON pdb_mapped_graph_mappings TO pdb_test_v404;
SET ROLE pdb_test_v404;
SET client_min_messages = warning;
SELECT pg_temp.v404_sql($q$SELECT plexaridb.pdb_mapped_graph_uninstall_triggers('v404ag')$q$) AS uninstall_unowned;
RESET client_min_messages;
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_mapped_graph_uninstall_triggers('v404ag') AS uninstall_owner;
RESET client_min_messages;
SELECT count(*) AS v404_triggers_left FROM pg_trigger WHERE tgrelid = 'public.v404_src'::regclass;
REVOKE ALL ON pdb_mapped_graph_mappings FROM pdb_test_v404;
DELETE FROM pdb_mapped_graph_mappings WHERE graph_name = 'v404ag';
DELETE FROM pdb_graphs WHERE graph_name = 'v404ag';
DROP TABLE public.v404_src;
REVOKE USAGE ON SCHEMA plexaridb FROM pdb_test_v404;
DROP ROLE pdb_test_v404;

-- The count triggers re-raise too: relationship writes under a tenant, a
-- user and the ACL error mode keep the type and triple counts in step with
-- the relationships.
CREATE TEMP VIEW v404_counts AS
SELECT (SELECT count(*) FROM pdb_edges WHERE edge_type IN ('V404E', 'V404F')) AS edges,
       (SELECT coalesce(sum(count), 0) FROM pdb_edge_type_counts WHERE edge_type IN ('V404E', 'V404F')) AS type_counts,
       (SELECT coalesce(sum(count), 0) FROM pdb_edge_type_counts WHERE edge_type = 'V404F') AS retyped,
       (SELECT coalesce(sum(count), 0) FROM pdb_triple_counts WHERE rel_type IN ('V404E', 'V404F')) AS triple_counts;
CREATE FUNCTION pg_temp.v404_rel_writes(lbl text) RETURNS SETOF text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pdb_cypher(format('CREATE (a:%1$s {k: 1})-[:V404E {w: 0}]->(b:%1$s {k: 1})', lbl));
    RETURN NEXT 'created ' || (SELECT row(c.*)::text FROM v404_counts c);
    PERFORM pdb_cypher(format('MATCH (:%1$s)-[r:V404E]->(:%1$s) SET r.w = 1', lbl));
    UPDATE pdb_edges SET edge_type = 'V404F' WHERE edge_type = 'V404E';
    RETURN NEXT 'updated ' || (SELECT row(c.*)::text FROM v404_counts c);
    PERFORM pdb_cypher(format('MATCH (:%1$s)-[r:V404F]->(:%1$s) DELETE r', lbl));
    RETURN NEXT 'deleted ' || (SELECT row(c.*)::text FROM v404_counts c);
END $$;
SET plexaridb.tenant_id = 't404';
SELECT pg_temp.v404_rel_writes('V404T') AS under_tenant;
RESET plexaridb.tenant_id;
SET plexaridb.current_user_id = 'u404';
SELECT pg_temp.v404_rel_writes('V404U') AS under_user;
RESET plexaridb.current_user_id;
SET plexaridb.acl_node_predicate = $$(properties->>'k')::int <> 3$$;
SET plexaridb.acl_traversal_mode = 'error';
SELECT pg_temp.v404_rel_writes('V404C') AS under_acl_error;
RESET plexaridb.acl_traversal_mode;
RESET plexaridb.acl_node_predicate;

-- The installed functions: every PL/pgSQL function in the plexaridb
-- schema with a broad handler has the re-raise line first in each such
-- block (a rough count over prosrc; the static check parses the files).
WITH f AS (
    SELECT p.oid::regprocedure AS fn, regexp_replace(p.prosrc, '--[^\n]*', '', 'g') AS src
      FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
     WHERE p.pronamespace = 'plexaridb'::regnamespace AND l.lanname = 'plpgsql'
), c AS (
    SELECT fn,
           (SELECT count(*) FROM regexp_matches(src,
               $r$\m(when|or)\s+(others|syntax_error_or_access_rule_violation|operator_intervention|sqlstate\s+'(42|57|40)[0-9a-z]{3}')\M$r$, 'gi')) AS broad,
           (SELECT count(*) FROM regexp_matches(src,
               $r$\mexception\s+when\s+insufficient_privilege\s+or\s+query_canceled\s+or\s+transaction_rollback\s+then\s+raise\s*;\s*when\M$r$, 'gi')) AS guarded
      FROM f
)
SELECT count(*) FILTER (WHERE guarded > 0) >= 60 AS v404_guarded_functions,
       string_agg(fn::text, ', ' ORDER BY fn::text) FILTER (WHERE broad > guarded) AS v404_unguarded
  FROM c;

DELETE FROM pdb_edges WHERE edge_type IN ('V404R', 'V404E', 'V404F');
DELETE FROM pdb_nodes WHERE node_type IN ('V404A', 'V404H', 'V404W', 'V404T', 'V404U', 'V404C');

-- ==============================================================================
-- REPORT STATUS AS s: Neo4j's status map per row -- started, committed,
-- transactionId (one per batch) and errorMessage -- under ON ERROR CONTINUE
-- and BREAK, the only modes it takes; no summary row.  transactionId's text
-- is the server's, so the rows show whether it is there and how many
-- batches share one.
-- ==============================================================================
-- CONTINUE: the failed batch's row did not commit and carries the error.
SELECT x FROM pdb_cypher(
    'UNWIND [1, 0, 2] AS x CALL { WITH x RETURN 10 / x AS y } '
    'IN TRANSACTIONS OF 1 ROW ON ERROR CONTINUE REPORT STATUS AS s '
    'RETURN x, y, s.started AS started, s.committed AS committed, '
    's.errorMessage AS error, s.transactionId IS NOT NULL AS has_tx, keys(s) AS keys') x;
-- BREAK: the rows after the failed batch never started, and have no
-- transaction.
SELECT x FROM pdb_cypher(
    'UNWIND [1, 0, 2] AS x CALL { WITH x RETURN 10 / x AS y } '
    'IN TRANSACTIONS OF 1 ROW ON ERROR BREAK REPORT STATUS AS s '
    'RETURN x, y, s.started AS started, s.committed AS committed, '
    's.errorMessage AS error, s.transactionId IS NOT NULL AS has_tx') x;
-- OF 2 ROWS: a batch's rows share its transaction; a failed batch fails
-- each of its rows.
SELECT pdb_cypher(
    'UNWIND [1, 0, 2, 3] AS x CALL { WITH x RETURN 10 / x AS y } '
    'IN TRANSACTIONS OF 2 ROWS ON ERROR CONTINUE REPORT STATUS AS s '
    'WITH s.transactionId AS tx, collect(x) AS xs, collect(s.committed) AS committed '
    'RETURN xs, committed ORDER BY xs[0]') AS batches;
-- A subquery that returns several rows repeats its row's status.
SELECT x FROM pdb_cypher(
    'UNWIND [1, 2] AS x CALL { WITH x UNWIND [x, x] AS z RETURN z } '
    'IN TRANSACTIONS OF 1 ROW ON ERROR CONTINUE REPORT STATUS AS s '
    'RETURN x, z, s.committed AS committed') x;
-- A writing subquery: the failed batch's write is rolled back, the others
-- stay.
SELECT x FROM pdb_cypher(
    'UNWIND [1, 0, 2] AS x CALL { WITH x CREATE (:V429W {v: 10 / x}) } '
    'IN TRANSACTIONS OF 1 ROW ON ERROR CONTINUE REPORT STATUS AS s '
    'RETURN x, s.committed AS committed') x;
SELECT count(*) AS v429_written FROM pdb_nodes WHERE node_type = 'V429W';
-- No summary row: the rows are the input's.
SELECT pdb_cypher(
    'UNWIND [1, 2, 3] AS x CALL { WITH x RETURN x AS z } '
    'IN TRANSACTIONS OF 1 ROW ON ERROR CONTINUE REPORT STATUS AS s RETURN count(*) AS n') AS v429_rows;
-- Refused, as Neo4j refuses them: REPORT STATUS under FAIL or with no ON
-- ERROR, without AS, and under a name already bound.
SELECT pg_temp.v384_try(
    'UNWIND [1] AS x CALL { WITH x RETURN x AS z } IN TRANSACTIONS OF 1 ROW '
    'ON ERROR FAIL REPORT STATUS AS s RETURN x') AS v429_fail_mode;
SELECT pg_temp.v384_try(
    'UNWIND [1] AS x CALL { WITH x RETURN x AS z } IN TRANSACTIONS '
    'REPORT STATUS AS s RETURN x') AS v429_no_mode;
SELECT pg_temp.v384_try(
    'UNWIND [1] AS x CALL { WITH x RETURN x AS z } IN TRANSACTIONS OF 1 ROW '
    'ON ERROR CONTINUE REPORT STATUS RETURN x') AS v429_no_name;
SELECT pg_temp.v384_try(
    'UNWIND [1] AS x CALL { WITH x RETURN x AS z } IN TRANSACTIONS OF 1 ROW '
    'ON ERROR CONTINUE REPORT STATUS AS x RETURN x') AS v429_bound_name;
DELETE FROM pdb_nodes WHERE node_type = 'V429W';
