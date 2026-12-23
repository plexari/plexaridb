-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher writes to a topology graph's nodes.
--
-- A topology graph keeps a node's values in its source table, so a property
-- write is a write to the node's source row, in the caller's transaction: what
-- the source holds afterwards is what the statement returns and what a later
-- read sees.  Every Cypher property form is here, each refusal, a rollback,
-- and the rights a write needs: the caller's and the running role's grants,
-- with the statement itself run as the table's owner.  CREATE inserts a source
-- row and DELETE deletes one, and the graph follows in the same transaction
-- (section 6).

CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public;
SET client_min_messages = warning;

CREATE SCHEMA tw;
CREATE TABLE tw.cust (
    id    int PRIMARY KEY,
    name  text,
    age   int,
    tags  text[],
    doc   jsonb,
    twice int GENERATED ALWAYS AS (age * 2) STORED,
    born  text NOT NULL DEFAULT 'here'
);
INSERT INTO tw.cust VALUES (1, 'ann', 30, '{a}', NULL), (2, 'bob', 40, NULL, NULL);

-- A source trigger: it rewrites a name, and records who ran it.
CREATE TABLE tw.audit (who text, what text);
CREATE FUNCTION tw.touch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.name = 'shout' THEN
        NEW.name := 'SHOUT';
    END IF;
    INSERT INTO tw.audit VALUES (current_user, NEW.name);
    RETURN NEW;
END $$;
CREATE TRIGGER tw_touch BEFORE UPDATE ON tw.cust FOR EACH ROW EXECUTE FUNCTION tw.touch();

SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tw_g', 'tw.cust', ARRAY['id'], 'TwCust');
SET plexaridb.current_graph = 'tw_g';

-- ----------------------------------------------------------------------------
-- 1. Each form reaches the source row
-- ----------------------------------------------------------------------------
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''ann''}) SET n.name = ''anne'' RETURN n.name AS name, n.age AS age');
SELECT id, name FROM tw.cust ORDER BY id;
-- SET n += map, a null clearing its column
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''bob''}) SET n += {age: 41, tags: [''b''], name: ''rob''} RETURN properties(n) AS p');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''rob''}) SET n += {tags: null} RETURN n.tags IS NULL AS cleared');
-- REMOVE n.p clears the column; the generated column follows it
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anne''}) REMOVE n.age RETURN properties(n) AS p');
SELECT id, age, twice FROM tw.cust ORDER BY id;
-- SET n.p = null is a REMOVE
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anne''}) SET n.tags = null RETURN keys(n) AS k');
-- A list into an array column, a map into a jsonb column
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anne''}) SET n.tags = [''x'', ''y''], n.doc = {a: 1} RETURN n.tags AS t, n.doc AS d');
-- SET n = map clears the property columns it does not name, and leaves the generated one
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anne''}) SET n = {name: ''anna'', born: ''there''} RETURN properties(n) AS p');
SELECT * FROM tw.cust WHERE id = 1;
-- A value that depends on the row, over every node
SELECT * FROM pdb_cypher('MATCH (n:TwCust) SET n.age = coalesce(n.age, 0) + 1 RETURN n.name AS name, n.age AS age ORDER BY name');
SELECT id, age, twice FROM tw.cust ORDER BY id;
-- The same value for every node: the shape an ordinary graph writes as
-- one batched update, which a topology graph writes to the source rows
SELECT * FROM pdb_cypher('MATCH (n:TwCust) SET n.age = 7 RETURN count(*) AS set');
-- A later MATCH in the same statement reads what the source holds
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 5 WITH n MATCH (m:TwCust {name: ''anna''}) RETURN m.age AS age, m.twice AS twice');
-- A source trigger's rewrite is what the statement returns
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''rob''}) SET n.name = ''shout'' RETURN n.name AS name');
-- The counters count what the same write to an ordinary graph counts
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n += {age: 6, tags: null, doc: null}');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) REMOVE n.age');

-- The source trigger ran as the table's owner, not the writer.
SELECT DISTINCT who = (SELECT r.rolname FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
                        WHERE c.oid = 'tw.cust'::regclass) AS ran_as_owner
FROM tw.audit;
-- The sync flag, which lets the sync's own writes past the SQL-level
-- write guard trigger, is off after a write.
SELECT current_setting('plexaridb.mapped_sync_in_progress') AS sync_flag;

