-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ==============================================================================
-- Promoted properties, with the node table in the store
-- (pdb_nodes on the graph access method)
-- ==============================================================================
-- Promoting a property (pdb_promote_property) means adding a generated column
-- and a covering index to pdb_nodes for one scalar property.  pdb_nodes is on
-- the graph access method, which holds exactly the node table's columns and
-- cannot build an index; the store keeps such a property as a typed node
-- column instead (pdb_store_register_node_column), read without the JSONB.  So
-- a promotion refuses and names that registration, the registry of promoted
-- properties stays empty, the table keeps its nine columns, and a demotion
-- finds nothing to undo.  The safe cast functions stay, and must be PARALLEL
-- UNSAFE (see below).
-- ==============================================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET client_min_messages = notice;

-- ------------------------------------------------------------------------------
-- Setup: wide rows, a value that will not cast, an absent key, and another
-- node type reusing the key.  The V40 labels and the 94xxxx id block are this
-- test's own.
-- ------------------------------------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 940000+g, 'V40Post', ARRAY['V40Post'],
       jsonb_build_object('creationDate', (1600000000000+g)::text,
                          'content', repeat('x', 240))
FROM generate_series(1,2000) g;

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (943001, 'V40Post',  ARRAY['V40Post'],  '{"creationDate":"not-a-number"}'),
    (943002, 'V40Post',  ARRAY['V40Post'],  '{"content":"no date here"}'),
    (943003, 'V40Other', ARRAY['V40Other'], '{"creationDate":"also-bad"}');

-- ------------------------------------------------------------------------------
-- A promotion refuses, naming the typed-column registration.
-- ------------------------------------------------------------------------------
SELECT * FROM pdb_promote_property('V40Post', 'creationDate', 'bigint');

-- Nothing was registered and nothing added: no promoted row, and the node
-- table keeps its nine columns.
SELECT count(*) AS promoted_rows
FROM pdb_promoted_properties_info() WHERE label = 'V40Post';
SELECT count(*) AS node_table_columns
FROM pg_attribute
WHERE attrelid = 'pdb_nodes'::regclass AND attnum > 0 AND NOT attisdropped;

-- A demotion finds nothing to undo.
SELECT pdb_demote_property('V40Post', 'creationDate') AS demoted;

-- The property still reads from the properties JSONB.
SELECT (properties->>'creationDate')::bigint AS jsonb_path_works
FROM pdb_nodes WHERE node_id = 940002;

-- ------------------------------------------------------------------------------
-- The safe cast survives a PARALLEL plan.
--
-- An EXCEPTION block starts a subtransaction, and parallel mode refuses one:
--
--     ERROR:  cannot start subtransactions during a parallel operation
--
-- so the cast functions are PARALLEL UNSAFE.  SAFE lets the planner hand them
-- to a worker, which fails at RUNTIME -- and only on a table big enough to
-- earn a parallel plan, which this fixture (2,000 rows) never does on its
-- own.
-- RESTRICTED keeps them out of workers but not out of
-- parallel mode: the leader runs in it whenever the plan has a Gather (or
-- the force below is on), and refuses the subtransaction there.  PostgreSQL's
-- documentation marks a function with an EXCEPTION block PARALLEL UNSAFE for
-- this reason.
--
-- Forcing the parallel plan is what lets this test catch a wrong marking:
-- without the force, it would pass with PARALLEL SAFE or RESTRICTED.
--
-- (The setting is debug_parallel_query on PG 16+; PG 15 calls it
-- force_parallel_mode, and naming the wrong one is an "unrecognized
-- configuration parameter" error rather than a silent no-op.  The name is
-- chosen by the server's version, so the output is the same on each.)
-- ------------------------------------------------------------------------------
-- The force is local to a transaction: outside one, a local setting only
-- warns and changes nothing, and a RESTRICTED marking would pass.
BEGIN;
SELECT set_config(CASE WHEN current_setting('server_version_num')::int >= 160000
                       THEN 'debug_parallel_query' ELSE 'force_parallel_mode' END,
                  'on', true) AS parallel_forced;
SET LOCAL parallel_setup_cost = 0;
SET LOCAL parallel_tuple_cost = 0;
SET LOCAL min_parallel_table_scan_size = 0;

SELECT count(*) AS parallel_safe_cast_survives
FROM pdb_nodes
WHERE node_type = 'V40Post'
  AND pdb_safe_cast_bigint(properties->>'creationDate') IS NULL;

COMMIT;

-- The general rule, checked over the whole extension: every PL/pgSQL function
-- with an EXCEPTION block is PARALLEL UNSAFE.
SELECT count(*) AS exception_block_functions_not_unsafe
FROM pg_proc p
JOIN pg_language l ON l.oid = p.prolang
WHERE p.pronamespace = (SELECT extnamespace FROM pg_extension WHERE extname = 'plexaridb')
  AND l.lanname = 'plpgsql'
  AND p.prosrc ~* '\mEXCEPTION\s+WHEN'
  AND p.proparallel <> 'u';

-- Cleanup: scoped to this test's own labels and id block.
DELETE FROM pdb_nodes WHERE node_type IN ('V40Post', 'V40Other');
