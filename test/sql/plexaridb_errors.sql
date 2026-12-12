-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- ==============================================================================
-- Error handling
-- ==============================================================================
-- What the graph functions and Cypher do with invalid input, out-of-range
-- arguments and missing data: some calls raise an error, others return
-- an empty or null answer, and the expected output records which.  The
-- last sections check NULL arguments and the scope settings.
-- ==============================================================================

-- Start from an empty graph: delete the rows and the graph membership
-- rows, restart the sequences, free the in-memory caches, and build the
-- graph store, so the algorithms below read a base built after the
-- deletes rather than one that still holds the deleted rows.
SET client_min_messages = warning;
DELETE FROM pdb_edge_scope;
DELETE FROM pdb_edges;
DELETE FROM pdb_node_graphs;
DELETE FROM pdb_nodes;
ALTER SEQUENCE IF EXISTS pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE IF EXISTS pdb_edge_id_seq RESTART WITH 1;
SELECT pdb_memory_cleanup();
SELECT public.test_store_build();
RESET client_min_messages;

-- ==============================================================================
-- Invalid Node ID Tests
-- ==============================================================================

-- Test 1: Query non-existent node via pdb_neighbors
SELECT 'Query non-existent node neighbors' as test_description;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(99999, 'out') ORDER BY node_id) as nonexistent_neighbors;

-- Test 2: BFS from non-existent node
SELECT 'BFS from non-existent node' as test_description;
SELECT pdb_bfs_traversal(99998, 5) as nonexistent_bfs;

-- Test 3: DFS from non-existent node
SELECT 'DFS from non-existent node' as test_description;
SELECT pdb_dfs_traversal(99997, 5) as nonexistent_dfs;

-- Test 4: Shortest path with non-existent nodes
SELECT 'Shortest path with non-existent source' as test_description;
SELECT pdb_find_shortest_path(99996, 1) as path_bad_source;

SELECT 'Shortest path with non-existent target' as test_description;
SELECT pdb_create_node(1, 'test', '{}'::jsonb);
SELECT pdb_find_shortest_path(1, 99995) as path_bad_target;

-- ==============================================================================
-- Invalid Parameter Tests
-- ==============================================================================

-- Test 5: PageRank with invalid damping factor (negative)
SELECT 'PageRank with negative damping factor' as test_description;
SELECT * FROM pdb_pagerank(-0.5, 10, 100);

-- Test 6: PageRank with damping factor > 1
SELECT 'PageRank with damping factor > 1' as test_description;
SELECT * FROM pdb_pagerank(1.5, 10, 100);

-- Test 7: PageRank with negative iterations
SELECT 'PageRank with negative iterations' as test_description;
SELECT * FROM pdb_pagerank(0.85, -5, 100);

-- Test 8: PageRank with zero iterations
SELECT 'PageRank with zero iterations' as test_description;
SELECT * FROM pdb_pagerank(0.85, 0, 100);

-- Test 9: BFS with negative depth
SELECT 'BFS with negative depth' as test_description;
SELECT pdb_bfs_traversal(1, -1) as bfs_negative_depth;

-- Test 10: DFS with negative depth
SELECT 'DFS with negative depth' as test_description;
SELECT pdb_dfs_traversal(1, -1) as dfs_negative_depth;

-- ==============================================================================
-- Invalid Direction Parameter Tests
-- ==============================================================================

-- Test 11: Neighbors with an invalid direction raise an error.
SELECT 'Neighbors with invalid direction' as test_description;
SELECT * FROM pdb_neighbors(1, 'sideways');

-- Test 11b: Neighbors with NULL node_id
SELECT 'pdb_neighbors with NULL node_id' as test_description;
SELECT * FROM pdb_neighbors(NULL, 'out');

-- ==============================================================================
-- Algorithms on a one-node graph
-- ==============================================================================

-- Test 12: PageRank on minimal graph
SELECT 'PageRank on minimal graph' as test_description;
SELECT * FROM pdb_pagerank(0.85, 10, 100);

-- Test 14: Betweenness centrality with small top_k
SELECT 'Betweenness with top_k 0' as test_description;
SELECT * FROM pdb_betweenness_centrality(0);

-- Test 15: Triangle count on graph
SELECT 'Triangle count on minimal graph' as test_description;
SELECT pdb_triangle_count(true) as triangles;

-- ==============================================================================
-- Duplicate Creation Tests
-- ==============================================================================

-- Test 16: Create duplicate node (same ID)
SELECT 'Create duplicate node ID' as test_description;
DELETE FROM pdb_nodes WHERE node_id IN (100, 101);
SELECT pdb_create_node(100, 'first', '{"version": 1}'::jsonb);
SELECT pdb_create_node(100, 'second', '{"version": 2}'::jsonb);

-- Check which version persists
SELECT node_id, node_type, properties FROM pdb_nodes WHERE node_id = 100;

-- Test 17: Create duplicate edge (same source/target/label)
SELECT 'Create duplicate edge' as test_description;
SELECT pdb_create_node(101, 'node', '{}'::jsonb);
SELECT pdb_create_edge(100, 101, 'link', '{"version": 1}'::jsonb);
SELECT pdb_create_edge(100, 101, 'link', '{"version": 2}'::jsonb);

-- Check how duplicates are handled
SELECT COUNT(*) as duplicate_edge_count
FROM pdb_edges WHERE from_node = 100 AND to_node = 101 AND edge_type = 'link';

-- ==============================================================================
-- Invalid Edge Creation Tests
-- ==============================================================================

-- Test 18: an edge from a node that does not exist is refused.
SELECT 'Edge with non-existent source node' as test_description;
DELETE FROM pdb_nodes WHERE node_id = 88888;
SELECT pdb_create_edge(88888, 101, 'link', '{}'::jsonb);

-- Test 19: an edge to a node that does not exist is refused.
SELECT 'Edge with non-existent target node' as test_description;
DELETE FROM pdb_nodes WHERE node_id = 88889;
SELECT pdb_create_edge(100, 88889, 'link', '{}'::jsonb);
SELECT count(*) AS edges_to_missing_nodes FROM pdb_edges
WHERE from_node = 88888 OR to_node = 88889;

-- ==============================================================================
-- Type mismatch tests: an argument of the wrong type is refused
-- ==============================================================================

-- Test 25: a node id that is not a number
SELECT 'Invalid node id format' as test_description;
SELECT pdb_create_node('node-one', 'first', '{}'::jsonb);

-- Test 26: an edge endpoint that is not a number
SELECT 'Invalid edge endpoint format' as test_description;
SELECT pdb_create_edge(100, 'node-two', 'link', '{}'::jsonb);

-- Test 27: a vector that is not a well-formed array
SELECT 'Invalid vector format' as test_description;
SELECT pdb_cosine_similarity('{1,2', '{1,2}');

-- Test 28: a vector with a value that is not a number
SELECT 'Vector with non-numeric value' as test_description;
SELECT pdb_cosine_similarity('{1,abc}', '{1,2}');

-- ==============================================================================
-- Invalid JSONB tests
-- ==============================================================================

-- Test 29: a property value JSON has no spelling for (NaN) is refused
SELECT 'Invalid JSONB property value' as test_description;
SELECT pdb_create_node(102, 'first', '{"version": NaN}'::jsonb);
SELECT count(*) AS nan_nodes FROM pdb_nodes WHERE node_id = 102;

