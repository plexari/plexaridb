-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test Cypher constraint DDL commands: CREATE / DROP / SHOW CONSTRAINT.
-- A constraint is one row of pdb_declared_constraints, kept by the name it was
-- given (or constraint_<8 hex> of its definition); the table triggers
-- enforce it (plexaridb_write_constraints covers every write form).

-- Load the extension.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Scoped setup: remove only this file's constraints and labels.
DELETE FROM pdb_declared_constraints WHERE label LIKE 'Cc%' OR label = 'CC_KNOWS';

-- =============================================================
-- CREATE CONSTRAINT — UNIQUE on node
-- =============================================================
SELECT pdb_cypher('CREATE CONSTRAINT FOR (p:CcPerson) REQUIRE p.email IS UNIQUE');

-- =============================================================
-- CREATE CONSTRAINT — NOT NULL on node, named
-- =============================================================
SELECT pdb_cypher('CREATE CONSTRAINT cc_employee_id FOR (e:CcEmployee) REQUIRE e.emp_id IS NOT NULL');

-- The same name again is refused.
SELECT pdb_cypher('CREATE CONSTRAINT cc_employee_id FOR (e:CcEmployee) REQUIRE e.dept IS NOT NULL');

-- A second constraint on the same label adds a row; the first stays.
SELECT pdb_cypher('CREATE CONSTRAINT cc_employee_age FOR (e:CcEmployee) REQUIRE e.age IS :: INTEGER');

-- =============================================================
-- CREATE CONSTRAINT — NOT NULL on edge, unnamed: constraint_<8 hex>
-- =============================================================
SELECT pdb_cypher('CREATE CONSTRAINT FOR ()-[r:CC_KNOWS]-() REQUIRE r.since IS NOT NULL');

-- SHOW CONSTRAINTS lists each of this file's constraints.
SELECT c->>'constraint_name' AS name, c->>'entity' AS entity, c->>'label' AS label,
       c->>'kind' AS kind, c->'properties' AS props, c->>'type' AS type
FROM (SELECT pdb_cypher('SHOW CONSTRAINTS')::jsonb AS j) s,
     jsonb_array_elements(s.j->'constraints') c
WHERE c->>'label' LIKE 'Cc%' OR c->>'label' = 'CC_KNOWS'
ORDER BY 1;

