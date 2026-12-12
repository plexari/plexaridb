-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_sql(): an SQL subquery as the right side of a Cypher IN
--
-- Tests `WHERE id(n) IN pdb_sql('SELECT ...')` — the planner pushes
-- the caller's SQL subquery into ScanNodes so PostgreSQL runs the
-- semi-join inside one query, with no join in the application.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- The data uses node ids 90001-90010 and IISQL_ names, and the setup
-- below removes only those.
DELETE FROM pdb_edges WHERE edge_type = 'IISQL_KNOWS';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 90000 AND 90100;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 90000 AND 90100;
DROP TABLE IF EXISTS iisql_purchases;

-- 10 Persons, plus a relational table marking 4 of them as recent.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT 90000 + i, 'IISQL_Person', ARRAY['IISQL_Person']::text[],
       jsonb_build_object('name', 'p' || i), 1
FROM generate_series(1, 10) AS i;

CREATE TABLE iisql_purchases (user_id BIGINT PRIMARY KEY, recent BOOLEAN);
INSERT INTO iisql_purchases VALUES
    (90001, TRUE), (90003, TRUE), (90005, TRUE), (90007, TRUE),  -- 4 recent
    (90002, FALSE), (90004, FALSE), (90006, FALSE), (90008, FALSE),
    (90009, FALSE), (90010, FALSE);

-- ============================================================================
-- §1: EXPLAIN shows [id-in-sql] annotation and no Filter above ScanNodes
-- ============================================================================
SELECT * FROM pdb_cypher(
  'EXPLAIN MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent") RETURN id(n) AS id'
);

-- ============================================================================
-- §2: Returns the same set as the SRF + SQL-semi-join pattern
-- ============================================================================
-- The pushed-down form: id(n) IN pdb_sql(...)
SELECT count(*) AS new_count FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent") RETURN id(n) AS id'
);

-- The reference: Cypher returns every row and SQL does the semi-join
SELECT count(*) AS old_count FROM pdb_cypher(
  'MATCH (n:IISQL_Person) RETURN id(n) AS id'
) AS cy
WHERE ((cy) ->> 'id')::bigint IN (SELECT user_id FROM iisql_purchases WHERE recent);

-- ============================================================================
-- §3: Identifiable rows come back (sanity check; ordered for determinism)
-- ============================================================================
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent") RETURN id(n) AS id'
) AS cy
ORDER BY id;

-- ============================================================================
-- §4: Composes with traversal — count friends only for recent users
-- ============================================================================
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
VALUES (90100001, 90001, 90002, 'IISQL_KNOWS', 1),
       (90100002, 90001, 90003, 'IISQL_KNOWS', 1),
       (90100003, 90003, 90005, 'IISQL_KNOWS', 1),
       (90100004, 90005, 90007, 'IISQL_KNOWS', 1),
       (90100005, 90007, 90009, 'IISQL_KNOWS', 1),
       (90100006, 90002, 90004, 'IISQL_KNOWS', 1);   -- non-recent, should be excluded

SELECT cy ->> 'id'      AS id,
       cy ->> 'friends' AS friends
FROM pdb_cypher(
  'MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent") RETURN id(n) AS id, count(f) AS friends'
) AS cy
ORDER BY (cy ->> 'id')::bigint;

-- ============================================================================
-- §5: Empty result set from the subquery → empty Cypher result
-- ============================================================================
SELECT count(*) AS empty_subq FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent AND user_id < 0") RETURN id(n) AS id'
);

-- ============================================================================
-- §6: Subquery with WHERE expression composes correctly (no escaping issues)
-- ============================================================================
SELECT count(*) AS users_in_first_half FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE user_id < 90006") RETURN id(n) AS id'
);

-- ============================================================================
-- §7: dst form — id(b) IN pdb_sql() pushes into the Expand's JOIN
-- ============================================================================
-- EXPLAIN should show [dst-id-in-sql] on the Expand and no Filter above it.
-- the Expand's row estimate follows the graph store's statistics, which
-- the rest of the database moves: masked
SELECT regexp_replace(p::text, '(Expand\([^)]*) \[est-rows=\d+\]', '\1 [est-rows=N]') AS pdb_cypher
  FROM pdb_cypher(
  'EXPLAIN MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) WHERE id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent") RETURN id(a) AS aid, id(b) AS bid'
) p;

