-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: pdb_memory_cleanup — session cache reset
-- The function releases the session's caches so a long-running session can
-- bound its memory; this test checks that queries and writes work around it.

-- Setup: create test graph data via Cypher
SELECT pdb_cypher('CREATE (a:Person {name: "Alice"})-[:KNOWS]->(b:Person {name: "Bob"})-[:KNOWS]->(c:Person {name: "Charlie"})-[:KNOWS]->(a)');

-- ============================================================================
-- Section 1: pdb_memory_cleanup works when caches are empty (first call)
-- ============================================================================
SELECT pdb_memory_cleanup();

-- ============================================================================
-- Section 2: Cypher queries populate plan cache, cleanup resets it
-- ============================================================================
SELECT pdb_cypher('MATCH (n:Person) RETURN n.name ORDER BY n.name');
SELECT pdb_cypher('MATCH (n)-[:KNOWS]->(m) RETURN n.name, m.name ORDER BY n.name');
SELECT pdb_cypher('MATCH (a)-[:KNOWS]->(b)-[:KNOWS]->(c) RETURN a.name, c.name ORDER BY a.name, c.name');

-- Cleanup releases plan cache
SELECT pdb_memory_cleanup();

-- Queries still work after cleanup (the cache is re-created on first use)
SELECT pdb_cypher('MATCH (n:Person) RETURN n.name ORDER BY n.name');

-- ============================================================================
-- Section 3: Fifty distinct queries in one session run to completion (the
-- plan cache evicts the least recently used plan when full; memory itself is
-- not measured here)
-- ============================================================================
DO $$
DECLARE
    i int;
BEGIN
    FOR i IN 1..50 LOOP
        PERFORM pdb_cypher('MATCH (n) WHERE n.name = "test_' || i || '" RETURN count(n)');
    END LOOP;
END $$;

SELECT 'repeated_queries_ok' AS result;

-- ============================================================================
-- Section 4: Cleanup is idempotent (safe to call multiple times)
-- ============================================================================
SELECT pdb_memory_cleanup();
SELECT pdb_memory_cleanup();
SELECT pdb_memory_cleanup();
SELECT 'idempotent_cleanup_ok' AS result;

-- ============================================================================
-- Section 5: Graph operations work after cleanup
-- ============================================================================
SELECT pdb_memory_cleanup();

SELECT pdb_cypher('MATCH (n:Person) RETURN count(n)');
SELECT pdb_cypher('MATCH (n)-[r:KNOWS]->(m) RETURN count(r)');

-- ============================================================================
-- Section 6: Write operations after cleanup
-- ============================================================================
SELECT pdb_memory_cleanup();

SELECT pdb_cypher('CREATE (n:Temp {name: "cleanup_test"}) RETURN n.name');
SELECT pdb_cypher('MATCH (n:Temp) DETACH DELETE n RETURN count(n)');

-- Final cleanup
SELECT pdb_memory_cleanup();
SELECT 'all_memory_tests_passed' AS result;

-- Teardown
DELETE FROM pdb_edges;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