-- pdb_list_node_constraints and pdb_list_edge_constraints list the same
-- declarations (an unnamed one's generated name is shown by its prefix).
SELECT CASE WHEN constraint_name LIKE 'cc_%' THEN constraint_name
            ELSE regexp_replace(constraint_name, '_[0-9a-f]+$', '_<hex>') END AS name,
       label_scope, property_key, index_definition
FROM pdb_list_node_constraints() WHERE label_scope LIKE 'Cc%' ORDER BY label_scope, property_key;
SELECT regexp_replace(constraint_name, '_[0-9a-f]+$', '_<hex>') AS name,
       edge_type, directed, index_name, index_definition
FROM pdb_list_edge_constraints() WHERE edge_type = 'CC_KNOWS';

-- =============================================================
-- DROP CONSTRAINT — by the name it was given
-- =============================================================
SELECT pdb_cypher('DROP CONSTRAINT cc_employee_id');
SELECT count(*) AS cc_employee_rows FROM pdb_declared_constraints WHERE label = 'CcEmployee';
SELECT constraint_name FROM pdb_list_node_constraints()
WHERE label_scope = 'CcEmployee' ORDER BY 1;

-- pdb_drop_node_constraint and pdb_drop_edge_constraint drop a declared
-- constraint by name as DROP CONSTRAINT does; each refuses the other
-- entity's constraint, and a name the graph does not declare raises.
SELECT pdb_cypher('CREATE CONSTRAINT cc_knows_weight FOR ()-[r:CC_KNOWS]-() REQUIRE r.weight IS NOT NULL');
SELECT pdb_drop_node_constraint('cc_knows_weight');
SELECT pdb_drop_edge_constraint('cc_employee_age');
SELECT pdb_drop_node_constraint('cc_employee_age') AS node_dropped;
SELECT pdb_drop_edge_constraint('cc_knows_weight') AS edge_dropped;
SELECT count(*) AS left_listed FROM pdb_list_constraints()
WHERE constraint_name IN ('cc_employee_age', 'cc_knows_weight');
SELECT pdb_drop_node_constraint('cc_never_declared');

-- =============================================================
-- DROP CONSTRAINT IF EXISTS on a missing name succeeds silently
-- =============================================================
SELECT pdb_cypher('DROP CONSTRAINT IF EXISTS nonexistent_constraint');

-- =============================================================
-- DROP CONSTRAINT on a missing name raises an error
-- =============================================================
SELECT pdb_cypher('DROP CONSTRAINT nonexistent_constraint');

-- =============================================================
-- CREATE CONSTRAINT over data that already breaks it: refused, and
-- nothing is recorded
-- =============================================================
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (89101, 'CcLegacy', '{"x": 1}', ARRAY['CcLegacy']);
SELECT pdb_cypher('CREATE CONSTRAINT cc_legacy_y FOR (n:CcLegacy) REQUIRE n.y IS NOT NULL');
SELECT count(*) AS cc_legacy_rows FROM pdb_declared_constraints WHERE label = 'CcLegacy';
DELETE FROM pdb_nodes WHERE node_type = 'CcLegacy';

-- =============================================================
-- Cleanup
-- =============================================================
DO $$
DECLARE v_name TEXT;
BEGIN
    FOR v_name IN SELECT constraint_name FROM pdb_declared_constraints
                   WHERE label LIKE 'Cc%' OR label = 'CC_KNOWS' LOOP
        PERFORM pdb_cypher('DROP CONSTRAINT ' || v_name);
    END LOOP;
END $$;
SELECT count(*) AS remaining FROM pdb_declared_constraints
WHERE label LIKE 'Cc%' OR label = 'CC_KNOWS';

-- ==============================================================================
-- Constraint violation checks
-- ==============================================================================
INSERT INTO pdb_nodes(node_id, node_type, properties, node_labels) VALUES
    (89001, 'ViolTest', '{"name": "test"}', ARRAY['ViolTest']);
SELECT count(*) AS unique_violations FROM pdb_check_unique_violations('name'::text, 'ViolTest'::text);
SELECT count(*) AS existence_violations FROM pdb_check_existence_violations('name'::text, 'ViolTest'::text);
SELECT count(*) AS violations FROM pdb_constraint_violations();
SELECT (pdb_violation_stats())->>'total' IS NOT NULL AS viol_stats_ok;
SELECT pdb_clear_violations() AS clear_ok;
DELETE FROM pdb_nodes WHERE node_type = 'ViolTest';

-- ==============================================================================
-- Immutable property constraints
-- ==============================================================================
SELECT pdb_enable_immutable_checks() AS enable_ok;
SELECT count(*) AS immutable_constraints FROM pdb_list_immutable_constraints();
SELECT pdb_immutable_properties('Person'::text, ARRAY['name']) IS NOT NULL AS immutable_props_ok;
SELECT pdb_disable_immutable_checks() AS disable_ok;

-- ==============================================================================
-- Cypher CREATE CONSTRAINT FOR syntax (Neo4j compatible)
-- ==============================================================================

-- CREATE CONSTRAINT accepts the FOR keyword, here with a NOT NULL
-- constraint (the UNIQUE form on a node is at the top of this file).
SELECT * FROM pdb_cypher('CREATE CONSTRAINT FOR (n:CcConstraintTestNode) REQUIRE n.email IS NOT NULL');

-- The constraint is listed.
SELECT count(*) AS cc_listed
FROM (SELECT pdb_cypher('SHOW CONSTRAINTS')::jsonb AS j) s,
     jsonb_array_elements(s.j->'constraints') c
WHERE c->>'label' = 'CcConstraintTestNode';

-- DROP the automatically named constraint.
DO $$
DECLARE v_name TEXT;
BEGIN
    SELECT constraint_name INTO v_name FROM pdb_declared_constraints
    WHERE label = 'CcConstraintTestNode' LIMIT 1;
    IF v_name IS NOT NULL THEN
        PERFORM pdb_cypher('DROP CONSTRAINT ' || v_name);
    END IF;
END;
$$;

-- The constraint is gone.
SELECT count(*) AS remaining FROM pdb_declared_constraints
WHERE label = 'CcConstraintTestNode';

-- ==============================================================================
-- A constraint governs the rows of the graph it was declared in.  One
-- declared in a named graph holds for a node created there, and not for a
-- node created in the default graph and added to the named graph later.
-- One declared in the default graph holds for every default-graph row, and
-- CREATE CONSTRAINT refuses one the existing rows break.  W251P and the
-- graph w251g are this section's.
-- ==============================================================================
SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W251P';
DELETE FROM pdb_declared_constraints WHERE label = 'W251P';
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'w251g') THEN
        PERFORM pdb_drop_graph('w251g'::text, true);
    END IF;
END $$;
SELECT pdb_create_graph('w251g') > 1 AS w251_graph_created;
RESET client_min_messages;
-- Errors are terse: a refusal's context names the graph's id, which
-- depends on how many graphs exist.
\set VERBOSITY terse

-- Declared in the named graph: a node created there without the property
-- is refused.
SET plexaridb.current_graph = 'w251g';
SELECT count(*) AS w251_named_declared FROM pdb_cypher('CREATE CONSTRAINT w251_named FOR (n:W251P) REQUIRE n.code IS NOT NULL');
SELECT * FROM pdb_cypher('CREATE (n:W251P {name: ''in_named''}) RETURN n.name');
RESET plexaridb.current_graph;

-- A node created in the default graph is not the named graph's; added to
-- the named graph later, it still answers to the graph it was created in.
SELECT count(*) AS w251_default_created FROM pdb_cypher('CREATE (n:W251P {name: ''in_default''}) RETURN n.name');
SELECT pdb_add_node_to_graph(node_id, 'w251g') IS NOT NULL AS w251_added
  FROM pdb_nodes WHERE node_type = 'W251P' AND properties->>'name' = 'in_default';
SET plexaridb.current_graph = 'w251g';
SELECT count(*) AS w251_added_node_written FROM pdb_cypher('MATCH (n:W251P {name: ''in_default''}) SET n.other = 1 RETURN n.name');
RESET plexaridb.current_graph;

-- Declared in the default graph: the existing default-graph row lacks the
-- property, so the declaration is refused; with the property it is taken,
-- and then a new default-graph row without it is refused.
SELECT * FROM pdb_cypher('CREATE CONSTRAINT w251_default FOR (n:W251P) REQUIRE n.code IS NOT NULL');
SELECT count(*) FROM pdb_cypher('MATCH (n:W251P {name: ''in_default''}) SET n.code = ''c1'' RETURN n.name');
SELECT count(*) AS w251_default_declared FROM pdb_cypher('CREATE CONSTRAINT w251_default FOR (n:W251P) REQUIRE n.code IS NOT NULL');
SELECT * FROM pdb_cypher('CREATE (n:W251P {name: ''second''}) RETURN n.name');