-- The dst-pushed query and the SRF + SQL semi-join produce the same set.
-- Recent users (90001, 90003, 90005, 90007) — the friend nodes our edges
-- point to.  Only edges where to_node is recent should match.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) WHERE id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent") RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- Same set via the SRF + SQL semi-join (Cypher first, SQL filter after)
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid'
) AS cy
WHERE ((cy) ->> 'bid')::bigint IN (SELECT user_id FROM iisql_purchases WHERE recent)
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- ============================================================================
-- §8: src and dst filters compose
-- ============================================================================
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b)
   WHERE id(a) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
     AND id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
   RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- ============================================================================
-- §9: NOT (id(n) IN pdb_sql(...)) — anti-join form
-- ============================================================================
-- EXPLAIN should show [id-not-in-sql] / [dst-id-not-in-sql].
SELECT * FROM pdb_cypher(
  'EXPLAIN MATCH (n:IISQL_Person) WHERE NOT (id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")) RETURN id(n) AS id'
);

-- the Expand's row estimate follows the graph store's statistics, which
-- the rest of the database moves: masked
SELECT regexp_replace(p::text, '(Expand\([^)]*) \[est-rows=\d+\]', '\1 [est-rows=N]') AS pdb_cypher
  FROM pdb_cypher(
  'EXPLAIN MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) WHERE NOT (id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")) RETURN id(a) AS aid, id(b) AS bid'
) p;

-- Set parity vs SRF + SQL anti-join (src form).  The 4 recent are
-- 90001/90003/90005/90007; NOT IN should return the other 6.
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE NOT (id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")) RETURN id(n) AS id'
) AS cy
ORDER BY id;

SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) RETURN id(n) AS id'
) AS cy
WHERE ((cy) ->> 'id')::bigint NOT IN (SELECT user_id FROM iisql_purchases WHERE recent)
ORDER BY id;

-- Dst-form NOT IN.  Edges from §4 are still in place:
--   90001→90002, 90001→90003, 90003→90005, 90005→90007, 90007→90009,
--   90002→90004
-- Recent users are {90001,90003,90005,90007}.  NOT IN on the dst side
-- keeps edges whose destination is NOT recent: 90001→90002,
-- 90007→90009, 90002→90004.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) WHERE NOT (id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")) RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- Set parity vs SRF + NOT IN
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid'
) AS cy
WHERE ((cy) ->> 'bid')::bigint NOT IN (SELECT user_id FROM iisql_purchases WHERE recent)
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- ============================================================================
-- §10: AND-combined positive on src + negated on dst
--   Source must be recent; destination must NOT be recent.
--   Recent edges with non-recent dst: 90001→90002 (src recent, dst not),
--   90007→90009 (src recent, dst not).
-- ============================================================================
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b)
   WHERE id(a) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
     AND NOT (id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent"))
   RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- ============================================================================
-- §11: Property-form — n.<prop> IN pdb_sql(...) for FK-style joins
-- ============================================================================
-- Update Persons with an email property and create a relational table
-- referencing those emails (typical "users + email_index" pattern).
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{email}',
                                             to_jsonb('user' || node_id || '@example.com'))
WHERE node_id BETWEEN 90000 AND 90100;

DROP TABLE IF EXISTS iisql_email_index;
CREATE TABLE iisql_email_index (email TEXT PRIMARY KEY, verified BOOLEAN);
INSERT INTO iisql_email_index VALUES
    ('user90001@example.com', TRUE),
    ('user90003@example.com', TRUE),
    ('user90005@example.com', FALSE),
    ('user90007@example.com', TRUE);   -- 3 verified, 1 not

-- EXPLAIN should show [pushdown] on ScanNodes (predicate consumed).
SELECT * FROM pdb_cypher(
  'EXPLAIN MATCH (n:IISQL_Person) WHERE n.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified") RETURN id(n) AS id'
);

