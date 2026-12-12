-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The core graph catalog, tables, id sequences and indexes.  Every statement
-- is idempotent, so the module can be applied over an installed extension.

-- ============================================================================
-- Multi-Graph Catalog
-- ============================================================================

INSERT INTO pdb_graphs (graph_id, graph_name) VALUES (1, 'default') ON CONFLICT DO NOTHING;
SELECT setval('pdb_graphs_graph_id_seq', GREATEST(1, (SELECT MAX(graph_id) FROM pdb_graphs)));

-- MVCC optimization — fillfactor for HOT updates
-- Graph tables receive heavy property updates (SET, MERGE). A fillfactor < 100
-- reserves page space so PostgreSQL can use Heap-Only Tuple (HOT) updates,
-- avoiding index bloat on property-only changes.
ALTER TABLE pdb_nodes SET (fillfactor = 80,
    autovacuum_vacuum_scale_factor = 0.05,
    autovacuum_analyze_scale_factor = 0.02,
    autovacuum_vacuum_cost_delay = 5);
ALTER TABLE pdb_edges_topology SET (fillfactor = 90,
    autovacuum_vacuum_scale_factor = 0.05,
    autovacuum_analyze_scale_factor = 0.02,
    autovacuum_vacuum_cost_delay = 5);
ALTER TABLE pdb_edge_payload SET (fillfactor = 90,
    autovacuum_vacuum_scale_factor = 0.05,
    autovacuum_analyze_scale_factor = 0.02,
    autovacuum_vacuum_cost_delay = 5);

-- Upgrade path — add node_labels if upgrading from a version
-- that did not include it. Safe to run on fresh installs (IF NOT EXISTS).
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'pdb_nodes' AND column_name = 'node_labels'
    ) THEN
        ALTER TABLE pdb_nodes ADD COLUMN node_labels TEXT[] NOT NULL DEFAULT '{}'::text[];
    END IF;
END
$$;

-- Indexes for performance
-- ============================================================================
-- Core-table indexes
-- ============================================================================
--
-- GENERATED FROM sql/indexes.toml -- do not add a CREATE INDEX here.
--
-- The manifest is the only place that decides this table's index set.  Add
-- or remove an index there, with its reason, then run tools/build_index_sql.sh.
-- scripts/check-index-manifest.sh fails if this block and the manifest drift.
--
-- @@PDB_GENERATED_INDEXES@@

-- Undirected edge view for algorithms that treat the graph as undirected
-- (PageRank, community detection, betweenness centrality, etc.)
CREATE OR REPLACE VIEW pdb_edges_undirected WITH (security_invoker = true) AS
SELECT edge_id, from_node, to_node, edge_type, properties, weight, graph_id, in_default FROM pdb_edges
UNION ALL
SELECT edge_id, to_node AS from_node, from_node AS to_node, edge_type, properties, weight, graph_id, in_default FROM pdb_edges;
