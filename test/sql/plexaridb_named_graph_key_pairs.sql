-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

CREATE EXTENSION IF NOT EXISTS plexaridb;
SET client_min_messages = warning;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ==============================================================================
-- An equality on a key in the default graph, with a named graph in the catalog
-- ==============================================================================
-- A scan or a MERGE that looks a node up by a property value asks the store
-- which nodes hold the value and keeps its own conditions as the check.  The
-- default graph of a catalog that also holds a named graph is asked the same
-- way: the statement's SQL still decides which graph a node belongs to.  Every
-- case runs with the lookup on and off (plexaridb.scan_key_pairs and
-- plexaridb.merge_key_pairs), and the rows must agree; the off form is plain
-- SQL over the node table, PostgreSQL's own answer.
-- ==============================================================================

SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;

SELECT pdb_create_graph('ngk_other') IS NOT NULL AS named_graph;
-- The key is declared, so a build gives it value-sorted pairs.
SELECT r::text AS declared FROM pdb_cypher('CREATE INDEX FOR (n:NgkA) ON (n.k)') r;

-- The rows of a read with the lookup on, and whether the rows with it off are
-- the same.
CREATE FUNCTION pg_temp.ngk_rows(q text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), '[]'::jsonb)
    FROM pdb_cypher(q) r
$$;
CREATE FUNCTION pg_temp.ngk_read(q text, OUT rows_on jsonb, OUT same boolean)
LANGUAGE plpgsql AS $$
DECLARE
  off_rows jsonb;
BEGIN
  SET LOCAL plexaridb.scan_key_pairs = on;
  rows_on := pg_temp.ngk_rows(q);
  SET LOCAL plexaridb.scan_key_pairs = off;
  off_rows := pg_temp.ngk_rows(q);
  SET LOCAL plexaridb.scan_key_pairs = on;
  same := rows_on = off_rows;
END $$;

-- Five nodes in the default graph, and one of the same label and value that
-- only the named graph holds.
SELECT pdb_cypher('UNWIND range(1, 5) AS i CREATE (:NgkA {k: i, home: ''default''})');
SET plexaridb.current_graph = 'ngk_other';
SELECT pdb_cypher('CREATE (:NgkA {k: 3, home: ''other''})');
SELECT pdb_cypher('CREATE (:NgkA {k: 9, home: ''other''})');
RESET plexaridb.current_graph;
SELECT public.test_store_build() IS NOT NULL AS built;

-- Straight after the build nothing is written since it: the base answers.
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkA {k: 3}) RETURN n.home AS home',
    'MATCH (n:NgkA) WHERE n.k = 3 RETURN n.home AS home',
    'MATCH (n:NgkA {k: 9}) RETURN n.home AS home',
    'UNWIND [1, 3, 9] AS i MATCH (n:NgkA {k: i}) RETURN i, n.home AS home'
  ]) AS q, LATERAL pg_temp.ngk_read(q) AS r;

-- The named graph's own read sees its nodes.
SET plexaridb.current_graph = 'ngk_other';
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_read('MATCH (n:NgkA {k: 3}) RETURN n.home AS home') r;
RESET plexaridb.current_graph;

-- A node that joins the default graph after the build is found there.
SELECT pdb_add_node_to_graph_id(node_id, 1) IS NOT NULL AS joined
  FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 9}';
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_read('MATCH (n:NgkA {k: 9}) RETURN n.home AS home') r;

-- A node that leaves the default graph after the build is not.
SELECT pdb_remove_node_from_graph_id(node_id, 1) IS NOT NULL AS left_default
  FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 2}';
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_read('MATCH (n:NgkA {k: 2}) RETURN n.home AS home') r;

-- Out and back in within one transaction, read between and after.
BEGIN;
SELECT pdb_remove_node_from_graph_id(node_id, 1) IS NOT NULL AS out_again
  FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 4}';
