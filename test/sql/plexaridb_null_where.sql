-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Null handling in WHERE clauses (Cypher's three-valued logic), and a
-- WHERE on an alias a WITH introduced.

-- Setup.  Clear node ids 1-3 and every Person node first, so the MATCH
-- statements below see only the three nodes created here.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
DELETE FROM pdb_edges WHERE from_node IN (1, 2, 3) OR to_node IN (1, 2, 3);
DELETE FROM pdb_edge_scope WHERE edge_id IN (
    SELECT edge_id FROM pdb_edges WHERE edge_type IN ('KNOWS', 'LIKES'));
DELETE FROM pdb_edges WHERE edge_type IN ('KNOWS', 'LIKES') AND
    (from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[])
     OR to_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[]));
DELETE FROM pdb_node_graphs WHERE node_id IN (
    SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[]);
DELETE FROM pdb_nodes WHERE node_labels @> ARRAY['Person']::text[] OR node_id IN (1, 2, 3);
RESET client_min_messages;

SELECT pdb_create_node(1, 'Person', '{"name": "Alice", "age": 30}'::jsonb);
SELECT pdb_create_node(2, 'Person', '{"name": "Bob"}'::jsonb);
SELECT pdb_create_node(3, 'Person', '{"name": "Carol", "age": null}'::jsonb);
SELECT pdb_create_edge(1, 2, 'KNOWS', '{"since": 2020}'::jsonb);
SELECT pdb_create_edge(2, 3, 'LIKES', '{"weight": 0.5}'::jsonb);

-- 1. null = null returns null (Cypher's three-valued logic)
SELECT * FROM pdb_cypher('RETURN null = null AS r');

-- 2. null <> null returns null
SELECT * FROM pdb_cypher('RETURN null <> null AS r');

-- 3. null <> 1 returns null
SELECT * FROM pdb_cypher('RETURN null <> 1 AS r');

-- 4. WHERE n.age IS NULL
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.age IS NULL RETURN n.name ORDER BY n.name');

-- 5. WHERE n.age IS NOT NULL
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.age IS NOT NULL RETURN n.name ORDER BY n.name');

-- 6. WHERE n.name = null (should return nothing)
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.name = null RETURN n.name ORDER BY n.name');

-- 7. WHERE n.missing > 1 (missing property = null, comparison returns null)
SELECT * FROM pdb_cypher('MATCH (n:Person) WHERE n.missing > 1 RETURN n.name ORDER BY n.name');

-- 8. Null AND/OR logic
SELECT * FROM pdb_cypher('RETURN (null AND true) AS r1, (null AND false) AS r2, (null OR true) AS r3, (null OR false) AS r4');

-- 9. NOT null
SELECT * FROM pdb_cypher('RETURN NOT null AS r');

-- 10. WHERE on a WITH alias filters the rows
SELECT * FROM pdb_cypher('MATCH (n:Person) WITH n.age AS age, n.name AS name WHERE age IS NOT NULL RETURN name, age ORDER BY name');

-- 11. WITH alias WHERE numeric comparison
SELECT * FROM pdb_cypher('MATCH (n:Person) WITH n.age AS age, n.name AS name WHERE age > 20 RETURN name, age ORDER BY name');

-- 12. WITH alias WHERE IS NULL
SELECT * FROM pdb_cypher('MATCH (n:Person) WITH n.age AS age, n.name AS name WHERE age IS NULL RETURN name ORDER BY name');

-- 13. coalesce with null
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name, coalesce(n.age, -1) AS age ORDER BY n.name');

-- 14. CASE WHEN with null
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name, CASE WHEN n.age IS NULL THEN "unknown" ELSE toString(n.age) END AS age_str ORDER BY n.name');

-- 15. null arithmetic propagation
SELECT * FROM pdb_cypher('RETURN 1 + null AS r');

-- Cleanup