-- ----------------------------------------------------------------------------
-- 2. Refusals
-- ----------------------------------------------------------------------------
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.nope = 1');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.id = 9');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.twice = 9');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.name = [1, 2]');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n = {name: ''z''}');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.doc.a = 2');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) REMOVE n.doc.a');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = ''old''');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n:Other');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) REMOVE n:TwCust');
SELECT * FROM pdb_cypher('MERGE (n:TwCust {name: ''anna''}) ON MATCH SET n.age = 1');
SELECT * FROM pdb_cypher('MATCH (a:TwCust {name: ''anna''}) CREATE (a)-[:KNOWS]->(a)');
-- A node whose source row is gone is not matched, so nothing is written for it.
BEGIN;
ALTER TABLE tw.cust DISABLE TRIGGER USER;
DELETE FROM tw.cust WHERE id = 2;
SELECT * FROM pdb_cypher('MATCH (n:TwCust) SET n.age = 1');
ROLLBACK;
-- A READ ONLY transaction cannot write the source.
BEGIN READ ONLY;
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 1');
ROLLBACK;
\set VERBOSITY default

-- ----------------------------------------------------------------------------
-- 3. A rollback leaves the source and the graph as they were
-- ----------------------------------------------------------------------------
SELECT jsonb_agg(to_jsonb(c) ORDER BY id) AS before FROM tw.cust c \gset
BEGIN;
SELECT * FROM pdb_cypher('MATCH (n:TwCust) SET n += {age: 99, name: ''gone''} RETURN count(*) AS written');
ROLLBACK;
SELECT jsonb_agg(to_jsonb(c) ORDER BY id) = :'before'::jsonb AS source_unchanged FROM tw.cust c;
SELECT * FROM pdb_cypher('MATCH (n:TwCust) RETURN n.name AS name, n.age AS age ORDER BY name');

-- ----------------------------------------------------------------------------
-- 4. Rights: the caller and the running role both need the grants
-- ----------------------------------------------------------------------------
SET client_min_messages = warning;
DROP ROLE IF EXISTS tw_writer;
CREATE ROLE tw_writer NOLOGIN;
SELECT pdb_grant_tenant_access('tw_writer') IS NOT NULL AS granted;
RESET client_min_messages;
GRANT USAGE ON SCHEMA tw TO tw_writer;
GRANT SELECT ON tw.cust TO tw_writer;
\set VERBOSITY terse
-- No UPDATE grant
SET ROLE tw_writer;
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 10');
RESET ROLE;
-- UPDATE on one column writes that column and no other
GRANT UPDATE (age) ON tw.cust TO tw_writer;
SET ROLE tw_writer;
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 10 RETURN n.age AS age');
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.name = ''x''');
RESET ROLE;
-- A writer who may not read the values back is refused
REVOKE SELECT ON tw.cust FROM tw_writer;
GRANT SELECT (id, age) ON tw.cust TO tw_writer;
SET ROLE tw_writer;
SELECT * FROM pdb_cypher('MATCH (n:TwCust) WHERE id(n) > 0 SET n.age = 11');
RESET ROLE;
GRANT SELECT ON tw.cust TO tw_writer;
-- A definer whose owner holds the grant does not lift a caller who does not
REVOKE UPDATE (age) ON tw.cust FROM tw_writer;
CREATE FUNCTION tw.lift() RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v bigint;
BEGIN
    SELECT count(*) INTO v FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 12 RETURN n.age AS a') t;
    RETURN v;
END $$;
GRANT EXECUTE ON FUNCTION tw.lift() TO tw_writer;
SET ROLE tw_writer;
SELECT tw.lift();
RESET ROLE;
-- A caller who holds the grant does not lift a definer who does not
GRANT UPDATE (age) ON tw.cust TO tw_writer;
GRANT CREATE ON SCHEMA tw TO tw_writer;
SET ROLE tw_writer;
CREATE FUNCTION tw.keep() RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v bigint;
BEGIN
    SELECT count(*) INTO v FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 13 RETURN n.age AS a') t;
    RETURN v;
END $$;
RESET ROLE;
REVOKE UPDATE (age) ON tw.cust FROM tw_writer;
GRANT UPDATE (age) ON tw.cust TO current_user;
SELECT tw.keep();
-- Row security on the source refuses the write, as it refuses the read
GRANT UPDATE (age) ON tw.cust TO tw_writer;
ALTER TABLE tw.cust ENABLE ROW LEVEL SECURITY;
CREATE POLICY tw_all ON tw.cust TO tw_writer USING (true);
SET ROLE tw_writer;
SELECT * FROM pdb_cypher('MATCH (n:TwCust {name: ''anna''}) SET n.age = 14');
RESET ROLE;
DROP POLICY tw_all ON tw.cust;
ALTER TABLE tw.cust DISABLE ROW LEVEL SECURITY;
\set VERBOSITY default
SELECT id, name, age FROM tw.cust ORDER BY id;

-- ----------------------------------------------------------------------------
-- 5. A graph that copies its source rows (not a topology graph) still
--    refuses a write to a synced node
-- ----------------------------------------------------------------------------
CREATE TABLE tw.copied (id int PRIMARY KEY, name text);
INSERT INTO tw.copied VALUES (1, 'kept');
SELECT nodes_synced FROM pdb_mapped_graph_create('tw_copy', 'tw.copied', ARRAY['id'], 'TwCopied');
SET plexaridb.current_graph = 'tw_copy';
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (n:TwCopied) SET n.name = ''lost''');
\set VERBOSITY default
SELECT name FROM tw.copied;
RESET plexaridb.current_graph;