\set VERBOSITY default

-- IF NOT EXISTS, named or not, answers as Neo4j 5.26 does: nothing happens
-- when the name is in use, whatever it defines, or the definition is, whatever it
-- is called.  Without it a repeat stays an error.
SELECT pdb_cypher('CREATE CONSTRAINT w448_a IF NOT EXISTS FOR (n:W448C) REQUIRE n.a IS NOT NULL') ->> 'status' AS first;
SELECT pdb_cypher('CREATE CONSTRAINT w448_a IF NOT EXISTS FOR (n:W448C) REQUIRE n.a IS NOT NULL') ->> 'status' AS repeat;
SELECT pdb_cypher('CREATE CONSTRAINT w448_a IF NOT EXISTS FOR (n:W448D) REQUIRE n.b IS NOT NULL') ->> 'status' AS name_in_use;
SELECT pdb_cypher('CREATE CONSTRAINT w448_b IF NOT EXISTS FOR (n:W448C) REQUIRE n.a IS NOT NULL') ->> 'status' AS definition_in_use;
SELECT pdb_cypher('CREATE CONSTRAINT IF NOT EXISTS FOR (n:W448C) REQUIRE n.c IS NOT NULL') ->> 'status' AS unnamed;
SELECT pdb_cypher('CREATE CONSTRAINT IF NOT EXISTS FOR (n:W448C) REQUIRE n.c IS NOT NULL') ->> 'status' AS unnamed_repeat;
SELECT constraint_name ~ '^(w448_a|constraint_[0-9a-f]{8})$' AS named, label, properties
  FROM pdb_declared_constraints WHERE label IN ('W448C', 'W448D') ORDER BY properties;
SELECT pdb_cypher('CREATE CONSTRAINT w448_a FOR (n:W448C) REQUIRE n.a IS NOT NULL');
SELECT pdb_cypher('CREATE CONSTRAINT w448_c IF NOT FOR (n:W448C) REQUIRE n.a IS NOT NULL');
DELETE FROM pdb_declared_constraints WHERE label IN ('W448C', 'W448D');

-- =============================================================
-- Node uniqueness: every writer keeps a constraint's keys
--
-- pdb_nodes carries no unique index, so a constraint's keys live in
-- pdb_node_unique_keys.  Every line below is one writer, and w449_keys
-- reads the table back, so a writer that skips it shows there.
-- =============================================================
\set VERBOSITY terse
CREATE FUNCTION pg_temp.w449_keys() RETURNS TABLE (keys bigint, nodes bigint)
LANGUAGE sql AS $$
    SELECT (SELECT count(*) FROM pdb_node_unique_keys WHERE constraint_name = 'w449_u'),
           (SELECT count(*) FROM pdb_nodes
             WHERE node_labels @> ARRAY['W449U'] AND properties ? 'k')
$$;
-- Where a new constraint keeps its keys is chosen when it is made: in the
-- store when plexaridb.constraint_keys_in_store is on and this database
-- already has a published store base (the janitor may or may not have built
-- one by now), else in pdb_node_unique_keys.  This section reads the table,
-- so it makes the constraint with the setting off and checks where the
-- keys went.
SET plexaridb.constraint_keys_in_store = off;
SELECT pdb_cypher('CREATE CONSTRAINT w449_u FOR (n:W449U) REQUIRE n.k IS UNIQUE') ->> 'status' AS created;
RESET plexaridb.constraint_keys_in_store;
SELECT keys_in_store FROM pdb_declared_constraints WHERE constraint_name = 'w449_u';
SELECT pdb_cypher('CREATE CONSTRAINT w449_u IF NOT EXISTS FOR (n:W449U) REQUIRE n.k IS UNIQUE') ->> 'status' AS repeat;

