-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- pdb_pagerank_write, the counterpart of gds.pageRank.write in Neo4j's
-- Graph Data Science (GDS) library
--
-- pdb_pagerank_write computes PageRank on a projection and stores each
-- node's score in pdb_nodes.properties.  Like gds.pageRank.write it
-- returns (node_properties_written, ran_iterations, did_converge,
-- compute_millis, write_millis).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;

-- Scoped cleanup: only this file's projection and its PrW ids.
SELECT pdb_mem_project_drop('prw_test') WHERE EXISTS (
    SELECT 1 FROM pdb_mem_project_list() WHERE projection_name='prw_test');
DELETE FROM pdb_edges WHERE edge_id BETWEEN 953000 AND 953099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 953000 AND 953099;

RESET client_min_messages;

-- Seed: 5 nodes, 6 edges — a small graph with a clear hub (953001).
--   953001 -- 953002
--   953001 -- 953003
--   953001 -- 953004
--   953001 -- 953005
--   953002 -- 953003
--   953004 -- 953005
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (953001, 'PrW', ARRAY['PrW'], '{}'::jsonb),
    (953002, 'PrW', ARRAY['PrW'], '{}'::jsonb),
    (953003, 'PrW', ARRAY['PrW'], '{}'::jsonb),
    (953004, 'PrW', ARRAY['PrW'], '{}'::jsonb),
    (953005, 'PrW', ARRAY['PrW'], '{}'::jsonb);

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (953001, 953001, 953002, 'PrWE'),
    (953002, 953001, 953003, 'PrWE'),
    (953003, 953001, 953004, 'PrWE'),
    (953004, 953001, 953005, 'PrWE'),
    (953005, 953002, 953003, 'PrWE'),
    (953006, 953004, 953005, 'PrWE');

-- Build projection
SELECT pdb_mem_project('prw_test',
    '{"node_types":"PrW","edge_types":"PrWE"}'::jsonb) IS NOT NULL AS projected;

-- ----------------------------------------------------------------------------
-- TEST 1: pdb_pagerank_write returns the GDS-shape summary row
-- ----------------------------------------------------------------------------

SELECT 'TEST 1: write returns 5 node properties' AS test;
SELECT node_properties_written, ran_iterations >= 1 AS iter_ok,
       compute_millis >= 0 AS compute_ok,  -- always-true: a timing varies with the host; a negative one would fail
       write_millis >= 0 AS write_ok  -- always-true: a timing varies with the host; a negative one would fail
FROM pdb_pagerank_write('prw_test', 'pr', 0.85, 30, 0.000001);
-- It writes 5 node properties, and both timings are >= 0.

-- ----------------------------------------------------------------------------
-- TEST 2: every test node carries the property
-- ----------------------------------------------------------------------------

SELECT 'TEST 2: all 5 nodes have pr property' AS test;
SELECT count(*) AS nodes_with_pr
FROM pdb_nodes
WHERE node_id BETWEEN 953001 AND 953005
  AND properties ? 'pr';
-- All 5 nodes carry it.

-- ----------------------------------------------------------------------------
-- TEST 3: hub node (953001) has the highest PageRank score
-- ----------------------------------------------------------------------------

SELECT 'TEST 3: hub has highest PR' AS test;
SELECT node_id
FROM pdb_nodes
WHERE node_id BETWEEN 953001 AND 953005
ORDER BY (properties->>'pr')::float8 DESC
LIMIT 1;
-- The hub, 953001, comes first.

-- ----------------------------------------------------------------------------
-- TEST 4: re-running with same property name overwrites cleanly
-- ----------------------------------------------------------------------------

SELECT 'TEST 4: rerun is idempotent (same shape)' AS test;
SELECT node_properties_written
FROM pdb_pagerank_write('prw_test', 'pr', 0.85, 30, 0.000001);
-- It writes the same 5 properties again.

-- ----------------------------------------------------------------------------
-- TEST 5: writing under a different property name leaves both intact
-- ----------------------------------------------------------------------------

SELECT 'TEST 5: second property coexists with first' AS test;
SELECT node_properties_written
FROM pdb_pagerank_write('prw_test', 'pr2', 0.85, 30, 0.000001);

SELECT count(*) AS nodes_with_both
FROM pdb_nodes
WHERE node_id BETWEEN 953001 AND 953005
  AND properties ? 'pr'
  AND properties ? 'pr2';
-- All 5 nodes carry both.

-- ----------------------------------------------------------------------------
-- TEST 6: written values match the streaming pdb_mem_project_pagerank
-- ----------------------------------------------------------------------------

SELECT 'TEST 6: written values match streaming kernel' AS test;
WITH streamed AS (
    SELECT node_id, score
    FROM pdb_mem_project_pagerank('prw_test', 0.85, 30, 0.000001)
),
written AS (
    SELECT node_id, (properties->>'pr')::float8 AS score
    FROM pdb_nodes
    WHERE node_id BETWEEN 953001 AND 953005
)
SELECT count(*) FILTER (WHERE abs(s.score - w.score) < 1e-9) AS exact_matches,
       count(*) AS total
FROM streamed s
JOIN written w USING (node_id);
-- All 5 match: every node's streamed score equals its written score.

-- ----------------------------------------------------------------------------
-- TEST 7: Cypher binding via CALL pdb.pagerank.write
-- ----------------------------------------------------------------------------

SELECT 'TEST 7: Cypher CALL pdb.pagerank.write' AS test;
SELECT pdb_cypher(
    'CALL pdb.pagerank.write(''prw_test'', ''pr_cy'') '
    'YIELD node_properties_written '
    'RETURN node_properties_written'
);
-- It returns {"node_properties_written": 5}.

-- Cleanup
SELECT pdb_mem_project_drop('prw_test');
DELETE FROM pdb_edges WHERE edge_id BETWEEN 953000 AND 953099;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 953000 AND 953099;