-- ----------------------------------------------------------------------------
-- 6. CREATE inserts a source row, DELETE deletes one, and the graph follows
-- ----------------------------------------------------------------------------
-- Customers keyed by a serial, orders naming a customer by a foreign key that
-- restricts its delete, and a join table of who knows whom that cascades.
CREATE SCHEMA tc;
CREATE TABLE tc.cust (id serial PRIMARY KEY, name text, born text NOT NULL DEFAULT 'here');
CREATE TABLE tc.ord (oid int PRIMARY KEY, cust_id int REFERENCES tc.cust(id), amt int);
CREATE TABLE tc.knows (a int REFERENCES tc.cust(id) ON DELETE CASCADE,
                       b int REFERENCES tc.cust(id) ON DELETE CASCADE);
INSERT INTO tc.cust (name) VALUES ('ann'), ('bob'), ('cy');
INSERT INTO tc.ord VALUES (10, 1, 5), (11, 2, 6);
INSERT INTO tc.knows VALUES (1, 2), (2, 3);
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tc_g', 'tc.cust', ARRAY['id'], 'TcCust');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tc_g', 'tc.ord', ARRAY['oid'], 'TcOrd');
SELECT pdb_mapped_graph_add_relation('tc_g', 'tc.ord', ARRAY['cust_id'], 'tc.cust', 'PLACED_BY') AS relations;
SELECT pdb_mapped_graph_add_join_table('tc_g', 'tc.knows', ARRAY['a'], 'tc.cust', ARRAY['b'], 'tc.cust', 'KNOWS') AS relations;
SET plexaridb.current_graph = 'tc_g';
-- Every relationship, by its ends' values: a key column is not a property,
-- so an order shows its amount.
CREATE FUNCTION tc.edges() RETURNS SETOF jsonb LANGUAGE sql AS $$
    SELECT * FROM plexaridb.pdb_cypher('MATCH (a)-[r]->(b) RETURN coalesce(a.name, toString(a.amt)) AS a, type(r) AS t, b.name AS b ORDER BY a, t, b')
$$;
SELECT count(*) AS mapped FROM pdb_mapped_node_map m
 WHERE m.source_schema = 'tc' AND m.deleted_at IS NULL \gset
SELECT jsonb_agg(e) AS edges_before FROM tc.edges() e \gset