SELECT r.rows_on AS while_out, r.same
  FROM pg_temp.ngk_read('MATCH (n:NgkA {k: 4}) RETURN n.home AS home') r;
SELECT pdb_add_node_to_graph_id(node_id, 1) IS NOT NULL AS back_in
  FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 4}';
SELECT r.rows_on AS back, r.same
  FROM pg_temp.ngk_read('MATCH (n:NgkA {k: 4}) RETURN n.home AS home') r;
COMMIT;

-- The same after a build that folds the moves in.
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkA {k: 2}) RETURN n.home AS home',
    'MATCH (n:NgkA {k: 3}) RETURN n.home AS home',
    'MATCH (n:NgkA {k: 9}) RETURN n.home AS home'
  ]) AS q, LATERAL pg_temp.ngk_read(q) AS r;

-- An expansion's source found by a WHERE on its key.
SELECT pdb_cypher('MATCH (a:NgkA {k: 1}), (b:NgkA {k: 5}) CREATE (a)-[:NGK_R]->(b)');
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_read('MATCH (a:NgkA)-[:NGK_R]->(b) WHERE a.k = 1 RETURN b.k AS k') r;

-- MERGE: a value the default graph holds matches there; a value only the
-- named graph holds is created in the default graph, and the named graph's
-- node is left as it was.  Each runs with the MERGE's lookup on and off in a
-- transaction rolled back, and once more for real.
CREATE FUNCTION pg_temp.ngk_merge(q text, OUT rows_on jsonb, OUT same boolean)
LANGUAGE plpgsql AS $$
DECLARE
  off_rows jsonb;
BEGIN
  BEGIN
    SET LOCAL plexaridb.merge_key_pairs = on;
    rows_on := pg_temp.ngk_rows(q);
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'ngk undo';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  BEGIN
    SET LOCAL plexaridb.merge_key_pairs = off;
    off_rows := pg_temp.ngk_rows(q);
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'ngk undo';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  same := rows_on = off_rows;
END $$;
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MERGE (n:NgkA {k: 3}) ON CREATE SET n.made = true RETURN n.home AS home, n.made AS made',
    'MERGE (n:NgkA {k: 2}) ON CREATE SET n.made = true RETURN n.home AS home, n.made AS made',
    'UNWIND range(1, 12) AS i MERGE (n:NgkA {k: i}) ON CREATE SET n.made = true RETURN count(n.made) AS made',
    'UNWIND range(1, 12) AS i MERGE (a:NgkA {k: i})-[:NGK_P]->(b:NgkB {k: i}) RETURN count(*) AS paths'
  ]) AS q, LATERAL pg_temp.ngk_merge(q) AS r;
SELECT pdb_cypher('MERGE (n:NgkA {k: 2}) ON CREATE SET n.made = true RETURN n.made AS made');
SELECT node_type, properties->>'k' AS k, properties->>'home' AS home, in_default
  FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 2}' ORDER BY node_id;

