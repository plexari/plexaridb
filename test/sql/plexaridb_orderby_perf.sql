-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: ORDER BY performance optimizations
-- Verifies:
--   - EXPLAIN shows a top-K Sort pushed into the SQL, and the LIMIT passed
--     down to ScanNodes (cases 1 and 8; with SKIP the top-K is SKIP + LIMIT);
--   - ORDER BY with LIMIT returns the right rows, descending and ascending,
--     with SKIP, on a string key, with a LIMIT equal to the row count, and
--     on a computed expression (cases 2 to 7).

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- The EXPLAIN cases below print est-rows unmasked: a scan's estimate is
-- capped at its pushed-down LIMIT (SKIP + LIMIT), far below the label's
-- 50 nodes, so the cap decides it and the figure is part of what they
-- check.

-- Setup: create 50 nodes with deterministic properties
SELECT pdb_create_node(20000 + i, 'SortPerf',
    jsonb_build_object('val', (50 - i), 'name', 'node_' || lpad(i::text, 3, '0')))
FROM generate_series(0, 49) AS i;

-- 1. Top-K in EXPLAIN plan
SELECT * FROM pdb_cypher('EXPLAIN MATCH (n:SortPerf) RETURN n.val AS v ORDER BY n.val DESC LIMIT 3');

-- 2. ORDER BY DESC LIMIT — should return top 3 values (50, 49, 48)
SELECT * FROM pdb_cypher('MATCH (n:SortPerf) RETURN n.val AS v ORDER BY n.val DESC LIMIT 3');

-- 3. ORDER BY ASC LIMIT — should return bottom 3 values (1, 2, 3)
SELECT * FROM pdb_cypher('MATCH (n:SortPerf) RETURN n.val AS v ORDER BY n.val ASC LIMIT 3');

-- 4. ORDER BY + SKIP + LIMIT — skip 2, take 3 (values: 48, 47, 46)
SELECT * FROM pdb_cypher('MATCH (n:SortPerf) RETURN n.val AS v ORDER BY n.val DESC SKIP 2 LIMIT 3');

-- 5. Sort on a string key: ORDER BY name ASC LIMIT
SELECT * FROM pdb_cypher('MATCH (n:SortPerf) RETURN n.name AS name, n.val AS v ORDER BY n.name ASC LIMIT 3');

-- 6. A LIMIT equal to the row count returns every row in order
SELECT * FROM pdb_cypher('MATCH (n:SortPerf) RETURN n.val AS v ORDER BY n.val DESC LIMIT 50');

-- 7. ORDER BY expression: ORDER BY computed value
SELECT * FROM pdb_cypher('MATCH (n:SortPerf) RETURN n.val AS v, n.val * 2 AS doubled ORDER BY n.val * 2 DESC LIMIT 3');

-- 8. EXPLAIN shows a top-K of SKIP + LIMIT when the query has both
SELECT * FROM pdb_cypher('EXPLAIN MATCH (n:SortPerf) RETURN n.val AS v ORDER BY n.val DESC SKIP 5 LIMIT 3');

-- Cleanup
DELETE FROM pdb_nodes WHERE node_id BETWEEN 20000 AND 20049;