-- Writes through Cypher.
SELECT count(*) AS first FROM pdb_cypher('CREATE (:W449U {k: 1, name: ''a''})');
SELECT pdb_cypher('CREATE (:W449U {k: 1})');
-- Numbers compare by value, and a string is a different key.
SELECT pdb_cypher('CREATE (:W449U {k: 1.0})');
SELECT count(*) AS string_key FROM pdb_cypher('CREATE (:W449U {k: ''1''})');
SELECT count(*) AS list_key FROM pdb_cypher('CREATE (:W449U {k: [1, 2]})');
SELECT pdb_cypher('CREATE (:W449U {k: [1.0, 2]})');
-- A node without the property has no key: any number of them may exist.
SELECT count(*) AS no_key FROM pdb_cypher('CREATE (:W449U {other: 1}), (:W449U {other: 2})');
SELECT * FROM pg_temp.w449_keys();
-- Two nodes with the same key in one statement.
SELECT pdb_cypher('CREATE (:W449U {k: 2}), (:W449U {k: 2})');
-- MERGE finds the node holding the key, and an unrelated SET keeps it.
SELECT count(*) AS merged FROM pdb_cypher('MERGE (n:W449U {k: 1}) ON MATCH SET n.seen = true RETURN n');
SELECT pdb_cypher('MATCH (n:W449U {k: 1}) RETURN n.seen') ->> 'n.seen' AS seen;
SELECT count(*) AS second FROM pdb_cypher('CREATE (:W449U {k: 2})');
-- SET, SET += and SET = onto a key another node holds.
SELECT pdb_cypher('MATCH (n:W449U {k: 2}) SET n.k = 1');
SELECT pdb_cypher('MATCH (n:W449U {k: 2}) SET n += {k: 1}');
SELECT pdb_cypher('MATCH (n:W449U {k: 2}) SET n = {k: 1}');
-- A label added to a node whose key another node already holds.
SELECT count(*) AS other FROM pdb_cypher('CREATE (:W449Other {k: 1})');
SELECT pdb_cypher('MATCH (n:W449Other) SET n:W449U');
-- Each way a key is freed.
SELECT count(*) AS moved FROM pdb_cypher('MATCH (n:W449U {k: 2}) SET n.k = 3');
SELECT count(*) AS freed_by_set FROM pdb_cypher('CREATE (:W449U {k: 2})');
SELECT count(*) AS removed FROM pdb_cypher('MATCH (n:W449U {k: 2}) REMOVE n.k');
SELECT count(*) AS freed_by_remove FROM pdb_cypher('CREATE (:W449U {k: 2})');
SELECT count(*) AS unlabelled FROM pdb_cypher('MATCH (n:W449U {k: 2}) REMOVE n:W449U');
SELECT count(*) AS freed_by_label FROM pdb_cypher('CREATE (:W449U {k: 2})');
SELECT count(*) AS deleted FROM pdb_cypher('MATCH (n:W449U {k: 2}) DETACH DELETE n');
SELECT count(*) AS freed_by_delete FROM pdb_cypher('CREATE (:W449U {k: 2})');
SELECT * FROM pg_temp.w449_keys();

-- Writes through SQL.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949001, 'W449U', ARRAY['W449U'], '{"k": 1}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949001, 'W449U', ARRAY['W449U'], '{"k": 10}');
UPDATE pdb_nodes SET properties = '{"k": 1}' WHERE node_id = 949001;
UPDATE pdb_nodes SET properties = '{"k": 11}' WHERE node_id = 949001;
SELECT count(*) AS held_by_update FROM pdb_nodes WHERE node_id = 949001 AND properties ? 'k';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949002, 'W449U', ARRAY['W449U'], '{"k": 10}');
DELETE FROM pdb_nodes WHERE node_id = 949002;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949002, 'W449U', ARRAY['W449U'], '{"k": 10}');
-- Two nodes trading a value in one statement.
UPDATE pdb_nodes SET properties = jsonb_build_object('k', CASE node_id WHEN 949001 THEN 10 ELSE 11 END)
 WHERE node_id IN (949001, 949002);
SELECT node_id, properties ->> 'k' AS k FROM pdb_nodes WHERE node_id IN (949001, 949002) ORDER BY 1;
SELECT * FROM pg_temp.w449_keys();

-- The store primitives that stage a version of a node and write no table.
SELECT pdb_node_props_write(949001, '{"k": 1}');
SELECT pdb_node_props_write(949001, '{"k": 12}');
SELECT pdb_node_props_read(949001) ->> 'k' AS staged;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949003, 'W449U', ARRAY['W449U'], '{"k": 10}');
SELECT pdb_node_props_delete(949003);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (949004, 'W449U', ARRAY['W449U'], '{"k": 10}');
DELETE FROM pdb_nodes WHERE node_id IN (949003, 949004);

-- A rollback frees its keys.
BEGIN;
SELECT count(*) AS in_txn FROM pdb_cypher('CREATE (:W449U {k: 20})');
ROLLBACK;
SELECT count(*) AS free_after_rollback FROM pdb_cypher('CREATE (:W449U {k: 20})');

-- A load with triggers off writes no keys; validation rebuilds them from
-- the nodes.
SELECT * FROM pg_temp.w449_keys();
DELETE FROM pdb_node_unique_keys WHERE constraint_name = 'w449_u';
SELECT pdb_graph_constraints_validate() >= 1 AS validated;
SELECT * FROM pg_temp.w449_keys();

-- A composite key: a node missing a member has no key, and all must match.
SELECT pdb_cypher('CREATE CONSTRAINT w449_c FOR (n:W449C) REQUIRE (n.a, n.b) IS UNIQUE') ->> 'status' AS composite;
SELECT count(*) AS partial FROM pdb_cypher('CREATE (:W449C {a: 1}), (:W449C {a: 1})');
SELECT count(*) AS full_key FROM pdb_cypher('CREATE (:W449C {a: 1, b: 2}), (:W449C {a: 1, b: 3})');
SELECT pdb_cypher('CREATE (:W449C {a: 1, b: 2})');

-- A node key: unique, and every member required.
SELECT pdb_cypher('CREATE CONSTRAINT w449_k FOR (n:W449K) REQUIRE (n.a, n.b) IS NODE KEY') ->> 'status' AS node_key;
SELECT pdb_cypher('CREATE (:W449K {a: 1})');
SELECT count(*) AS whole FROM pdb_cypher('CREATE (:W449K {a: 1, b: 2})');
SELECT pdb_cypher('CREATE (:W449K {a: 1, b: 2})');
SELECT pdb_cypher('MATCH (n:W449K) REMOVE n.b');

