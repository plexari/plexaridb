-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_scope_backfill() is the ONLY membership-repair path: an explicit
-- operator action, never a side effect of install or upgrade.  The install
-- path does schema, not data (enforced by
-- scripts/check-install-no-data-work.sh), so the explicit repair must
-- actually repair -- it carries the whole duty, and a membership hole is
-- never silently left behind.
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public, pg_catalog;

-- Raw inserts (hook path): default-graph membership populates on write.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (983001, 'V83Scope', ARRAY['V83Scope'], '{}'::jsonb),
       (983002, 'V83Scope', ARRAY['V83Scope'], '{}'::jsonb);
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (983101, 983001, 983002, 'V83SCOPED');

SELECT count(*) AS node_memberships FROM pdb_nodes
WHERE node_id IN (983001, 983002) AND pdb_node_in_graph_id(node_id, 1);
SELECT count(*) AS edge_memberships FROM pdb_edges
WHERE edge_id = 983101 AND pdb_edge_in_graph_id(edge_id, 1);

-- Deliberately break membership: the shape a path that skipped the
-- insert hooks leaves behind, which install does not repair.
UPDATE pdb_edges SET in_default = false WHERE edge_id = 983101;
UPDATE pdb_nodes SET in_default = false WHERE node_id = 983002;

SELECT count(*) AS edge_scope_broken FROM pdb_edges
WHERE edge_id = 983101 AND pdb_edge_in_graph_id(edge_id, 1);
SELECT count(*) AS node_scope_broken FROM pdb_nodes
WHERE node_id = 983002 AND pdb_node_in_graph_id(node_id, 1);

-- The explicit operator repair restores both memberships.
SELECT pdb_scope_backfill() IS NOT NULL AS backfill_ran;

SELECT count(*) AS node_membership_repaired FROM pdb_nodes
WHERE node_id = 983002 AND pdb_node_in_graph_id(node_id, 1);
SELECT count(*) AS edge_membership_repaired FROM pdb_edges
WHERE edge_id = 983101 AND pdb_edge_in_graph_id(edge_id, 1);

-- Scoped cleanup only.
DELETE FROM pdb_edges WHERE edge_type = 'V83SCOPED';
DELETE FROM pdb_nodes WHERE node_type = 'V83Scope';