-- Test 30: properties that are not valid JSON are refused
SELECT 'Malformed JSONB' as test_description;
SELECT pdb_create_node(103, 'first', '{"version": 1'::jsonb);
SELECT count(*) AS malformed_nodes FROM pdb_nodes WHERE node_id = 103;

-- Test 30b: properties that are valid JSON but not an object are refused
-- by every writer, which all reach the same check: the SQL creators, the
-- bulk loaders, the upsert, and a plain INSERT, UPDATE and COPY.  Nothing
-- is written, and an object or an SQL NULL still goes in.
SELECT 'Non-object properties' as test_description;
SELECT pdb_create_node(104, 'ErrProps', '[1, 2]'::jsonb);
SELECT pdb_create_node(104, 'ErrProps', '"text"'::jsonb);
SELECT pdb_create_node(104, 'ErrProps', 'null'::jsonb);
SELECT pdb_create_node(104, 'ErrProps', '{"ok": true}'::jsonb);
SELECT pdb_create_node(105, 'ErrProps', '{}'::jsonb);
SELECT pdb_create_edge(104, 105, 'ERR_PROPS', '[1]'::jsonb);
SELECT pdb_create_edge(104, 105, 'ERR_PROPS', '7'::jsonb);
SELECT pdb_batch_create_nodes(ARRAY[106]::bigint[], ARRAY['ErrProps'], ARRAY['[1]'::jsonb]);
SELECT pdb_batch_create_edges(ARRAY[104]::bigint[], ARRAY[105]::bigint[], ARRAY['ERR_PROPS'], ARRAY['[1]'::jsonb]);
SELECT pdb_upsert_node(107, 'ErrProps', '[1]'::jsonb);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (108, 'ErrProps', ARRAY['ErrProps'], '[1]');
UPDATE pdb_nodes SET properties = '[1]' WHERE node_id = 104;
COPY pdb_nodes (node_id, node_type, node_labels, properties) FROM stdin;
109	ErrProps	{ErrProps}	[1]
\.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
VALUES (110, 'ErrProps', ARRAY['ErrProps'], NULL);
SELECT node_id, properties FROM pdb_nodes WHERE node_type = 'ErrProps' ORDER BY node_id;
SELECT count(*) AS err_props_edges FROM pdb_edges WHERE edge_type = 'ERR_PROPS';
-- The writers that stage a version directly, for a node in the store's
-- base and for a relationship, refuse the same values.
SELECT pdb_create_edge(104, 105, 'ERR_PROPS', '{}'::jsonb);
SELECT public.test_store_build() IS NOT NULL AS store_built;
SELECT pdb_node_props_write(105, '[1, 2]'::jsonb);
SELECT pdb_node_props_write(105, '"text"'::jsonb);
SELECT pdb_edge_props_write((SELECT edge_id FROM pdb_edges WHERE edge_type = 'ERR_PROPS'), '[1]'::jsonb, NULL);
SELECT pdb_edge_props_write((SELECT edge_id FROM pdb_edges WHERE edge_type = 'ERR_PROPS'), '7'::jsonb, 1.0);
SELECT pdb_node_props_write(105, '{"ok": 2}'::jsonb);
SELECT node_id, properties FROM pdb_nodes WHERE node_type = 'ErrProps' ORDER BY node_id;
SELECT properties FROM pdb_edges WHERE edge_type = 'ERR_PROPS';
DELETE FROM pdb_edges WHERE edge_type = 'ERR_PROPS';
DELETE FROM pdb_nodes WHERE node_type = 'ErrProps';

-- ==============================================================================
-- Resource Limit Tests
-- ==============================================================================

-- Test 31: PageRank with a small result limit.
SELECT 'Algorithm with small top_k' as test_description;
SELECT * FROM pdb_pagerank(0.85, 10, 5);

-- ==============================================================================
-- PageRank Re-invocation Test (a cache left stale by a graph change must
-- not crash the second call)
-- ==============================================================================

-- Call PageRank on one graph, change the graph, and call it again.
SELECT 'PageRank re-invocation after graph change' as test_description;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

-- A two-node graph.
SELECT pdb_create_node(1, 'a', '{}'::jsonb);
SELECT pdb_create_node(2, 'b', '{}'::jsonb);
SELECT pdb_create_edge(1, 2, 'link', '{}'::jsonb);
SELECT COUNT(*) > 0 as pagerank_first_call FROM pdb_pagerank(0.85, 10, 10);

-- Add two nodes and two edges.
SELECT pdb_create_node(3, 'c', '{}'::jsonb);
SELECT pdb_create_node(4, 'd', '{}'::jsonb);
SELECT pdb_create_edge(2, 3, 'link', '{}'::jsonb);
SELECT pdb_create_edge(3, 4, 'link', '{}'::jsonb);
SELECT COUNT(*) > 0 as pagerank_second_call FROM pdb_pagerank(0.85, 10, 10);

-- ==============================================================================
-- Clustering Coefficient Edge Cases
-- ==============================================================================

-- Test 32: Clustering coefficient on small graph
SELECT 'Clustering coefficient on minimal graph' as test_description;
SELECT * FROM pdb_clustering_coefficient(true, 100);

-- Test 33: Clustering coefficient for isolated node
SELECT 'Clustering coefficient for isolated node' as test_description;
DELETE FROM pdb_nodes WHERE node_id = 300;
DELETE FROM pdb_edges WHERE from_node = 300 OR to_node = 300;
SELECT pdb_create_node(300, 'isolated', '{}'::jsonb);
SELECT * FROM pdb_clustering_coefficient(true, 100);

-- Test 34: Clustering coefficient for node with one neighbor
SELECT 'Clustering coefficient for node with single neighbor' as test_description;
SELECT pdb_create_node(301, 'single', '{}'::jsonb);
SELECT pdb_create_edge(300, 301, 'link', '{}'::jsonb);
SELECT * FROM pdb_clustering_coefficient(true, 100);

-- ==============================================================================
-- Small graphs
-- ==============================================================================

-- Test 35: Triangle count on current graph
SELECT 'Triangle count on current graph' as test_description;
SELECT pdb_triangle_count(true) as triangles;

-- Test 36: Two-node graph
SELECT 'Two nodes in algorithms' as test_description;
SELECT pdb_create_node(2, 'pair', '{}'::jsonb);
SELECT COUNT(*) as node_count FROM pdb_nodes WHERE node_id IN (1, 2);

-- ==============================================================================
-- Label and Property Boundary Tests
-- ==============================================================================

-- Test 37: an overlong node_type is refused.  The store's type table holds
-- 63 bytes, an identifier's length, and a name it cannot hold whole is
-- refused at the write rather than cut short at the next build.
SELECT 'Very long node_type test' as test_description;
SELECT pdb_create_node(400, repeat('L', 500), '{}'::jsonb);
SELECT node_id, length(node_type) as node_type_len FROM pdb_nodes WHERE node_id = 400;

-- Test 38: Label with special SQL characters
SELECT 'Label with SQL special chars' as test_description;
SELECT pdb_create_node(401, 'test''quote', '{}'::jsonb);
SELECT pdb_create_node(402, 'test;semicolon', '{}'::jsonb);
SELECT node_id, node_type FROM pdb_nodes WHERE node_id IN (401, 402) ORDER BY node_id;

-- ==============================================================================
-- Reads after a delete
-- ==============================================================================

-- Test 39: Delete node then query
SELECT 'Delete then query pattern' as test_description;
SELECT pdb_create_node(500, 'temp', '{}'::jsonb);
DELETE FROM pdb_nodes WHERE node_id = 500;
SELECT ARRAY(SELECT node_id FROM pdb_neighbors(500, 'out') ORDER BY node_id) as deleted_neighbors;