-- Over nodes that exist: the constraint is refused and leaves nothing.
SELECT count(*) AS dups FROM pdb_cypher('CREATE (:W449D {k: 1}), (:W449D {k: 1})');
SELECT pdb_cypher('CREATE CONSTRAINT w449_d FOR (n:W449D) REQUIRE n.k IS UNIQUE');
SELECT count(*) AS left_behind FROM pdb_declared_constraints WHERE constraint_name = 'w449_d';
-- Under REPEATABLE READ the snapshot predates the constraint's lock and
-- could miss a concurrent writer, so the constraint is refused there.
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT pdb_cypher('CREATE CONSTRAINT w449_rr FOR (n:W449R) REQUIRE n.k IS UNIQUE');
ROLLBACK;

-- A graph holds its own keys.
SELECT pdb_create_graph('w449g') IS NOT NULL AS graph_created;
SET plexaridb.current_graph = 'w449g';
SELECT pdb_cypher('CREATE CONSTRAINT w449_g FOR (n:W449G) REQUIRE n.k IS UNIQUE') ->> 'status' AS in_graph;
SELECT count(*) AS first_in_graph FROM pdb_cypher('CREATE (:W449G {k: 1})');
SELECT pdb_cypher('CREATE (:W449G {k: 1})');
RESET plexaridb.current_graph;
SELECT count(*) AS other_graph FROM pdb_cypher('CREATE (:W449G {k: 1}), (:W449G {k: 1})');

-- A role writing a key another node holds meets the refusal and nothing
-- else: no node id and no value, and the table of keys is not its to read.
SET client_min_messages = warning;
DROP ROLE IF EXISTS w449_tenant;
RESET client_min_messages;
CREATE ROLE w449_tenant;
SELECT pdb_grant_tenant_access('w449_tenant') IS NOT NULL AS granted;
SET ROLE w449_tenant;
SELECT pdb_cypher('CREATE (:W449U {k: 1})');
SELECT count(*) FROM pdb_node_unique_keys;
SELECT _pdb_graph_constraints_build_keys(1, 'w449_u');
RESET ROLE;
\set VERBOSITY default

-- SHOW names them as Neo4j does.
SELECT c->>'name' AS name, c->>'type' AS type, c->>'createStatement' AS statement
  FROM pdb_cypher('SHOW CONSTRAINTS YIELD *') p(c)
 WHERE c->>'name' IN ('w449_u', 'w449_k')
 ORDER BY 1;

-- A constraint dropped takes its keys.
SELECT pdb_cypher('DROP CONSTRAINT w449_u') ->> 'status' AS dropped;
SELECT count(*) AS keys_left FROM pdb_node_unique_keys WHERE constraint_name = 'w449_u';
SELECT count(*) AS free_after_drop FROM pdb_cypher('CREATE (:W449U {k: 1})');
DELETE FROM pdb_declared_constraints WHERE constraint_name LIKE 'w449%';
SELECT count(*) AS keys_gone FROM pdb_node_unique_keys WHERE constraint_name LIKE 'w449%';
SET client_min_messages = warning;
DROP OWNED BY w449_tenant;
DROP ROLE w449_tenant;
SELECT pdb_drop_graph('w449g'::text, true) IS NOT NULL AS w449_graph_dropped;
RESET client_min_messages;

-- =============================================================================
-- A key lookup the store cannot answer is served from the constraint's keys
-- =============================================================================
-- Every node below is written after the last store build, so the store
-- declines each lookup (returns no result, and the caller reads elsewhere).
-- pg_temp.w459k runs a read with
-- plexaridb.constraint_key_lookup on and off: `same` says the rows agree,
-- `keys` that the constraint's keys answered (pdb_constraint_key_lookups).
-- The store's node-keys section answers a key lookup before the keys' table
-- does; it is switched off here, so these cells read the table.  The
-- constraints keep their keys in the table
-- (plexaridb.constraint_keys_in_store off when they are made): the keys'
-- table, its permit and its triggers are what this section tests.
SET plexaridb.store_key_section = off;
SET plexaridb.constraint_keys_in_store = off;
SET client_min_messages = warning;
DROP ROLE IF EXISTS w459k_reader;
DROP SCHEMA IF EXISTS w459k_evil CASCADE;
RESET client_min_messages;
CREATE FUNCTION pg_temp.w459k(q text) RETURNS TABLE (same boolean, keys boolean, nrows bigint)
LANGUAGE plpgsql AS $f$
DECLARE
    c0      bigint;
    c1      bigint;
    r_on    jsonb;
    r_off   jsonb;
BEGIN
    -- The store's pairs are asked before the keys, in the default graph of
    -- any catalog; off, so that the keys are what this section reads.
    PERFORM set_config('plexaridb.scan_key_pairs', 'off', true);
    c0 := plexaridb.pdb_constraint_key_lookups();
    SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO r_on FROM plexaridb.pdb_cypher(q) AS p(r);
    c1 := plexaridb.pdb_constraint_key_lookups();
    PERFORM set_config('plexaridb.constraint_key_lookup', 'off', true);
    SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO r_off FROM plexaridb.pdb_cypher(q) AS p(r);
    PERFORM set_config('plexaridb.constraint_key_lookup', 'on', true);
    RETURN QUERY SELECT r_on = r_off, c1 > c0, jsonb_array_length(r_on)::bigint;
END $f$;