BEGIN;
-- CREATE with the key left to its default: the row's defaults come back
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''dee''}) RETURN n.name AS name, n.born AS born, n.id IS NULL AS key_not_a_property');
SELECT id, name, born FROM tc.cust WHERE name = 'dee';
-- A later MATCH in the same statement finds it, and so does the next statement
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''eve''}) WITH n MATCH (m:TcCust {name: ''eve''}) RETURN id(m) = id(n) AS same');
SELECT * FROM pdb_cypher('MATCH (n:TcCust) RETURN n.name AS name ORDER BY name');
-- An order created naming a customer has its relationship at once
SELECT * FROM pdb_cypher('CREATE (o:TcOrd {oid: 12, cust_id: 3, amt: 7}) WITH o MATCH (o)-[:PLACED_BY]->(c) RETURN c.name AS name');
-- Several rows, one statement each
SELECT * FROM pdb_cypher('UNWIND [''f1'', ''f2''] AS nm CREATE (n:TcCust {name: nm}) RETURN count(*) AS created');
-- The counters count what the same write to an ordinary graph counts
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''gus'', born: ''there''})');
-- A plain DELETE of a node with a relationship raises, as for any node
\set VERBOSITY terse
SAVEPOINT s;
SELECT * FROM pdb_cypher('MATCH (o:TcOrd {amt: 6}) DELETE o');
ROLLBACK TO s;
\set VERBOSITY default
-- DETACH DELETE deletes the row; the graph drops the node and its relationship
SELECT * FROM pdb_cypher('MATCH (o:TcOrd {amt: 6}) DETACH DELETE o');
SELECT oid FROM tc.ord ORDER BY oid;
-- A customer's join rows cascade at the source; the graph drops its relationships
SELECT * FROM pdb_cypher('MATCH (c:TcCust {name: ''bob''}) DETACH DELETE c');
SELECT * FROM tc.knows;
SELECT * FROM tc.edges();
-- What a deleted node's variable reads afterwards, as for any node
\set VERBOSITY terse
SAVEPOINT s;
SELECT * FROM pdb_cypher('MATCH (c:TcCust {name: ''dee''}) DETACH DELETE c RETURN c.name');
ROLLBACK TO s;
-- A foreign key that restricts raises the source's own error
SAVEPOINT s;
SELECT * FROM pdb_cypher('MATCH (c:TcCust {name: ''ann''}) DETACH DELETE c');
ROLLBACK TO s;
\set VERBOSITY default
-- A node with no relationship, of a table no foreign key names, is deleted
-- by a plain DELETE
SELECT * FROM pdb_cypher('CREATE (o:TcOrd {oid: 13, amt: 9})');
SELECT * FROM pdb_cypher('MATCH (o:TcOrd {amt: 9}) DELETE o');
SELECT count(*) AS left FROM tc.ord WHERE oid = 13;
-- The sync flag the write guard trigger reads is off after the graph
-- follows.
SELECT current_setting('plexaridb.mapped_sync_in_progress') AS sync_flag;
ROLLBACK;

-- A rollback leaves the source, the map and the relationships as they were.
SELECT count(*) = :mapped AS map_unchanged FROM pdb_mapped_node_map m
 WHERE m.source_schema = 'tc' AND m.deleted_at IS NULL;
SELECT jsonb_agg(e) = :'edges_before'::jsonb AS edges_unchanged FROM tc.edges() e;
SELECT id, name FROM tc.cust ORDER BY id;

\set VERBOSITY terse
-- A plain DELETE refuses while a foreign key would change other rows: the
-- join table's cascade, though this customer has no row there.  DETACH
-- DELETE is the form that lets it act.
SELECT * FROM pdb_cypher('CREATE (c:TcCust {name: ''hal''}) WITH c DELETE c');
-- A label no table holds, and more than one label
SELECT * FROM pdb_cypher('CREATE (n:TcNope {name: ''x''})');
SELECT * FROM pdb_cypher('CREATE (n:TcCust:TcOrd {name: ''x''})');
-- A property the table has no column for
SELECT * FROM pdb_cypher('CREATE (n:TcCust {nope: 1})');
-- MERGE stays refused
SELECT * FROM pdb_cypher('MERGE (n:TcCust {name: ''hal''})');
-- A key the source cannot hold
SELECT * FROM pdb_cypher('CREATE (o:TcOrd {amt: 1})');