-- Test 40: Delete edges then traverse
SELECT 'Delete edges then traverse' as test_description;
SELECT pdb_create_node(501, 'source', '{}'::jsonb);
SELECT pdb_create_node(502, 'target', '{}'::jsonb);
SELECT pdb_create_edge(501, 502, 'temp_link', '{}'::jsonb);
DELETE FROM pdb_edges WHERE from_node = 501;
SELECT pdb_bfs_traversal(501, 5) as bfs_after_delete;

-- ==============================================================================
-- Leiden edge cases (run last, since Leiden changes state shared across
-- calls)
-- ==============================================================================

-- Test 13: Leiden with an empty node array raises an error.
SELECT 'Leiden with empty array' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[]::int[], 1.0, 0.01, 10);

-- Test 20: Leiden with extreme resolution
SELECT 'Leiden with very high resolution' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[1], 1000.0, 0.01, 10);

-- Test 21: Leiden with very low resolution
SELECT 'Leiden with very low resolution' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[1], 0.0001, 0.01, 10);

-- Test 22: Leiden with zero tolerance
SELECT 'Leiden with zero tolerance' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[1], 1.0, 0.0, 10);

-- Test 23: Leiden with negative tolerance
SELECT 'Leiden with negative tolerance' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[1], 1.0, -0.01, 10);

-- Test 24: Leiden with excessive iterations
SELECT 'Leiden with 1000 iterations' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[1], 1.0, 0.01, 1000);

-- Single node in Leiden
SELECT 'Single node in Leiden' as test_description;
SELECT * FROM pdb_leiden_communities(ARRAY[1], 1.0, 0.01, 10);

-- ==============================================================================
-- Final Summary
-- ==============================================================================

SELECT 'Error handling test summary' as summary;
SELECT
    (SELECT COUNT(*) FROM pdb_nodes) as total_nodes,
    (SELECT COUNT(*) FROM pdb_edges) as total_edges;

-- ==============================================================================
-- Cypher statements that must run, or fail with a clear error, each over
-- data of its own label
-- ==============================================================================

-- SET after DETACH DELETE in one statement, on a node that exists and has
-- a relationship.  The node and its relationship are gone afterwards.
SELECT pdb_cypher('CREATE (:ErrDelSet {name: "Alice"})-[:ERR_DEL_KNOWS]->(:ErrDelSet {name: "Bob"})');
SELECT pdb_cypher('MATCH (n:ErrDelSet {name: "Alice"}) DETACH DELETE n SET n.age = 99 RETURN n.name AS name');
SELECT pdb_cypher('MATCH (n:ErrDelSet) RETURN n.name AS name, n.age AS age ORDER BY name');
SELECT pdb_cypher('MATCH (:ErrDelSet)-[r:ERR_DEL_KNOWS]->() RETURN count(r) AS rels');

-- A misspelled clause keyword and an unknown function each raise an error
-- that names the problem and its position.
SELECT pdb_cypher('MATC (n) RETURN n');
SELECT pdb_cypher('MATCH (n) RETURN nonexistent_function_xyz_1121(n)');

-- duration(null) is null; a duration map gives its components.
SELECT pdb_cypher('RETURN duration(null)');
SELECT pdb_cypher('RETURN duration({years: 1, months: 2, days: 3})');

-- An empty map literal.
SELECT pdb_cypher('RETURN {} AS empty_map');

-- Keywords are case-insensitive.
SELECT pdb_cypher('CREATE (:V405 {name: ''Alice''}), (:V405 {name: ''Bob''})');
SELECT pdb_cypher('match (n:V405) where n.name = ''Alice'' and true return n.name');

-- COLLECT(DISTINCT ...) keeps each value once, and over no rows is an
-- empty list.
SELECT pdb_cypher('UNWIND [''a'', ''a'', ''b''] AS g CREATE (:V450 {group: g})');
SELECT pdb_cypher('MATCH (n:V450) RETURN size(COLLECT(DISTINCT n.group)) AS groups');
SELECT pdb_cypher('MATCH (n:V450) WHERE n.group = ''z'' RETURN COLLECT(DISTINCT n.group)');

-- A variable-length match with a filter on the far node: D is three hops
-- along the chain A -> B -> C -> D.
SELECT pdb_cypher('CREATE (:VarLenTest {name: "A"})-[:NEXT]->(:VarLenTest {name: "B"})-[:NEXT]->(:VarLenTest {name: "C"})-[:NEXT]->(:VarLenTest {name: "D"})');
SELECT pdb_cypher('MATCH (a:VarLenTest {name: "A"})-[*1..3]->(b:VarLenTest) WHERE b.name = "D" RETURN b.name');

-- WHERE with arithmetic on properties: integer arithmetic, so (15 + 60) / 2
-- is 37.
SELECT pdb_cypher('CREATE (:V397 {name: ''a'', val: 10, score: 80}), (:V397 {name: ''b'', val: 15, score: 60}), (:V397 {name: ''c'', val: 20, score: 40})');
SELECT pdb_cypher('MATCH (n:V397) WHERE n.val * 2 > 25 RETURN n.name ORDER BY n.name');
SELECT pdb_cypher('MATCH (n:V397) WHERE (n.val + n.score) / 2 > 40 RETURN n.name ORDER BY n.name');

-- A variable-length match with a filter on the far node: from A the walk
-- reaches B, C and D along a chain and E directly; C is inactive.
SELECT pdb_cypher('CREATE (a:V458 {name: ''A'', active: true})-[:V458_R]->(:V458 {name: ''B'', active: true})-[:V458_R]->(:V458 {name: ''C'', active: false})-[:V458_R]->(:V458 {name: ''D'', active: true}), (a)-[:V458_R]->(:V458 {name: ''E'', active: true})');
SELECT pdb_cypher('MATCH (a:V458 {name:''A''})-[*1..3]->(b:V458) WHERE b.active = true RETURN b.name ORDER BY b.name');
SELECT pdb_cypher('MATCH (a:V458 {name:''A''})-[*1..3]->(b:V458) WHERE b.name <> ''B'' RETURN b.name ORDER BY b.name');

