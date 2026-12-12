-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Row security on the source tables of a topology graph.
--
-- For a role a policy restricts, a node whose source row the policy hides is no
-- node: no row, no relationship at either end, no count, no key hit.  Each read
-- below runs as a restricted role, as a role whose policy shows every row (the
-- same per-row check, which must hide nothing), and as the owner; each answer sits
-- beside what plain SQL on the source tables says for the same role.

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public;
SET client_min_messages = warning;

CREATE SCHEMA tr;
CREATE TABLE tr.cust (id int PRIMARY KEY, tenant text NOT NULL, name text);
CREATE TABLE tr.ord (id int PRIMARY KEY, cust_id int REFERENCES tr.cust (id),
                     tenant text NOT NULL, amt int);
CREATE TABLE tr.knows (src int NOT NULL, dst int NOT NULL);
INSERT INTO tr.cust VALUES (1, 'a', 'ann'), (2, 'a', 'bob'), (3, 'b', 'cy'), (4, 'b', 'dee');
-- Order 14 is tenant a's, placed by tenant b's customer: the order shows, its
-- relationship does not.
INSERT INTO tr.ord VALUES (10, 1, 'a', 5), (11, 3, 'b', 7), (12, 2, 'a', 9),
                          (13, 4, 'b', 1), (14, 3, 'a', 2);
INSERT INTO tr.knows VALUES (1, 2), (1, 3), (3, 4), (2, 4);

-- Row security on before registration: accepted.
ALTER TABLE tr.cust ENABLE ROW LEVEL SECURITY;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('default', 'tr.cust', ARRAY['id'],
       'Cust', ARRAY['id', 'tenant', 'name']);
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('default', 'tr.ord', ARRAY['id'],
       'Ord', ARRAY['id', 'tenant', 'amt']);
SELECT pdb_mapped_graph_add_relation('default', 'tr.ord', ARRAY['cust_id'], 'tr.cust', 'PLACED_BY')
       IS NOT NULL AS related;
SELECT pdb_mapped_graph_add_join_table('default', 'tr.knows', ARRAY['src'], 'tr.cust',
       ARRAY['dst'], 'tr.cust', 'KNOWS') AS knows;
SELECT public.test_store_build() IS NOT NULL AS built;
-- And after: the graph reads it from the next statement.
ALTER TABLE tr.ord ENABLE ROW LEVEL SECURITY;

DROP ROLE IF EXISTS tr_a;
DROP ROLE IF EXISTS tr_open;
CREATE ROLE tr_a NOLOGIN;
CREATE ROLE tr_open NOLOGIN;
SELECT bool_and(pdb_grant_tenant_access(r) IS NOT NULL) AS granted
FROM unnest(ARRAY['tr_a', 'tr_open']) r;
GRANT USAGE ON SCHEMA tr TO tr_a, tr_open;
GRANT SELECT ON tr.cust, tr.ord, tr.knows TO tr_a, tr_open;
CREATE POLICY tr_cust_a ON tr.cust FOR SELECT TO tr_a USING (tenant = 'a');
CREATE POLICY tr_ord_a ON tr.ord FOR SELECT TO tr_a USING (tenant = 'a');
CREATE POLICY tr_cust_open ON tr.cust FOR SELECT TO tr_open USING (true);
CREATE POLICY tr_ord_open ON tr.ord FOR SELECT TO tr_open USING (true);