-- Set parity: pushed vs SRF + SQL semi-join
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE n.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified") RETURN id(n) AS id'
) AS cy
ORDER BY id;

SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) RETURN id(n) AS id, n.email AS email'
) AS cy
WHERE (cy ->> 'email') IN (SELECT email FROM iisql_email_index WHERE verified)
ORDER BY id;

-- ============================================================================
-- §12: Property-form on Expand dst — b.<prop> IN pdb_sql(...)
-- ============================================================================
-- Edges already loaded from §4 (IISQL_KNOWS).  Filter the destinations
-- whose email is verified.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) WHERE b.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified") RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- ============================================================================
-- §13: $param-bound SQL — pdb_sql($p) instead of pdb_sql('literal')
-- ============================================================================
-- The user passes the SQL text via pdb_cypher's params map.  Lets one
-- cached Cypher template serve many filter shapes without
-- string-concatenating into the Cypher text.

-- 13a: id-form with $param
SELECT * FROM pdb_cypher(
  'EXPLAIN MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql($mysql) RETURN id(n) AS id',
  jsonb_build_object('mysql', 'SELECT user_id FROM iisql_purchases WHERE recent')
);

SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql($mysql) RETURN id(n) AS id',
  jsonb_build_object('mysql', 'SELECT user_id FROM iisql_purchases WHERE recent')
) AS cy
ORDER BY id;

-- 13b: same template, different param value (cache reuse)
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql($mysql) RETURN id(n) AS id',
  jsonb_build_object('mysql', 'SELECT user_id FROM iisql_purchases WHERE NOT recent')
) AS cy
ORDER BY id;

-- 13c: property-form with $param.  Re-create the email reference.
UPDATE pdb_nodes SET properties = jsonb_set(properties, '{email}',
                                             to_jsonb('user' || node_id || '@example.com'))
WHERE node_id BETWEEN 90000 AND 90100;
DROP TABLE IF EXISTS iisql_email_index;
CREATE TABLE iisql_email_index (email TEXT PRIMARY KEY, verified BOOLEAN);
INSERT INTO iisql_email_index VALUES
    ('user90001@example.com', TRUE),
    ('user90003@example.com', TRUE),
    ('user90007@example.com', TRUE);

SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE n.email IN pdb_sql($emls) RETURN id(n) AS id',
  jsonb_build_object('emls', 'SELECT email FROM iisql_email_index WHERE verified')
) AS cy
ORDER BY id;

-- 13d: error cases — clear messages, not silently wrong rows
DO $$
BEGIN
  PERFORM count(*) FROM pdb_cypher(
    'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql($missing) RETURN id(n)'
  );
  RAISE NOTICE 'expected error did not fire (missing params)';
EXCEPTION WHEN undefined_parameter THEN
  RAISE NOTICE 'no-params correctly rejected';
END
$$;

DO $$
BEGIN
  PERFORM count(*) FROM pdb_cypher(
    'MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql($mysql) RETURN id(n)',
    jsonb_build_object('mysql', 42)
  );
  RAISE NOTICE 'expected error did not fire (wrong type)';
EXCEPTION WHEN datatype_mismatch THEN
  RAISE NOTICE 'non-string param correctly rejected';
END
$$;

-- ============================================================================
-- §14: NOT (n.<prop> IN pdb_sql(...)) — property-form anti-join
-- ============================================================================
-- After §13c, iisql_email_index holds {90001,90003,90007} as verified.
-- The other 7 Persons (90002,90004,90005,90006,90008,90009,90010) should
-- come back from a NOT-IN query.  Edges from §4 are still loaded.

-- EXPLAIN should show [pushdown] on ScanNodes and no Filter above it.
SELECT * FROM pdb_cypher(
  'EXPLAIN MATCH (n:IISQL_Person) WHERE NOT (n.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified")) RETURN id(n) AS id'
);

-- 14a: src-side, literal pdb_sql arg.  Set parity vs SRF + NOT IN.
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE NOT (n.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified")) RETURN id(n) AS id'
) AS cy
ORDER BY id;

SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) RETURN id(n) AS id, n.email AS email'
) AS cy
WHERE (cy ->> 'email') NOT IN (SELECT email FROM iisql_email_index WHERE verified)
ORDER BY id;

-- 14b: src-side with $param-bound SQL.
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) WHERE NOT (n.email IN pdb_sql($emls)) RETURN id(n) AS id',
  jsonb_build_object('emls', 'SELECT email FROM iisql_email_index WHERE verified')
) AS cy
ORDER BY id;

-- 14c: dst-side on Expand.  Edges from §4: 90001→90002, 90001→90003,
-- 90003→90005, 90005→90007, 90007→90009, 90002→90004.  Verified emails
-- belong to {90001,90003,90007}, so NOT IN on the dst keeps edges whose
-- to_node is NOT one of those: 90001→90002, 90003→90005, 90007→90009
-- and 90002→90004 are kept; 90001→90003 and 90005→90007 are excluded.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) WHERE NOT (b.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified")) RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- Set parity vs SRF + NOT IN.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid, b.email AS bemail'
) AS cy
WHERE (cy ->> 'bemail') NOT IN (SELECT email FROM iisql_email_index WHERE verified)
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- 14d: AND-combined positive on src + negated on dst.
-- Source's email must be verified, dst's email must NOT be verified.
-- Edges with src verified ({90001,90003,90007} as src): 90001→90002 (dst
-- not verified ✓), 90001→90003 (dst verified ✗), 90003→90005 (dst not
-- verified ✓), 90007→90009 (dst not verified ✓).
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b)
   WHERE a.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified")
     AND NOT (b.email IN pdb_sql("SELECT email FROM iisql_email_index WHERE verified"))
   RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- ============================================================================
-- §15: Multiple id() IN pdb_sql() AND-chained on the same Expand side.
--   The planner moves every one of them out of the Filter, where pdb_sql
--   cannot run (it is not a Cypher function): the first fills the
--   dedicated id_subquery_sql slot, the rest attach to dst_where_expr /
--   scan_where_expr and are rendered by the AST emitter.  Each form is
--   compared with a three-way intersect in SQL.
-- ============================================================================
-- Set up two more relational sources so we can exercise 3-way AND.
DROP TABLE IF EXISTS iisql_audited;
CREATE TABLE iisql_audited (uid BIGINT PRIMARY KEY);
INSERT INTO iisql_audited VALUES (90001), (90003), (90005);

DROP TABLE IF EXISTS iisql_subscribed;
CREATE TABLE iisql_subscribed (uid BIGINT PRIMARY KEY);
INSERT INTO iisql_subscribed VALUES (90001), (90005), (90007);

-- §15a: src-side 3-way -- ScanNodes path.  Recent ∩ audited ∩ subscribed
-- = {90001, 90005} (both sets share 90001 and 90005, recent {01,03,05,07}).
SELECT * FROM pdb_cypher(
  'EXPLAIN MATCH (n:IISQL_Person)
   WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
     AND id(n) IN pdb_sql("SELECT uid FROM iisql_audited")
     AND id(n) IN pdb_sql("SELECT uid FROM iisql_subscribed")
   RETURN id(n) AS id'
);

SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person)
   WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
     AND id(n) IN pdb_sql("SELECT uid FROM iisql_audited")
     AND id(n) IN pdb_sql("SELECT uid FROM iisql_subscribed")
   RETURN id(n) AS id'
) AS cy
ORDER BY id;

-- Set parity vs SRF + 3-way intersect.
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person) RETURN id(n) AS id'
) AS cy
WHERE ((cy) ->> 'id')::bigint IN (SELECT user_id FROM iisql_purchases WHERE recent)
  AND ((cy) ->> 'id')::bigint IN (SELECT uid FROM iisql_audited)
  AND ((cy) ->> 'id')::bigint IN (SELECT uid FROM iisql_subscribed)
ORDER BY id;

