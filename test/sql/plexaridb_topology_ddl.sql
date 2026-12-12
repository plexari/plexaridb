-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- DDL on the source tables of a topology graph.
--
-- Each source has an anchor: a view in plexaridb_sources over the columns the
-- graph reads, returning no row.  PostgreSQL refuses, through it, a DROP or a
-- type change that would break the graph; with CASCADE the graph follows the
-- drop in the same statement; a rename is followed.  Each case is marked
-- "-- ddl: <case>", and scripts/check-topology-ddl.sh fails when a case on its
-- list has no mark here.
--
-- The graph: people with pets (a relation over the pet's foreign key) who know
-- each other (a join table), all in the default graph, so the store serves it.

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public;

CREATE SCHEMA td;
CREATE TABLE td.person (id bigint PRIMARY KEY, name text, city text);
CREATE TABLE td.pet (pet_id bigint PRIMARY KEY, owner_id bigint REFERENCES td.person (id), pname text);
CREATE TABLE td.knows (src bigint NOT NULL REFERENCES td.person (id),
                       dst bigint NOT NULL REFERENCES td.person (id), PRIMARY KEY (src, dst));
INSERT INTO td.person VALUES (1, 'Ada', 'London'), (2, 'Grace', 'NYC'), (3, 'Linus', 'Helsinki');
INSERT INTO td.pet VALUES (10, 1, 'Rex'), (11, 2, 'Tom');
INSERT INTO td.knows VALUES (1, 2), (2, 3);

CREATE FUNCTION td.register() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    SET LOCAL client_min_messages = warning;
    PERFORM pdb_mapped_graph_create_topology('default', 'td.person', ARRAY['id'], 'Person',
                                               ARRAY['id', 'name', 'city']);
    PERFORM pdb_mapped_graph_create_topology('default', 'td.pet', ARRAY['pet_id'], 'Pet',
                                               ARRAY['pet_id', 'pname']);
    PERFORM pdb_mapped_graph_add_relation('default', 'td.pet', ARRAY['owner_id'], 'td.person',
                                            'OWNED_BY');
    PERFORM pdb_mapped_graph_add_join_table('default', 'td.knows', ARRAY['src'], 'td.person',
                                              ARRAY['dst'], 'td.person', 'KNOWS');
END $$;

-- What the graph holds, store and source reads alike: per label and type the
-- count, and the people's names and cities.
CREATE FUNCTION td.shape() RETURNS TABLE(what text, n bigint) LANGUAGE sql AS $$
    SELECT 'Person', (SELECT (c->>'c')::bigint FROM pdb_cypher('MATCH (p:Person) RETURN count(p) AS c') c)
    UNION ALL
    SELECT 'Pet', (SELECT (c->>'c')::bigint FROM pdb_cypher('MATCH (p:Pet) RETURN count(p) AS c') c)
    UNION ALL
    SELECT 'OWNED_BY', (SELECT (c->>'c')::bigint FROM pdb_cypher('MATCH ()-[r:OWNED_BY]->() RETURN count(r) AS c') c)
    UNION ALL
    SELECT 'KNOWS', (SELECT (c->>'c')::bigint FROM pdb_cypher('MATCH ()-[r:KNOWS]->() RETURN count(r) AS c') c)
    UNION ALL
    SELECT 'node map', (SELECT count(*) FROM pdb_mapped_node_map)
    UNION ALL
    SELECT 'anchors', (SELECT count(*) FROM pg_class c
                        WHERE c.relnamespace = 'plexaridb_sources'::regnamespace);
$$;

SELECT td.register();
SELECT test_store_build() AS built;

-- Each source has one anchor, over its keys, its foreign keys and its listed
-- properties, each once, returning no row; it belongs to the graph's owner and
-- grants nothing.
SELECT m.source_table, m.mapping_type, m.edge_type,
       (SELECT array_agg(a.name ORDER BY a.attnum) FROM _pdb_mapped_anchor_columns(m.anchor_oid) a) AS anchored
  FROM pdb_mapped_graph_mappings m ORDER BY 1, 2, 3;
SELECT count(*) AS anchors,
       bool_and(c.relacl::text NOT LIKE '%=r/%' AND c.relacl::text NOT LIKE '{=%') AS no_public_grant,
       bool_and(pg_get_viewdef(c.oid) LIKE '%WHERE false%') AS returns_no_row,
       bool_and(c.reloptions @> ARRAY['security_invoker=true']) AS invoker
  FROM pg_class c WHERE c.relnamespace = 'plexaridb_sources'::regnamespace;
SELECT * FROM td.shape();

-- ddl: drop-table
-- A plain DROP is refused, with PostgreSQL's own message naming the anchor.
DROP TABLE td.knows;

-- ddl: drop-column
ALTER TABLE td.person DROP COLUMN city;

-- ddl: alter-column-type
-- Of a property and of a key alike.
ALTER TABLE td.person ALTER COLUMN city TYPE varchar(80);
ALTER TABLE td.pet ALTER COLUMN pet_id TYPE numeric(10, 2);

-- ddl: drop-anchor
-- The anchor itself cannot be dropped out from under its source.
DO $$ BEGIN
    EXECUTE format('DROP VIEW %s', (SELECT m.anchor_oid::regclass FROM pdb_mapped_graph_mappings m
                                     WHERE m.source_table = 'pet' LIMIT 1));
END $$;

-- ddl: rename-column
-- A property keeps the name Cypher reads it by; its column is followed.
ALTER TABLE td.person RENAME COLUMN name TO full_name;
SELECT properties_columns, properties_sources FROM pdb_mapped_graph_mappings
 WHERE source_table = 'person';
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name ORDER BY name');
-- A write through the renamed property reaches the renamed column.
SELECT * FROM pdb_cypher('MATCH (p:Person {id: 1}) SET p.name = ''Ada L'' RETURN p.name AS name');
SELECT id, full_name FROM td.person ORDER BY id;
-- Two columns swapping names: each property stays with its column.
ALTER TABLE td.person RENAME COLUMN full_name TO tmp;
ALTER TABLE td.person RENAME COLUMN city TO full_name;
ALTER TABLE td.person RENAME COLUMN tmp TO city;
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name, p.city AS city ORDER BY name');
ALTER TABLE td.person RENAME COLUMN full_name TO tmp;
ALTER TABLE td.person RENAME COLUMN city TO full_name;
ALTER TABLE td.person RENAME COLUMN tmp TO city;
ALTER TABLE td.person RENAME COLUMN full_name TO name;
SELECT properties_columns, properties_sources FROM pdb_mapped_graph_mappings
 WHERE source_table = 'person';
-- A foreign key and a key renamed: the relation and the nodes stay, and a
-- refresh reads them under their new names.
ALTER TABLE td.pet RENAME COLUMN owner_id TO holder;
ALTER TABLE td.pet RENAME COLUMN pet_id TO pid;
SELECT mapping_type, id_columns, fk_columns FROM pdb_mapped_graph_mappings
 WHERE source_table = 'pet' ORDER BY 1;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM pdb_cypher('MATCH (p:Pet)-[:OWNED_BY]->(o:Person) RETURN p.pet_id AS pet, p.pname AS pname, o.id AS owner ORDER BY pet');
-- The change log keys a renamed key's rows under its new name.
SET client_min_messages = warning;
SELECT pdb_mapped_graph_install_triggers('default') > 0 AS logging;
RESET client_min_messages;
INSERT INTO td.pet VALUES (12, 3, 'Kit');
SELECT source_table, source_pk FROM pdb_mapped_change_log WHERE applied_at IS NULL ORDER BY log_seq;
SELECT count(*) > 0 AS applied FROM pdb_mapped_graph_refresh_incremental('default');
SELECT * FROM pdb_cypher('MATCH (p:Pet) RETURN p.pet_id AS pet ORDER BY pet');
DELETE FROM td.pet WHERE pid = 12;
SELECT count(*) > 0 AS applied FROM pdb_mapped_graph_refresh_incremental('default');

-- ddl: rename-table
-- A renamed source is still held, by OID.
ALTER TABLE td.knows RENAME TO knows2;
SELECT * FROM pdb_cypher('MATCH (a:Person)-[:KNOWS]->(b:Person) RETURN a.id AS a, b.id AS b ORDER BY a');
ALTER TABLE td.knows2 RENAME TO knows;
DROP TABLE td.knows;

-- ddl: release-bind
-- An intended change between release and bind, in one transaction.
BEGIN;
SELECT pdb_mapped_source_release('default', 'td.person');
ALTER TABLE td.person ALTER COLUMN city TYPE varchar(80);
SELECT pdb_mapped_source_bind('default', 'td.person');
COMMIT;
SELECT * FROM pdb_cypher('MATCH (p:Person {id: 2}) RETURN p.city AS city');
-- A property whose column goes while released leaves the label, with a notice.
BEGIN;
SELECT pdb_mapped_source_release('default', 'td.person');
ALTER TABLE td.person DROP COLUMN city;
SELECT pdb_mapped_source_bind('default', 'td.person');
SELECT properties_columns FROM pdb_mapped_graph_mappings WHERE source_table = 'person';
ROLLBACK;
-- Reads and a refresh refuse a released source; a rolled-back release leaves
-- the anchor in place.
BEGIN;
SELECT pdb_mapped_source_release('default', 'td.pet');
SELECT * FROM pdb_cypher('MATCH (p:Pet) RETURN p.pname AS pname');
ROLLBACK;
BEGIN;
SELECT pdb_mapped_source_release('default', 'td.pet');
SELECT count(*) FROM pdb_mapped_graph_refresh('default');
ROLLBACK;
SELECT count(*) AS held FROM pdb_mapped_graph_mappings m JOIN pg_class c ON c.oid = m.anchor_oid
 WHERE m.source_table = 'pet';
-- A release that is not bound fails at commit.
BEGIN;
SELECT pdb_mapped_source_release('default', 'td.pet');
COMMIT;
-- A key's type change is refused at bind: it would give every node a new
-- identity.
BEGIN;
SELECT pdb_mapped_source_release('default', 'td.pet');
ALTER TABLE td.pet ALTER COLUMN pid TYPE numeric(10, 2);
SELECT pdb_mapped_source_bind('default', 'td.pet');
ROLLBACK;

-- ddl: drop-column-cascade-property
-- The property leaves the label; the nodes and the other properties stay.
SET client_min_messages = warning;
ALTER TABLE td.person DROP COLUMN city CASCADE;
RESET client_min_messages;
SELECT properties_columns FROM pdb_mapped_graph_mappings WHERE source_table = 'person';
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name, p.city AS city ORDER BY name');
SELECT * FROM td.shape();

-- ddl: drop-column-cascade-foreign-key
-- The relation leaves the graph; the pets stay.
ALTER TABLE td.pet DROP COLUMN holder CASCADE;
SELECT test_store_build() AS built;
SELECT * FROM td.shape();

-- ddl: drop-column-cascade-key
-- The source leaves the graph: its nodes and keys go, its rows stay.
ALTER TABLE td.pet DROP COLUMN pid CASCADE;
SELECT test_store_build() AS built;
SELECT * FROM td.shape();
SELECT count(*) AS pet_rows FROM td.pet;
DROP TABLE td.pet;

-- ddl: drop-table-cascade
-- A join table, then a node source with the relations into it.
CREATE TABLE td.pet (pet_id bigint PRIMARY KEY, owner_id bigint, pname text);
INSERT INTO td.pet VALUES (10, 1, 'Rex'), (11, 2, 'Tom');
SET client_min_messages = warning;
SELECT pdb_mapped_graph_create_topology('default', 'td.pet', ARRAY['pet_id'], 'Pet',
                                          ARRAY['pet_id', 'pname']) IS NOT NULL AS registered;
SELECT pdb_mapped_graph_add_relation('default', 'td.pet', ARRAY['owner_id'], 'td.person', 'OWNED_BY');
SELECT test_store_build() AS built;
RESET client_min_messages;
SELECT * FROM td.shape();
DROP TABLE td.knows CASCADE;
SELECT test_store_build() AS built;
SELECT * FROM td.shape();
DROP TABLE td.person CASCADE;
SELECT test_store_build() AS built;
SELECT source_table, mapping_type FROM pdb_mapped_graph_mappings ORDER BY 1, 2;
SELECT * FROM td.shape();

-- ddl: unregister
-- One source leaves, its rows stay, and it can be registered again.
SELECT pdb_mapped_source_unregister('default', 'td.pet');
SELECT count(*) AS pet_rows FROM td.pet;
SELECT * FROM td.shape();
SET client_min_messages = warning;
SELECT pdb_mapped_graph_create_topology('default', 'td.pet', ARRAY['pet_id'], 'Pet',
                                          ARRAY['pet_id', 'pname']) IS NOT NULL AS registered_again;
SELECT test_store_build() AS built;
RESET client_min_messages;
SELECT * FROM td.shape();

-- ddl: truncate
-- Allowed: the rows go, and a refresh empties the label.
TRUNCATE td.pet;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT test_store_build() AS built;
SELECT * FROM td.shape();

-- ddl: partition
-- A partitioned source: its parent's columns are anchored; attaching,
-- detaching and dropping a partition are not blocked, and reads follow.
CREATE TABLE td.ev (id bigint NOT NULL, part int NOT NULL, label text, PRIMARY KEY (id, part))
    PARTITION BY LIST (part);
CREATE TABLE td.ev1 PARTITION OF td.ev FOR VALUES IN (1);
CREATE TABLE td.ev2 (id bigint NOT NULL, part int NOT NULL, label text, PRIMARY KEY (id, part));
INSERT INTO td.ev VALUES (1, 1, 'one');
INSERT INTO td.ev2 VALUES (2, 2, 'two');
SET client_min_messages = warning;
SELECT pdb_mapped_graph_create_topology('default', 'td.ev', ARRAY['id', 'part'], 'Ev',
                                          ARRAY['label']) IS NOT NULL AS registered;
RESET client_min_messages;
ALTER TABLE td.ev ATTACH PARTITION td.ev2 FOR VALUES IN (2);
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM pdb_cypher('MATCH (e:Ev) RETURN e.label AS label ORDER BY label');
ALTER TABLE td.ev DETACH PARTITION td.ev2;
DROP TABLE td.ev1;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SELECT * FROM pdb_cypher('MATCH (e:Ev) RETURN e.label AS label ORDER BY label');
ALTER TABLE td.ev DROP COLUMN label;
SELECT pdb_mapped_source_unregister('default', 'td.ev');

-- ddl: drop-schema-cascade
-- Several sources at once, one with a relation into another.
CREATE SCHEMA td2;
CREATE TABLE td2.a (id int PRIMARY KEY, b_id int);
CREATE TABLE td2.b (id int PRIMARY KEY);
INSERT INTO td2.b VALUES (1);
INSERT INTO td2.a VALUES (1, 1);
SET client_min_messages = warning;
SELECT pdb_mapped_graph_create_topology('default', 'td2.a', ARRAY['id'], 'TdA') IS NOT NULL AS a;
SELECT pdb_mapped_graph_create_topology('default', 'td2.b', ARRAY['id'], 'TdB') IS NOT NULL AS b;
SELECT pdb_mapped_graph_add_relation('default', 'td2.a', ARRAY['b_id'], 'td2.b', 'TD_POINTS');
DROP SCHEMA td2 CASCADE;
RESET client_min_messages;
SELECT source_schema, source_table FROM pdb_mapped_graph_mappings ORDER BY 1, 2;
SELECT * FROM pdb_cypher('MATCH (a:TdA) RETURN count(a) AS c');

-- ddl: not-owner
-- A role that may write the graph's tables but does not own the source table
-- or the graph can neither release nor unregister it, nor make or drop an
-- anchor through the functions every role may call.
SET client_min_messages = warning;
DROP ROLE IF EXISTS td_other;
CREATE ROLE td_other NOLOGIN;
RESET client_min_messages;
GRANT USAGE ON SCHEMA plexaridb TO td_other;
GRANT SELECT, UPDATE ON pdb_mapped_graph_mappings TO td_other;
SELECT m.source_oid AS pet_oid, m.anchor_oid AS pet_anchor FROM pdb_mapped_graph_mappings m
 WHERE m.source_table = 'pet' LIMIT 1 \gset
SET ROLE td_other;
SELECT pdb_mapped_source_release('default', 'td.pet');
SELECT pdb_mapped_source_unregister('default', 'td.pet');
SELECT _pdb_mapped_anchor_put(1, :pet_oid, ARRAY['pname'], ARRAY['pname'], NULL);
SELECT _pdb_mapped_anchor_drop(1, :pet_anchor, :pet_oid);
SELECT _pdb_mapped_anchor_drop(NULL, :pet_anchor, NULL);
RESET ROLE;
SELECT count(*) AS still_held FROM pdb_mapped_graph_mappings m JOIN pg_class c ON c.oid = m.anchor_oid
 WHERE m.source_table = 'pet';
REVOKE ALL ON pdb_mapped_graph_mappings FROM td_other;
REVOKE ALL ON SCHEMA plexaridb FROM td_other;
DROP ROLE td_other;

-- ddl: event-triggers-off
-- With the event triggers bypassed (session_replication_role = replica, a
-- superuser's setting) nothing follows the DDL, so what reads a source
-- refuses instead of answering wrong.
INSERT INTO td.pet VALUES (10, NULL, 'Rex');
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SET session_replication_role = replica;
DROP TABLE td.pet CASCADE;
RESET session_replication_role;
SELECT * FROM pdb_cypher('MATCH (p:Pet) RETURN p.pname AS pname');
-- A count reads only the graph, and keeps its answer until the table is removed.
SELECT * FROM pdb_cypher('MATCH (p:Pet) RETURN count(p) AS c');
SELECT count(*) FROM pdb_mapped_graph_refresh('default');
SELECT pdb_mapped_source_unregister('default', 'td.pet');
-- Two columns swapping names unseen: the read refuses until bind reads them
-- as now named.
CREATE TABLE td.person (id bigint PRIMARY KEY, name text, city text);
INSERT INTO td.person VALUES (1, 'Ada', 'London');
SET client_min_messages = warning;
SELECT pdb_mapped_graph_create_topology('default', 'td.person', ARRAY['id'], 'Person',
                                          ARRAY['name', 'city']) IS NOT NULL AS registered;
RESET client_min_messages;
SET session_replication_role = replica;
ALTER TABLE td.person RENAME COLUMN name TO tmp;
ALTER TABLE td.person RENAME COLUMN city TO name;
ALTER TABLE td.person RENAME COLUMN tmp TO city;
RESET session_replication_role;
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name');
SELECT pdb_mapped_source_bind('default', 'td.person');
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name');

-- ddl: orphaned-anchor
-- An anchor no mapping holds (as a restore without the graph leaves one) is
-- listed and dropped.
SET session_replication_role = replica;
DELETE FROM pdb_mapped_graph_mappings WHERE source_table = 'person';
RESET session_replication_role;
SELECT source FROM pdb_mapped_anchors_orphaned();
SELECT pdb_mapped_anchors_drop_orphaned() AS dropped;
SELECT count(*) AS left_over FROM pdb_mapped_anchors_orphaned();
SELECT pdb_mapped_graph_drop('default');

-- ddl: graph-drop
-- Dropping the graph frees its tables.
CREATE TABLE td.solo (id int PRIMARY KEY, v text);
SET client_min_messages = warning;
SELECT pdb_mapped_graph_create_topology('solo_graph', 'td.solo', ARRAY['id'], 'Solo') IS NOT NULL AS registered;
RESET client_min_messages;
SELECT pdb_mapped_graph_drop('solo_graph');
SELECT count(*) AS anchors FROM pg_class c WHERE c.relnamespace = 'plexaridb_sources'::regnamespace;
DROP TABLE td.solo;