-- The reads, one function so each role runs the same ones.
CREATE FUNCTION tr.reads() RETURNS TABLE (q text, graph jsonb, sql_says jsonb)
LANGUAGE sql AS $$
  SELECT 'count(n:Cust)',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH (n:Cust) RETURN count(n) AS n') c),
         to_jsonb((SELECT count(*) FROM tr.cust))
  UNION ALL
  SELECT 'count(n)',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH (n) RETURN count(n) AS n') c),
         to_jsonb((SELECT count(*) FROM tr.cust) + (SELECT count(*) FROM tr.ord))
  UNION ALL
  SELECT 'id(n)',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH (n:Cust) RETURN count(DISTINCT id(n)) AS n') c),
         to_jsonb((SELECT count(*) FROM tr.cust))
  UNION ALL
  SELECT 'names',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH (n:Cust) RETURN n.name AS name ORDER BY name') c),
         (SELECT jsonb_agg(name ORDER BY name) FROM tr.cust)
  UNION ALL
  SELECT 'key 1',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH (c:Cust {id: 1}) RETURN c.name AS name') c),
         (SELECT jsonb_agg(name) FROM tr.cust WHERE id = 1)
  UNION ALL
  SELECT 'key 3',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH (c:Cust {id: 3}) RETURN c.name AS name') c),
         (SELECT jsonb_agg(name) FROM tr.cust WHERE id = 3)
  UNION ALL
  SELECT 'placed by',
         (SELECT jsonb_agg(c) FROM pdb_cypher(
            'MATCH (o:Ord)-[:PLACED_BY]->(c:Cust) RETURN o.id AS o, c.name AS c ORDER BY o') c),
         (SELECT jsonb_agg(jsonb_build_object('o', o.id, 'c', c.name) ORDER BY o.id)
            FROM tr.ord o JOIN tr.cust c ON c.id = o.cust_id)
  UNION ALL
  SELECT 'count(r) placed by',
         (SELECT jsonb_agg(c) FROM pdb_cypher(
            'MATCH (:Ord)-[r:PLACED_BY]->() RETURN count(r) AS n') c),
         to_jsonb((SELECT count(*) FROM tr.ord o JOIN tr.cust c ON c.id = o.cust_id))
  UNION ALL
  SELECT 'knows',
         (SELECT jsonb_agg(c) FROM pdb_cypher(
            'MATCH (a:Cust)-[:KNOWS]->(b:Cust) RETURN a.name AS a, b.name AS b ORDER BY a, b') c),
         (SELECT jsonb_agg(jsonb_build_object('a', a.name, 'b', b.name) ORDER BY a.name, b.name)
            FROM tr.knows k JOIN tr.cust a ON a.id = k.src JOIN tr.cust b ON b.id = k.dst)
  UNION ALL
  SELECT 'reached from ann',
         (SELECT jsonb_agg(c) FROM pdb_cypher(
            'MATCH (:Cust {name: ''ann''})-[:KNOWS*1..2]->(b) RETURN DISTINCT b.name AS b ORDER BY b') c),
         NULL
  UNION ALL
  SELECT 'count(r)',
         (SELECT jsonb_agg(c) FROM pdb_cypher('MATCH ()-[r]->() RETURN count(r) AS n') c),
         to_jsonb((SELECT count(*) FROM tr.ord o JOIN tr.cust c ON c.id = o.cust_id)
                + (SELECT count(*) FROM tr.knows k JOIN tr.cust a ON a.id = k.src
                     JOIN tr.cust b ON b.id = k.dst))
  UNION ALL
  SELECT 'pdb_nodes',
         to_jsonb((SELECT count(*) FROM pdb_nodes)),
         to_jsonb((SELECT count(*) FROM tr.cust) + (SELECT count(*) FROM tr.ord))
  UNION ALL
  SELECT 'pdb_edges',
         to_jsonb((SELECT count(*) FROM pdb_edges)),
         NULL
$$;
GRANT USAGE ON SCHEMA tr TO tr_a, tr_open;
GRANT EXECUTE ON FUNCTION tr.reads() TO tr_a, tr_open;

SET ROLE tr_a;
SELECT * FROM tr.reads();
RESET ROLE;
SET ROLE tr_open;
SELECT * FROM tr.reads();
RESET ROLE;
SELECT * FROM tr.reads();

-- A parallel worker applies the row-security check as the leader does.
SET ROLE tr_a;
SET debug_parallel_query = on;
SELECT count(*) AS nodes_in_parallel FROM pdb_nodes;
SELECT count(*) AS edges_in_parallel FROM pdb_edges;
RESET debug_parallel_query;
RESET ROLE;

-- The store's own readers answer no restricted role; a whole-graph function
-- that reads through SQL counts what the role sees: five nodes, three edges
-- counted at both ends.
\set VERBOSITY terse
SET ROLE tr_a;
SELECT pdb_node_props_read(1);
SELECT count(*) AS nodes, sum(out_degree) AS edges, sum(total_degree) AS edge_ends
FROM pdb_degree_histogram();
RESET ROLE;

-- The sync flag is a setting anyone may set; it opens nothing.
SET ROLE tr_a;
SET plexaridb.mapped_sync_in_progress = on;
SELECT * FROM pdb_cypher('MATCH (n:Cust) RETURN count(n) AS two');
RESET plexaridb.mapped_sync_in_progress;
RESET ROLE;

