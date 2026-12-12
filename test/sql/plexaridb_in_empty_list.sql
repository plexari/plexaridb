-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- plexaridb_in_empty_list.sql
-- Verifies: IN operator with empty lists, null elements, mixed types
-- IN follows Cypher's three-valued null logic.

-- Setup
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- Test 1: 1 IN [] => false
SELECT * FROM pdb_cypher('RETURN 1 IN [] AS r', NULL);

-- Test 2: "a" IN [] => false
SELECT * FROM pdb_cypher('RETURN "a" IN [] AS r', NULL);

-- Test 3: 1 IN [1,2,3] => true
SELECT * FROM pdb_cypher('RETURN 1 IN [1,2,3] AS r', NULL);

-- Test 4: 1 IN [2,3,4] => false
SELECT * FROM pdb_cypher('RETURN 1 IN [2,3,4] AS r', NULL);

-- Test 5: 1 IN [null] => null (ternary)
SELECT * FROM pdb_cypher('RETURN 1 IN [null] AS r', NULL);

-- Test 6: 1 IN [1, null] => true (found match)
SELECT * FROM pdb_cypher('RETURN 1 IN [1, null] AS r', NULL);

-- Test 7: 1 IN [2, null] => null (no match, null comparison)
SELECT * FROM pdb_cypher('RETURN 1 IN [2, null] AS r', NULL);

-- Test 8: null IN [] => false (empty list)
SELECT * FROM pdb_cypher('RETURN null IN [] AS r', NULL);

-- Test 9: null IN [1, 2] => null
SELECT * FROM pdb_cypher('RETURN null IN [1, 2] AS r', NULL);

-- Test 10: null IN [1, null, 3] => null
SELECT * FROM pdb_cypher('RETURN null IN [1, null, 3] AS r', NULL);

-- Test 11: reverse on heterogeneous list
SELECT * FROM pdb_cypher('RETURN reverse(["a", 1, true]) AS r', NULL);

-- Test 12: mixed-type concatenation
SELECT * FROM pdb_cypher('RETURN ["a"] + [1] AS r', NULL);

-- Test 13: [] + [] => []
SELECT * FROM pdb_cypher('RETURN [] + [] AS r', NULL);

-- Test 14: size([]) => 0
SELECT * FROM pdb_cypher('RETURN size([]) AS r', NULL);

-- Test 15: head([]) => null
SELECT * FROM pdb_cypher('RETURN head([]) AS r', NULL);

-- Test 16: last([]) => null
SELECT * FROM pdb_cypher('RETURN last([]) AS r', NULL);

-- Test 17: tail([]) => []
SELECT * FROM pdb_cypher('RETURN tail([]) AS r', NULL);

-- Test 18: reverse([]) => []
SELECT * FROM pdb_cypher('RETURN reverse([]) AS r', NULL);

-- Test 19: list comprehension on empty => []
SELECT * FROM pdb_cypher('RETURN [x IN [] | x * 2] AS r', NULL);

-- Test 20: filter to empty => []
SELECT * FROM pdb_cypher('RETURN [x IN [1,2,3] WHERE x > 5] AS r', NULL);

-- Test 21: IN with MATCH context
SELECT pdb_create_node(1, 'T305', '{"val": 1}'::jsonb);
SELECT pdb_create_node(2, 'T305', '{"val": 2}'::jsonb);
SELECT pdb_create_node(3, 'T305', '{"val": 3}'::jsonb);

SELECT * FROM pdb_cypher('
    MATCH (n:T305)
    WHERE n.val IN [1, 3]
    RETURN n.val AS v
    ORDER BY n.val
', NULL);

-- Test 22: IN with empty list in WHERE (filters out all)
SELECT * FROM pdb_cypher('
    MATCH (n:T305)
    WHERE n.val IN []
    RETURN n.val AS v
', NULL);

-- Cleanup
