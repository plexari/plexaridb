-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- A join table in a topology graph.
--
-- Each row is one relationship, with no node of its own, so a hop is one hop.  The
-- graph's edges must always equal what the tables say, so every change below ends
-- in the same comparison, and a full refresh and an incremental one must agree.

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public;
SET client_min_messages = warning;

CREATE SCHEMA tj;
CREATE TABLE tj.people (id int PRIMARY KEY, name text);
CREATE TABLE tj.follows (id serial PRIMARY KEY, src int, dst int, since date);
CREATE TABLE tj.books (isbn text PRIMARY KEY, title text);
CREATE TABLE tj.wrote (author int NOT NULL, book text NOT NULL);
CREATE TABLE tj.pairs (a int NOT NULL, b int NOT NULL, name text, PRIMARY KEY (a, b));
CREATE TABLE tj.pair_links (a1 int, b1 int, a2 int, b2 int);
INSERT INTO tj.people SELECT i, 'p' || i FROM generate_series(1, 6) i;
INSERT INTO tj.follows (src, dst) VALUES (1, 2), (2, 3), (3, 4), (4, 1), (1, 2), (5, NULL), (NULL, 5), (1, 99);
INSERT INTO tj.books VALUES ('b1', 'One'), ('b2', 'Two');
INSERT INTO tj.wrote VALUES (1, 'b1'), (2, 'b1'), (2, 'b2');
INSERT INTO tj.pairs VALUES (1, 1, 'x'), (1, 2, 'y'), (2, 1, 'z');
INSERT INTO tj.pair_links VALUES (1, 1, 1, 2), (1, 2, 2, 1);

SELECT count(*) AS registered FROM (VALUES
    ('tj.people', 'Person', ARRAY['id'], ARRAY['id', 'name']),
    ('tj.books', 'Book', ARRAY['isbn'], ARRAY['isbn', 'title']),
    ('tj.pairs', 'Pair', ARRAY['a', 'b'], ARRAY['a', 'b', 'name'])
) v(src, label, keys, props), LATERAL pdb_mapped_graph_create_topology('default', src, keys, label, props) r;
RESET client_min_messages;

-- Do the graph's FOLLOWS edges equal the rows of the table, counting repeats?
CREATE FUNCTION tj.follows_agree(OUT agree boolean, OUT edges bigint, OUT rows_in_tables bigint)
LANGUAGE plpgsql AS $$
DECLARE
    v_graph jsonb;
    v_sql   jsonb;
BEGIN
    SELECT coalesce(jsonb_agg(c ORDER BY c->>'a', c->>'b'), '[]') INTO v_graph
      FROM pdb_cypher('MATCH (x:Person)-[:FOLLOWS]->(y:Person) RETURN x.id AS a, y.id AS b') c;
    SELECT coalesce(jsonb_agg(jsonb_build_object('a', f.src, 'b', f.dst) ORDER BY f.src::text, f.dst::text), '[]') INTO v_sql
      FROM tj.follows f
      JOIN tj.people s ON s.id = f.src
      JOIN tj.people d ON d.id = f.dst;
    agree := v_graph = v_sql;
    edges := jsonb_array_length(v_graph);
    rows_in_tables := jsonb_array_length(v_sql);
END $$;

