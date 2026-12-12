-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- projections.sql
--
-- Apache 2.0, part of the core extension (not the enterprise add-on).
--
-- =============================================================================

-- ============================================================================
-- Named graph projections: the catalog table
--
-- pdb_graph_project(), pdb_graph_project_drop(), pdb_graph_project_list()
-- and pdb_graph_project_estimate() are defined in
-- sql/extension/010_sql_functions.sql.  This file creates only their
-- catalog, at module-load time, so pdb_graph_project_drop() and
-- pdb_graph_project_list() can read it before the first
-- pdb_graph_project() call creates it.
-- ============================================================================
CREATE TABLE IF NOT EXISTS pdb_graph_projections (
    name TEXT PRIMARY KEY,
    config JSONB,
    node_count INTEGER,
    edge_count INTEGER,
    created_at TIMESTAMPTZ DEFAULT now(),
    memory_estimate_mb DOUBLE PRECISION
);