-- Whether the store was asked shows in the engine's log line for the lookup
-- (plexaridb.log_expand_sql): it is in the default graph and in the named
-- graph, where it names the nodes of both graphs holding the value, and it is
-- not under a label scope or for a role row security binds.
-- The rows are the same each time.
SELECT pdb_cypher('CREATE (:NgkA {k: 20, home: ''default''})');
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT pdb_cypher('MATCH (n:NgkA {k: 20}) RETURN n.home AS asked_in_default_graph');
SELECT pdb_cypher('MERGE (n:NgkA {k: 20}) RETURN n.home AS asked_by_merge');
SET plexaridb.current_graph = 'ngk_other';
SELECT pdb_cypher('MATCH (n:NgkA {k: 3}) RETURN n.home AS asked_in_named_graph_for_both');
RESET plexaridb.current_graph;
SET plexaridb.allowed_labels = 'NgkA';
SELECT pdb_cypher('MATCH (n:NgkA {k: 20}) RETURN n.home AS not_asked_under_label_scope');
RESET plexaridb.allowed_labels;
-- Row security on the node table does not bind its owner, who is still asked;
-- a role it binds is not.
ALTER TABLE plexaridb.pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY ngk_all ON plexaridb.pdb_nodes USING (true);
SELECT pdb_cypher('MATCH (n:NgkA {k: 20}) RETURN n.home AS asked_as_owner_of_rls_table');
SET client_min_messages = warning;
DROP ROLE IF EXISTS ngk_login;
CREATE ROLE ngk_login;
SELECT pdb_grant_tenant_access('ngk_login') IS NOT NULL AS granted;
SET client_min_messages = log;
SET ROLE ngk_login;
SELECT pdb_cypher('MATCH (n:NgkA {k: 20}) RETURN n.home AS not_asked_under_row_security');
RESET ROLE;
DROP POLICY ngk_all ON plexaridb.pdb_nodes;
ALTER TABLE plexaridb.pdb_nodes DISABLE ROW LEVEL SECURITY;
SET plexaridb.scan_key_pairs = off;
SELECT pdb_cypher('MATCH (n:NgkA {k: 20}) RETURN n.home AS not_asked_with_switch_off');
RESET plexaridb.scan_key_pairs;
RESET client_min_messages;
RESET plexaridb.log_expand_sql;
SET client_min_messages = warning;
DROP OWNED BY ngk_login;
DROP ROLE ngk_login;
RESET client_min_messages;

-- ==============================================================================
-- A node MERGE's kept plan and a lookup by an `id` property, beside a named graph
-- ==============================================================================
-- A node MERGE hands the nodes the store names to a plan it keeps; the plan's
-- text carries the graph condition, so a node that left the default graph since
-- the build, which the store still names, is not matched there: the MERGE
-- creates its own.  With the MERGE's lookup off the answer is plain SQL's.
SELECT pdb_cypher('CREATE (:NgkA {k: 30, home: ''default''})');
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT pdb_remove_node_from_graph_id(node_id, 1) IS NOT NULL AS left_default
  FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 30}';
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_merge('MERGE (n:NgkA {k: 30}) ON CREATE SET n.home = ''made'' RETURN n.home AS home') r;
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_merge('UNWIND [1, 3, 5, 30, 31] AS i MERGE (n:NgkA {k: i}) ON CREATE SET n.home = ''made'' RETURN i, n.home AS home') r;

-- The nodes holding an `id` property are kept in a column of the store once the
-- property is registered for the node type.  The default graph is asked for
-- them beside a named graph as well, and the statement's SQL still decides
-- membership: an id only the named graph holds is not found in the default
-- graph, and one that left it is not either.  Each read runs with the probe on
-- and off (plexaridb.scan_hot_id_probe); off is plain SQL.
CREATE FUNCTION pg_temp.ngk_id_read(q text, OUT rows_on jsonb, OUT same boolean)
LANGUAGE plpgsql AS $$
DECLARE
  off_rows jsonb;
BEGIN
  SET LOCAL plexaridb.scan_hot_id_probe = on;
  rows_on := pg_temp.ngk_rows(q);
  SET LOCAL plexaridb.scan_hot_id_probe = off;
  off_rows := pg_temp.ngk_rows(q);
  SET LOCAL plexaridb.scan_hot_id_probe = on;
  same := rows_on = off_rows;
