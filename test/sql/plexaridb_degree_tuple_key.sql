-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- A count(DISTINCT ...) of the neighbors of nodes the plan has already
-- produced, grouped by those nodes' properties, is answered from the
-- store's degree counts (plexaridb.count_store_paths), for the shape
-- MATCH (s)-[:KNOWS]-(f)<-[:MEMBER]-(forum)-[:CONTAINER]->(post)
-- RETURN forum.id, forum.title, count(DISTINCT post).
--
-- Fixture (label V50, ids 950xxx):
--   S(950001) KNOWS P1(950002), P2(950003); S2(950005) KNOWS P2, P3(950004)
--   Forums: F1 {id:1, title:'A'} member P1 AND P2 (multiplicity 2 from S)
--           F2 {id:2, title:'B'} member P1;  F3 {id:3, title:'C'} member P2
--           F4 {id:1, title:'A'} member P3 (shares F1's tuple, reachable
--           from S2 only);  F5 {id:5} (no title) member P3
--   Posts (V50Post): F1 -> X1,X2,X3;  F2 -> X1 (shared dst), X4;
--           F2 -> N (a V50Other node: not a post); F4 -> X5; F5 -> X6
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;

DELETE FROM pdb_edges WHERE edge_type IN ('V50Knows', 'V50Member', 'V50Container');
DELETE FROM pdb_nodes WHERE node_type IN ('V50Person', 'V50Forum', 'V50Post', 'V50Other');

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (950001, 'V50Person', ARRAY['V50Person'], '{"id": 950001}'),
    (950002, 'V50Person', ARRAY['V50Person'], '{"id": 950002}'),
    (950003, 'V50Person', ARRAY['V50Person'], '{"id": 950003}'),
    (950004, 'V50Person', ARRAY['V50Person'], '{"id": 950004}'),
    (950005, 'V50Person', ARRAY['V50Person'], '{"id": 950005}'),
    (950101, 'V50Forum', ARRAY['V50Forum'], '{"id": 1, "title": "A"}'),
    (950102, 'V50Forum', ARRAY['V50Forum'], '{"id": 2, "title": "B"}'),
    (950103, 'V50Forum', ARRAY['V50Forum'], '{"id": 3, "title": "C"}'),
    (950104, 'V50Forum', ARRAY['V50Forum'], '{"id": 1, "title": "A"}'),
    (950105, 'V50Forum', ARRAY['V50Forum'], '{"id": 5}'),
    (950201, 'V50Post', ARRAY['V50Post'], '{"id": 201}'),
    (950202, 'V50Post', ARRAY['V50Post'], '{"id": 202}'),
    (950203, 'V50Post', ARRAY['V50Post'], '{"id": 203}'),
    (950204, 'V50Post', ARRAY['V50Post'], '{"id": 204}'),
    (950205, 'V50Post', ARRAY['V50Post'], '{"id": 205}'),
    (950206, 'V50Post', ARRAY['V50Post'], '{"id": 206}'),
    (950301, 'V50Other', ARRAY['V50Other'], '{"id": 301}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (950001, 950001, 950002, 'V50Knows'),
    (950002, 950001, 950003, 'V50Knows'),
    (950003, 950005, 950003, 'V50Knows'),
    (950004, 950005, 950004, 'V50Knows'),
    (950011, 950101, 950002, 'V50Member'),
    (950012, 950101, 950003, 'V50Member'),
    (950013, 950102, 950002, 'V50Member'),
    (950014, 950103, 950003, 'V50Member'),
    (950015, 950104, 950004, 'V50Member'),
    (950016, 950105, 950004, 'V50Member'),
    (950021, 950101, 950201, 'V50Container'),
    (950022, 950101, 950202, 'V50Container'),
    (950023, 950101, 950203, 'V50Container'),
    (950024, 950102, 950201, 'V50Container'),
    (950025, 950102, 950204, 'V50Container'),
    (950026, 950102, 950301, 'V50Container'),
    (950027, 950104, 950205, 'V50Container'),
    (950028, 950105, 950206, 'V50Container');

SELECT public.test_store_build() IS NOT NULL AS built;
-- After a server restart, the first build in a backend can leave delta
-- entries replayed from the journal pending, because they land after the
-- snapshot the build counted from.  The degree counts below need an empty
-- delta, so a second build runs when any are pending.
DO $$
BEGIN
    IF (SELECT delta_pending FROM pdb_graph_store_health()) > 0 THEN
        PERFORM public.test_store_build();
    END IF;
END $$;
SELECT loaded, stale, delta_pending FROM pdb_graph_store_health();
-- The settings and state the degree counts depend on, printed so that a
-- run where they do not answer shows why.
SELECT (SELECT string_agg(graph_name, ',' ORDER BY graph_id) FROM pdb_graphs) AS graphs,
       current_setting('plexaridb.exec_native_chain') AS native_chain,
       current_setting('plexaridb.expand_csr_topology') AS csr_topology,
       current_setting('plexaridb.count_store_paths') AS count_store,
       current_setting('plexaridb.csr_typed_runs') AS typed_runs,
       pdb_graph_store_typed_runs() AS store_typed_runs;
RESET client_min_messages;

-- ---------------------------------------------------------------------------
-- Answered from the degree counts, with the same values as without them.
-- F1 is reached twice (multiplicity 2) and counts its 3 posts once; F2
-- counts X1 (also F1's) and X4, not the V50Other node; F3 has no post and
-- no row.  plexaridb.count_store_paths on, then off.
-- ---------------------------------------------------------------------------
SET plexaridb.count_store_paths = on;
SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950001})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY posts DESC, forumId
$$);
SELECT pdb_count_store_hits() AS served_on;
SET plexaridb.count_store_paths = off;
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950001})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY posts DESC, forumId
$$);