-- §15b: dst-side 3-way on Expand.  Edges from §4 (intact):
--   90001->{02,03}, 90003->05, 90005->07, 90007->09, 90002->04.
-- Intersect of {recent {01,03,05,07}, audited {01,03,05}, subscribed
-- {01,05,07}} = {01,05}.  Of alice's friends {02,03}, neither is
-- in the intersect.  Of dst nodes overall, the edges whose to_node
-- lands in {01,05} are: 90003->90005.  So expect {90003 -> 90005}.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b)
   WHERE id(b) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
     AND id(b) IN pdb_sql("SELECT uid FROM iisql_audited")
     AND id(b) IN pdb_sql("SELECT uid FROM iisql_subscribed")
   RETURN id(a) AS aid, id(b) AS bid'
) AS cy
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- Set parity vs SRF + 3-way intersect.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid
FROM pdb_cypher(
  'MATCH (a:IISQL_Person)-[:IISQL_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid'
) AS cy
WHERE ((cy) ->> 'bid')::bigint IN (SELECT user_id FROM iisql_purchases WHERE recent)
  AND ((cy) ->> 'bid')::bigint IN (SELECT uid FROM iisql_audited)
  AND ((cy) ->> 'bid')::bigint IN (SELECT uid FROM iisql_subscribed)
ORDER BY (cy ->> 'aid')::bigint, (cy ->> 'bid')::bigint;

-- §15c: positive + negated mix on the same side.
--   id(n) IN recent AND NOT (id(n) IN audited) = recent \ audited.
--   recent = {90001,03,05,07}; audited = {90001,03,05}; diff = {90007}.
SELECT (cy ->> 'id')::bigint AS id
FROM pdb_cypher(
  'MATCH (n:IISQL_Person)
   WHERE id(n) IN pdb_sql("SELECT user_id FROM iisql_purchases WHERE recent")
     AND NOT (id(n) IN pdb_sql("SELECT uid FROM iisql_audited"))
   RETURN id(n) AS id'
) AS cy
ORDER BY id;

DROP TABLE iisql_audited;
DROP TABLE iisql_subscribed;

-- ============================================================================
-- Property-form pdb_sql with non-text inner-query column types.
-- The emitter wraps the inner subquery in a (x)::text cast so the
-- comparison always lines up with text-out properties; a bare
-- `properties->>'k' IN (<sql>)` fails type-check when the inner SELECT
-- returns int / numeric / uuid.
-- ============================================================================
SELECT pdb_cypher('CREATE (a:IISQL_T {n: "a", val: 10}), (b:IISQL_T {n: "b", val: 20}), (c:IISQL_T {n: "c", val: 30})');
SELECT pdb_cypher('MATCH (n:IISQL_T) WHERE n.val IN pdb_sql("SELECT 10 UNION SELECT 30") RETURN n.n AS name ORDER BY name');
SELECT pdb_cypher('MATCH (n:IISQL_T) WHERE NOT n.val IN pdb_sql("SELECT 10") RETURN n.n AS name ORDER BY name');
-- A text column against text properties answers as well.
SELECT pdb_cypher('MATCH (n:IISQL_T) WHERE n.n IN pdb_sql("SELECT ''a'' UNION SELECT ''b''") RETURN n.n AS name ORDER BY name');
SELECT pdb_cypher('MATCH (n:IISQL_T) DETACH DELETE n');