END $$;
SELECT pdb_cypher('UNWIND range(1, 4) AS i CREATE (:NgkI {id: i, home: ''default''})-[:NGK_I]->(:NgkJ {id: i})');
SET plexaridb.current_graph = 'ngk_other';
SELECT pdb_cypher('CREATE (:NgkS {id: 1})-[:NGK_I]->(:NgkI {id: 50, home: ''other''})');
SELECT pdb_cypher('CREATE (:NgkI {id: 2, home: ''other''})');
RESET plexaridb.current_graph;
SELECT pdb_store_register_hot_property('id', 'NgkI');
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT pdb_remove_node_from_graph_id(node_id, 1) IS NOT NULL AS left_default
  FROM pdb_nodes WHERE node_type = 'NgkI' AND properties @> '{"id": 4, "home": "default"}';
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkI {id: 2}) RETURN n.home AS home',
    'MATCH (n:NgkI {id: 50}) RETURN n.home AS home',
    'MATCH (n:NgkI {id: 4}) RETURN n.home AS home',
    'MATCH (n:NgkI {id: 3})-[:NGK_I]->(m) RETURN m.id AS id'
  ]) AS q, LATERAL pg_temp.ngk_id_read(q) AS r;

-- In the named graph a scan, and a shortest path's target written with an id,
-- ask for the nodes of every graph holding the id; the query's membership test
-- keeps the named graph's.  Asked for the default graph's nodes, the store
-- would answer "none" for a node only the named graph holds (id 50), and the
-- default graph's node holding id 3 is named by the store and not found.
SET plexaridb.current_graph = 'ngk_other';
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkI {id: 50}) RETURN n.home AS home',
    'MATCH (n:NgkI {id: 2}) RETURN n.home AS home',
    'MATCH p = shortestPath((a:NgkS)-[*..3]->(b:NgkI {id: 50})) RETURN length(p) AS hops',
    'MATCH p = shortestPath((a:NgkS)-[*..3]->(b:NgkI {id: 2})) RETURN length(p) AS hops',
    'MATCH p = shortestPath((a:NgkS)-[*..3]->(b:NgkI {id: 3})) RETURN length(p) AS hops'
  ]) AS q, LATERAL pg_temp.ngk_id_read(q) AS r;
RESET plexaridb.current_graph;

-- Asked in the default graph and in the named one, by the engine's log line.
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT pdb_cypher('MATCH (n:NgkI {id: 2}) RETURN n.home AS id_asked_in_default_graph');
SET plexaridb.current_graph = 'ngk_other';
SELECT pdb_cypher('MATCH (n:NgkI {id: 2}) RETURN n.home AS id_asked_in_named_graph_for_both');
SELECT pdb_cypher('MATCH p = shortestPath((a:NgkS)-[*..3]->(b:NgkI {id: 50})) RETURN length(p) AS target_asked_in_named_graph');
RESET plexaridb.current_graph;
RESET client_min_messages;
RESET plexaridb.log_expand_sql;

-- A node that joins the default graph after the build was outside it when the
-- build read it: the store names it all the same, for the id lookup, the value
-- lookup and the MERGE, which matches it and creates nothing.
SET plexaridb.current_graph = 'ngk_other';
SELECT pdb_cypher('CREATE (:NgkI {id: 77, home: ''joined''}), (:NgkA {k: 77, home: ''joined''})');
RESET plexaridb.current_graph;
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT count(pdb_add_node_to_graph_id(node_id, 1)) AS joined
  FROM pdb_nodes WHERE properties @> '{"home": "joined"}';
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_id_read('MATCH (n:NgkI {id: 77}) RETURN n.home AS home') r;
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_read('MATCH (n:NgkA {k: 77}) RETURN n.home AS home') r;
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_merge('MERGE (n:NgkA {k: 77}) ON CREATE SET n.home = ''made'' RETURN n.home AS home') r;
SELECT pdb_cypher('MERGE (n:NgkA {k: 77}) ON CREATE SET n.home = ''made'' RETURN n.home AS home');
SELECT count(*) AS holding_77 FROM pdb_nodes WHERE node_type = 'NgkA' AND properties @> '{"k": 77}';

