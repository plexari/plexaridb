-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- SQL/PGQ Compatibility Layer Tests
-- Tests SQL:2023 Property Graph Queries (PGQ) syntax translation and execution
-- ============================================================================

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
DELETE FROM pdb_property_graphs WHERE graph_name != 'default';
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;

-- ============================================================================
-- Test 1: Property Graph DDL
-- ============================================================================

-- Create a property graph definition
SELECT pdb_create_property_graph(
  'social',
  ARRAY['Person', 'Company'],
  ARRAY['KNOWS', 'WORKS_AT'],
  'Social network graph'
);

-- Create another property graph
SELECT pdb_create_property_graph(
  'knowledge',
  ARRAY['Concept', 'Entity'],
  ARRAY['RELATED_TO', 'IS_A']
);

-- List all property graphs
SELECT graph_name, description, vertex_labels, edge_labels
FROM pdb_list_property_graphs();

-- Update existing property graph (upsert)
SELECT pdb_create_property_graph(
  'social',
  ARRAY['Person', 'Company', 'Location'],
  ARRAY['KNOWS', 'WORKS_AT', 'LIVES_IN'],
  'Updated social network'
);

-- Verify update
SELECT graph_name, vertex_labels, edge_labels
FROM pdb_list_property_graphs()
WHERE graph_name = 'social';

-- Drop a property graph
SELECT pdb_drop_property_graph('knowledge');

-- Verify drop
SELECT graph_name FROM pdb_list_property_graphs() ORDER BY graph_name;

-- Cannot drop default graph
SELECT pdb_drop_property_graph('default');
SELECT graph_name FROM pdb_list_property_graphs() WHERE graph_name = 'default';

-- ============================================================================
-- Test 2: PGQ-to-Cypher Translation
-- ============================================================================

-- Basic node-edge-node pattern
SELECT pdb_pgq_to_cypher(
  '(p IS Person)-[k IS KNOWS]->(f IS Person)',
  'p.name AS person, f.name AS friend'
);

-- Pattern with inline WHERE
SELECT pdb_pgq_to_cypher(
  '(p IS Person WHERE p.name = ''Alice'')-[k IS KNOWS]->(f IS Person)',
  'f.name AS friend'
);

-- Anonymous node and edge patterns
SELECT pdb_pgq_to_cypher(
  '(IS Person)-[IS KNOWS]->(f IS Person)',
  'f.name'
);

-- Left-directed edge
SELECT pdb_pgq_to_cypher(
  '(a IS Person)<-[f IS FOLLOWS]-(b IS Person)',
  'a.name, b.name'
);

-- Undirected edge
SELECT pdb_pgq_to_cypher(
  '(a IS Person)-[r IS KNOWS]-(b IS Person)',
  'a.name, b.name'
);

-- Cypher-style colon syntax (pass-through)
SELECT pdb_pgq_to_cypher(
  '(p:Person)-[k:KNOWS]->(f:Person)',
  'p.name, f.name'
);

-- Multi-hop pattern
SELECT pdb_pgq_to_cypher(
  '(a IS Person)-[r1 IS KNOWS]->(b IS Person)-[r2 IS KNOWS]->(c IS Person)',
  'a.name AS start, c.name AS end_node'
);

-- Default columns (*)
SELECT pdb_pgq_to_cypher(
  '(p IS Person)-[k IS KNOWS]->(f IS Person)'
);

-- Multiple WHERE conditions from different nodes
SELECT pdb_pgq_to_cypher(
  '(p IS Person WHERE p.age > 20)-[k IS KNOWS]->(f IS Person WHERE f.city = ''NYC'')',
  'p.name, f.name'
);

-- ============================================================================
-- Test 3: GRAPH_TABLE Execution
-- ============================================================================

-- Set up test data
SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30, "city": "NYC"}');
SELECT pdb_create_node(2, 'Person', '{"name": "Bob", "age": 25, "city": "SF"}');
SELECT pdb_create_node(3, 'Person', '{"name": "Charlie", "age": 35, "city": "NYC"}');
SELECT pdb_create_node(4, 'Company', '{"name": "Acme Corp"}');
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}');
SELECT pdb_create_edge(2, 3, 'KNOWS', '{"since": 2021}');
SELECT pdb_create_edge(1, 3, 'KNOWS', '{"since": 2019}');
SELECT pdb_create_edge(1, 4, 'WORKS_AT', '{"role": "Engineer"}');
SELECT pdb_create_edge(2, 4, 'WORKS_AT', '{"role": "Manager"}');