-- ============================================================================
-- §16: Counts and aggregates under id(n) IN pdb_sql(...) count only the rows
-- the subquery keeps.  The planner moves the subquery onto the scan (or the
-- hop's end), out of every Filter, so a count fast path that renders the
-- scan into its own SQL must render the subquery too.
--   pick = {90001, 90003}.  Edges: 90001->90002, 90001->90003,
--   90003->90005, 90005->90007, 90007->90009, 90002->90004.
-- ============================================================================
DROP TABLE IF EXISTS iisql_pick;
CREATE TABLE iisql_pick (uid BIGINT PRIMARY KEY);
INSERT INTO iisql_pick VALUES (90001), (90003);

-- §16a: a scan's count: 2, 2, 2; NOT IN 8; the unlabeled scan 2
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(*) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(DISTINCT n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE NOT id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (n) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(n) AS c');
-- the subquery as a parameter, and a count read through a WITH: 2, 2
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql($q) RETURN count(n) AS c',
                  '{"q": "SELECT uid FROM iisql_pick"}'::jsonb);
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") WITH count(n) AS c RETURN c');
-- the other aggregates agree with the count: 2 rows, names p1 and p3
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(n.name) AS c, min(n.name) AS lo, max(n.name) AS hi');

-- §16b: a count over one hop from the filtered source: 3, 3, 3, 3; the
-- distinct sources 2; NOT IN 3
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(*) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(f) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[r:IISQL_KNOWS]->() WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(r) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(DISTINCT f) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(DISTINCT n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE NOT id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(*) AS c');

-- §16c: count(DISTINCT v) over one hop counts v's own column, filter or
-- none.  Sources 90001, 02, 03, 05, 07: 5 (the destinations are 6).  With
-- a second 90001->90002 edge, 7 distinct relationships reach 6 distinct
-- destinations; per source 90001 holds 3 relationships to 2 ends.
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) RETURN count(DISTINCT n) AS c');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
VALUES (90100007, 90001, 90002, 'IISQL_KNOWS', 1);
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[r:IISQL_KNOWS]->(f) RETURN count(DISTINCT r) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[r:IISQL_KNOWS]->(f) RETURN count(DISTINCT f) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[r:IISQL_KNOWS]->(f) WHERE id(n) = 90001 RETURN id(n) AS id, count(DISTINCT r) AS c');
SET plexaridb.count_match_pushdown = off;
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[r:IISQL_KNOWS]->(f) RETURN count(DISTINCT r) AS c');
RESET plexaridb.count_match_pushdown;
DELETE FROM pdb_edges WHERE edge_id = 90100007;

-- §16d: with a store built, the same counts: 2, 2, 3
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(DISTINCT n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person)-[:IISQL_KNOWS]->(f) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(*) AS c');

-- §16e: statements in one session that differ only in the hop end's
-- subquery each run their own.  90001's ends: 90003, then 90002.  The
-- walks from 90001 through 90003: 1 (90001-90003->90005); through node 1,
-- which does not exist: 0.
SELECT pdb_cypher('MATCH (a) WHERE id(a) = 90001 MATCH (a)-[:IISQL_KNOWS]->(b) WHERE id(b) IN pdb_sql("SELECT 90003") RETURN id(b) AS b');
SELECT pdb_cypher('MATCH (a) WHERE id(a) = 90001 MATCH (a)-[:IISQL_KNOWS]->(b) WHERE id(b) IN pdb_sql("SELECT 90002") RETURN id(b) AS b');
SELECT pdb_cypher('MATCH (a) WHERE id(a) = 90001 MATCH (a)-[:IISQL_KNOWS]-(b:IISQL_Person)-[:IISQL_KNOWS]->(c:IISQL_Person) WHERE id(b) IN pdb_sql("SELECT 90003") RETURN count(*) AS c');
SELECT pdb_cypher('MATCH (a) WHERE id(a) = 90001 MATCH (a)-[:IISQL_KNOWS]-(b:IISQL_Person)-[:IISQL_KNOWS]->(c:IISQL_Person) WHERE id(b) IN pdb_sql("SELECT 1") RETURN count(*) AS c');

-- §16f: under a scope the text is checked (a restricted session's policy):
-- a table named with its schema is read, and the count keeps only the
-- subquery's rows as the rows do (2; the two names); a table named without
-- one is refused, the count as the rows -- the count does not answer for
-- the label without the subquery.
SET plexaridb.allowed_labels = 'IISQL_Person';
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM plexaridb.iisql_pick") RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM plexaridb.iisql_pick") RETURN n.name AS name ORDER BY name');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN count(n) AS c');
SELECT pdb_cypher('MATCH (n:IISQL_Person) WHERE id(n) IN pdb_sql("SELECT uid FROM iisql_pick") RETURN n.name AS name');
RESET plexaridb.allowed_labels;
DROP TABLE iisql_pick;

-- ============================================================================
-- Cleanup
-- ============================================================================
DROP TABLE iisql_email_index;
DELETE FROM pdb_edges WHERE edge_type = 'IISQL_KNOWS';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 90000 AND 90100;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 90000 AND 90100;
DROP TABLE iisql_purchases;