-- A sync or a build by a restricted role would drop what its policy hides:
-- refused.  Every sync function asks _pdb_mapped_source_whole first, through
-- _pdb_mapped_source_rel (check-topology-row-security.sh); this role holds no
-- grant to reach one, so it asks the question directly.  The owner's sync is whole.
GRANT EXECUTE ON FUNCTION pdb_graph_store_build() TO tr_a;  -- bare-build: names the function, does not call it
INSERT INTO tr.cust VALUES (5, 'b', 'eve');
SET ROLE tr_a;
SELECT _pdb_mapped_source_whole('tr.cust'::regclass);
SELECT _pdb_mapped_source_whole('tr.knows'::regclass) AS no_policy_no_refusal;
SELECT pdb_graph_store_build();  -- bare-build: the refusal is the assertion
RESET ROLE;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM pdb_cypher('MATCH (n:Cust) RETURN count(n) AS all_five');
SET ROLE tr_a;
SELECT * FROM pdb_cypher('MATCH (n:Cust) RETURN count(n) AS still_two');
RESET ROLE;
REVOKE EXECUTE ON FUNCTION pdb_graph_store_build() FROM tr_a;  -- bare-build: names the function, does not call it

-- A definer function runs as its owner for a caller the policy restricts: the
-- graph applies one role's policies, never two, so it raises.
CREATE FUNCTION tr.peek() RETURNS SETOF jsonb LANGUAGE sql SECURITY DEFINER
SET search_path = plexaridb, pg_catalog AS $$
  SELECT c FROM pdb_cypher('MATCH (n:Cust) RETURN count(n) AS n') c
$$;
GRANT EXECUTE ON FUNCTION tr.peek() TO tr_a;
SET ROLE tr_a;
SELECT * FROM tr.peek();
RESET ROLE;
SELECT * FROM tr.peek();

-- Cypher writes stay refused under row security: they run as the owner.
GRANT UPDATE ON tr.cust TO tr_a;
SET ROLE tr_a;
SELECT * FROM pdb_cypher('MATCH (n:Cust {id: 1}) SET n.name = ''anna''');
RESET ROLE;

-- A policy turned on later on a join table cannot be applied to its
-- relationships, which have no map to their rows: a restricted read raises.
ALTER TABLE tr.knows ENABLE ROW LEVEL SECURITY;
CREATE POLICY tr_knows_a ON tr.knows FOR SELECT TO tr_a USING (src < 3);
SET ROLE tr_a;
SELECT * FROM pdb_cypher('MATCH (:Cust)-[r:KNOWS]->() RETURN count(r) AS n');
RESET ROLE;
SELECT * FROM pdb_cypher('MATCH (:Cust)-[r:KNOWS]->() RETURN count(r) AS owner_reads_all');
\set VERBOSITY default

-- The row-security check sees every node a scan emits, of any label and graph, before the
-- scan's quals and the membership join.  A role row security names nothing
-- for on tr.cust, and not granted it, sees none of its nodes rather than an
-- error, and reads its own graph's source untouched.
CREATE TABLE tr.own (id INT PRIMARY KEY, name TEXT);
INSERT INTO tr.own VALUES (1, 'o1'), (2, 'o2');
SET client_min_messages = warning;
DROP ROLE IF EXISTS tr_x;
CREATE ROLE tr_x NOLOGIN;
SELECT pdb_grant_tenant_access('tr_x') IS NOT NULL AS granted;
GRANT USAGE ON SCHEMA tr TO tr_x;
GRANT SELECT ON tr.own TO tr_x;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('trown', 'tr.own', ARRAY['id'], 'Own');
SET ROLE tr_x;
SELECT row_security_active('tr.cust') AS restricted_on_cust;
SELECT * FROM pdb_cypher('MATCH (c:Cust) RETURN count(c) AS cust_seen');
SET plexaridb.current_graph = 'trown';
SELECT * FROM pdb_cypher('MATCH (o:Own) RETURN o.name AS name ORDER BY name');
SELECT * FROM pdb_cypher('MATCH (o:Own) RETURN count(o) AS n');
RESET plexaridb.current_graph;
RESET ROLE;
-- The key column alone shows the nodes the policy gives (id 1 here),
-- and a value is still refused without SELECT on its column.
GRANT SELECT (id) ON tr.cust TO tr_x;
CREATE POLICY tr_cust_x ON tr.cust FOR SELECT TO tr_x USING (id = 1);
SET ROLE tr_x;
SELECT * FROM pdb_cypher('MATCH (c:Cust) RETURN count(c) AS cust_seen');
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (c:Cust) RETURN c.name AS name');
\set VERBOSITY default
RESET ROLE;
DROP POLICY tr_cust_x ON tr.cust;
REVOKE SELECT (id) ON tr.cust FROM tr_x;
SELECT pdb_mapped_graph_drop('trown');

DROP FUNCTION tr.peek();
DROP FUNCTION tr.reads();
SELECT pdb_mapped_graph_drop('default');
DROP SCHEMA tr CASCADE;
DROP OWNED BY tr_a;
DROP OWNED BY tr_open;
DROP OWNED BY tr_x;
DROP ROLE tr_a;
DROP ROLE tr_x;
DROP ROLE tr_open;