-- Basic query using default graph
SELECT * FROM pdb_graph_table(
  NULL,
  '(p IS Person)-[k IS KNOWS]->(f IS Person)',
  'p.name AS person, f.name AS friend'
) ORDER BY 1;

-- Query with 'default' graph name
SELECT * FROM pdb_graph_table(
  'default',
  '(p IS Person)-[k IS KNOWS]->(f IS Person)',
  'p.name AS person, f.name AS friend'
) ORDER BY 1;

-- Query with named property graph
SELECT * FROM pdb_graph_table(
  'social',
  '(p IS Person)-[k IS KNOWS]->(f IS Person)',
  'p.name AS person, f.name AS friend'
) ORDER BY 1;

-- Query with inline WHERE filter
SELECT * FROM pdb_graph_table(
  NULL,
  '(p IS Person WHERE p.name = ''Alice'')-[k IS KNOWS]->(f IS Person)',
  'f.name AS friend'
) ORDER BY 1;

-- Multi-hop traversal
SELECT * FROM pdb_graph_table(
  NULL,
  '(a IS Person WHERE a.name = ''Alice'')-[r1 IS KNOWS]->(b IS Person)-[r2 IS KNOWS]->(c IS Person)',
  'b.name AS intermediate, c.name AS friend_of_friend'
) ORDER BY 1;

-- Mixed node types (Person -> Company)
SELECT * FROM pdb_graph_table(
  NULL,
  '(p IS Person)-[w IS WORKS_AT]->(c IS Company)',
  'p.name AS employee, c.name AS company'
) ORDER BY 1;

-- Cypher-style colon syntax also works in graph_table
SELECT * FROM pdb_graph_table(
  NULL,
  '(p:Person)-[k:KNOWS]->(f:Person)',
  'p.name AS person, f.name AS friend'
) ORDER BY 1;

-- ============================================================================
-- Test 4: Error Handling
-- ============================================================================

-- Non-existent property graph should error
DO $$
BEGIN
  PERFORM * FROM pdb_graph_table(
    'nonexistent',
    '(p IS Person)',
    'p.name'
  );
  RAISE NOTICE 'ERROR: should have failed';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: caught expected error for nonexistent graph';
END $$;

-- ============================================================================
-- Test 5: Comparison - Same Query in PGQ vs Cypher
-- ============================================================================

-- PGQ style
SELECT * FROM pdb_graph_table(
  NULL,
  '(p IS Person WHERE p.city = ''NYC'')-[k IS KNOWS]->(f IS Person)',
  'p.name AS person, f.name AS friend'
) ORDER BY 1;