-- ==============================================================================
-- A lookup inside a named graph
-- ==============================================================================
-- The store keeps the nodes of every graph and no named graph's membership.
-- Inside a named graph it is asked which nodes hold the value in any graph, and
-- the statement's SQL, which tests the graph's membership rows, decides which
-- of them belong.  So a node that only the default graph holds is named by the
-- store and still not found, and one that leaves the named graph after a build
-- is not found either.  Every read runs with the lookup on and off; off is
-- plain SQL over the node table.
SELECT pdb_create_graph('ngk_in') IS NOT NULL AS named_graph;
SELECT graph_id AS ngk_in FROM pdb_graphs WHERE graph_name = 'ngk_in' \gset
SELECT r::text AS declared FROM pdb_cypher('CREATE INDEX FOR (n:NgkN) ON (n.k)') r;
-- k 1..4 in the default graph alone; 3 and 4 then join the named graph as
-- well; 5..8 are created in the named graph; k 1 again, there only.
SELECT pdb_cypher('UNWIND range(1, 4) AS i CREATE (:NgkN {k: i, home: ''default''})');
SELECT count(pdb_add_node_to_graph_id(node_id, :ngk_in)) AS in_both
  FROM pdb_nodes WHERE node_type = 'NgkN' AND (properties->>'k')::int IN (3, 4);
SET plexaridb.current_graph = 'ngk_in';
SELECT pdb_cypher('UNWIND range(5, 8) AS i CREATE (:NgkN {k: i, home: ''named''})');
SELECT pdb_cypher('CREATE (:NgkN {k: 1, home: ''named''})');
RESET plexaridb.current_graph;
SELECT public.test_store_build() IS NOT NULL AS built;

SET plexaridb.current_graph = 'ngk_in';
-- 1: the named graph's own node, not the default graph's.  2: nothing.  3: the
-- node in both.  5: a node only there.
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkN {k: 1}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 2}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 3}) RETURN n.home AS home',
    'MATCH (n:NgkN) WHERE n.k = 5 RETURN n.home AS home',
    'UNWIND range(1, 9) AS i MATCH (n:NgkN {k: i}) RETURN i, n.home AS home'
  ]) AS q, LATERAL pg_temp.ngk_read(q) AS r;

-- After the build: 4 leaves the named graph, 2 joins it, 6 changes its value,
-- 7 is deleted, and 9 is created in a transaction and read inside it.
SELECT pdb_remove_node_from_graph_id(node_id, :ngk_in) IS NOT NULL AS left_named
  FROM pdb_nodes WHERE node_type = 'NgkN' AND properties @> '{"k": 4}';
SELECT pdb_add_node_to_graph_id(node_id, :ngk_in) IS NOT NULL AS joined_named
  FROM pdb_nodes WHERE node_type = 'NgkN' AND properties @> '{"k": 2}';
SELECT pdb_cypher('MATCH (n:NgkN {k: 6}) SET n.k = 60');
SELECT pdb_cypher('MATCH (n:NgkN {k: 7}) DELETE n');
BEGIN;
SELECT pdb_cypher('CREATE (:NgkN {k: 9, home: ''in transaction''})');
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkN {k: 4}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 2}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 6}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 60}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 7}) RETURN n.home AS home',
    'MATCH (n:NgkN {k: 9}) RETURN n.home AS home'
  ]) AS q, LATERAL pg_temp.ngk_read(q) AS r;
ROLLBACK;

-- MERGE inside the named graph.  3 is there (in both): matched.  The value 4
-- is held by a node that left: created.  10 is held nowhere: created.  The
-- last statement matches five and creates seven.
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MERGE (n:NgkN {k: 3}) ON CREATE SET n.home = ''made'' RETURN n.home AS home',
    'MERGE (n:NgkN {k: 4}) ON CREATE SET n.home = ''made'' RETURN n.home AS home',
    'MERGE (n:NgkN {k: 10}) ON CREATE SET n.home = ''made'' RETURN n.home AS home',
    'UNWIND range(1, 12) AS i MERGE (n:NgkN {k: i}) ON CREATE SET n.home = ''made'' RETURN n.home AS home, count(*) AS n'
  ]) AS q, LATERAL pg_temp.ngk_merge(q) AS r;
