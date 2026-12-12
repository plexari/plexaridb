-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- What the extension's tables need so that pg_dump can carry them.
--
-- pg_dump writes an extension's table only when it is marked, and a
-- parallel pg_restore loads marked tables in no order.  So built-in rows
-- carry a mark that a user's change clears (_pdb_default_row_gives_way),
-- three parent tables keep their child rows by trigger and not by foreign
-- key (_pdb_snapshot_rows_follow, _pdb_graph_type_in_use,
-- _pdb_store_node_column_dropped), and a table a dump cannot restore
-- refuses it (_pdb_dump_refuse).  The restore itself is tested across
-- pg_dump in test/tap/t/075_dump_manifest_roundtrip.pl; this file holds
-- the behavior of each piece.  PostgreSQL's catalog is the reference for
-- what is marked.

SET client_min_messages = warning;

-- ============================================================================
-- 1. Built-in rows and the user's rows
-- ============================================================================
-- Every row the install inserted is a default, and the dump condition
-- selects none of them.
SELECT count(*) AS built_in, count(*) FILTER (WHERE NOT is_default) AS selected
  FROM pdb_algorithm_limits;
SELECT count(*) FILTER (WHERE NOT is_default) AS selected FROM pdb_error_codes;

-- A changed built-in limit stops being a default and keeps its
-- description; a new limit is the user's from the start.
SELECT pdb_set_algorithm_limit('pagerank', 123);
SELECT pdb_set_algorithm_limit('dm_algorithm', 5, 'a limit of the user''s');
SELECT algorithm_name, max_objects, is_default, description <> '' AS described
  FROM pdb_algorithm_limits
 WHERE algorithm_name IN ('pagerank', 'dm_algorithm', 'bfs') ORDER BY 1;

-- A plain UPDATE clears the mark too; one that changes nothing leaves it.
UPDATE pdb_algorithm_limits SET max_objects = max_objects WHERE algorithm_name = 'dfs';
UPDATE pdb_algorithm_limits SET max_objects = 77 WHERE algorithm_name = 'dijkstra';
SELECT algorithm_name, is_default FROM pdb_algorithm_limits
 WHERE algorithm_name IN ('dfs', 'dijkstra') ORDER BY 1;

-- A restore inserts the user's row over the built-in one: the built-in row
-- gives way.  This is the statement a restore runs.
INSERT INTO pdb_algorithm_limits (algorithm_name, max_objects, description)
VALUES ('node2vec', 9, 'restored');
SELECT max_objects, is_default, description FROM pdb_algorithm_limits WHERE algorithm_name = 'node2vec';

-- A row of the user's does not give way to another insert.
INSERT INTO pdb_algorithm_limits (algorithm_name, max_objects) VALUES ('node2vec', 10);

-- The error catalog behaves the same.
SELECT pdb_add_error_code('QE001', 'a changed built-in message');
SELECT pdb_add_error_code('DM001', 'a code of the user''s');
SELECT code, is_default FROM pdb_error_codes WHERE code IN ('QE001', 'QE002', 'DM001') ORDER BY 1;
SELECT count(*) AS codes FROM pdb_error_codes WHERE code = 'QE001';

-- ============================================================================
-- 2. A snapshot's rows follow it
-- ============================================================================
SELECT count(*) AS created FROM pdb_cypher('CREATE (:DmDoc {name: "a"})-[:DM_REL]->(:DmDoc {name: "b"})');
SELECT pdb_create_snapshot('dm_snapshot') IS NOT NULL AS snapshot;
SELECT (SELECT count(*) FROM pdb_snapshot_nodes n JOIN pdb_graph_snapshots s ON s.id = n.snapshot_id
         WHERE s.snapshot_name = 'dm_snapshot') AS nodes,
       (SELECT count(*) FROM pdb_snapshot_edges e JOIN pdb_graph_snapshots s ON s.id = e.snapshot_id
         WHERE s.snapshot_name = 'dm_snapshot') AS edges;
DELETE FROM pdb_graph_snapshots WHERE snapshot_name = 'dm_snapshot';
SELECT (SELECT count(*) FROM pdb_snapshot_nodes) AS nodes_left,
       (SELECT count(*) FROM pdb_snapshot_edges) AS edges_left;

-- ============================================================================
-- 3. A graph type in use stays
-- ============================================================================
SELECT pdb_gql_create_graph_type('dm_type', '[{"label": "DmDoc", "properties": {"name": "string"}}]'::jsonb) IS NOT NULL AS type_created;
SELECT pdb_gql_create_property_graph('dm_typed_graph', 'dm_type') IS NOT NULL AS graph_created;
DELETE FROM pdb_graph_types WHERE type_name = 'dm_type';
UPDATE pdb_graph_types SET type_name = 'dm_type_renamed' WHERE type_name = 'dm_type';
DELETE FROM pdb_graph_type_assignments WHERE graph_name = 'dm_typed_graph';
DELETE FROM pdb_graph_types WHERE type_name = 'dm_type';
SELECT count(*) AS types_left FROM pdb_graph_types WHERE type_name = 'dm_type';

-- ============================================================================
-- 4. A store column's pairs go with it
-- ============================================================================
SELECT pdb_store_register_node_index('DmDoc', 'rank', 'int64');
SELECT (SELECT count(*) FROM pdb_store_node_columns WHERE node_type = 'DmDoc') AS columns,
       (SELECT count(*) FROM pdb_store_node_indexes WHERE node_type = 'DmDoc') AS pairs;
DELETE FROM pdb_store_node_columns WHERE node_type = 'DmDoc' AND prop_key = 'rank';
SELECT count(*) AS pairs_left FROM pdb_store_node_indexes WHERE node_type = 'DmDoc';

-- ============================================================================
-- 5. What is marked, and what refuses
-- ============================================================================
-- No two tables whose rows travel are tied by a foreign key.
SELECT count(*) AS keys_between_marked_tables
  FROM pg_constraint k,
       (SELECT x.oid FROM pg_extension e, unnest(e.extconfig, e.extcondition) AS x(oid, cond)
         WHERE e.extname = 'plexaridb' AND x.cond NOT LIKE '%_pdb_dump_refuse%') m1,
       (SELECT x.oid FROM pg_extension e, unnest(e.extconfig, e.extcondition) AS x(oid, cond)
         WHERE e.extname = 'plexaridb' AND x.cond NOT LIKE '%_pdb_dump_refuse%') m2
 WHERE k.contype = 'f' AND k.conrelid = m1.oid AND k.confrelid = m2.oid AND k.conrelid <> k.confrelid;

-- The audit log is created on first use, and is not the extension's.
SELECT c.relname, EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e') AS of_extension
  FROM pg_class c WHERE c.oid = 'plexaridb.pdb_audit_log'::regclass;

-- The condition of a refusing table: fine while the table is empty, an
-- error naming the table and the pg_dump option once it holds a row.
SELECT x.cond FROM pg_extension e, unnest(e.extconfig, e.extcondition) AS x(oid, cond)
 WHERE e.extname = 'plexaridb' AND x.oid = 'plexaridb.pdb_external_ids'::regclass;
SELECT count(*) AS rows_refused FROM pdb_external_ids WHERE plexaridb._pdb_dump_refuse('pdb_external_ids');
SELECT (pdb_set_external_id((SELECT min(node_id) FROM pdb_nodes WHERE node_type = 'DmDoc'), 'dm-ext-1')) ->> 'external_id' AS external_id;
\set VERBOSITY default
SELECT count(*) FROM pdb_external_ids WHERE plexaridb._pdb_dump_refuse('pdb_external_ids');
\set VERBOSITY terse