-- Equivalent Cypher
SELECT * FROM pdb_cypher('
  MATCH (p:Person)-[k:KNOWS]->(f:Person)
  WHERE p.city = ''NYC''
  RETURN p.name AS person, f.name AS friend
  ORDER BY person
');

-- ============================================================================
-- Test 6: Quantified path patterns (SQL/PGQ {m,n} -> Cypher *m..n)
-- ============================================================================

-- {m,n} -> *m..n
SELECT pdb_pgq_to_cypher(
  '(a IS Person)-[r IS KNOWS]->{1,3}(b IS Person)',
  'a.name, b.name'
);

-- {n} -> *n  (exact length)
SELECT pdb_pgq_to_cypher(
  '(a IS Person)-[r IS KNOWS]->{2}(b IS Person)',
  'a.name, b.name'
);

-- {m,} -> *m..  (open upper bound)
SELECT pdb_pgq_to_cypher(
  '(a IS Person)-[r IS KNOWS]->{2,}(b IS Person)',
  'a.name, b.name'
);

-- Variable-length traversal executes: Alice reaches Bob (1 hop) and
-- Charlie (1 hop direct, plus 2 hops Alice->Bob->Charlie).
SELECT * FROM pdb_graph_table(
  NULL,
  '(a IS Person WHERE a.name = ''Alice'')-[r IS KNOWS]->{1,2}(b IS Person)',
  'b.name AS reachable'
) ORDER BY 1;

-- ============================================================================
-- Test 7: Named-graph label scoping (a label outside the graph is rejected)
-- ============================================================================

-- 'social' contains Person/Company/Location, KNOWS/WORKS_AT/LIVES_IN.
-- A vertex label the graph does not declare must be rejected, not silently
-- widened to the whole store.
DO $$
BEGIN
  PERFORM * FROM pdb_graph_table(
    'social',
    '(x IS Spaceship)-[k IS KNOWS]->(y IS Person)',
    'x.name'
  );
  RAISE NOTICE 'ERROR: should have rejected out-of-graph label';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected vertex label not in property graph';
END $$;

-- An edge type the graph does not declare must also be rejected.
DO $$
BEGIN
  PERFORM * FROM pdb_graph_table(
    'social',
    '(p IS Person)-[r IS MARRIED_TO]->(q IS Person)',
    'p.name'
  );
  RAISE NOTICE 'ERROR: should have rejected out-of-graph edge type';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected edge type not in property graph';
END $$;

-- A label that IS in the graph still works.
SELECT * FROM pdb_graph_table(
  'social',
  '(p IS Person)-[w IS WORKS_AT]->(c IS Company)',
  'p.name AS employee, c.name AS company'
) ORDER BY 1;

-- ============================================================================
-- Test 8: Unsupported syntax fails loudly instead of mistranslating
-- ============================================================================

-- Label alternation is not supported: must error, not silently keep 'Person'.
DO $$
BEGIN
  PERFORM pdb_pgq_to_cypher('(p IS Person|Company)', 'p.name');
  RAISE NOTICE 'ERROR: should have rejected label alternation';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected unsupported label expression';
END $$;

-- Stray unexpected characters must error rather than being skipped.
DO $$
BEGIN
  PERFORM pdb_pgq_to_cypher('(p IS Person) @@@ (q IS Person)', 'p.name');
  RAISE NOTICE 'ERROR: should have rejected unexpected characters';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected unexpected pattern character';
END $$;

-- ============================================================================
-- Test 9: CREATE PROPERTY GRAPH DDL (PG19 SQL/PGQ syntax) -> Mapped Graph
-- ============================================================================
-- Clear nodes created by earlier tests in this file and advance the node-id
-- sequence past any survivors: mapped-graph node sync allocates from
-- pdb_node_id_seq and must not collide with explicitly-numbered test nodes.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT setval('pdb_node_id_seq', GREATEST(1000, (SELECT COALESCE(MAX(node_id), 0) + 1 FROM pdb_nodes)), false);

-- Source tables: orders.user_id -> users (a foreign key on the source
-- vertex's table).
CREATE TABLE pgq9_users  (id BIGINT PRIMARY KEY, name TEXT);
CREATE TABLE pgq9_orders (id BIGINT PRIMARY KEY,
                          user_id BIGINT REFERENCES pgq9_users(id),
                          total NUMERIC);
INSERT INTO pgq9_users  VALUES (1, 'Alice'), (2, 'Bob');
INSERT INTO pgq9_orders VALUES (10, 1, 99.0), (11, 2, 5.0);

-- Accept the PG19-shaped DDL as text. KEY omitted on pgq9_users to exercise the
-- primary-key default.
SELECT pdb_create_property_graph_ddl($ddl$
  CREATE PROPERTY GRAPH pgq9_shop
    VERTEX TABLES (
      pgq9_users  LABEL Buyer  PROPERTIES (name),
      pgq9_orders KEY (id) LABEL Purchase PROPERTIES (total)
    )
    EDGE TABLES (
      pgq9_orders SOURCE KEY (id) REFERENCES pgq9_orders (id)
                  DESTINATION KEY (user_id) REFERENCES pgq9_users (id)
                  LABEL PLACED_BY
    )
$ddl$) AS created_graph;

-- Query the resulting graph with Cypher under the current_graph setting.
SET plexaridb.current_graph = 'pgq9_shop';
SELECT * FROM pdb_cypher(
  'MATCH (o:Purchase)-[:PLACED_BY]->(u:Buyer) RETURN u.name AS buyer, o.total AS amt'  -- label-absent: the property graph above names these labels
) ORDER BY 1;
RESET plexaridb.current_graph;

-- A standalone junction table is rejected (not silently mistranslated).
CREATE TABLE pgq9_follows (a_id BIGINT REFERENCES pgq9_users(id),
                           b_id BIGINT REFERENCES pgq9_users(id));
DO $$
BEGIN
  PERFORM pdb_create_property_graph_ddl($d$
    CREATE PROPERTY GRAPH pgq9_social
      VERTEX TABLES ( pgq9_users LABEL Buyer )
      EDGE TABLES (
        pgq9_follows SOURCE KEY (a_id) REFERENCES pgq9_users (id)
                     DESTINATION KEY (b_id) REFERENCES pgq9_users (id)
                     LABEL FOLLOWS
      )
  $d$);
  RAISE NOTICE 'ERROR: junction table should have been rejected';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected standalone junction edge table';
END $$;

-- Input that is not a CREATE PROPERTY GRAPH statement is rejected.
DO $$
BEGIN
  PERFORM pdb_create_property_graph_ddl('SELECT 1');
  RAISE NOTICE 'ERROR: non-DDL should have been rejected';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected non-DDL input';
END $$;

-- Cleanup for this test.
SELECT pdb_mapped_graph_drop('pgq9_shop');
DROP TABLE pgq9_follows, pgq9_orders, pgq9_users CASCADE;

-- ============================================================================
-- Test 10: pdb_graph_table resolves a Mapped Graph by name
-- ============================================================================
-- The GRAPH_TABLE operator and Mapped Graph share a name space: a graph
-- registered via the mapped-graph API (here through the DDL statement) is
-- queryable through pdb_graph_table('<name>', ...), scoped automatically.
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
SELECT setval('pdb_node_id_seq', GREATEST(1000, (SELECT COALESCE(MAX(node_id), 0) + 1 FROM pdb_nodes)), false);

CREATE TABLE pgq10_users  (id BIGINT PRIMARY KEY, name TEXT);
CREATE TABLE pgq10_orders (id BIGINT PRIMARY KEY,
                           user_id BIGINT REFERENCES pgq10_users(id), total NUMERIC);
INSERT INTO pgq10_users  VALUES (1, 'Alice'), (2, 'Bob');
INSERT INTO pgq10_orders VALUES (10, 1, 99.0), (11, 2, 5.0);

SELECT pdb_create_property_graph_ddl($ddl$
  CREATE PROPERTY GRAPH pgq10_shop
    VERTEX TABLES ( pgq10_users  LABEL Buyer    PROPERTIES (name),
                    pgq10_orders LABEL Purchase PROPERTIES (total) )
    EDGE TABLES ( pgq10_orders SOURCE KEY (id) REFERENCES pgq10_orders (id)
                               DESTINATION KEY (user_id) REFERENCES pgq10_users (id)
                               LABEL PLACED_BY )
$ddl$);

-- Query the mapped graph through the GRAPH_TABLE-style operator, by name.
SELECT * FROM pdb_graph_table(
  'pgq10_shop',
  '(o IS Purchase)-[:PLACED_BY]->(u IS Buyer)',
  'u.name AS buyer, o.total AS amt'
) ORDER BY 1;

-- The query scope is transient: current_graph is unchanged afterward.
SHOW plexaridb.current_graph;

-- An unknown graph name is rejected (checked against both registries).
DO $$
BEGIN
  PERFORM * FROM pdb_graph_table('pgq10_nope', '(n IS Buyer)', 'n.name');
  RAISE NOTICE 'ERROR: unknown graph should have been rejected';
EXCEPTION
  WHEN OTHERS THEN
    RAISE NOTICE 'OK: rejected unknown graph name';
END $$;

SELECT pdb_mapped_graph_drop('pgq10_shop');
DROP TABLE pgq10_orders, pgq10_users CASCADE;

-- ============================================================================
-- Cleanup
-- ============================================================================

DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
DELETE FROM pdb_property_graphs WHERE graph_name != 'default';
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
