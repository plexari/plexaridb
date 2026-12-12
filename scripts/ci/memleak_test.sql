-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Memory leak test: exercises key PlexariDB operations in loops
-- Run via psql to detect leaks via RSS growth or under Valgrind

-- Setup: run in a database of its own (memleak_check.sh makes one); the
-- extension is never dropped outside a TAP cluster.
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public, pg_catalog;

-- 1. Graph creation / destruction cycles (SPI memory)
DO $$
BEGIN
  FOR i IN 1..50 LOOP
    PERFORM pdb_cypher('CREATE (n:MemLeak {id: ' || i || ', payload: ''' || repeat('x', 1000) || '''})');
  END LOOP;
END $$;

-- 2. Property-heavy queries (JSONB allocation)
DO $$
BEGIN
  FOR i IN 1..100 LOOP
    PERFORM pdb_cypher('MATCH (n:MemLeak) WHERE n.id < 25 RETURN n.id, n.payload');
  END LOOP;
END $$;

-- 3. Variable-length path (BFS memory allocation)
DO $$
BEGIN
  -- Create edges for path traversal
  FOR i IN 1..49 LOOP
    PERFORM pdb_cypher('MATCH (a:MemLeak {id: ' || i || '}), (b:MemLeak {id: ' || (i + 1) || '}) CREATE (a)-[:NEXT]->(b)');
  END LOOP;
  -- Run BFS repeatedly
  FOR i IN 1..50 LOOP
    PERFORM pdb_cypher('MATCH (a:MemLeak {id: 1})-[*1..5]->(b) RETURN count(b)');
  END LOOP;
END $$;

-- 4. Aggregation queries (result set memory)
DO $$
BEGIN
  FOR i IN 1..100 LOOP
    PERFORM pdb_cypher('MATCH (n:MemLeak) RETURN count(n), min(n.id), max(n.id)');
  END LOOP;
END $$;

-- 5. Plan cache churn (plan allocation/eviction)
DO $$
BEGIN
  FOR i IN 1..200 LOOP
    -- Unique query shapes to force cache eviction
    PERFORM pdb_cypher('MATCH (n:MemLeak) WHERE n.id = ' || (i % 50 + 1) || ' RETURN n.id');
  END LOOP;
END $$;

-- 6. Cleanup (tests SPI memory on DROP)
SELECT pdb_cypher('MATCH (n:MemLeak) DETACH DELETE n');

-- Summary
SELECT 'memleak_test.sql completed successfully' AS status;