-- A value repeated within one statement is created once and matched after;
-- so is a node the transaction created itself.
BEGIN;
SELECT pdb_cypher('UNWIND [21, 21, 3, 21] AS i MERGE (n:NgkN {k: i}) ON CREATE SET n.home = ''made'' RETURN count(DISTINCT id(n)) AS nodes, count(*) AS matched_or_made');
SELECT pdb_cypher('CREATE (:NgkN {k: 22, home: ''in transaction''})');
SELECT pdb_cypher('MERGE (n:NgkN {k: 22}) ON CREATE SET n.home = ''made'' RETURN n.home AS home');
SELECT pdb_cypher('MATCH (n:NgkN) WHERE n.k IN [21, 22] RETURN n.k AS k, count(*) AS c ORDER BY k');
ROLLBACK;
-- For real: the node that left stays as it was, in the default graph alone,
-- and the named graph gets a node of its own; a second MERGE matches that one.
SELECT pdb_cypher('MERGE (n:NgkN {k: 4}) ON CREATE SET n.home = ''made'' RETURN n.home AS home');
SELECT pdb_cypher('MERGE (n:NgkN {k: 4}) ON CREATE SET n.home = ''made again'' RETURN n.home AS home');
RESET plexaridb.current_graph;
SELECT n.properties->>'home' AS home, n.in_default,
       EXISTS (SELECT 1 FROM pdb_node_graphs g
                WHERE g.node_id = n.node_id AND g.graph_id = :ngk_in) AS in_named
  FROM pdb_nodes n WHERE n.node_type = 'NgkN' AND n.properties @> '{"k": 4}' ORDER BY n.node_id;

-- Where the store declines inside a named graph the statement runs its scoped
-- SQL alone.  A uniqueness constraint's keys are the default graph's, and
-- narrowing a named graph's read by them would lose the graph's own nodes, or
-- have a MERGE create a second node for a value the graph holds.  The store
-- declines here twice over: its lookup is switched off, and the key's column
-- holds a value that is not an integer.
SELECT r::text AS constrained
  FROM pdb_cypher('CREATE CONSTRAINT ngk_u FOR (n:NgkU) REQUIRE n.k IS UNIQUE') r;
SELECT pdb_cypher('CREATE (:NgkU {k: 1, home: ''default''})');
SET plexaridb.current_graph = 'ngk_in';
SELECT pdb_cypher('CREATE (:NgkU {k: 2, home: ''named''}), (:NgkU {k: ''two'', home: ''named''})');
RESET plexaridb.current_graph;
SELECT public.test_store_build() IS NOT NULL AS built;
SET plexaridb.current_graph = 'ngk_in';
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkU {k: 2}) RETURN n.home AS home',
    'MATCH (n:NgkU) WHERE n.k = 2 RETURN n.home AS home',
    'MATCH (n:NgkU {k: 1}) RETURN n.home AS home'
  ]) AS q, LATERAL pg_temp.ngk_read(q) AS r;
SELECT r.rows_on, r.same
  FROM pg_temp.ngk_merge('MERGE (n:NgkU {k: 2}) ON CREATE SET n.home = ''made'' RETURN n.home AS home') r;
