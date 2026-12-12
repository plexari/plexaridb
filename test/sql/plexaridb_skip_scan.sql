-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PG18 Skip Scan Index Optimization
-- Tests analyze, optimize, idempotency

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================
-- Section 1: Analyze function
-- ============================================================
-- The graph tables carry no B-tree (the topology and the nodes are both
-- pdb_graph_am tables): the store serves them through pdb_graph_idx
-- alone, so the analyzer finds nothing redundant, and the optimizer says so
-- and does nothing.
SELECT pdb_skip_scan_analyze()->>'status' AS analyze_status;
SELECT (pdb_skip_scan_analyze()->>'total_redundant')::int AS redundant_count;
SELECT (pdb_skip_scan_analyze()->>'pg_version_num')::int > 0 AS has_version;
SELECT pdb_skip_scan_analyze()->>'recommendation' IS NOT NULL AS has_recommendation;

-- ============================================================
-- Section 2: Optimize dry run
-- ============================================================
SELECT pdb_skip_scan_optimize('{"dry_run": true}'::jsonb)->>'status' AS dry_run_status;
SELECT pdb_skip_scan_optimize('{"dry_run": true}'::jsonb)->>'action' AS dry_run_action;
SELECT pdb_skip_scan_optimize('{"dry_run": true}'::jsonb)->>'reason' AS dry_run_reason;

-- ============================================================
-- Section 3: Safe optimization (leftmost-prefix only)
-- ============================================================
SELECT pdb_skip_scan_optimize('{"include_skip_scan": false}'::jsonb)->>'action' AS safe_action;

-- idx_pdb_edges_from and idx_pdb_edges_to do not exist to be dropped:
-- sql/indexes.toml, the single place that decides this table's index set,
-- does not declare them.  The assertions that they are gone hold for that
-- reason: they are absent from every install, not dropped by
-- pdb_skip_scan_optimize() above.
SELECT count(*) = 0 AS edges_from_gone FROM pg_indexes WHERE indexname = 'idx_pdb_edges_from';
SELECT count(*) = 0 AS edges_to_gone FROM pg_indexes WHERE indexname = 'idx_pdb_edges_to';

-- The covering B-tree indexes on (from_node, edge_type) and (to_node,
-- edge_type) are absent too: a pair of pdb_graph_idx indexes, which answer
-- from the store's CSR (compressed sparse row) adjacency, serves that access
-- at one virtual page per index, where covering B-trees grow with the edges.
-- The assertions check that the covering indexes are absent from every
-- install and that the two pdb_graph_idx indexes exist.
SELECT count(*) = 0 AS from_type_covering_retired
FROM pg_indexes WHERE indexname = 'idx_pdb_edges_from_type_covering';
SELECT count(*) = 0 AS to_type_covering_retired
FROM pg_indexes WHERE indexname = 'idx_pdb_edges_to_type_covering';
SELECT count(*) = 1 AS from_gidx_exists
FROM pg_indexes WHERE indexname = 'idx_pdb_edges_from_gidx';
SELECT count(*) = 1 AS to_gidx_exists
FROM pg_indexes WHERE indexname = 'idx_pdb_edges_to_gidx';

-- ============================================================
-- Section 4: Idempotency
-- ============================================================
SELECT (pdb_skip_scan_analyze()->>'droppable_now')::int AS still_droppable;