-- Rights: INSERT on the columns given, DELETE on the table.
SET client_min_messages = warning;
DROP ROLE IF EXISTS tc_writer;
CREATE ROLE tc_writer NOLOGIN;
SELECT pdb_grant_tenant_access('tc_writer') IS NOT NULL AS granted;
RESET client_min_messages;
GRANT USAGE ON SCHEMA tc TO tc_writer;
GRANT SELECT ON tc.cust, tc.ord, tc.knows TO tc_writer;
SET ROLE tc_writer;
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''ida''})');
SELECT * FROM pdb_cypher('CREATE (n:TcCust)');
SELECT * FROM pdb_cypher('MATCH (c:TcCust {name: ''cy''}) DETACH DELETE c');
RESET ROLE;
GRANT INSERT (born) ON tc.cust TO tc_writer;
GRANT USAGE ON SEQUENCE tc.cust_id_seq TO tc_writer;
SET ROLE tc_writer;
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''ida''})');
BEGIN;
SELECT * FROM pdb_cypher('CREATE (n:TcCust {born: ''far''}) RETURN n.born AS born');
ROLLBACK;
RESET ROLE;
-- A tenant session does not run the graph's sync, so it cannot create or
-- delete a node: a node it made would carry no tenant stamp.
BEGIN;
SET LOCAL plexaridb.tenant_id = 'tc_tenant';
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''ida''})');
ROLLBACK;
-- A source renamed since registration, with another table under its old name:
-- the create reaches the renamed table and syncs from it, and the other table
-- is neither written nor read.
BEGIN;
ALTER TABLE tc.cust RENAME TO cust_was;
CREATE TABLE tc.cust (id int PRIMARY KEY, name text);
SELECT * FROM pdb_cypher('CREATE (n:TcCust {name: ''ida''})');
SELECT count(*) AS in_renamed FROM tc.cust_was WHERE name = 'ida';
SELECT count(*) AS in_other FROM tc.cust;
SELECT * FROM pdb_cypher('MATCH (n:TcCust {name: ''ida''}) RETURN count(n) AS ida');
ROLLBACK;
\set VERBOSITY default
RESET plexaridb.current_graph;

-- The sync a create or delete runs for the graph is run as the graph's
-- recorded owner, as a refresh is: with the owner's rights on the source and
-- no one else's.  tf_owner registers its table; tf_writer, with rights on the
-- table and none on the graph, creates through it.
SET client_min_messages = warning;
DROP ROLE IF EXISTS tf_owner;
DROP ROLE IF EXISTS tf_writer;
DROP ROLE IF EXISTS tf_new;
CREATE ROLE tf_owner NOLOGIN;
CREATE ROLE tf_writer NOLOGIN;
CREATE ROLE tf_new NOLOGIN;
GRANT USAGE ON SCHEMA plexaridb TO tf_owner, tf_new;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA plexaridb TO tf_owner, tf_new;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA plexaridb TO tf_owner, tf_new;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA plexaridb TO tf_owner, tf_new;
REVOKE ALL ON plexaridb.pdb_mapped_graph_owner FROM tf_owner, tf_new;
SELECT pdb_grant_tenant_access('tf_writer') IS NOT NULL AS granted;
CREATE SCHEMA tf;
GRANT USAGE, CREATE ON SCHEMA tf TO tf_owner;
GRANT USAGE ON SCHEMA tf TO tf_writer, tf_new;
SET ROLE tf_owner;
CREATE TABLE tf.item (id serial PRIMARY KEY, name text);
INSERT INTO tf.item (name) VALUES ('a');
GRANT SELECT, INSERT, DELETE ON tf.item TO tf_writer;
GRANT USAGE ON SEQUENCE tf.item_id_seq TO tf_writer;
SET client_min_messages = error;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tf_g', 'tf.item', ARRAY['id'], 'TfItem');
RESET ROLE;
RESET client_min_messages;
SET plexaridb.current_graph = 'tf_g';
SET ROLE tf_writer;
SELECT * FROM pdb_cypher('CREATE (n:TfItem {name: ''b''}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TfItem) RETURN count(n) AS items');
RESET ROLE;
-- The table passes to another owner, and the graph's owner holds nothing on
-- it: the create's sync cannot read the source, and the create is refused
-- whole.  With SELECT granted back it goes through.
ALTER TABLE tf.item OWNER TO tf_new;
\set VERBOSITY terse
SET ROLE tf_writer;
SELECT * FROM pdb_cypher('CREATE (n:TfItem {name: ''c''}) RETURN n.name AS name');
RESET ROLE;
SELECT count(*) AS rows_after_the_refusal FROM tf.item;
GRANT SELECT ON tf.item TO tf_owner;
SET ROLE tf_writer;
SELECT * FROM pdb_cypher('CREATE (n:TfItem {name: ''c''}) RETURN n.name AS name');
RESET ROLE;
-- The table's new owner registers it in a graph of its own.  That graph's
-- mapping does not take the first graph's anchor, though it is an anchor of
-- the same table: an anchor is its graph's owner's.
SELECT m.anchor_oid AS tf_anchor FROM pdb_mapped_graph_mappings m WHERE m.graph_name = 'tf_g' \gset
SET ROLE tf_new;
SET client_min_messages = error;
SELECT nodes_synced FROM pdb_mapped_graph_create('tf_n', 'tf.item', ARRAY['id'], 'TfCopy');
RESET client_min_messages;
UPDATE pdb_mapped_graph_mappings SET anchor_oid = :tf_anchor WHERE graph_name = 'tf_n';
SELECT pdb_mapped_graph_drop('tf_n') IS NOT NULL AS dropped;
RESET ROLE;
SELECT count(*) AS anchors_kept FROM pg_class WHERE oid = :tf_anchor;
-- The guard reads the catalogs with the system's own operators, whatever
-- the writer's search path puts first.  The writer here has the first
-- graph's owner's rights, so the anchor's ownership refuses nothing, and
-- an "=" of its own that calls every two oids equal: the first graph's
-- anchor is still not the anchor of another table.
CREATE TABLE tf.other (id INT PRIMARY KEY);
ALTER TABLE tf.other OWNER TO tf_new;
GRANT tf_owner TO tf_new;
CREATE SCHEMA tf_ops;
GRANT USAGE ON SCHEMA tf_ops TO tf_new;
CREATE FUNCTION tf_ops.always(oid, oid) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT true';
CREATE OPERATOR tf_ops.= (LEFTARG = oid, RIGHTARG = oid, FUNCTION = tf_ops.always);
SET ROLE tf_new;
SET client_min_messages = error;
SELECT nodes_synced FROM pdb_mapped_graph_create('tf_n2', 'tf.other', ARRAY['id'], 'TfOther');
RESET client_min_messages;
SET search_path = tf_ops, plexaridb, pg_catalog, public;
UPDATE pdb_mapped_graph_mappings SET anchor_oid = :tf_anchor WHERE graph_name = 'tf_n2';
RESET search_path;
SELECT pdb_mapped_graph_drop('tf_n2') IS NOT NULL AS dropped;
RESET ROLE;
REVOKE tf_owner FROM tf_new;
DROP SCHEMA tf_ops CASCADE;
DROP TABLE tf.other;
-- A graph with no owner row syncs for no one, a create included; and with
-- its registrations in place it is not renamed or deleted by a role that
-- holds the tables.
DELETE FROM pdb_mapped_graph_owner o USING pdb_graphs g
 WHERE g.graph_id = o.graph_id AND g.graph_name = 'tf_g';
