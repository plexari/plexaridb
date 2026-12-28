-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- A topology graph in the default graph.
--
-- The fast paths that read the store serve only the default graph, and
-- only while it is the catalog's one graph, so a topology graph registered
-- there reads through them.  In return every row in that graph belongs to
-- a registration: a value is read by graph, so a node of the graph's own
-- would lose its row.  Registration refuses a default graph that holds
-- such a node, and the store refuses a write of one.

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public;
SET client_min_messages = warning;

CREATE SCHEMA tgd;
CREATE TABLE tgd.customers (id int PRIMARY KEY, name text NOT NULL);
CREATE TABLE tgd.orders (id int PRIMARY KEY, customer_id int NOT NULL REFERENCES tgd.customers, total int);
INSERT INTO tgd.customers VALUES (1, 'Ada'), (2, 'Bob'), (3, 'Cyd');
INSERT INTO tgd.orders VALUES (10, 1, 5), (11, 1, 7), (12, 2, 9);

-- A default graph with a node of its own is refused, and its reads are untouched.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (976001, 'TgdNative', ARRAY['TgdNative'], '{"name": "mine"}');
RESET client_min_messages;
\set VERBOSITY terse
SELECT * FROM pdb_mapped_graph_create_topology('default', 'tgd.customers', ARRAY['id'], 'Customer', ARRAY['id', 'name']);
SELECT properties ->> 'name' AS native_still_reads FROM pdb_nodes WHERE node_id = 976001;
-- So is one with nodes staged for a build.
DELETE FROM pdb_nodes WHERE node_id = 976001;
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels) VALUES (976002, 'TgdNative', ARRAY['TgdNative']);
SELECT * FROM pdb_mapped_graph_create_topology('default', 'tgd.customers', ARRAY['id'], 'Customer', ARRAY['id', 'name']);
\set VERBOSITY default
DELETE FROM pdb_nodes_staging;

-- With none, it registers, and a second source joins it.
SELECT graph_id, nodes_synced FROM pdb_mapped_graph_create_topology('default', 'tgd.customers', ARRAY['id'], 'Customer', ARRAY['id', 'name']);
SELECT graph_id, nodes_synced FROM pdb_mapped_graph_create_topology('default', 'tgd.orders', ARRAY['id'], 'Order', ARRAY['id', 'total']);
SELECT pdb_mapped_graph_add_relation('default', 'tgd.orders', ARRAY['customer_id'], 'tgd.customers', 'PLACED_BY') AS relations;
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;

-- Reads answer from the source, through the store's fast paths: the graph is
-- the only one.
SELECT * FROM pdb_cypher('MATCH (c:Customer) RETURN c.name AS name ORDER BY name');
SELECT * FROM pdb_cypher('MATCH (o:Order)-[:PLACED_BY]->(c:Customer) WHERE c.name = ''Ada'' RETURN o.total AS total ORDER BY total');
SELECT pdb_tam_topology_scans() AS t0 \gset
SELECT * FROM pdb_cypher('MATCH (o:Order)-[:PLACED_BY]->(c:Customer) RETURN count(*) AS c');
SELECT pdb_tam_topology_scans() = :t0 AS read_no_table;
-- A value is current, with no refresh.
UPDATE tgd.customers SET name = 'Ida' WHERE id = 1;
SELECT * FROM pdb_cypher('MATCH (o:Order)-[:PLACED_BY]->(c:Customer) RETURN DISTINCT c.name AS name ORDER BY name');
UPDATE tgd.customers SET name = 'Ada' WHERE id = 1;

-- In the default graph too, a Cypher write goes to the source row, and a
-- create or delete brings the graph along (plexaridb_topology_writes has every
-- form); rolled back here.
BEGIN;
SELECT * FROM pdb_cypher('MATCH (c:Customer) WHERE c.name = ''Ada'' SET c.name = ''Ada Two'' RETURN c.name AS written');
SELECT name FROM tgd.customers WHERE id = 1;
SELECT * FROM pdb_cypher('MATCH (c:Customer) WHERE c.name = ''Cyd'' DETACH DELETE c');
SELECT * FROM pdb_cypher('CREATE (c:Customer {id: 7, name: ''Eve''}) RETURN c.name AS created');
SELECT id, name FROM tgd.customers ORDER BY id;
SELECT * FROM pdb_cypher('MATCH (c:Customer) RETURN c.name AS name ORDER BY name');
ROLLBACK;

