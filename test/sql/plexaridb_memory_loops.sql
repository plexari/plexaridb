-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Memory optimization for large queries
-- Verify per-iteration cleanup in FOREACH, UNWIND, and collect()

-- Setup
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Clean up any test data from previous runs
SELECT pdb_cypher('MATCH (n:Mem319) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:MemNest319) DETACH DELETE n');

-- ============================================================
-- Test 1: FOREACH with 200 iterations (per-iteration context reset)
-- ============================================================
SELECT pdb_cypher('
  CREATE (seed:Mem319 {name: ''seed''})
  WITH seed
  FOREACH (i IN range(1, 200) |
    CREATE (:Mem319 {idx: i, batch: ''foreach_200''})
  )
  RETURN seed.name
');

-- Verify all 200 items + seed created
SELECT pdb_cypher('MATCH (n:Mem319) RETURN count(n) AS cnt');

-- ============================================================
-- Test 2: Nested FOREACH (outer 5 × inner 20 = 100 nodes)
-- ============================================================
SELECT pdb_cypher('
  WITH range(1, 5) AS outers
  FOREACH (o IN outers |
    FOREACH (i IN range(1, 20) |
      CREATE (:MemNest319 {outer: o, inner: i})
    )
  )
  RETURN ''done''
');

SELECT pdb_cypher('MATCH (n:MemNest319) RETURN count(n) AS cnt');

-- ============================================================
-- Test 3: FOREACH with SET (per-iteration work rows freed)
-- ============================================================
SELECT pdb_cypher('
  UNWIND range(1, 5) AS i
  CREATE (n:Mem319 {idx: i, batch: ''set_target'', val: 0})
  RETURN count(n) AS created
');

SELECT pdb_cypher('
  MATCH (n:Mem319 {batch: ''set_target''})
  WITH collect(n) AS nodes
  FOREACH (n IN nodes |
    SET n.val = n.idx * 10
  )
  RETURN ''updated''
');

-- Verify SET applied correctly
SELECT pdb_cypher('
  MATCH (n:Mem319 {batch: ''set_target''})
  RETURN n.idx AS idx, n.val AS val
  ORDER BY n.idx
');

-- ============================================================
-- Test 4: Large UNWIND (5000 elements, row_ensure_slots pfree)
-- ============================================================
SELECT pdb_cypher('
  UNWIND range(1, 5000) AS i
  RETURN count(i) AS cnt
');

-- ============================================================
-- Test 5: collect() with array doubling (pfree old array)
-- ============================================================
SELECT pdb_cypher('
  UNWIND range(1, 2000) AS i
  WITH collect(i) AS nums
  RETURN size(nums) AS sz
');

-- ============================================================
-- Test 6: Nested UNWIND (Cartesian product, tests memory limits)
-- ============================================================
SELECT pdb_cypher('
  UNWIND range(1, 100) AS a
  UNWIND range(1, 100) AS b
  RETURN count(*) AS cnt
');

-- ============================================================
-- Test 7: FOREACH with MERGE (exercises per-iteration reset + SPI)
-- ============================================================
SELECT pdb_cypher('
  WITH range(1, 50) AS items
  FOREACH (i IN items |
    MERGE (:Mem319 {idx: i, batch: ''merge_test''})
  )
  RETURN ''merged''
');

SELECT pdb_cypher('
  MATCH (n:Mem319 {batch: ''merge_test''})
  RETURN count(n) AS cnt
');

-- ============================================================
-- Test 8: CALL {} subquery with large input
-- ============================================================
SELECT pdb_cypher('
  UNWIND range(1, 100) AS i
  CALL {
    WITH i
    RETURN i * 2 AS doubled
  }
  RETURN count(doubled) AS cnt
');

-- Cleanup
SELECT pdb_cypher('MATCH (n:Mem319) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:MemNest319) DETACH DELETE n');