-- Registration refuses what it could not keep right.
\set VERBOSITY terse
SELECT pdb_mapped_graph_add_join_table('default', 'follows', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
SELECT pdb_mapped_graph_add_join_table('default', 'tj.nothing', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
CREATE VIEW tj.aview AS SELECT * FROM tj.follows;
SELECT pdb_mapped_graph_add_join_table('default', 'tj.aview', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
CREATE TABLE tj.secured (src int, dst int);
ALTER TABLE tj.secured ENABLE ROW LEVEL SECURITY;
SELECT pdb_mapped_graph_add_join_table('default', 'tj.secured', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
-- Both ends are node sources of this graph.
CREATE TABLE tj.elsewhere (id int PRIMARY KEY);
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['src'], 'tj.elsewhere', ARRAY['dst'], 'tj.people', 'FOLLOWS');
SELECT pdb_mapped_graph_add_join_table('no_such_graph', 'tj.follows', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
SELECT pdb_mapped_graph_add_join_table('default', 'tj.people', ARRAY['id'], 'tj.people', ARRAY['id'], 'tj.people', 'SELF', true);
-- The columns are the key, in number, and in type, since a relationship is found by key text.
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['src', 'dst'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['nope'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY[]::text[], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
CREATE TABLE tj.wide (src bigint, dst numeric);
SELECT pdb_mapped_graph_add_join_table('default', 'tj.wide', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
-- A numeric's text carries its scale, so a key of another scale never meets.
CREATE TABLE tj.items (code numeric(10, 0) PRIMARY KEY);
CREATE TABLE tj.bought (who int, code numeric(10, 2));
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('default', 'tj.items', ARRAY['code'], 'Item', ARRAY['code']);
SELECT pdb_mapped_graph_add_join_table('default', 'tj.bought', ARRAY['who'], 'tj.people', ARRAY['code'], 'tj.items', 'BOUGHT');
-- Only the table's owner registers it.
SET client_min_messages = warning;
DROP ROLE IF EXISTS tj_stranger;
RESET client_min_messages;
CREATE ROLE tj_stranger NOLOGIN;
GRANT USAGE ON SCHEMA tj, plexaridb TO tj_stranger;
GRANT SELECT ON tj.follows TO tj_stranger;
SET ROLE tj_stranger;
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS', true);
SELECT * FROM pdb_mapped_graph_create_topology('default', 'tj.follows', ARRAY['id'], 'Follow', ARRAY['id']);
RESET ROLE;
REVOKE ALL ON tj.follows FROM tj_stranger;
REVOKE ALL ON SCHEMA tj, plexaridb FROM tj_stranger;
DROP ROLE tj_stranger;
-- Columns left behind read null, so the registrant says they accept that.
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS');
\set VERBOSITY default

SET client_min_messages = warning;
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'FOLLOWS', p_other_columns_stay => true) AS follows;
SELECT pdb_mapped_graph_add_join_table('default', 'tj.wrote', ARRAY['author'], 'tj.people', ARRAY['book'], 'tj.books', 'WROTE') AS wrote;
SELECT pdb_mapped_graph_add_join_table('default', 'tj.pair_links', ARRAY['a1', 'b1'], 'tj.pairs', ARRAY['a2', 'b2'], 'tj.pairs', 'LINKS') AS links;
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;
-- A table takes one role in a graph, and an edge type has one source.
\set VERBOSITY terse
SELECT pdb_mapped_graph_add_join_table('default', 'tj.follows', ARRAY['dst'], 'tj.people', ARRAY['src'], 'tj.people', 'FOLLOWED_BY', true);
CREATE TABLE tj.likes (a int, b int);
SELECT pdb_mapped_graph_add_join_table('default', 'tj.likes', ARRAY['a'], 'tj.people', ARRAY['b'], 'tj.people', 'FOLLOWS');
\set VERBOSITY default

-- A row is one edge and no node.  Two rows between one pair are two edges; a row
-- with a null end, or an end with no row, makes none.
SELECT * FROM tj.follows_agree();
SELECT count(*) AS nodes FROM pdb_nodes;
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:WROTE]->(b:Book) RETURN a.name AS who, b.title AS what ORDER BY who, what');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN a.name AS a, b.name AS b ORDER BY a');
-- Either way along it, and over several hops.
SELECT * FROM pdb_cypher('MATCH (p:Person {id: 1})-[:FOLLOWS]-(f:Person) RETURN count(DISTINCT f) AS c');
SELECT * FROM pdb_cypher('MATCH (p:Person {id: 1})-[:FOLLOWS*1..2]->(f:Person) RETURN f.id AS id ORDER BY id');
SELECT * FROM pdb_cypher('MATCH (p:Person {id: 1})-[:FOLLOWS*1..3]-(f:Person) WHERE f.id <> 1 RETURN count(DISTINCT f) AS c');
-- It reads no table: the connections are the store's.
SELECT pdb_tam_topology_scans() AS t0 \gset
SELECT * FROM pdb_cypher('MATCH (x:Person)-[:FOLLOWS]->(y:Person) RETURN count(*) AS c');
SELECT pdb_tam_topology_scans() = :t0 AS read_no_table;
-- A node's null column is a property not set: keys(n) and properties(n) leave
-- it out, as a native node's would.
UPDATE tj.people SET name = NULL WHERE id = 2;
SELECT * FROM pdb_cypher('MATCH (p:Person {id: 2}) RETURN keys(p) AS k, properties(p) AS props, p.name AS name');
UPDATE tj.people SET name = 'p2' WHERE id = 2;

-- A join-table row's other columns are not relationship properties: they read
-- null and keys(r) is empty, as the topology mode documentation says.
UPDATE tj.follows SET since = '2026-01-01' WHERE src = 1;
SELECT * FROM pdb_cypher('MATCH (:Person {id: 1})-[r:FOLLOWS]->(:Person {id: 2}) RETURN r.since AS since, type(r) AS t, keys(r) AS k LIMIT 1');

-- The store refuses any writer of these edges other than the graph's refresh:
-- a Cypher CREATE, SET or DELETE on them is an error.
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (a:Person {id: 5}), (b:Person {id: 6}) CREATE (a)-[:FOLLOWS]->(b)');
SELECT * FROM pdb_cypher('MATCH (:Person {id: 1})-[r:FOLLOWS]->() SET r.x = 1');
SELECT * FROM pdb_cypher('MATCH (:Person {id: 1})-[r:FOLLOWS]->() DELETE r');
\set VERBOSITY default
SELECT * FROM tj.follows_agree();

-- Every kind of change, by a full refresh.
INSERT INTO tj.follows (src, dst) VALUES (5, 6);
DELETE FROM tj.follows WHERE src = 2;
UPDATE tj.follows SET dst = 6 WHERE src = 3;
UPDATE tj.follows SET src = 6 WHERE src = 4;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM tj.follows_agree();
-- A person gone from the table takes the edges to and from them.
DELETE FROM tj.people WHERE id = 6;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM tj.follows_agree();
-- A new person, and a row that named them before they came.
INSERT INTO tj.people VALUES (99, 'late');
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM tj.follows_agree();

-- The same, row by row.  Triggers log the from key of a changed row, old and new.
SET client_min_messages = warning;
SELECT pdb_mapped_graph_install_triggers('default') AS tables_logged;
RESET client_min_messages;
SELECT tgname ~ 'follows' AS on_the_join_table, count(*) FROM pg_trigger
 WHERE tgrelid = 'tj.follows'::regclass AND NOT tgisinternal GROUP BY 1;
CREATE FUNCTION tj.step() RETURNS TABLE (agree boolean, edges bigint, rows_in_tables bigint)
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pdb_mapped_graph_refresh_incremental('default');
    RETURN QUERY SELECT * FROM tj.follows_agree();
END $$;
INSERT INTO tj.people VALUES (6, 'back');
INSERT INTO tj.follows (src, dst) VALUES (6, 1), (6, 1), (1, 6);
SELECT * FROM tj.step();
-- One of two parallel edges goes, and one stays.
DELETE FROM tj.follows WHERE id = (SELECT min(id) FROM tj.follows WHERE src = 6 AND dst = 1);
SELECT * FROM tj.step();
-- The from end moves: both the old key's edge and the new key's are redone.
UPDATE tj.follows SET src = 5 WHERE src = 6;
SELECT * FROM tj.step();
-- The to end moves, and the edge moves with it.
UPDATE tj.follows SET dst = 3 WHERE src = 5 AND dst = 1;
SELECT * FROM tj.step();
-- A change to a column no relationship reads.
UPDATE tj.follows SET since = '2026-02-02';
SELECT * FROM tj.step();
-- A to node goes, then a from node, then one comes back with its rows still there.
DELETE FROM tj.people WHERE id = 3;
SELECT * FROM tj.step();
DELETE FROM tj.people WHERE id = 1;
SELECT * FROM tj.step();
INSERT INTO tj.people VALUES (1, 'again'), (3, 'again');
SELECT * FROM tj.step();
-- Several statements together, and a change that undoes itself.
BEGIN;
INSERT INTO tj.follows (src, dst) VALUES (2, 5), (2, 5);
DELETE FROM tj.follows WHERE src = 2 AND dst = 5;
INSERT INTO tj.follows (src, dst) VALUES (2, 4);
UPDATE tj.follows SET dst = NULL WHERE src = 1 AND dst = 2;
COMMIT;
SELECT * FROM tj.step();
-- A to node's key changes: a row naming the old key makes no edge, and one
-- naming the new key does.
UPDATE tj.people SET id = 20 WHERE id = 4;
SELECT * FROM tj.step();
UPDATE tj.follows SET dst = 20 WHERE dst = 4;
SELECT * FROM tj.step();
-- A node goes and comes back between two refreshes: its edges both ways return.
DELETE FROM tj.people WHERE id = 5;
INSERT INTO tj.people VALUES (5, 'back again');
SELECT * FROM tj.step();

-- An incremental refresh and a full one leave the same edges.
SELECT array_agg(e ORDER BY e) AS incremental FROM (
    SELECT from_node || '>' || to_node AS e FROM pdb_edges_topology WHERE edge_type_id = pdb_edge_type_id('FOLLOWS')) x \gset
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT array_agg(e ORDER BY e) = :'incremental'::text[] AS full_agrees FROM (
    SELECT from_node || '>' || to_node AS e FROM pdb_edges_topology WHERE edge_type_id = pdb_edge_type_id('FOLLOWS')) x;
-- A key of two columns, row by row.
INSERT INTO tj.pair_links VALUES (2, 1, 1, 1);
DELETE FROM tj.pair_links WHERE a1 = 1 AND b1 = 1;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN a.name AS a, b.name AS b ORDER BY a');

-- The from key moves, and the old key's edge goes with it.
UPDATE tj.pair_links SET a1 = 1, b1 = 1 WHERE a1 = 2 AND b1 = 1;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN a.name AS a, b.name AS b ORDER BY a');
-- A row with no whole key names no node: every write to it still succeeds, and
-- it makes no edge until its key is whole.
INSERT INTO tj.pair_links VALUES (NULL, 1, 1, 1), (1, NULL, 1, 1);
UPDATE tj.pair_links SET a2 = 2, b2 = 1 WHERE a1 IS NULL;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN count(*) AS c');
UPDATE tj.pair_links SET a1 = 1 WHERE a1 IS NULL;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN count(*) AS c');
UPDATE tj.pair_links SET a1 = NULL WHERE b2 = 1 AND a2 = 2;
DELETE FROM tj.pair_links WHERE a1 IS NULL;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN count(*) AS c');

-- A to node's key of two columns changes, and then the rows follow it.
UPDATE tj.pairs SET b = 5 WHERE a = 1 AND b = 1;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN count(*) AS c');
UPDATE tj.pair_links SET b1 = 5, b2 = 5 WHERE a1 = 1 AND b1 = 1 AND a2 = 1 AND b2 = 1;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (a:Pair)-[:LINKS]->(b:Pair) RETURN a.name AS a, b.name AS b');

-- A named topology graph takes a join table too.  The fast paths that read the
-- store serve only the default graph, so its queries take a slower path.
SET client_min_messages = warning;
SELECT pdb_mapped_graph_drop('default');
SELECT count(*) AS nodes_left, (SELECT count(*) FROM pdb_edges_topology) AS edges_left FROM pdb_nodes;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tj_named', 'tj.people', ARRAY['id'], 'NamedPerson', ARRAY['id', 'name']);
SELECT pdb_mapped_graph_add_join_table('tj_named', 'tj.follows', ARRAY['src'], 'tj.people', ARRAY['dst'], 'tj.people', 'NAMED_FOLLOWS', true) AS follows;
RESET client_min_messages;
SET plexaridb.current_graph = 'tj_named';
SELECT * FROM pdb_cypher('MATCH (:NamedPerson)-[r:NAMED_FOLLOWS]->(:NamedPerson) RETURN count(r) AS c');
RESET plexaridb.current_graph;

SET client_min_messages = warning;
SELECT pdb_mapped_graph_drop('tj_named');
DROP SCHEMA tj CASCADE;