-- The store refuses every other writer but the sync; a label no source holds,
-- and a property the source has no column for, are refused by the write-through.
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CREATE (:Note {t: ''x''})');
SELECT * FROM pdb_cypher('MATCH (c:Customer) WHERE c.name = ''Ada'' SET c.age = 1');
SELECT * FROM pdb_cypher('MERGE (c:Customer {id: 99})');
INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (976003, 'Note', ARRAY['Note']);
UPDATE pdb_nodes SET properties = '{"a": 1}' WHERE node_type = 'Customer';
DELETE FROM pdb_nodes WHERE node_type = 'Customer';
INSERT INTO pdb_edges (from_node, to_node, edge_type)
SELECT min(node_id), max(node_id), 'TGD_NEW' FROM pdb_nodes;
UPDATE pdb_edges SET properties = '{"a": 1}' WHERE edge_type = 'PLACED_BY';
INSERT INTO pdb_edge_payload (edge_id, properties)
SELECT min(edge_id), '{"a": 1}' FROM pdb_edges_topology;
SELECT * FROM pdb_cypher('MATCH ()-[r:PLACED_BY]->() SET r.a = 1');
DELETE FROM pdb_edges WHERE edge_type = 'PLACED_BY';
\set VERBOSITY default
SELECT count(*) AS nodes, (SELECT count(*) FROM pdb_edges) AS edges, (SELECT count(*) FROM pdb_edge_payload) AS payload FROM pdb_nodes;
-- A staged node is refused at the build that would take it in.
INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels) VALUES (976004, 'Note', ARRAY['Note']);
\set VERBOSITY terse
SELECT public.test_store_build() IS NOT NULL AS refused;
\set VERBOSITY default
DELETE FROM pdb_nodes_staging;

-- A refresh still writes: a new row reaches the graph.
INSERT INTO tgd.customers VALUES (4, 'Dee');
SET client_min_messages = warning;
SELECT pdb_mapped_graph_refresh('default') IS NOT NULL AS refreshed;
RESET client_min_messages;
SELECT * FROM pdb_cypher('MATCH (c:Customer) RETURN count(c) AS customers');

-- An edge still in the delta is refused as a built one is.
INSERT INTO tgd.orders VALUES (13, 2, 3);
SET client_min_messages = warning;
SELECT pdb_mapped_graph_refresh('default') IS NOT NULL AS refreshed;
RESET client_min_messages;
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH ()-[r:PLACED_BY]->() SET r.a = 1');
\set VERBOSITY default
DELETE FROM tgd.orders WHERE id = 13;

-- A row deleted from its source and not refreshed: where a value is read it is
-- gone, on a chain as on a plain scan, with no node made up in its place.
DELETE FROM tgd.orders WHERE id = 12;
SET client_min_messages = warning;
SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;
SELECT * FROM pdb_cypher('MATCH (o:Order)-[:PLACED_BY]->(c:Customer) RETURN o.total AS total, c.name AS name ORDER BY total');
SELECT * FROM pdb_cypher('MATCH (c:Customer)<-[:PLACED_BY]-(o:Order) RETURN c.name AS name, o.total AS total, labels(o) AS labels ORDER BY total');
-- Where no value is read the node is still counted until a refresh (orders 12
-- and 13), whatever the plan's shape: a scan at the plan's root that reads no
-- value answers as the same scan under a sort, and a Cypher statement that
-- reads a node by identity alone as count(o); one that reads a value of it
-- drops them, for every column it returns.
SELECT node_labels AS at_the_root FROM pdb_nodes WHERE node_labels @> ARRAY['Order']::text[];
SELECT node_labels AS under_a_sort FROM pdb_nodes WHERE node_labels @> ARRAY['Order']::text[] ORDER BY node_id;
SELECT * FROM pdb_cypher('MATCH (o:Order) RETURN count(o) AS orders');
SELECT * FROM pdb_cypher('MATCH (o:Order) RETURN id(o) IS NOT NULL AS identity_read');
SELECT * FROM pdb_cypher('MATCH (o:Order) RETURN count(o.total) AS totals');
SELECT * FROM pdb_cypher('MATCH (o:Order) RETURN count(o) AS orders, count(o.total) AS totals');