SET ROLE tf_new;
UPDATE pdb_graphs SET graph_name = 'tf_taken' WHERE graph_name = 'tf_g';
DELETE FROM pdb_graphs WHERE graph_name = 'tf_g';
RESET ROLE;
SET ROLE tf_writer;
SELECT * FROM pdb_cypher('CREATE (n:TfItem {name: ''d''}) RETURN n.name AS name');
RESET ROLE;
SELECT string_agg(name, ' ' ORDER BY id) AS rows_kept FROM tf.item;
\set VERBOSITY default
-- The sync's entry is the access method's: no SQL function starts it, and
-- the function it runs answers only inside the owner's switch.
SELECT count(*) AS sql_entries FROM pg_proc WHERE proname = 'pdb_mapped_follow_as_owner';
SELECT _pdb_mapped_follow_node(g.graph_id, 'tf.item'::regclass, 'tf', 'item', ARRAY['1'])
  FROM pdb_graphs g WHERE g.graph_name = 'tf_g';
RESET plexaridb.current_graph;
SELECT pdb_mapped_graph_set_owner('tf_g', 'tf_owner');

SET client_min_messages = warning;
SELECT pdb_mapped_graph_drop('tf_g') IS NOT NULL AS dropped;
DROP SCHEMA tf CASCADE;
REVOKE ALL ON SCHEMA plexaridb FROM tf_owner, tf_writer, tf_new;
DROP OWNED BY tf_owner, tf_writer, tf_new;
DROP ROLE tf_owner;
DROP ROLE tf_writer;
DROP ROLE tf_new;
SELECT pdb_mapped_graph_drop('tw_g') IS NOT NULL AS dropped;
SELECT pdb_mapped_graph_drop('tw_copy') IS NOT NULL AS dropped;
SELECT pdb_mapped_graph_drop('tc_g') IS NOT NULL AS dropped;
DROP SCHEMA tw CASCADE;
DROP SCHEMA tc CASCADE;
REVOKE ALL ON SCHEMA plexaridb FROM tw_writer, tc_writer;
DROP OWNED BY tw_writer, tc_writer;
DROP ROLE tw_writer;
DROP ROLE tc_writer;
