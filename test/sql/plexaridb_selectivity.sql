-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- plexaridb_selectivity: compound selectivity estimation + property indexes
-- ============================================================================

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup
DELETE FROM pdb_edges WHERE from_node BETWEEN 35001 AND 35020 OR to_node BETWEEN 35001 AND 35020;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 35001 AND 35020;

SELECT pdb_create_node(35001, 'Sel350', '{"name": "Alice", "age": 30, "city": "NYC", "active": true}'::jsonb);
SELECT pdb_create_node(35002, 'Sel350', '{"name": "Bob", "age": 25, "city": "LA", "active": true}'::jsonb);
SELECT pdb_create_node(35003, 'Sel350', '{"name": "Charlie", "age": 35, "city": "NYC", "active": false}'::jsonb);
SELECT pdb_create_node(35004, 'Sel350', '{"name": "Diana", "age": 30, "city": "SF", "active": true}'::jsonb);
SELECT pdb_create_node(35005, 'Sel350', '{"name": "Eve", "age": 28, "city": "NYC", "active": true}'::jsonb);

SELECT pdb_create_edge(35001, 35002, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(35001, 35003, 'KNOWS', '{"since": 2018}'::jsonb);
SELECT pdb_create_edge(35002, 35004, 'KNOWS', '{"since": 2021}'::jsonb);

-- ============================================================================
-- Section 1: the setting plexaridb.optimizer_selectivity_aware
-- ============================================================================
SHOW plexaridb.optimizer_selectivity_aware;

SET plexaridb.optimizer_selectivity_aware = off;
SHOW plexaridb.optimizer_selectivity_aware;

SET plexaridb.optimizer_selectivity_aware = on;

-- ============================================================================
-- Section 2: Two-condition compound WHERE
-- ============================================================================
SELECT * FROM pdb_cypher('MATCH (n:Sel350) WHERE n.city = "NYC" AND n.age = 30 RETURN n.name') ORDER BY 1;

-- ============================================================================
-- Section 3: Three-condition compound WHERE
-- ============================================================================
SELECT * FROM pdb_cypher('MATCH (n:Sel350) WHERE n.city = "NYC" AND n.age = 30 AND n.active = true RETURN n.name') ORDER BY 1;

-- ============================================================================
-- Section 4: Compound WHERE with the setting off — the same answer
-- ============================================================================
SET plexaridb.optimizer_selectivity_aware = off;
SELECT * FROM pdb_cypher('MATCH (n:Sel350) WHERE n.city = "NYC" AND n.age = 30 RETURN n.name') ORDER BY 1;
SET plexaridb.optimizer_selectivity_aware = on;

-- ============================================================================
-- Section 5: ORDER BY on JSONB property
-- ============================================================================
SELECT * FROM pdb_cypher('MATCH (n:Sel350) RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 6: ORDER BY DESC with LIMIT
-- ============================================================================
SELECT * FROM pdb_cypher('MATCH (n:Sel350) RETURN n.name ORDER BY n.name DESC LIMIT 2');

-- ============================================================================
-- Section 7: Property index for nodes -- refused:
-- pdb_nodes is served by the graph store, and no index can be built over it;
-- the typed-column registration is the hint.  Nothing is created and the
-- drop reports nothing to drop.
-- ============================================================================
SELECT pdb_create_property_index('nodes'::text, 'name'::text, 'pdb_nodes'::text);
SELECT count(*) FROM pg_indexes WHERE indexname = 'pdb_pidx_nodes';
SELECT pdb_drop_property_index('nodes'::text);
SELECT count(*) FROM pg_indexes WHERE indexname = 'pdb_pidx_nodes';

-- ============================================================================
-- Section 8: Property index for edges -- refused: the
-- edge payload is served by the graph store, and no index can be built over
-- it; the hot-property registry is the hint.  Nothing is created and the
-- drop reports nothing to drop.
-- ============================================================================
SELECT pdb_create_property_index('edges'::text, 'since'::text, 'pdb_edges'::text);
SELECT count(*) FROM pg_indexes WHERE indexname = 'pdb_pidx_edges';
SELECT pdb_drop_property_index('edges'::text);

-- The concurrent form refuses the same way, and any other table is an
-- error: neither form builds an index, and neither is withheld from
-- PUBLIC, since neither runs any text it is given.
SELECT pdb_create_property_index_async('nodes'::text, 'name'::text, 'pdb_nodes'::text);
SELECT pdb_create_property_index_async('edges'::text, 'since'::text, 'pdb_edges'::text,
                                       '{"partial": true, "partial_filter": "true"}'::jsonb);
SELECT pdb_create_property_index('other'::text, 'name'::text, 'pdb_other'::text);
SELECT p.oid::regprocedure AS fn,
       has_function_privilege('public', p.oid, 'EXECUTE') AS public_may
FROM pg_proc p
WHERE p.proname IN ('pdb_create_property_index', 'pdb_create_property_index_async')
ORDER BY 1::text;
SELECT count(*) FROM pg_indexes WHERE indexname LIKE 'pdb_pidx_%';

-- ============================================================================
-- Section 9: Suggest property indexes
-- ============================================================================
SELECT target, property_key, has_index FROM pdb_suggest_property_indexes()
WHERE target = 'nodes' ORDER BY property_key;
-- has_index answers from the store's registrations: a node key indexed for
-- a node type (by function and by Cypher CREATE INDEX), an edge key that is a
-- hot property of a relationship type.
SELECT pdb_store_register_node_index('Sel350', 'city', 'str');
SELECT pdb_cypher('CREATE INDEX sel350_name FOR (n:Sel350) ON (n.name)');
SELECT pdb_store_register_hot_edge_property('since', 'KNOWS');
SELECT target, property_key, has_index FROM pdb_suggest_property_indexes()
WHERE property_key IN ('city', 'name', 'active', 'since') ORDER BY target, property_key;
-- pdb_list_property_indexes lists the same registrations.
SELECT table_name, property_key, index_name, index_type,
       coalesce(settings->>'node_type', settings->>'edge_type') AS scope
FROM pdb_list_property_indexes()
WHERE property_key IN ('city', 'name', 'since') ORDER BY table_name, property_key;
-- The GIN indexes pdb_index_maintenance_config lists and configures are the
-- full-text node indexes; the store's indexes above are not among them.
SELECT pdb_fulltext_create_index('nodes', 'sel350_ft', ARRAY['name']);
SELECT index_name, pg_index_name, fastupdate, valid FROM pdb_index_maintenance_config();
SELECT index_name, fastupdate FROM pdb_index_maintenance_config('sel350_ft', false);
SELECT pdb_index_maintenance_config('sel350_name', true);
SELECT pdb_fulltext_drop_index('sel350_ft');
-- The property-index functions act on the store's named indexes: a reindex
-- is refused (the store rebuilds them), a drop goes through DROP INDEX, and
-- the form over a target and a property, whose creator refuses, refuses.
SELECT pdb_reindex_async('sel350_name');
SELECT pdb_reindex_async('sel350_no_such_index');
SELECT pdb_remove_property_index('sel350_name') AS removed;
SELECT count(*) AS still_listed FROM pdb_list_property_indexes() WHERE index_name = 'sel350_name';
SELECT pdb_remove_property_index('sel350_name') AS removed_again,
       pdb_drop_property_index('sel350_name') AS dropped_again;
SELECT pdb_drop_property_index('nodes', 'city');

-- ============================================================================
-- Section 9b: pdb_explain_warnings names a large sequential scan with its
-- row estimate, and a plan over the cost threshold with its cost
-- ============================================================================
CREATE TEMP TABLE sel350_scan AS SELECT generate_series(1, 5000) AS g;
ANALYZE sel350_scan;
SELECT warning_type, detail, severity FROM pdb_explain_warnings('SELECT g FROM sel350_scan');
SELECT warning_type, count(*) > 0 AS present,
       bool_and(detail ~ '^(Sequential scan on sel350_scan \(5000 rows\)|Total cost [0-9.]+ exceeds threshold)$') AS detail_shape
FROM pdb_explain_warnings('SELECT 1 FROM sel350_scan a, sel350_scan b')
GROUP BY warning_type ORDER BY warning_type;
DROP TABLE sel350_scan;

-- A NULL label or type filters nothing: the whole count, as the forms
-- without an argument answer.
SELECT pdb_estimate_node_count(NULL) = pdb_estimate_node_count() AS null_label_counts_all,
       pdb_estimate_node_count('Sel350') > 0 AS label_counted,
       pdb_estimate_edge_count(NULL) = pdb_estimate_edge_count() AS null_type_counts_all,
       pdb_estimate_edge_count(NULL) > 0 AS edges_nonzero;

-- ============================================================================
-- Section 10: Compound WHERE on Expand destination
-- ============================================================================
SELECT * FROM pdb_cypher('MATCH (a:Sel350 {name: "Alice"})-[:KNOWS]->(b:Sel350) WHERE b.city = "LA" AND b.active = true RETURN b.name');

-- Cleanup
DELETE FROM pdb_edges WHERE from_node BETWEEN 35001 AND 35020 OR to_node BETWEEN 35001 AND 35020;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 35001 AND 35020;