-- With ORDER BY ... LIMIT 1: the degree counts give a superset of the top
-- row, and the Sort and Limit above them finish it.
SET plexaridb.count_store_paths = on;
SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950001})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY posts DESC, forumId LIMIT 1
$$);
SELECT pdb_count_store_hits() AS served_limit;

-- A single grouping property is answered from the degree counts too.
SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950001})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY title
$$);
SELECT pdb_count_store_hits() AS served_single_key;

-- ---------------------------------------------------------------------------
-- Shapes the degree counts decline after starting: two forums with one
-- grouping tuple (F1 and F4 are both {1, 'A'} from S2), a missing key (F5
-- has no title), and a plain count beside the distinct one.  Each is
-- answered without them (counter 0); the first also runs with the setting
-- off, for the same rows.
-- ---------------------------------------------------------------------------
SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950005})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY posts DESC, forumId
$$);
SELECT pdb_count_store_hits() AS declined_shared_tuple;
SET plexaridb.count_store_paths = off;
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950005})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY posts DESC, forumId
$$);
SET plexaridb.count_store_paths = on;

SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950005})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.title AS title, count(DISTINCT post) AS posts
  ORDER BY posts DESC, title
$$);
SELECT pdb_count_store_hits() AS declined_missing_key;

SELECT pdb_gai_stats_reset();
SELECT * FROM pdb_cypher($$
  MATCH (s:V50Person {id: 950001})-[:V50Knows]-(f:V50Person)<-[:V50Member]-(forum:V50Forum)-[:V50Container]->(post:V50Post)
  RETURN forum.id AS forumId, forum.title AS title, count(DISTINCT post) AS posts, count(post) AS rows
  ORDER BY posts DESC, forumId
$$);
SELECT pdb_count_store_hits() AS declined_plain_count;
RESET plexaridb.count_store_paths;

-- Cleanup
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V50Knows', 'V50Member', 'V50Container');
DELETE FROM pdb_nodes WHERE node_type IN ('V50Person', 'V50Forum', 'V50Post', 'V50Other');
RESET client_min_messages;
