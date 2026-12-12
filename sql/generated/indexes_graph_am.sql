-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

--   The node by its id. Uniqueness by id is the access method's rule, checked
--   at insert, and a duplicate names this index as it named the primary key it
--   replaces; the index serves the lookup. A B-tree cannot be built over
--   pdb_graph_am.
CREATE INDEX IF NOT EXISTS pdb_nodes_pkey ON pdb_nodes USING pdb_graph_idx(node_id);
--   The label scan, MATCH (n:Label): node_labels @> ARRAY['Label'] served from
--   the store's label-keyed section, which lists per label the base nodes
--   whose array carries it. The scan emits that list less the nodes written
--   since the build that the statement can see, then those nodes, always
--   rechecked on the fetched row, so a label written since the build is found
--   and one removed is not. Replaces the pdb_node_labels junction and its two
--   B-trees (one row per node).
CREATE INDEX IF NOT EXISTS pdb_nodes_labels ON pdb_nodes USING pdb_graph_idx(node_labels);
--   Outbound adjacency, served from the CSR store: one virtual page instead of
--   a B-tree copy of the topology. Serviceable only while the store is fresh
--   (heap TIDs present, relfilenumber match, delta 0, segments 0) —
--   amcostestimate disables it otherwise and the planner falls back; amrescan
--   refuses as the belt. Replaces idx_pdb_edges_from_type_covering.
CREATE INDEX IF NOT EXISTS idx_pdb_edges_from_gidx ON pdb_edges_topology USING pdb_graph_idx(from_node);
--   Inbound adjacency, the mirror of the above. Direction bit 1 of the same
--   CSR runs; same freshness gating.
CREATE INDEX IF NOT EXISTS idx_pdb_edges_to_gidx ON pdb_edges_topology USING pdb_graph_idx(to_node);
--   The edge by its id: the view's join to the payload and every WHERE edge_id
--   = ... probe, served from the store's edge-id section. Replaces the primary
--   key a heap topology had; a B-tree cannot be built over pdb_graph_am.
CREATE INDEX IF NOT EXISTS idx_pdb_edges_eid_gidx ON pdb_edges_topology USING pdb_graph_idx(edge_id);
--   The payload row by its edge id: the view's join and every by-id read,
--   served from the store's payload section and the delta's property versions.
--   Takes the old primary key's name; uniqueness by id is the access method's
--   own rule. The GIN over properties went with the heap: a GIN cannot be
--   built over pdb_graph_am, and an edge property read often is registered as
--   a hot property of the store (pdb_store_register_hot_edge_property).
CREATE INDEX IF NOT EXISTS pdb_edge_payload_pkey ON pdb_edge_payload USING pdb_graph_idx(edge_id);