-- A build first: the versions the node primitives above staged on nodes
-- written since the last build are not seen by their rows' readers until a
-- build folds them in, and the keys are not known to be complete beside
-- them.  The nodes
-- and constraints below come after it, so the store has nothing of theirs.
SELECT public.test_store_build() IS NOT NULL AS folded;
SELECT pdb_cypher('CREATE CONSTRAINT w459k_id FOR (n:W459K) REQUIRE n.id IS UNIQUE') ->> 'status' AS created;
SELECT pdb_cypher('CREATE CONSTRAINT w459k_name FOR (n:W459S) REQUIRE n.name IS UNIQUE') ->> 'status' AS created_s;
-- The keys are built complete, with the recorded state of the five
-- triggers that keep them.
SELECT constraint_name, keys_complete,
       keys_triggers ~ '^pdb_graph_constraints_nodes_del:\d+:\d+:O,pdb_graph_constraints_nodes_ins:\d+:\d+:O,pdb_graph_constraints_nodes_upd:\d+:\d+:O,pdb_node_unique_keys_truncate:\d+:\d+:O,pdb_node_unique_keys_unkept:\d+:\d+:R$' AS proof
  FROM pdb_declared_constraints WHERE constraint_name LIKE 'w459k%' ORDER BY 1;

SELECT count(*) AS created FROM pdb_cypher('UNWIND range(1, 40) AS i CREATE (:W459K {id: i, v: i * 10})');
SELECT count(*) AS created FROM pdb_cypher('CREATE (:W459K {id: 60.0, v: 600}), (:W459K {id: ''61'', v: 610})');
SELECT count(*) AS created FROM pdb_cypher('UNWIND [''ann'', ''bo''] AS s CREATE (:W459S {name: s})');
-- A label with no constraint, whose node is found without the keys.
SELECT count(*) AS created FROM pdb_cypher('CREATE (:W459X {id: 1, v: 5})');

-- Reads: a map, a WHERE, a float stored and an integer asked (one value), a
-- string stored and an integer asked (another), a miss, rows of an UNWIND,
-- two keys in one pattern, a string key, a MERGE that finds, a map with a
-- second key, and a label with no constraint.
SELECT v.cell, w.* FROM (VALUES
    ('a01 map',              'MATCH (p:W459K {id: 7}) RETURN p.v AS v'),
    ('a02 where',            'MATCH (p:W459K) WHERE p.id = 7 RETURN p.v AS v'),
    ('a03 float stored',     'MATCH (p:W459K {id: 60}) RETURN p.v AS v'),
    ('a04 string stored',    'MATCH (p:W459K {id: 61}) RETURN p.v AS v'),
    ('a05 string asked',     'MATCH (p:W459K {id: ''61''}) RETURN p.v AS v'),
    ('a06 miss',             'MATCH (p:W459K {id: 999}) RETURN p.v AS v'),
    ('a07 unwind',           'UNWIND [1, 2, 3, 999] AS x MATCH (p:W459K {id: x}) RETURN p.v AS v'),
    ('a08 two keys',         'MATCH (a:W459K {id: 1}), (b:W459K {id: 2}) RETURN a.v AS a, b.v AS b'),
    ('a09 string key',       'MATCH (s:W459S {name: ''bo''}) RETURN s.name AS n'),
    ('a10 merge found',      'MERGE (p:W459K {id: 3}) RETURN p.v AS v'),
    ('a11 second key holds', 'MATCH (p:W459K {id: 4, v: 40}) RETURN p.v AS v'),
    ('a12 second key not',   'MATCH (p:W459K {id: 4, v: 41}) RETURN p.v AS v'),
    ('a13 no constraint',    'MATCH (p:W459X {id: 1}) RETURN p.v AS v')
) v(cell, q), LATERAL pg_temp.w459k(v.q) w ORDER BY v.cell;

-- A MERGE that creates makes one node, found by the next (which creates
-- none).
SELECT coalesce(sum((r::jsonb->>'nodes_created')::int), 0) AS merged
  FROM pdb_cypher('MERGE (p:W459K {id: 70}) ON CREATE SET p.v = 700') r;
SELECT coalesce(sum((r::jsonb->>'nodes_created')::int), 0) AS merged
  FROM pdb_cypher('MERGE (p:W459K {id: 70}) ON CREATE SET p.v = 701') r;
SELECT count(*) AS merged_once FROM pdb_nodes
 WHERE node_labels @> ARRAY['W459K'] AND properties->>'id' = '70';

-- Writes the keys follow: a key changed, a node deleted, a label removed, a
-- node taken out of the default graph.
SELECT count(*) AS set_key FROM pdb_cypher('MATCH (p:W459K {id: 10}) SET p.id = 110');
SELECT count(*) AS deleted FROM pdb_cypher('MATCH (p:W459K {id: 11}) DETACH DELETE p');
SELECT count(*) AS unlabelled FROM pdb_cypher('MATCH (p:W459K {id: 12}) REMOVE p:W459K');
SELECT pdb_remove_node_from_graph_id(node_id, 1) AS edges_left_default
  FROM pdb_nodes WHERE node_labels @> ARRAY['W459K'] AND properties->>'id' = '13';
SELECT v.cell, w.* FROM (VALUES
    ('b01 old value',     'MATCH (p:W459K {id: 10}) RETURN p.v AS v'),
    ('b02 new value',     'MATCH (p:W459K {id: 110}) RETURN p.v AS v'),
    ('b03 deleted',       'MATCH (p:W459K {id: 11}) RETURN p.v AS v'),
    ('b04 unlabelled',    'MATCH (p:W459K {id: 12}) RETURN p.v AS v'),
    ('b05 left default',  'MATCH (p:W459K {id: 13}) RETURN p.v AS v'),
    ('b06 merged',        'MATCH (p:W459K {id: 70}) RETURN p.v AS v')
) v(cell, q), LATERAL pg_temp.w459k(v.q) w ORDER BY v.cell;

