-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- avg/sum/min/max on list (collection) arguments
-- ==============================================================================
-- As in Neo4j, avg([3,6,8,9]) is 6.5: a list argument is expanded and
-- aggregated over its elements, beside the usual aggregation over rows.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT pdb_create_node(1, 'Val', '{"x": 10}'::jsonb);
SELECT pdb_create_node(2, 'Val', '{"x": 20}'::jsonb);
SELECT pdb_create_node(3, 'Val', '{"x": 30}'::jsonb);

RESET client_min_messages;

-- ==============================================================================
-- Test 1: avg on list literal
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN avg([3,6,8,9]) AS result');

-- ==============================================================================
-- Test 2: sum on list literal
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN sum([1,2,3,4]) AS result');

-- ==============================================================================
-- Test 3: min/max on list literal
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN min([5,2,8,1]) AS mn, max([5,2,8,1]) AS mx');

-- ==============================================================================
-- Test 4: avg on empty list = null
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN avg([]) AS result');

-- ==============================================================================
-- Test 5: null elements skipped
-- ==============================================================================
SELECT * FROM pdb_cypher('RETURN avg([1, null, 3]) AS result');

-- ==============================================================================
-- Test 6: avg on collected list from MATCH
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (v:Val) WITH COLLECT(v.x) AS vals RETURN avg(vals) AS result');

-- ==============================================================================
-- Test 7: sum on collected list
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (v:Val) WITH COLLECT(v.x) AS vals RETURN sum(vals) AS result');

-- ==============================================================================
-- Test 8: Aggregation over rows
-- ==============================================================================
SELECT * FROM pdb_cypher('MATCH (v:Val) RETURN avg(v.x) AS avg_val, sum(v.x) AS sum_val, min(v.x) AS min_val, max(v.x) AS max_val');

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