SET plexaridb.scan_key_pairs = off;
SELECT pdb_cypher('MATCH (n:NgkU {k: 2}) RETURN n.home AS home_with_the_lookup_off');
SELECT pdb_cypher('MERGE (n:NgkU {k: 2}) ON CREATE SET n.home = ''made'' RETURN n.home AS merged_with_the_lookup_off');
RESET plexaridb.scan_key_pairs;
SELECT pdb_cypher('MERGE (n:NgkU {k: 2}) ON CREATE SET n.home = ''made'' RETURN n.home AS merged');
-- Neither statement logs a lookup: the store declined, and the keys were not
-- asked in its place.
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT pdb_cypher('MATCH (n:NgkU {k: 2}) RETURN n.home AS no_lookup_logged');
SELECT pdb_cypher('MERGE (n:NgkU {k: 2}) RETURN n.home AS no_lookup_logged_by_merge');
RESET client_min_messages;
RESET plexaridb.log_expand_sql;
RESET plexaridb.current_graph;
SELECT count(*) AS holding_2 FROM pdb_nodes WHERE node_type = 'NgkU' AND properties @> '{"k": 2}';

-- The nodes holding an `id` property, inside the named graph.  The store's
-- answer replaces the test of the property in the SQL, so it has to be exact
-- for a node written since the build: one whose id changed, one that lost the
-- label, one that was deleted.  Ids 1..3 are in the default graph alone and
-- 11..16 in the named graph, each with one relationship; id 2 is in both
-- graphs as two nodes.
SELECT pdb_cypher('UNWIND range(1, 3) AS i CREATE (:NgkM {id: i, home: ''default''})-[:NGK_M]->(:NgkT {id: i})');
SET plexaridb.current_graph = 'ngk_in';
SELECT pdb_cypher('UNWIND range(11, 16) AS i CREATE (:NgkM {id: i, home: ''named''})-[:NGK_M]->(:NgkT {id: i})');
SELECT pdb_cypher('CREATE (:NgkM {id: 2, home: ''named''})-[:NGK_M]->(:NgkT {id: 2})');
RESET plexaridb.current_graph;
SELECT pdb_store_register_hot_property('id', 'NgkM');
SELECT public.test_store_build() IS NOT NULL AS built;
SET plexaridb.current_graph = 'ngk_in';
SELECT pdb_cypher('MATCH (n:NgkM {id: 12}) SET n.id = 120');
SELECT pdb_cypher('MATCH (n:NgkM {id: 13}) REMOVE n:NgkM SET n:NgkGone');
SELECT pdb_cypher('MATCH (n:NgkM {id: 14}) DETACH DELETE n');
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkM {id: 11}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 2}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 1}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 12}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 120}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 13}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 14}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 15})-[:NGK_M]->(m) RETURN m.id AS id',
    'MATCH (n:NgkM {id: 3})-[:NGK_M]->(m) RETURN m.id AS id'
  ]) AS q, LATERAL pg_temp.ngk_id_read(q) AS r;
-- An id that is not an integer makes the column unfit for the lookup, which
-- then declines for every id of the label; the rows are the SQL's.
BEGIN;
SELECT pdb_cypher('CREATE (:NgkM {id: ''sixteen'', home: ''named''})');
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkM {id: ''sixteen''}) RETURN n.home AS home',
    'MATCH (n:NgkM {id: 16}) RETURN n.home AS home'
  ]) AS q, LATERAL pg_temp.ngk_id_read(q) AS r;
