-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Optimizer rule GUC toggles + filter pushdown through Project
-- Tests: the settings exist and toggle per session, a WHERE after WITH is
-- pushed through the Project (NebulaGraph calls this rule
-- PushFilterDownAppendVertices), and results hold with every rule switched off.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup
DELETE FROM pdb_edges WHERE from_node BETWEEN 34701 AND 34720 OR to_node BETWEEN 34701 AND 34720;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 34701 AND 34720;
SELECT pdb_create_node(34701, 'Opt347', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(34702, 'Opt347', '{"name": "Bob", "age": 25}'::jsonb);
SELECT pdb_create_node(34703, 'Opt347', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(34704, 'Opt347', '{"name": "Diana", "age": 28}'::jsonb);
SELECT pdb_create_node(34705, 'Opt347', '{"name": "Eve", "age": 40}'::jsonb);
SELECT pdb_create_edge(34701, 34702, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(34701, 34703, 'KNOWS', '{"since": 2018}'::jsonb);
SELECT pdb_create_edge(34702, 34704, 'KNOWS', '{"since": 2021}'::jsonb);
SELECT pdb_create_edge(34703, 34705, 'KNOWS', '{"since": 2019}'::jsonb);

-- ==============================================================================
-- 1. GUC variables exist and default to on
-- ==============================================================================
SHOW plexaridb.optimizer_predicate_pushdown;
SHOW plexaridb.optimizer_limit_pushdown;
SHOW plexaridb.optimizer_sort_pushdown;
SHOW plexaridb.optimizer_distinct_pushdown;
SHOW plexaridb.optimizer_skip_dst_props;
SHOW plexaridb.optimizer_filter_through_project;

-- ==============================================================================
-- 2. GUCs can be toggled at session level
-- ==============================================================================
SET plexaridb.optimizer_predicate_pushdown = off;
SHOW plexaridb.optimizer_predicate_pushdown;
SET plexaridb.optimizer_predicate_pushdown = on;

SET plexaridb.optimizer_filter_through_project = off;
SHOW plexaridb.optimizer_filter_through_project;
SET plexaridb.optimizer_filter_through_project = on;

-- ==============================================================================
-- 3. Filter through Project: WITH ... WHERE pushdown
-- ==============================================================================
SELECT * FROM pdb_cypher('
  MATCH (n:Opt347)-[:KNOWS]->(m:Opt347)
  WITH n, m
  WHERE m.age > 30
  RETURN n.name AS src, m.name AS dst
  ORDER BY dst
');

-- ==============================================================================
-- 4. Filter through Project: equality
-- ==============================================================================
SELECT * FROM pdb_cypher('
  MATCH (n:Opt347)-[:KNOWS]->(m:Opt347)
  WITH n, m
  WHERE m.name = "Bob"
  RETURN n.name AS src, m.name AS dst
');

-- ==============================================================================
-- 5. Multi-hop filter through Project
-- ==============================================================================
SELECT * FROM pdb_cypher('
  MATCH (a:Opt347)-[:KNOWS]->(b:Opt347)-[:KNOWS]->(c:Opt347)
  WITH a, c
  WHERE c.age > 30
  RETURN a.name AS src, c.name AS dst
');

-- ==============================================================================
-- 6. Filter through Project with edge predicate
-- ==============================================================================
SELECT count(*) FROM pdb_cypher('
  MATCH (n:Opt347)-[r:KNOWS]->(m:Opt347)
  WITH n, r, m
  WHERE r.since > 2019
  RETURN n.name, m.name
');

-- ==============================================================================
-- 7. All six optimizer rule switches off: the results are unchanged
-- ==============================================================================
SET plexaridb.optimizer_predicate_pushdown = off;
SET plexaridb.optimizer_limit_pushdown = off;
SET plexaridb.optimizer_sort_pushdown = off;
SET plexaridb.optimizer_distinct_pushdown = off;
SET plexaridb.optimizer_skip_dst_props = off;
SET plexaridb.optimizer_filter_through_project = off;

SELECT * FROM pdb_cypher('
  MATCH (n:Opt347)-[:KNOWS]->(m:Opt347)
  WHERE m.age > 30
  RETURN n.name AS src, m.name AS dst
  ORDER BY dst
  LIMIT 2
');

-- Reset all
RESET plexaridb.optimizer_predicate_pushdown;
RESET plexaridb.optimizer_limit_pushdown;
RESET plexaridb.optimizer_sort_pushdown;
RESET plexaridb.optimizer_distinct_pushdown;
RESET plexaridb.optimizer_skip_dst_props;
RESET plexaridb.optimizer_filter_through_project;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges WHERE from_node BETWEEN 34701 AND 34720 OR to_node BETWEEN 34701 AND 34720;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 34701 AND 34720;