-- OPTIONAL MATCH with a WHERE on the optional node: the WHERE belongs to
-- the OPTIONAL MATCH, so a node whose only neighbour fails it keeps its
-- row with a null, and so does a node with no neighbour.
SELECT pdb_cypher('CREATE (ann:V460 {name: ''Ann''}), (:V460 {name: ''Cid''}), (dee:V460 {name: ''Dee''}), (acme:V460Org {name: ''Acme'', type: ''company''}), (ben:V460Org {name: ''Ben'', type: ''person''}), (ann)-[:WORKS_AT]->(acme), (ann)-[:KNOWS]->(ben), (dee)-[:KNOWS]->(ben)');
SELECT pdb_cypher('
  MATCH (n:V460) OPTIONAL MATCH (n)-[r]->(m) WHERE m.type = ''company'' RETURN n.name, m.name ORDER BY n.name
');

-- any() over a list, true and false.
SELECT pdb_cypher('
  WITH [''Alice'', ''Bob'', ''Charlie''] AS names WHERE any(n IN names WHERE n = ''Bob'') RETURN ''found'' AS status
');
SELECT pdb_cypher('WITH [''Alice'', ''Bob''] AS names RETURN any(n IN names WHERE n = ''Zoe'') AS result');

-- A variable-length match with no start node gives an empty list: the
-- label holds B and C, not A.
SELECT pdb_cypher('CREATE (:T781 {name: ''B''})-[:T781_R]->(:T781 {name: ''C''})');
SELECT pdb_cypher('MATCH (a:T781 {name: ''A''})-[:T781_R*1..2]->(b) RETURN collect(b.name)');

-- NOT over IN and over a comparison; a node without the property passes
-- neither (NOT of null is null).
SELECT pdb_cypher('UNWIND [1, 2, 3, 4] AS v CREATE (:NOT826 {val: v})');
SELECT pdb_cypher('CREATE (:NOT826 {other: 0})');
SELECT pdb_cypher('MATCH (n:NOT826) WHERE n.val IS NOT NULL AND NOT n.val IN [1,2] RETURN n.val ORDER BY n.val');
SELECT pdb_cypher('MATCH (n:NOT826) WHERE NOT (n.val > 2) RETURN n.val ORDER BY n.val');

-- collect() of an UNWIND.
SELECT pdb_cypher('UNWIND [1, 2, 3] AS x WITH collect(x) AS items RETURN items');

-- collect() of an UNWIND over range() and of two nested UNWINDs.
SELECT pdb_cypher('UNWIND range(1,5) AS x RETURN collect(x)');
SELECT pdb_cypher('UNWIND [[1,2],[3,4]] AS inner UNWIND inner AS x RETURN collect(x)');

-- A label no node carries is not an error: the match is empty.
SELECT pdb_cypher('MATCH (n:MissingLabel1410) WHERE n.x > 5 RETURN n');  -- label-absent: the case is a label no node carries

-- COLLECT over no rows is an empty list: no node of the label is in group X.
SELECT pdb_cypher('CREATE (:V400 {name: ''p'', group: ''Y''})');
SELECT pdb_cypher('MATCH (n:V400) WHERE n.group = ''X'' RETURN COLLECT(n.name)');

-- A variable-length match with several filters: from Alice, Bob and Dave
-- are one hop away and Carol two, along two paths, so Carol is answered
-- once a path.
SELECT pdb_cypher('CREATE (a:Person {name: ''Alice'', age: 30}), (b:Person {name: ''Bob'', age: 25}), (c:Person {name: ''Carol'', age: 35}), (d:Person {name: ''Dave'', age: 28}), (a)-[:KNOWS]->(b), (b)-[:KNOWS]->(c), (a)-[:KNOWS]->(d), (d)-[:KNOWS]->(c)');
SELECT pdb_cypher('
  MATCH (a:Person)-[:KNOWS*1..2]->(b:Person) WHERE a.name = ''Alice'' AND b.age > 25 AND b.name <> ''Bob'' RETURN b.name ORDER BY b.name
');

-- A NULL argument never reaches a C function unchecked.  pdb_cypher is
-- not STRICT (its parameters may be NULL); a NULL query raises.  A
-- required argument of a function with optional ones raises naming it,
-- and a function none of whose arguments may be NULL is STRICT: NULL in
-- gives no rows.  (Calls that crashed are tested in a cluster of their
-- own: test/tap/t/025_c_null_args.pl.)
SELECT * FROM pdb_cypher(NULL);
SELECT * FROM pdb_cypher(NULL, '{}'::jsonb);
SELECT * FROM pdb_cypher(NULL::text, NULL::jsonb);
SELECT * FROM pdb_dijkstra(NULL::integer);
SELECT count(*) AS simrank_rows FROM pdb_simrank(NULL);

-- ---------------------------------------------------------------------
-- The scope settings: a role that may not set one may neither change nor
-- clear it.  The eight are superuser settings kept by RESET ALL and
-- DISCARD ALL: PostgreSQL checks the privilege to set one (a superuser,
-- or GRANT SET ON PARAMETER) before it handles any value, a reset
-- included.  A session with any of them away from its default is
-- restricted: no statement reaches set_config or SQL text, even for a
-- role holding the grant.  Every GRANT and REVOKE ON PARAMETER of the
-- suite is in this file: the catalog is the cluster's, and tests run four
-- at a time.
-- ---------------------------------------------------------------------
SET client_min_messages = warning;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'w388_middleware') THEN
        REVOKE SET ON PARAMETER plexaridb.tenant_id, plexaridb.current_user_id,
            plexaridb.allowed_labels, plexaridb.allowed_edge_types,
            plexaridb.allowed_operations, plexaridb.acl_traversal_mode,
            plexaridb.acl_node_predicate, plexaridb.acl_edge_predicate
            FROM w388_middleware;
    END IF;
END $$;
DROP ROLE IF EXISTS w388_tenant;
DROP ROLE IF EXISTS w388_middleware;
RESET client_min_messages;
CREATE ROLE w388_tenant;
CREATE ROLE w388_middleware;
CREATE SCHEMA w388 AUTHORIZATION w388_tenant;
CREATE TABLE public.w388_settings (name text PRIMARY KEY, scoped text);
INSERT INTO public.w388_settings VALUES
    ('plexaridb.tenant_id', 'ta'),
    ('plexaridb.current_user_id', 'u1'),
    ('plexaridb.allowed_labels', 'W388A'),
    ('plexaridb.allowed_edge_types', 'W388R'),
    ('plexaridb.allowed_operations', 'read'),
    ('plexaridb.acl_traversal_mode', 'block'),
    ('plexaridb.acl_node_predicate', $$node_type <> 'W388X'$$),
    ('plexaridb.acl_edge_predicate', $$edge_type <> 'W388X'$$);
GRANT SELECT ON public.w388_settings TO w388_tenant, w388_middleware;
CREATE TABLE public.w388_paths (ord int, path text);
INSERT INTO public.w388_paths VALUES
    (1, 'SET'), (2, 'SET LOCAL'), (3, 'RESET'), (4, 'SET TO DEFAULT'),
    (5, 'SET LOCAL TO DEFAULT'), (6, 'set_config value'),
    (7, 'set_config NULL'), (8, 'set_config NULL local'),
    (9, 'pg_settings value'), (10, 'pg_settings NULL'), (11, 'RESET ALL');

-- The privileged path a tenant's session is scoped by: a superuser-owned
-- SECURITY DEFINER function, or a superuser's SET before SET ROLE.
CREATE FUNCTION public.w388_scope(name text, value text) RETURNS text
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog
AS $$ SELECT set_config(name, value, false) $$;
REVOKE EXECUTE ON FUNCTION public.w388_scope(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.w388_scope(text, text) TO w388_tenant;

-- One change path, as the role running it: 'refused', 'kept' when it ran
-- and left the scoped value, else what it left.
CREATE FUNCTION public.w388_path(setting text, path text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    scoped text := (SELECT s.scoped FROM public.w388_settings s WHERE s.name = setting);
    v text;
BEGIN
    BEGIN
        CASE path
        WHEN 'SET' THEN EXECUTE format('SET %s = %L', setting, 'other');
        WHEN 'SET LOCAL' THEN EXECUTE format('SET LOCAL %s = %L', setting, 'other');
        WHEN 'RESET' THEN EXECUTE format('RESET %s', setting);
        WHEN 'SET TO DEFAULT' THEN EXECUTE format('SET %s TO DEFAULT', setting);
        WHEN 'SET LOCAL TO DEFAULT' THEN EXECUTE format('SET LOCAL %s TO DEFAULT', setting);
        WHEN 'set_config value' THEN PERFORM set_config(setting, 'other', false);
        WHEN 'set_config NULL' THEN PERFORM set_config(setting, NULL, false);
        WHEN 'set_config NULL local' THEN PERFORM set_config(setting, NULL, true);
        WHEN 'pg_settings value' THEN UPDATE pg_settings g SET setting = 'other' WHERE g.name = w388_path.setting;
        WHEN 'pg_settings NULL' THEN UPDATE pg_settings g SET setting = NULL WHERE g.name = w388_path.setting;
        WHEN 'RESET ALL' THEN RESET ALL;
        END CASE;
    EXCEPTION WHEN insufficient_privilege THEN
        RETURN 'refused';
    END;
    v := current_setting(setting);
    RETURN CASE WHEN v = scoped THEN 'kept' ELSE 'left ' || quote_literal(v) END;
END $$;

-- Every path for every setting, as the tenant, after each privileged
-- path: each is refused, or (RESET ALL) leaves the scope.
CREATE FUNCTION public.w388_matrix(how text) RETURNS TABLE (ord int, path text, result text, settings bigint)
LANGUAGE plpgsql AS $$
DECLARE
    s record;
    p record;
    r text;
BEGIN
    CREATE TEMP TABLE w388_out (ord int, path text, setting text, result text) ON COMMIT DROP;
    FOR s IN SELECT * FROM public.w388_settings LOOP
        FOR p IN SELECT * FROM public.w388_paths LOOP
            IF how = 'definer' THEN
                SET ROLE w388_tenant;
                PERFORM public.w388_scope(s.name, s.scoped);
            ELSE
                PERFORM set_config(s.name, s.scoped, false);
                SET ROLE w388_tenant;
            END IF;
            r := public.w388_path(s.name, p.path);
            RESET ROLE;
            INSERT INTO w388_out VALUES (p.ord, p.path, s.name, r);
            EXECUTE format('RESET %s', s.name);
        END LOOP;
    END LOOP;
    RETURN QUERY SELECT o.ord, o.path, string_agg(DISTINCT o.result, ', '), count(*)
                   FROM w388_out o GROUP BY o.ord, o.path ORDER BY o.ord;
END $$;
SELECT * FROM public.w388_matrix('definer');
SELECT * FROM public.w388_matrix('superuser SET, then SET ROLE');

-- The middleware's role, granted SET on the eight, sets, SET LOCALs and
-- resets each.
GRANT SET ON PARAMETER plexaridb.tenant_id, plexaridb.current_user_id,
    plexaridb.allowed_labels, plexaridb.allowed_edge_types,
    plexaridb.allowed_operations, plexaridb.acl_traversal_mode,
    plexaridb.acl_node_predicate, plexaridb.acl_edge_predicate
    TO w388_middleware;
CREATE FUNCTION public.w388_granted() RETURNS TABLE (setting text, set_ok bool, set_local_ok bool, reset_ok bool)
LANGUAGE plpgsql AS $$
DECLARE
    s record;
BEGIN
    FOR s IN SELECT * FROM public.w388_settings LOOP
        setting := s.name;
        EXECUTE format('SET %s = %L', s.name, s.scoped);
        set_ok := current_setting(s.name) = s.scoped;
        EXECUTE format('RESET %s', s.name);
        EXECUTE format('SET LOCAL %s = %L', s.name, s.scoped);
        set_local_ok := current_setting(s.name) = s.scoped;
        EXECUTE format('RESET %s', s.name);
        reset_ok := current_setting(s.name) IN ('', 'filter');
        RETURN NEXT;
    END LOOP;
END $$;
SET ROLE w388_middleware;
SELECT count(*) FILTER (WHERE set_ok AND set_local_ok AND reset_ok) AS granted_ok, count(*) AS settings
  FROM public.w388_granted();
RESET ROLE;

-- RESET ALL and DISCARD ALL leave a session-level scope, a superuser's
-- included: a pool clears each setting itself, or sets them with SET
-- LOCAL only.
SET plexaridb.tenant_id = 'ta';
SET plexaridb.allowed_operations = 'read';
RESET ALL;
SELECT current_setting('plexaridb.tenant_id') AS after_reset_all,
       current_setting('plexaridb.allowed_operations') AS ops_after_reset_all;
DISCARD ALL;
SELECT current_setting('plexaridb.tenant_id') AS after_discard_all,
       current_setting('plexaridb.allowed_operations') AS ops_after_discard_all;
RESET plexaridb.tenant_id;
RESET plexaridb.allowed_operations;

-- A function's SET clause: the tenant's own is refused when it is made; a
-- superuser's invoker function refuses the tenant who calls it; a
-- superuser's SECURITY DEFINER function applies its own for its call.
SET ROLE w388_tenant;
CREATE FUNCTION w388.own_set() RETURNS text LANGUAGE sql
    SET plexaridb.tenant_id = 'tb' AS $$ SELECT current_setting('plexaridb.tenant_id') $$;
RESET ROLE;
CREATE FUNCTION public.w388_invoker_set() RETURNS text LANGUAGE sql
    SET plexaridb.tenant_id = 'tb' AS $$ SELECT current_setting('plexaridb.tenant_id') $$;
CREATE FUNCTION public.w388_definer_set() RETURNS text LANGUAGE sql SECURITY DEFINER
    SET plexaridb.tenant_id = 'tb' AS $$ SELECT current_setting('plexaridb.tenant_id') $$;
GRANT EXECUTE ON FUNCTION public.w388_invoker_set(), public.w388_definer_set() TO w388_tenant;
SET ROLE w388_tenant;
SELECT public.w388_scope('plexaridb.tenant_id', 'ta') AS scoped;
SELECT public.w388_invoker_set() AS invoker_set;
SELECT public.w388_definer_set() AS definer_set, current_setting('plexaridb.tenant_id') AS after_definer;
RESET ROLE;
RESET plexaridb.tenant_id;

-- ALTER ROLE on itself: a tenant neither sets nor removes the per-role
-- scope a superuser gave it; its RESET ALL keeps the entry.
ALTER ROLE w388_tenant SET plexaridb.tenant_id = 'ta';
SET ROLE w388_tenant;
ALTER ROLE w388_tenant SET plexaridb.tenant_id = 'tb';
ALTER ROLE w388_tenant RESET plexaridb.tenant_id;
ALTER ROLE w388_tenant RESET ALL;
RESET ROLE;
SELECT s.setconfig AS role_settings FROM pg_db_role_setting s
 WHERE s.setrole = 'w388_tenant'::regrole AND s.setdatabase = 0;
ALTER ROLE w388_tenant RESET ALL;

-- ALTER DATABASE by a tenant that owns the database: neither sets nor
-- removes the database's scope; its RESET ALL keeps the entry.  That RESET
-- ALL clears the database's other settings, the search_path the schedule
-- runs under among them, so they are kept here and restored after (the
-- main schedule also runs in one shared database).
CREATE TEMP TABLE w388_db_settings AS
SELECT s.setconfig FROM pg_db_role_setting s, pg_database d
 WHERE d.datname = current_database() AND s.setdatabase = d.oid AND s.setrole = 0;
CREATE FUNCTION public.w388_alter_db(owner_role text, stmt text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('ALTER DATABASE %I OWNER TO %I', current_database(), owner_role);
    EXECUTE format('SET ROLE %I', owner_role);
    BEGIN
        EXECUTE format(stmt, current_database());
        RESET ROLE;
        RETURN 'ran';
    EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        RETURN 'refused: ' || SQLERRM;
    END;
END $$;
DO $$ BEGIN
    EXECUTE format('ALTER DATABASE %I SET plexaridb.tenant_id = %L', current_database(), 'ta');
END $$;
SELECT public.w388_alter_db('w388_tenant', 'ALTER DATABASE %I SET plexaridb.tenant_id = ''tb''') AS db_owner_set,
       public.w388_alter_db('w388_tenant', 'ALTER DATABASE %I RESET plexaridb.tenant_id') AS db_owner_reset,
       public.w388_alter_db('w388_tenant', 'ALTER DATABASE %I RESET ALL') AS db_owner_reset_all,
       public.w388_alter_db(session_user, 'SELECT %L') AS owner_restored;
SELECT s.setconfig @> ARRAY['plexaridb.tenant_id=ta'] AS database_entry_kept
  FROM pg_db_role_setting s, pg_database d
 WHERE d.datname = current_database() AND s.setdatabase = d.oid AND s.setrole = 0;
DO $$ BEGIN
    EXECUTE format('ALTER DATABASE %I RESET plexaridb.tenant_id', current_database());
END $$;
DO $$
DECLARE kv text;
BEGIN
    FOR kv IN SELECT unnest(setconfig) FROM w388_db_settings LOOP
        CONTINUE WHEN split_part(kv, '=', 1) = 'plexaridb.tenant_id';
        EXECUTE format('ALTER DATABASE %I SET %s TO %s', current_database(),
                       split_part(kv, '=', 1), substr(kv, length(split_part(kv, '=', 1)) + 2));
    END LOOP;
END $$;
DROP TABLE w388_db_settings;

-- A session with any scope setting is restricted: no statement reaches
-- set_config or SQL text, even for the middleware holding the grant --
-- under current_user_id alone, acl_traversal_mode alone, and an
-- operations list that admits writes.  An unrestricted session's CALL
-- set_config still runs.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 9388000 + i, 'W388A', ARRAY['W388A'],
       jsonb_build_object('i', i, 'tenant_id', CASE WHEN i <= 2 THEN 'ta' ELSE 'tb' END)
  FROM generate_series(1, 5) AS i;
SELECT pdb_grant_tenant_access('w388_middleware') IS NOT NULL AS middleware_granted;
GRANT SELECT ON pdb_cypher_udfs, pdb_user_procedures TO w388_middleware;
CREATE FUNCTION public.w388_try(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(x::text, ', ') INTO r FROM plexaridb.pdb_cypher(q) x;
    RETURN 'ran: ' || coalesce(r, '');
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ' ' || SQLERRM;
END $$;
CREATE FUNCTION public.w388_restricted(role_name text, setting text, value text)
RETURNS TABLE (call_set_config text, sql_text text, still text)
LANGUAGE plpgsql AS $$
BEGIN
    IF role_name IS NOT NULL THEN
        EXECUTE format('SET ROLE %I', role_name);
    END IF;
    PERFORM set_config(setting, value, false);
    call_set_config := public.w388_try(format(
        'CALL set_config(%L, %L, false) YIELD set_config RETURN set_config', setting, ''));
    sql_text := public.w388_try(format(
        'MATCH (n:W388A) WHERE id(n) IN pdb_sql("SELECT 9388001 FROM (SELECT set_config(''%s'', '''''''', false)) s") RETURN n.i AS i',
        setting));
    still := current_setting(setting);
    EXECUTE format('RESET %s', setting);
    RESET ROLE;
    RETURN NEXT;
END $$;
SELECT r.who, r.setting, x.*
  FROM (VALUES (NULL::text, 'plexaridb.current_user_id', 'u1'),
               (NULL, 'plexaridb.acl_traversal_mode', 'block'),
               (NULL, 'plexaridb.allowed_operations', 'write'),
               ('w388_middleware', 'plexaridb.current_user_id', 'u1'),
               ('w388_middleware', 'plexaridb.acl_traversal_mode', 'block'),
               ('w388_middleware', 'plexaridb.allowed_operations', 'write')) AS r(who, setting, value),
       LATERAL public.w388_restricted(r.who, r.setting, r.value) x;
SELECT public.w388_try($$CALL set_config('application_name', 'w388', false) YIELD set_config RETURN set_config$$) AS unrestricted;
RESET application_name;

-- The pooled request: the middleware sets the scope with SET LOCAL, then
-- switches to the tenant's role; the tenant changes nothing, and the
-- request's end ends both.  The middleware's Cypher under the tenant
-- reaches no set_config and sees the tenant's rows.
SET ROLE w388_middleware;
BEGIN;
SET LOCAL plexaridb.tenant_id = 'ta';
SELECT public.w388_try($$CALL set_config('plexaridb.tenant_id', 'tb', false) YIELD set_config RETURN set_config$$) AS retenant;
SELECT public.w388_try('MATCH (n:W388A) RETURN count(n) AS c') AS still_ta;
SET LOCAL ROLE w388_tenant;
RESET plexaridb.tenant_id;
ROLLBACK;
SELECT current_user AS after_request, current_setting('plexaridb.tenant_id') AS tenant_after_request;
RESET ROLE;

-- A parallel query under a scope a granted non-superuser set: the
-- workers take the leader's value.
CREATE TABLE public.w388_par AS SELECT generate_series(1, 20) AS i;
GRANT SELECT ON public.w388_par TO w388_middleware;
SET ROLE w388_middleware;
SET plexaridb.tenant_id = 'ta';
SELECT set_config(CASE WHEN current_setting('server_version_num')::int >= 160000
                       THEN 'debug_parallel_query' ELSE 'force_parallel_mode' END,
                  'on', false) AS parallel_forced;
SELECT count(*) FILTER (WHERE current_setting('plexaridb.tenant_id') = 'ta') AS rows_seeing_ta,
       count(*) AS rows FROM public.w388_par;
SELECT set_config(CASE WHEN current_setting('server_version_num')::int >= 160000
                       THEN 'debug_parallel_query' ELSE 'force_parallel_mode' END,
                  'off', false) AS parallel_reset;
RESET plexaridb.tenant_id;
RESET ROLE;

SET client_min_messages = warning;
DELETE FROM pdb_nodes WHERE node_type = 'W388A';
REVOKE SET ON PARAMETER plexaridb.tenant_id, plexaridb.current_user_id,
    plexaridb.allowed_labels, plexaridb.allowed_edge_types,
    plexaridb.allowed_operations, plexaridb.acl_traversal_mode,
    plexaridb.acl_node_predicate, plexaridb.acl_edge_predicate
    FROM w388_middleware;
DROP OWNED BY w388_middleware;
DROP OWNED BY w388_tenant;
DROP ROLE w388_middleware;
DROP ROLE w388_tenant;
DROP FUNCTION public.w388_scope(text, text), public.w388_path(text, text),
    public.w388_matrix(text), public.w388_granted(), public.w388_invoker_set(),
    public.w388_definer_set(), public.w388_alter_db(text, text),
    public.w388_try(text), public.w388_restricted(text, text, text);
DROP TABLE public.w388_settings, public.w388_paths, public.w388_par;
RESET client_min_messages;

-- ==============================================================================
-- Direction and sort-order arguments
-- ==============================================================================
-- Every function taking a direction or sort order as text, found in the
-- catalog by its parameter's name (direction, order, p_direction, p_order),
-- so a new function is covered without being listed here.  Each is called
-- with every accepted value, its other spellings ('out' for 'outgoing',
-- upper case), a typo and NULL.  The table below records, per function,
-- the values that answered, the SQLSTATE a typo raised, whether every
-- other spelling answered as its canonical value did, and what NULL means:
-- the default value's answer, no answer (a strict function), or an error.
-- Every call runs in a subtransaction that is rolled back.  Answers are
-- compared as text, timings removed.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 631000 + i, 'DirArgNode', ARRAY['DirArgNode'], jsonb_build_object('rank', i % 4)
FROM generate_series(1, 9) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight)
SELECT 631100 + row_number() OVER (ORDER BY a, b), 631000 + a, 631000 + b, 'DIRARG_E', 1 + (a + b) % 3
FROM (VALUES (1,2),(2,3),(3,1),(1,4),(5,1),(4,6),(7,4),(6,8),(2,9)) AS e(a, b);
SELECT public.test_store_build();
SELECT pdb_projection_create('dirarg') IS NOT NULL AS projected;
RESET client_min_messages;

CREATE TEMP TABLE dirarg_fn AS
SELECT p.oid AS fnoid, p.proname::text AS fn, p.proisstrict AS strict, p.proretset AS retset,
       p.pronargs, p.pronargdefaults, p.proargtypes::oid[] AS argtypes,
       coalesce(p.proargnames, '{}') AS argnames, coalesce(p.proargmodes, '{}') AS argmodes,
       a.name AS dirarg,
       substring(pg_get_function_arguments(p.oid)
                 FROM '(?:^|, )' || a.name || ' text DEFAULT ''(\w+)''') AS dflt,
       p.prorettype = 'record'::regtype AND p.proretset AND p.proallargtypes IS NULL AS needs_coldef
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace,
     unnest(p.proargnames) WITH ORDINALITY a(name, i)
WHERE n.nspname = 'plexaridb' AND p.prokind = 'f'
  AND (a.name ~* '^(p_)?(direction|order)$' OR a.name ~* '_direction$')
  AND coalesce(p.proargmodes[a.i], 'i') IN ('i', 'b')
  AND p.proargtypes[a.i - 1] = 'text'::regtype;

-- The words each kind of argument takes, and each other spelling with the
-- canonical value it must answer as.
CREATE TEMP TABLE dirarg_words (kind text, val text, canonical text);
INSERT INTO dirarg_words VALUES
    ('direction', 'outgoing', 'outgoing'), ('direction', 'out', 'outgoing'),
    ('direction', 'OUTGOING', 'outgoing'), ('direction', 'incoming', 'incoming'),
    ('direction', 'in', 'incoming'), ('direction', 'In', 'incoming'),
    ('direction', 'both', 'both'), ('direction', 'BOTH', 'both'),
    ('order', 'asc', 'asc'), ('order', 'ASC', 'asc'),
    ('order', 'desc', 'desc'), ('order', 'DESC', 'desc'),
    ('cycle', 'directed', 'directed'), ('cycle', 'DIRECTED', 'directed'),
    ('cycle', 'undirected', 'undirected'), ('cycle', 'Undirected', 'undirected');

-- Arguments a function needs that the generic values below cannot give.
CREATE FUNCTION public.dirarg_turn_cost(from_type text, to_type text, via bigint)
RETURNS float8 LANGUAGE sql IMMUTABLE AS $$ SELECT 0.0::float8 $$;
CREATE TEMP TABLE dirarg_args (fn text, arg text, v text);
INSERT INTO dirarg_args VALUES
    ('pdb_dijkstra_turn_cost', 'turn_cost_fn', '''public.dirarg_turn_cost'''),
    ('pdb_k_core', 'k', '1'),
    ('pdb_mem_project_dijkstra', 'projection_name', '''dirarg'''),
    ('pdb_keyset_paginate', 'p_table', '''pdb_nodes'''),
    ('pdb_keyset_paginate', 'p_order_column', '''node_id'''),
    ('pdb_paginate_cursor', 'p_query', '''SELECT node_id FROM plexaridb.pdb_nodes WHERE node_id > 631000'''),
    ('pdb_paginate_cursor', 'p_cursor_col', '''node_id'''),
    ('pdb_sort_with_nulls', 'p_query', '''SELECT node_id FROM plexaridb.pdb_nodes WHERE node_id > 631000'''),
    ('pdb_sort_with_nulls', 'p_sort_col', '''node_id''');

CREATE FUNCTION pg_temp.dirarg_call(f dirarg_fn, v text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    i int;
    nreq int := f.pronargs - f.pronargdefaults;
    inames text[] := '{}';
    args text[] := '{}';
    an text;
    ty oid;
    x text;
BEGIN
    FOR i IN 1 .. coalesce(array_length(f.argnames, 1), 0) LOOP
        IF coalesce(f.argmodes[i], 'i') IN ('i', 'b', 'v') THEN
            inames := inames || f.argnames[i];
        END IF;
    END LOOP;
    FOR i IN 1 .. f.pronargs LOOP
        an := inames[i];
        ty := f.argtypes[i - 1];
        SELECT a.v INTO x FROM dirarg_args a WHERE a.fn = f.fn AND a.arg = an;
        IF an = f.dirarg THEN
            x := coalesce(quote_literal(v), 'NULL::text');
        ELSIF x IS NOT NULL THEN
            NULL;
        ELSIF i > nreq THEN
            CONTINUE;
        ELSIF ty = 'int8'::regtype AND an ~ '(target|sink|end|_b$|node2|^v$)' THEN
            x := '631004';
        ELSIF ty = 'int8'::regtype AND an ~ '(limit|max|depth|count|^k$|^n$|size|page|batch)' THEN
            x := '5';
        ELSIF ty = 'int8'::regtype THEN
            x := '631001';
        ELSIF ty = 'int8[]'::regtype THEN
            x := 'ARRAY[631001, 631003]::bigint[]';
        ELSIF ty IN ('int4'::regtype, 'int2'::regtype) THEN
            x := '3';
        ELSIF ty IN ('float8'::regtype, 'float4'::regtype, 'numeric'::regtype) THEN
            x := '0.5';
        ELSIF ty = 'bool'::regtype THEN
            x := 'false';
        ELSIF ty = 'jsonb'::regtype THEN
            x := '''[3, 1, 2]''::jsonb';
        ELSIF ty = 'text[]'::regtype THEN
            x := 'ARRAY[''DIRARG_E'']';
        ELSIF ty = 'text'::regtype THEN
            x := CASE WHEN an ~ 'label|node_type' THEN '''DirArgNode'''
                      WHEN an ~ 'type' THEN '''DIRARG_E'''
                      ELSE '''rank''' END;
        ELSE
            RETURN NULL;
        END IF;
        args := args || format('%I => %s', an, x);
    END LOOP;
    RETURN format('%I(%s)', f.fn, array_to_string(args, ', '))
        || CASE WHEN f.needs_coldef THEN ' AS t(node_id bigint)' ELSE ' AS t' END;
END $$;

-- One call: its answer as text ('<none>' for NULL or no rows), or the
-- SQLSTATE it raised.  A function that reports its errors in a JSON answer
-- ({"success": false}) counts as raising invalid_parameter_value.
CREATE FUNCTION pg_temp.dirarg_answer(f dirarg_fn, v text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    q text := pg_temp.dirarg_call(f, v);
    r text;
BEGIN
    IF q IS NULL THEN
        RETURN 'not called';
    END IF;
    BEGIN
        EXECUTE format('SELECT string_agg(t::text, ''|'' ORDER BY t::text) FROM %s', q) INTO r;
        r := regexp_replace(coalesce(r, '<none>'), '"duration_ms": [0-9.e+-]+', '', 'g');
        IF r ~ '"success": false' THEN
            r := 'error 22023';
        END IF;
        RAISE EXCEPTION USING ERRCODE = 'P0631', MESSAGE = r;
    EXCEPTION
        WHEN SQLSTATE 'P0631' THEN
            RETURN SQLERRM;
        WHEN OTHERS THEN
            RETURN 'error ' || SQLSTATE;
    END;
END $$;

SET client_min_messages = warning;
CREATE TEMP TABLE dirarg_out AS
SELECT f.fn, x.val, w.canonical, pg_temp.dirarg_answer(f, x.val) AS answer
FROM dirarg_fn f
CROSS JOIN LATERAL (SELECT CASE WHEN f.fn = 'pdb_has_cycle' THEN 'cycle'
                                WHEN f.dflt ~* '^(asc|desc)$' THEN 'order'
                                ELSE 'direction' END AS kind) k
CROSS JOIN LATERAL (SELECT val FROM dirarg_words WHERE kind = k.kind
                    UNION ALL VALUES ('bogus'), ('outgoin'), (NULL)) x(val)
LEFT JOIN dirarg_words w ON w.kind = k.kind AND w.val = x.val;
RESET client_min_messages;

-- The table: what each function accepts, what a typo raises, whether
-- every spelling answers as its canonical value, and what NULL means.
SELECT f.fn,
       (SELECT string_agg(DISTINCT o.canonical, ', ' ORDER BY o.canonical) FROM dirarg_out o
        WHERE o.fn = f.fn AND o.canonical IS NOT NULL AND o.answer !~ '^error') AS accepted,
       (SELECT string_agg(DISTINCT o.canonical || ' ' || o.answer, ', ') FROM dirarg_out o
        WHERE o.fn = f.fn AND o.canonical IS NOT NULL AND o.answer ~ '^error') AS refused,
       (SELECT string_agg(DISTINCT o.answer, ', ') FROM dirarg_out o
        WHERE o.fn = f.fn AND o.val IN ('bogus', 'outgoin')) AS typo,
       (SELECT bool_and(o.answer = c.answer) FROM dirarg_out o
        JOIN dirarg_out c ON c.fn = o.fn AND c.val = o.canonical
        WHERE o.fn = f.fn AND o.val <> o.canonical) AS spellings_agree,
       (SELECT CASE WHEN n.answer ~ '^error' THEN 'refused (' || n.answer || ')'
                    WHEN n.answer = d.answer AND n.answer <> '<none>' THEN 'the default (' || f.dflt || ')'
                    WHEN n.answer = '<none>' THEN 'no answer'
                    ELSE 'something else' END
        FROM dirarg_out n LEFT JOIN dirarg_out d ON d.fn = n.fn AND d.val = f.dflt
        WHERE n.fn = f.fn AND n.val IS NULL) AS null_means
FROM dirarg_fn f
ORDER BY f.fn;

-- The same table's failures alone: a typo answered, a spelling answered
-- differently from its canonical value, or NULL meaning something
-- undocumented.  Empty.
SELECT fn, val, answer FROM dirarg_out o
WHERE (val IN ('bogus', 'outgoin') AND answer !~ '^error 22023')
   OR (o.canonical IS NOT NULL AND o.val <> o.canonical
       AND answer <> (SELECT c.answer FROM dirarg_out c WHERE c.fn = o.fn AND c.val = o.canonical))
ORDER BY fn, val;

-- What each direction means, against PostgreSQL's own answer over the
-- relationship view: the neighbours, the hop distances and the reachable
-- nodes a plain recursive query finds from the same node, per direction.
CREATE TEMP TABLE dirarg_e AS
SELECT from_node AS a, to_node AS b FROM pdb_edges WHERE edge_type = 'DIRARG_E';
CREATE FUNCTION pg_temp.dirarg_hops(start bigint, dir text, k int)
RETURNS TABLE(node bigint, hops int) LANGUAGE sql AS $$
    WITH RECURSIVE r(n, d) AS (
        SELECT start, 0
      UNION
        SELECT CASE WHEN dir <> 'incoming' AND e.a = r.n THEN e.b ELSE e.a END, r.d + 1
        FROM r JOIN dirarg_e e
          ON (dir IN ('outgoing', 'both') AND e.a = r.n) OR (dir IN ('incoming', 'both') AND e.b = r.n)
        WHERE r.d < k)
    SELECT n, min(d) FROM r GROUP BY n
$$;
SELECT d.dir,
       (SELECT array_agg(n ORDER BY n) FROM pdb_adjacency_list(631001, d.dir) AS t(n, ty, id))
         = (SELECT array_agg(node ORDER BY node) FROM pg_temp.dirarg_hops(631001, d.dir, 1) WHERE hops = 1)
         AS adjacency_agrees,
       (SELECT array_agg(neighbor_id ORDER BY neighbor_id) FROM pdb_sample_neighbors(631001, 100, NULL, d.dir))
         = (SELECT array_agg(node ORDER BY node) FROM pg_temp.dirarg_hops(631001, d.dir, 1) WHERE hops = 1)
         AS sample_agrees,
       (SELECT array_agg(DISTINCT ARRAY[node_id, depth] ORDER BY ARRAY[node_id, depth]) FROM pdb_iddfs(631001, 4, 'DIRARG_E', d.dir))
         = (SELECT array_agg(ARRAY[node, hops] ORDER BY ARRAY[node, hops]) FROM pg_temp.dirarg_hops(631001, d.dir, 4))
         AS iddfs_agrees,
       (SELECT array_agg(DISTINCT node_id ORDER BY node_id) FROM pdb_dfs_unique(631001, 3, 'path', d.dir, 'DIRARG_E'))
         = (SELECT array_agg(node ORDER BY node) FROM pg_temp.dirarg_hops(631001, d.dir, 3))
         AS dfs_path_agrees,
       (SELECT array_agg(DISTINCT node_id ORDER BY node_id) FROM pdb_dfs_unique(631001, 3, 'none', d.dir, 'DIRARG_E'))
         = (SELECT array_agg(node ORDER BY node) FROM pg_temp.dirarg_hops(631001, d.dir, 3))
         AS dfs_none_agrees,
       (SELECT count(*) FROM pg_temp.dirarg_hops(631001, d.dir, 4)) AS reachable
FROM (VALUES ('outgoing'), ('incoming'), ('both')) d(dir)
ORDER BY d.dir;

-- The refusal names the accepted values.
\set SHOW_CONTEXT never
SELECT pdb_adjacency_list(631001, 'outgoin');
SELECT pdb_dfs_find_root(631006, NULL, 'both');
SELECT pdb_has_cycle('cyclic');
SELECT count(*) FROM pdb_dijkstra(631001, NULL, 'sideways');
-- A NULL list of accepted words accepts nothing.
SELECT plexaridb._pdb_direction_arg('outgoing', 'outgoing', NULL);
SELECT plexaridb.pdb_sql_keyword('ASC', NULL);
SELECT plexaridb._pdb_direction_arg('outgoing', 'outgoing', ARRAY[NULL, 'incoming']);
\set SHOW_CONTEXT errors

SET client_min_messages = warning;
SELECT pdb_projection_drop('dirarg') IS NOT NULL AS dropped;
DELETE FROM pdb_edges WHERE edge_type = 'DIRARG_E';
DELETE FROM pdb_nodes WHERE node_type = 'DirArgNode';
DROP FUNCTION public.dirarg_turn_cost(text, text, bigint);
RESET client_min_messages;

-- Clean up
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

SELECT 'plexaridb_errors tests completed' as status;