ROLLBACK;
-- A hop whose source is found by a WHERE on its declared key: 5 is the named
-- graph's node, 1 the named graph's and not the default graph's, 4 not there.
SELECT pdb_cypher('MATCH (a:NgkN), (b:NgkN) WHERE a.home = ''named'' AND b.home = ''named'' AND a.k IN [1, 5] AND b.k = 8 CREATE (a)-[:NGK_H]->(b)');
RESET plexaridb.current_graph;
SELECT pdb_cypher('MATCH (a:NgkN), (b:NgkN) WHERE a.home = ''default'' AND b.home = ''default'' AND a.k IN [1, 4] AND b.k = 3 CREATE (a)-[:NGK_H]->(b)');
SET plexaridb.current_graph = 'ngk_in';
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (a:NgkN)-[:NGK_H]->(b) WHERE a.k = 5 RETURN b.k AS k, b.home AS home',
    'MATCH (a:NgkN)-[:NGK_H]->(b) WHERE a.k = 1 RETURN a.home AS a_home, b.k AS k',
    'MATCH (a:NgkN)-[:NGK_H]->(b) WHERE a.k = 4 RETURN b.k AS k'
  ]) AS q, LATERAL pg_temp.ngk_read(q) AS r;
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT pdb_cypher('MATCH (a:NgkN)-[:NGK_H]->(b) WHERE a.k = 5 RETURN b.k AS hop_source_asked_in_named_graph');
RESET client_min_messages;
RESET plexaridb.log_expand_sql;
-- Readers that take the store's nodes as their answer do not run inside a
-- named graph: a count over the relationships of the node with an id, and a
-- property of it, see the named graph's node and not the default graph's.
SELECT q, r.rows_on, r.same
  FROM unnest(ARRAY[
    'MATCH (n:NgkM {id: 2})-[:NGK_M]->(m) RETURN count(m) AS n',
    'MATCH (n:NgkM {id: 1})-[:NGK_M]->(m) RETURN count(m) AS n',
    'MATCH (n:NgkM {id: 2})-[:NGK_M]->(m) RETURN count(*) AS c, collect(n.home) AS homes',
    'MATCH (n:NgkM {id: 1}) RETURN count(n) AS n',
    'MATCH (n:NgkM {id: 2}) RETURN n.home AS home, count(*) AS c',
    'MATCH (n:NgkM {id: 3})-[:NGK_M]->(m:NgkT) RETURN m.id AS id, count(*) AS c',
    'MATCH (n:NgkM {id: 2})-->(m) RETURN n.home AS home, m.id AS id'
  ]) AS q, LATERAL pg_temp.ngk_id_read(q) AS r;

-- Whether the store was asked, by the engine's log line: it is inside the named
-- graph, for a value and for an id; it is not under a label scope or for a role
-- row security binds.
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SELECT pdb_cypher('MATCH (n:NgkN {k: 5}) RETURN n.home AS asked_in_named_graph');
SELECT pdb_cypher('MATCH (n:NgkM {id: 11}) RETURN n.home AS id_asked_in_named_graph');
SELECT pdb_cypher('MERGE (n:NgkN {k: 5}) RETURN n.home AS asked_by_merge_in_named_graph');
SELECT pdb_cypher('MATCH (n:NgkU {k: 2}) RETURN n.home AS store_declines_no_keys_asked');
SET plexaridb.allowed_labels = 'NgkN,NgkM';
SELECT pdb_cypher('MATCH (n:NgkN {k: 5}) RETURN n.home AS not_asked_under_label_scope');
SELECT pdb_cypher('MATCH (n:NgkM {id: 11}) RETURN n.home AS id_not_asked_under_label_scope');
RESET plexaridb.allowed_labels;
ALTER TABLE plexaridb.pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY ngk_all ON plexaridb.pdb_nodes USING (true);
SET client_min_messages = warning;
DROP ROLE IF EXISTS ngk_login;
CREATE ROLE ngk_login;
SELECT pdb_grant_tenant_access('ngk_login') IS NOT NULL AS granted;
SET client_min_messages = log;
SET ROLE ngk_login;
SELECT pdb_cypher('MATCH (n:NgkN {k: 5}) RETURN n.home AS not_asked_under_row_security');
SELECT pdb_cypher('MATCH (n:NgkM {id: 11}) RETURN n.home AS id_not_asked_under_row_security');
RESET ROLE;
DROP POLICY ngk_all ON plexaridb.pdb_nodes;
ALTER TABLE plexaridb.pdb_nodes DISABLE ROW LEVEL SECURITY;
RESET client_min_messages;
RESET plexaridb.log_expand_sql;
RESET plexaridb.current_graph;
SET client_min_messages = warning;
DROP OWNED BY ngk_login;
DROP ROLE ngk_login;
RESET client_min_messages;