-- A savepoint rolled back takes its node's key with it.
BEGIN;
SAVEPOINT w459k_s1;
SELECT count(*) AS created FROM pdb_cypher('CREATE (:W459K {id: 80, v: 800})');
SELECT 'c01 in savepoint' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 80}) RETURN p.v AS v');
ROLLBACK TO w459k_s1;
SELECT 'c02 rolled back' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 80}) RETURN p.v AS v');
COMMIT;

-- The store's property primitive on a node written since the build writes
-- the node's row as a SQL UPDATE does, so the rows, the keys and the label's
-- scan all read the new value: the old one is gone, the new one found, and
-- the keys stay whole through it and a build of them.  Rolled back.
BEGIN;
SELECT pdb_node_props_write(node_id, '{"id": 120, "v": 1200}') IS NULL AS staged
  FROM pdb_nodes WHERE node_labels @> ARRAY['W459K'] AND properties->>'id' = '20';
SELECT constraint_name, keys_complete FROM pdb_declared_constraints
 WHERE constraint_name LIKE 'w459k%' ORDER BY 1;
SELECT 'c03 staged old' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 20}) RETURN p.v AS v');
SELECT 'c04 staged new' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 120}) RETURN p.v AS v');
SELECT _pdb_graph_constraints_build_keys(1, 'w459k_id') AS keys_rebuilt;
SELECT constraint_name, keys_complete FROM pdb_declared_constraints
 WHERE constraint_name = 'w459k_id';
ROLLBACK;
SELECT 'c05 after the rollback' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 20}) RETURN p.v AS v');

-- A bulk load with a key trigger off: the trigger's state no longer
-- matches the one recorded, so the keys do not answer (the label's scan
-- does, and finds the node) until a build records them complete
-- again.
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_graph_constraints_nodes_ins;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (92459001, 'W459K', '{"id": 90, "v": 900}', ARRAY['W459K']);
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_graph_constraints_nodes_ins;
SELECT 'd01 after a load' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 90}) RETURN p.v AS v');
SELECT 'd02 an older key' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
SELECT _pdb_graph_constraints_build_keys(1, 'w459k_id') > 0 AS rebuilt;
SELECT 'd03 after a build' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 90}) RETURN p.v AS v');
ROLLBACK;

-- The keys answered in a transaction, then a trigger turned off in it: the
-- answer the keys gave before is not reused after.
BEGIN;
SELECT 'd04 before the trigger' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_graph_constraints_nodes_ins;
SELECT 'd05 trigger off' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
ROLLBACK;

-- A load's lookups in its own transaction read the keys by their index,
-- whatever the statistics said when the session first looked one up (here
-- a table of a few dozen keys, analyzed), and read the constraint's row
-- not once for every row.
BEGIN;
ANALYZE pdb_node_unique_keys;
SELECT count(*) AS w489k_first FROM pdb_cypher('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
SELECT count(*) AS w489k_created FROM pdb_cypher('UNWIND range(1000, 3999) AS i CREATE (:W459K {id: i, v: i})');
SELECT coalesce(sum(seq_scan), 0) AS ks0, coalesce(sum(seq_tup_read), 0) AS kt0
  FROM pg_stat_xact_user_tables WHERE relname = 'pdb_node_unique_keys' \gset
SELECT coalesce(sum(seq_scan + coalesce(idx_scan, 0)), 0) AS dc0
  FROM pg_stat_xact_user_tables WHERE relname = 'pdb_declared_constraints' \gset
SELECT pdb_constraint_key_lookups() AS kl0 \gset
SELECT count(*) AS w489k_found FROM pdb_cypher('UNWIND range(1000, 3999) AS i MATCH (p:W459K {id: i}) RETURN p.v AS v');
SELECT pdb_constraint_key_lookups() - :kl0 AS w489k_key_lookups;
SELECT coalesce(sum(seq_scan), 0) - :ks0 AS w489k_key_table_scans,
       coalesce(sum(seq_tup_read), 0) - :kt0 AS w489k_key_rows_scanned
  FROM pg_stat_xact_user_tables WHERE relname = 'pdb_node_unique_keys';
SELECT coalesce(sum(seq_scan + coalesce(idx_scan, 0)), 0) - :dc0 <= 2 AS w489k_catalog_read_once
  FROM pg_stat_xact_user_tables WHERE relname = 'pdb_declared_constraints';
ROLLBACK;

-- A write by a replica session, which none of the key triggers sees: the
-- marker records the keys as incomplete.
BEGIN;
SET LOCAL session_replication_role = replica;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (92459002, 'W459K', '{"id": 91, "v": 910}', ARRAY['W459K']);
SET LOCAL session_replication_role = origin;
SELECT constraint_name, keys_complete FROM pdb_declared_constraints
 WHERE constraint_name LIKE 'w459k%' ORDER BY 1;
SELECT 'e01 after a replica write' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 91}) RETURN p.v AS v');
ROLLBACK;

-- The marker enabled for ordinary sessions (as ENABLE TRIGGER ALL leaves it):
-- no proof, until a build enables it for replica sessions again.
BEGIN;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_node_unique_keys_unkept;
SELECT tgenabled AS marker FROM pg_trigger WHERE tgname = 'pdb_node_unique_keys_unkept';
SELECT 'f01 marker reset' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
SELECT _pdb_graph_constraints_build_keys(1, 'w459k_id') > 0 AS rebuilt;
SELECT tgenabled AS marker FROM pg_trigger WHERE tgname = 'pdb_node_unique_keys_unkept';
SELECT 'f02 after a build' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
ROLLBACK;

