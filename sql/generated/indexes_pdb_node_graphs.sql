-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

--   "All nodes in graph X" and "is node Y in graph X" — the membership
--   predicate, the sole truth for graph membership.
CREATE INDEX IF NOT EXISTS idx_pdb_node_graphs_graph ON pdb_node_graphs(graph_id, node_id);
