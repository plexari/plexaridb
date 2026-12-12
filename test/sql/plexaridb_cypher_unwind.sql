-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB Cypher UNWIND Tests
-- Tests UNWIND clause for iterating lists into rows
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create test graph
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30, "hobbies": ["reading", "hiking", "coding"]}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25, "hobbies": ["gaming", "cooking"]}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35}'::jsonb);
SELECT pdb_create_node(100, 'Sentinel', '{"name": "S"}'::jsonb);

SELECT pdb_create_edge(1, 2, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'KNOWS', '{}'::jsonb);
SELECT pdb_create_edge(1, 3, 'KNOWS', '{}'::jsonb);

-- ==============================================================================
-- Test: UNWIND literal list
-- ==============================================================================
SELECT 'Test: UNWIND literal list' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [1, 2, 3] AS x RETURN x'
);

-- ==============================================================================
-- Test: UNWIND with expression
-- ==============================================================================
SELECT 'Test: UNWIND with multiplication' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [10, 20, 30] AS x RETURN x * 2 AS doubled'
);

-- ==============================================================================
-- Test: UNWIND string list
-- ==============================================================================
SELECT 'Test: UNWIND strings' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [''alpha'', ''beta'', ''gamma''] AS s RETURN s'
);

-- ==============================================================================
-- Test: UNWIND with WITH filter (WHERE goes on WITH, not UNWIND)
-- ==============================================================================
SELECT 'Test: UNWIND with WITH filter' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [1, 2, 3, 4, 5] AS x WITH x WHERE x > 3 RETURN x'
);

-- ==============================================================================
-- Test: UNWIND empty list
-- ==============================================================================
SELECT 'Test: UNWIND empty list' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [] AS x RETURN x'
);

-- ==============================================================================
-- Test: UNWIND with aggregation
-- ==============================================================================
SELECT 'Test: UNWIND with sum' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [1, 2, 3, 4, 5] AS x RETURN sum(x) AS total'
);

-- ==============================================================================
-- Test: UNWIND with count
-- ==============================================================================
SELECT 'Test: UNWIND with count' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [10, 20, 30, 40] AS x RETURN count(x) AS cnt'
);

-- ==============================================================================
-- Test: UNWIND with DISTINCT
-- ==============================================================================
SELECT 'Test: UNWIND with DISTINCT' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [1, 2, 2, 3, 3, 3] AS x RETURN DISTINCT x ORDER BY x'
);

-- ==============================================================================
-- Test: UNWIND after MATCH
-- ==============================================================================
SELECT 'Test: UNWIND after MATCH' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (n:Person) WHERE n.name = ''Alice'' UNWIND n.hobbies AS h RETURN n.name AS name, h AS hobby ORDER BY h'
);

-- ==============================================================================
-- Test: UNWIND with ORDER BY
-- ==============================================================================
SELECT 'Test: UNWIND with ORDER BY DESC' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [3, 1, 4, 1, 5] AS x RETURN x ORDER BY x DESC'
);

-- ==============================================================================
-- Test: UNWIND with LIMIT
-- ==============================================================================
SELECT 'Test: UNWIND with LIMIT' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [1, 2, 3, 4, 5] AS x RETURN x LIMIT 3'
);

-- ==============================================================================
-- Test: UNWIND nested in WITH
-- ==============================================================================
SELECT 'Test: UNWIND with WITH' as test_description;
SELECT * FROM pdb_cypher(
    'UNWIND [1, 2, 3] AS x WITH x * 10 AS scaled RETURN scaled ORDER BY scaled'
);

-- ==============================================================================
-- Test: UNWIND a list bound by a prior WITH (plan_references_var_above
-- recurses into UNWIND's list_expr; otherwise dead-variable pruning drops
-- the WITH item and the list is null at runtime).
-- ==============================================================================
SELECT 'Test: WITH list AS xs UNWIND xs' as test_description;
SELECT * FROM pdb_cypher(
    'WITH [10, 20, 30] AS xs UNWIND xs AS x RETURN x'
);
SELECT * FROM pdb_cypher(
    'WITH [10, 20, 30] AS lst UNWIND lst AS y RETURN y'
);

-- ==============================================================================
-- Test: WITH ... ORDER BY alias / WITH ... WHERE alias.  The analyzer adds
-- the WITH's aliases to scope before it analyzes the sort items, so
-- `ORDER BY age` after `WITH n.age AS age` is accepted.
-- ==============================================================================
SELECT 'Test: WITH ORDER BY alias' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) WITH s.name AS who, 1 AS pos ORDER BY pos DESC RETURN who, pos'
);
SELECT 'Test: WITH WHERE alias' as test_description;
SELECT * FROM pdb_cypher(
    'MATCH (s:Sentinel) WITH s.name AS who, 5 AS k WHERE k > 0 RETURN who, k'
);

-- ==============================================================================
-- Test: WITH a, b AS n1, c AS n2 CREATE (n1)-[:T]->(n2) — mutation cases
-- in plan_references_var_above.  The dead-variable pass must see the
-- final CREATE clause's reference to n1/n2; were the WITH Project dropped
-- as an identity, CREATE would read stale slots and draw parallel edges
-- between the first row's values rather than a chain.
-- ==============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'CHAIN_T';
DELETE FROM pdb_nodes WHERE node_type = 'Chain' OR 'Chain' = ANY(node_labels);
SELECT 'Test: WITH→UNWIND→WITH→CREATE chain builds chain not parallel edges' as test_description;
SELECT pdb_cypher($q$
  CREATE (a:Chain {var: 'start'}), (b:Chain {var: 'end'})
  WITH *
  UNWIND range(1, 5) AS i
  CREATE (n:Chain {var: i})
  WITH a, b, [a] + collect(n) + [b] AS nodeList
  UNWIND range(0, size(nodeList) - 2, 1) AS i
  WITH nodeList[i] AS n1, nodeList[i+1] AS n2
  CREATE (n1)-[:CHAIN_T]->(n2)
$q$);
-- 6 distinct (from,to) edges form a chain, not 6 parallel edges.
SELECT count(DISTINCT (from_node, to_node)) AS distinct_pairs,
       count(*) AS total_edges
  FROM pdb_edges WHERE edge_type = 'CHAIN_T';

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT 'plexaridb_cypher_unwind tests completed' as status;
