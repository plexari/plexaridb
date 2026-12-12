-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_in_subquery.sql
-- Verifies: IN operator works correctly inside EXISTS/COUNT subqueries
-- and CALL {} subqueries with proper variable scoping
--
-- An EXISTS or COUNT subquery must apply an IN in its WHERE clause: a
-- WHERE clause left out would let the subquery match every row.

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Create test data
SELECT pdb_create_node(98001, 'InSub', '{"val": 1, "name": "Alice"}'::jsonb);
SELECT pdb_create_node(98002, 'InSub', '{"val": 2, "name": "Bob"}'::jsonb);
SELECT pdb_create_node(98003, 'InSub', '{"val": 3, "name": "Charlie"}'::jsonb);
SELECT pdb_create_node(98004, 'InSub', '{"val": 4, "name": "Diana"}'::jsonb);

SELECT pdb_create_edge(98001, 98002, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(98002, 98003, 'KNOWS', '{}'::jsonb);

-- ============================================================
-- 1. EXISTS with IN: should only match nodes with val in list
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (m:InSub)
    WHERE m.val IN [1, 2] AND m.val = n.val
  }
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 2. EXISTS with impossible IN list: should return nothing
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (m:InSub)
    WHERE m.val IN [999]
  }
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 3. EXISTS with empty IN list: should return nothing
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (m:InSub)
    WHERE m.val IN []
  }
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 4. NOT EXISTS with IN: inverse filter
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE NOT EXISTS {
    MATCH (m:InSub)
    WHERE m.val IN [1, 2] AND m.val = n.val
  }
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 5. EXISTS with IN on string property
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (m:InSub)
    WHERE m.name IN ["Alice", "Charlie"] AND m.name = n.name
  }
  RETURN n.name AS name ORDER BY name
');

-- ============================================================
-- 6. COUNT with IN: count matching nodes
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE COUNT {
    MATCH (m:InSub)
    WHERE m.val IN [1, 2, 3]
  } = 3
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 7. COUNT with IN and correlation
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE COUNT {
    MATCH (m:InSub)
    WHERE m.val IN [1, 2] AND m.val = n.val
  } > 0
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 8. IN with CALL {} subquery using outer variable
-- ============================================================
SELECT pdb_cypher('
  WITH [1, 3] AS allowed
  CALL {
    WITH allowed
    MATCH (n:InSub)
    WHERE n.val IN allowed
    RETURN n.val AS v
  }
  RETURN v ORDER BY v
');

-- ============================================================
-- 9. IN inside CALL {} with literal list
-- ============================================================
SELECT pdb_cypher('
  CALL {
    MATCH (n:InSub)
    WHERE n.val IN [2, 4]
    RETURN n.val AS v
  }
  RETURN v ORDER BY v
');

-- ============================================================
-- 10. IN combined with other predicates inside EXISTS
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (m:InSub)
    WHERE m.val IN [1, 2, 3] AND m.val > 1 AND m.val = n.val
  }
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 11. IN with variable-held list (not literal)
-- ============================================================
SELECT pdb_cypher('WITH [1,2,3] AS mylist RETURN 2 IN mylist AS r');

-- ============================================================
-- 12. NOT IN (via NOT expression)
-- ============================================================
SELECT pdb_cypher('RETURN NOT 1 IN [1,2,3] AS r');

-- ============================================================
-- 13. IN with null elements (ternary logic)
-- ============================================================
SELECT pdb_cypher('RETURN 1 IN [2, null] AS r');

-- ============================================================
-- 14. EXISTS with IN on edge pattern
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (n)-[:KNOWS]->(m:InSub)
    WHERE m.val IN [2, 3]
  }
  RETURN n.val AS v ORDER BY v
');

-- ============================================================
-- 15. IN with mixed types in EXISTS WHERE
-- ============================================================
SELECT pdb_cypher('
  MATCH (n:InSub)
  WHERE EXISTS {
    MATCH (m:InSub)
    WHERE m.val IN [1, 4] AND m.name IN ["Alice", "Diana"] AND m.val = n.val
  }
  RETURN n.name AS name ORDER BY name
');

-- Cleanup