-- A drop takes what the map names and leaves the default graph.  It takes the
-- change-log triggers too: a write to the source then goes through in silence.
SET client_min_messages = warning;
SELECT pdb_mapped_graph_install_triggers('default') AS sources_with_triggers;
BEGIN;
SELECT pdb_mapped_graph_drop('default');
SELECT count(*) AS triggers_in_the_drop FROM pg_trigger WHERE tgrelid::regclass::text LIKE 'tgd.%' AND tgname LIKE '\_pdb\_vchange%';
ROLLBACK;
SELECT count(*) AS triggers_after_a_rollback FROM pg_trigger WHERE tgrelid::regclass::text LIKE 'tgd.%' AND tgname LIKE '\_pdb\_vchange%';
RESET client_min_messages;
SELECT pdb_mapped_graph_drop('default');
SELECT count(*) AS triggers_left FROM pg_trigger WHERE tgrelid::regclass::text LIKE 'tgd.%' AND tgname LIKE '\_pdb\_vchange%';
BEGIN;
INSERT INTO tgd.customers VALUES (90, 'Zoe');
UPDATE tgd.customers SET name = 'Zed' WHERE id = 90;
DELETE FROM tgd.customers WHERE id = 90;
ROLLBACK;
-- A trigger an earlier release's drop left behind warns, and no longer
-- refuses the write.
CREATE TRIGGER _pdb_vchange_1_tgd_customers_ins AFTER INSERT ON tgd.customers
    REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_insert('1', 'tgd', 'id', 'customers');
BEGIN;
INSERT INTO tgd.customers VALUES (91, 'Yan');
SELECT count(*) AS written FROM tgd.customers WHERE id = 91;
SELECT count(*) AS logged FROM pdb_mapped_change_log WHERE source_pk = '91';
ROLLBACK;
-- The same once the default graph is registered again over another table: the
-- trigger names a table that graph does not have.
BEGIN;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('default', 'tgd.orders', ARRAY['id'], 'Order', ARRAY['id', 'total']);
INSERT INTO tgd.customers VALUES (92, 'Xan');
SELECT count(*) AS written FROM tgd.customers WHERE id = 92;
SELECT count(*) AS logged FROM pdb_mapped_change_log WHERE source_pk = '92';
-- A trigger that names a table the graph does have, from another one, is
-- still refused.
CREATE TRIGGER forged AFTER INSERT ON tgd.customers
    REFERENCING NEW TABLE AS new_rows FOR EACH STATEMENT
    EXECUTE FUNCTION plexaridb._pdb_vchange_stmt_insert('1', 'tgd', 'id', 'orders');
\set VERBOSITY terse
SAVEPOINT refused;
INSERT INTO tgd.customers VALUES (93, 'Wim');
ROLLBACK TO SAVEPOINT refused;
-- What the hint says to run lets the table's writes through.
SET LOCAL client_min_messages TO error;
DO $$
DECLARE
    v_hint TEXT;
BEGIN
    INSERT INTO tgd.customers VALUES (93, 'Wim');
EXCEPTION WHEN object_not_in_prerequisite_state THEN
    GET STACKED DIAGNOSTICS v_hint = PG_EXCEPTION_HINT;
    EXECUTE substring(v_hint FROM 'DROP TRIGGER.*;');
END $$;
INSERT INTO tgd.customers VALUES (93, 'Wim');
SELECT name FROM tgd.customers WHERE id = 93;
\set VERBOSITY default
ROLLBACK;
DROP TRIGGER _pdb_vchange_1_tgd_customers_ins ON tgd.customers;
SELECT count(*) AS nodes_left, (SELECT count(*) FROM pdb_edges) AS edges_left, (SELECT count(*) FROM pdb_mapped_node_map) AS map_left FROM pdb_nodes;
SELECT graph_id, graph_name FROM pdb_graphs ORDER BY 1;
SELECT count(*) AS still_in_the_source FROM tgd.customers;
-- And the graph is an ordinary one again.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (976005, 'TgdNative', ARRAY['TgdNative'], '{"name": "back"}');
SELECT * FROM pdb_cypher('MATCH (n:TgdNative) RETURN n.name AS name');
DELETE FROM pdb_nodes WHERE node_id = 976005;

-- A named topology graph refuses a node of its own too: such a node would be
-- counted but its values never read.
SELECT graph_id > 1 AS named, nodes_synced FROM pdb_mapped_graph_create_topology('tgd_named', 'tgd.customers', ARRAY['id'], 'NamedCustomer', ARRAY['name']);
SET plexaridb.current_graph = 'tgd_named';
\set VERBOSITY terse
SELECT * FROM pdb_cypher('CREATE (:Note {t: ''x''})');
\set VERBOSITY default
SELECT * FROM pdb_cypher('MATCH (c:NamedCustomer) RETURN count(c) AS customers');
RESET plexaridb.current_graph;
SELECT pdb_mapped_graph_drop('tgd_named');
DROP SCHEMA tgd CASCADE;