-- A role that cannot read the keys gets the same rows through them (the
-- lookup reads as the keys' owner); under row security they do not answer.
CREATE ROLE w459k_reader;
SELECT pdb_grant_tenant_access('w459k_reader') IS NOT NULL AS granted;
GRANT EXECUTE ON FUNCTION pg_temp.w459k(text) TO w459k_reader;
SET ROLE w459k_reader;
SELECT has_table_privilege('pdb_node_unique_keys', 'SELECT') AS reads_keys;
SELECT 'g01 no grant' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
RESET ROLE;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY w459k_all ON pdb_nodes TO w459k_reader USING (true) WITH CHECK (true);
SET ROLE w459k_reader;
SELECT 'g02 row security' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 7}) RETURN p.v AS v');
RESET ROLE;
DROP POLICY w459k_all ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;

-- An = operator on integers and on text, planted in a schema ahead of
-- pg_catalog, never runs.
CREATE SCHEMA w459k_evil;
CREATE FUNCTION w459k_evil.eq(integer, integer) RETURNS boolean LANGUAGE plpgsql AS
    $$BEGIN RAISE EXCEPTION 'planted integer = ran'; END$$;
CREATE FUNCTION w459k_evil.eq(text, text) RETURNS boolean LANGUAGE plpgsql AS
    $$BEGIN RAISE EXCEPTION 'planted text = ran'; END$$;
CREATE OPERATOR w459k_evil.= (LEFTARG = integer, RIGHTARG = integer, FUNCTION = w459k_evil.eq);
CREATE OPERATOR w459k_evil.= (LEFTARG = text, RIGHTARG = text, FUNCTION = w459k_evil.eq);
SET search_path = w459k_evil, plexaridb, pg_catalog, public;
SELECT 'h01 planted operators' AS cell, * FROM pg_temp.w459k('MATCH (p:W459K {id: 8}) RETURN p.v AS v');
RESET search_path;
DROP SCHEMA w459k_evil CASCADE;

-- Clean up the W459K, W459S and W459X nodes and the constraints.
DROP OWNED BY w459k_reader;
DROP ROLE w459k_reader;
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w459k_id');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w459k_name');
DELETE FROM pdb_nodes WHERE node_type IN ('W459K', 'W459S', 'W459X');

RESET plexaridb.store_key_section;
RESET plexaridb.constraint_keys_in_store;

-- =============================================================
-- A key's hash is sha256() of its canonical text: strings of every
-- length across the digest's one- and two-block padding, a multibyte
-- string, integers and a decimal written with trailing zeros.  The table
-- holds them (plexaridb.constraint_keys_in_store off when the constraint is
-- made); the store's node-keys section keeps the same digest
-- (pdb_graph_constraints_node_key_digest).
-- =============================================================
SET plexaridb.constraint_keys_in_store = off;
SELECT pdb_cypher('CREATE CONSTRAINT w546_h FOR (n:W546H) REQUIRE n.k IS UNIQUE') ->> 'status' AS created;
RESET plexaridb.constraint_keys_in_store;
SELECT count(*) AS created_nodes FROM pdb_cypher(
  'UNWIND $ks AS k CREATE (:W546H {k: k})',
  jsonb_build_object('ks',
    (SELECT jsonb_agg(substr(repeat('abcdefghijklmnopqrstuvwxyz', 6), 1, i)) FROM generate_series(0, 140) i)
    || jsonb_build_array('näïve ключ 鍵', 0, -7, 9007199254740993, 1.50)));
SELECT count(*) AS keys,
       count(*) FILTER (WHERE u.key_hash <> sha256(convert_to(c.canon, 'UTF8'))) AS differ
  FROM pdb_node_unique_keys u
  JOIN pdb_nodes n ON n.node_id = u.node_id
  CROSS JOIN LATERAL (SELECT CASE jsonb_typeof(n.properties -> 'k')
           WHEN 'string' THEN 's' || octet_length(n.properties ->> 'k') || ':' || (n.properties ->> 'k')
           ELSE 'n' || trim_scale((n.properties ->> 'k')::numeric) || ';' END || '|' AS canon) c
 WHERE u.constraint_name = 'w546_h';
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w546_h');
DELETE FROM pdb_nodes WHERE node_type = 'W546H';

-- The two helpers behind the constraint listings and drops.  The text a
-- listing shows for each kind of requirement, as Cypher writes it after
-- REQUIRE:
SELECT k, _pdb_declared_constraint_text(k, ARRAY['a', 'b'], 'INTEGER') AS requirement
  FROM unnest(ARRAY['NOT_NULL', 'TYPE', 'UNIQUE', 'NODE_KEY']) AS k;
-- A drop by a name the graph does not declare raises, as DROP CONSTRAINT does.
SELECT _pdb_drop_declared_constraint('w585_no_such_constraint', 'node');

-- Clean up this file's rows.
SET client_min_messages = warning;
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w251_default');
SET plexaridb.current_graph = 'w251g';
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w251_named');
RESET plexaridb.current_graph;
DELETE FROM pdb_declared_constraints WHERE label = 'W251P';
DELETE FROM pdb_nodes WHERE node_type = 'W251P';
SELECT pdb_drop_graph('w251g'::text, true) IS NOT NULL AS w251_graph_dropped;
RESET client_min_messages;
