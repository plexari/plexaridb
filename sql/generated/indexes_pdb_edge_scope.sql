-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

--   "All edges in graph X" and "is edge E in graph X" — the traversal hot
--   path's membership check.
CREATE INDEX IF NOT EXISTS idx_pdb_edge_scope_graph ON pdb_edge_scope(graph_id, edge_id);
