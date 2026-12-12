-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
-- ============================================================================
-- The two-hop degree fast path: count(DISTINCT dst) grouped by the middle
-- node's property tuple, where the middle hop is walked in the store from
-- the rows the plan below it produced, and the keys are fetched only for
-- the groups it returns.  Its answer is exact only when the keys include a
-- store column the build proved unique (forum id here); without one the
-- fast path declines (returns no answer) and the general executor answers.
--
-- Fixture (label V54, ids 954xxx): S knows F1, F2, F3.  Forums M1..M6
-- {id, title}; M1 has members F1,F2; M2: F2; M3: F3; M4: F1,F3; M5: F2;
-- M6: nobody.  Posts per forum: M1 5, M2 4, M3 3, M4 3, M5 1, M6 9 (never
-- reached).  M2 also contains one non-Post node.  M5 has no title.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V54Knows', 'V54Member', 'V54Contains');
DELETE FROM pdb_nodes WHERE node_type IN ('V54Person', 'V54Forum', 'V54Post', 'V54Other');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V54Forum';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (954000, 'V54Person', ARRAY['V54Person'], '{"id": 954000, "nm": "S"}'),
    (954001, 'V54Person', ARRAY['V54Person'], '{"id": 954001, "nm": "F1"}'),
    (954002, 'V54Person', ARRAY['V54Person'], '{"id": 954002, "nm": "F2"}'),
    (954003, 'V54Person', ARRAY['V54Person'], '{"id": 954003, "nm": "F3"}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 954100 + i, 'V54Forum', ARRAY['V54Forum'],
       CASE WHEN i = 5 THEN jsonb_build_object('id', 954100 + i)
            ELSE jsonb_build_object('id', 954100 + i, 'title', 'M' || i) END
FROM generate_series(1, 6) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 954200 + i, 'V54Post', ARRAY['V54Post'], jsonb_build_object('n', i)
FROM generate_series(1, 25) i;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (954300, 'V54Other', ARRAY['V54Other'], '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (954001, 954000, 954001, 'V54Knows', '{}'),
    (954002, 954000, 954002, 'V54Knows', '{}'),
    (954003, 954000, 954003, 'V54Knows', '{}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (954011, 954101, 954001, 'V54Member', '{}'), (954012, 954101, 954002, 'V54Member', '{}'),
    (954013, 954102, 954002, 'V54Member', '{}'),
    (954014, 954103, 954003, 'V54Member', '{}'),
    (954015, 954104, 954001, 'V54Member', '{}'), (954016, 954104, 954003, 'V54Member', '{}'),
    (954017, 954105, 954002, 'V54Member', '{}');
-- posts: M1 5 (201-205), M2 4 (206-209) + the Other node, M3 3 (210-212),
-- M4 3 (213-215), M5 1 (216), M6 9 (217-225)
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 954100 + i, CASE WHEN i <= 5 THEN 954101 WHEN i <= 9 THEN 954102
                        WHEN i <= 12 THEN 954103 WHEN i <= 15 THEN 954104
                        WHEN i <= 16 THEN 954105 ELSE 954106 END,
       954200 + i, 'V54Contains', '{}'
FROM generate_series(1, 25) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (954199, 954102, 954300, 'V54Contains', '{}');

-- id becomes a store column; the build proves it unique for V54Forum.
SELECT pdb_store_register_hot_property('id', 'V54Forum');
SELECT public.test_store_build() IS NOT NULL AS built;
DO $$
BEGIN
    IF (SELECT delta_pending FROM pdb_graph_store_health()) > 0 THEN
        PERFORM public.test_store_build();
    END IF;
END $$;
SELECT loaded, stale, delta_pending FROM pdb_graph_store_health();
SELECT (SELECT string_agg(graph_name, ',' ORDER BY graph_id) FROM pdb_graphs) AS graphs,
       current_setting('plexaridb.count_store_paths') AS count_store,
       current_setting('plexaridb.expand_csr_topology') AS csr_topology,
       pdb_graph_store_typed_runs() AS store_typed_runs;
RESET client_min_messages;

-- Each shape runs with the store fast paths on (pdb_degree_two_hop_hits()
-- advances only when this fast path answered) and off
-- (plexaridb.count_store_paths, so the general executor answers); the rows
-- must match.
CREATE TEMP TABLE v54_tmp (x int);
CREATE OR REPLACE FUNCTION pg_temp.v54(q text) RETURNS TABLE(mode text, res jsonb)
LANGUAGE plpgsql AS $$
DECLARE before bigint; after bigint;
BEGIN
    PERFORM set_config('plexaridb.count_store_paths', 'on', true);
    before := pdb_degree_two_hop_hits();
    RETURN QUERY SELECT 'on'::text, r FROM pdb_cypher(q) r;
    after := pdb_degree_two_hop_hits();
    RETURN QUERY SELECT 'two_hop_hits', to_jsonb(after - before);
    PERFORM set_config('plexaridb.count_store_paths', 'off', true);
    RETURN QUERY SELECT 'off'::text, r FROM pdb_cypher(q) r;
    PERFORM set_config('plexaridb.count_store_paths', 'on', true);
END $$;
-- (1) forums of S's friends by distinct post count, top 2
--     (M1 5, M2 4; M2's non-Post child is not counted).
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);

-- (2) ties at the k-th count: M3 and M4 both 3 -> the fast path returns both
--     (a superset), the Sort/Limit keep M3.
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 3$$);

-- (3) ascending: M5 has 1 post and no title -> its key is missing: the
--     fast path declines after it has walked, and the general executor
--     answers (M5's title null).
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n, forumId LIMIT 2$$);

-- (4) the unique column alone as the key: nothing fetched.
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);

-- (5) no limit: every forum reached, in the Sort's order.
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, count(DISTINCT p) AS n
    ORDER BY forumId$$);

-- (6) a key tuple without a proved-unique column (title only): the fast
--     path declines; the tuple-key degree count or the general executor
--     answers the same.
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    WHERE m.id <> 954105
    RETURN m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, title LIMIT 2$$);

-- (7) a predicate on the middle hop's destination: the fast path declines.
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    WHERE m.title <> 'M1'
    RETURN m.id AS forumId, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);

-- Node writes since the build: the node epoch has moved, so the fast path
-- checks the touched nodes (nodes the delta may change).  A node write the
-- walk never reaches leaves it answering; a touched forum (a node the walk
-- arrives at) or a touched post (a neighbor its degree counts) makes it
-- decline, and the general executor follows the new labels; too many
-- touched nodes make it decline before walking; after a rebuild it answers
-- again.
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (954107, 'V54Forum', ARRAY['V54Forum'], '{"id": 954107, "title": "M7"}');
SELECT live = built AS w214_epoch_fresh FROM pdb_store_node_epoch;
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);
-- a post of M2 loses its label: M2's degree is 3, the fast path declines
UPDATE pdb_nodes SET node_type = 'V54Other', node_labels = ARRAY['V54Other'] WHERE node_id = 954206;
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);
-- forum M1 loses its label: a node the walk arrives at is touched, the
-- fast path declines
UPDATE pdb_nodes SET node_type = 'V54Other', node_labels = ARRAY['V54Other'] WHERE node_id = 954101;
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);
-- past the cap (10,001 written nodes): it declines before walking
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 954900000 + g, 'V54Post', ARRAY['V54Post'], jsonb_build_object('n', g) FROM generate_series(1, 10001) g;
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);
DELETE FROM pdb_nodes WHERE node_id > 954900000 AND node_type = 'V54Post';
-- rebuilt: the fast path answers, with the new labels
SELECT public.test_store_build() IS NOT NULL AS w214_rebuilt;
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);

-- An edge write does not switch the fast path off until the rebuild.  An
-- edge between nodes off the walk (M6's posts) leaves it answering; an edge
-- at a forum the walk reads (a new post of M3) makes it decline, and the
-- general executor counts the new post.
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES (954198, 954106, 954225, 'V54Contains', '{}');
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (954226, 'V54Post', ARRAY['V54Post'], '{"n": 26}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES (954197, 954103, 954226, 'V54Contains', '{}');
SELECT * FROM pg_temp.v54($$
    MATCH (s:V54Person {id: 954000})-[:V54Knows]-(f:V54Person)<-[:V54Member]-(m:V54Forum)-[:V54Contains]->(p:V54Post)
    RETURN m.id AS forumId, m.title AS title, count(DISTINCT p) AS n
    ORDER BY n DESC, forumId LIMIT 2$$);
DELETE FROM pdb_edges WHERE edge_id IN (954197, 954198);
DELETE FROM pdb_nodes WHERE node_id = 954226;
-- Cleanup (scoped; edges before nodes)
DELETE FROM pdb_edges WHERE edge_type IN ('V54Knows', 'V54Member', 'V54Contains');
DELETE FROM pdb_nodes WHERE node_type IN ('V54Person', 'V54Forum', 'V54Post', 'V54Other');
DELETE FROM pdb_store_hot_properties WHERE node_type = 'V54Forum';
SELECT public.test_store_build() IS NOT NULL AS v54_cleanup_rebuild;

-- A hub of degree 120, anchored by a literal id, with a two-hop
-- count(DISTINCT x) grouped by a property the store does not carry: the
-- tuple-key degree count answers it, and when that declines, the
-- multi-hop expansion that walks the chain in one pass answers.  A decline
-- after the count has built its tables frees them once (a second free
-- would abort the backend at the next memory context reset), and a source
-- written since the build, with pending edges of its own, is counted, not
-- skipped as a node with no edges.  Counters: pdb_count_store_hits() for
-- the degree count, pdb_csr_topo_hits() for the multi-hop expansion's
-- reads of the CSR (compressed sparse row) store.
DELETE FROM pdb_edges WHERE edge_type IN ('W219A', 'W219B');
DELETE FROM pdb_nodes WHERE node_type IN ('W219H', 'W219G', 'W219X');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (917901, 'W219H', ARRAY['W219H'], '{"id": 917901}');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) SELECT 917910000 + g, 'W219G', ARRAY['W219G'], jsonb_build_object('id', 917910000 + g, 'name', 'g' || lpad(g::text, 3, '0')) FROM generate_series(1, 120) g;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) SELECT 917920000 + g, 'W219X', ARRAY['W219X'], jsonb_build_object('id', 917920000 + g) FROM generate_series(1, 30) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) SELECT 917930000 + g, 917901, 917910000 + g, 'W219A' FROM generate_series(1, 120) g;
-- group g reaches x_(g mod 30 + 1) and x_((g + 7) mod 30 + 1); g001 also x_3
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) SELECT 917940000 + g, 917910000 + g, 917920000 + (g % 30) + 1, 'W219B' FROM generate_series(1, 120) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) SELECT 917950000 + g, 917910000 + g, 917920000 + ((g + 7) % 30) + 1, 'W219B' FROM generate_series(1, 120) g;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917960001, 917910001, 917920003, 'W219B');
SELECT public.test_store_build() IS NOT NULL AS w219_built;
SELECT pdb_count_store_hits() AS w219_c0, pdb_csr_topo_hits() AS w219_t0 \gset
-- nothing written since the build: the degree count answers
SELECT pdb_cypher('MATCH (h:W219H {id: 917901})-[:W219A]->(g:W219G)-[:W219B]->(x:W219X) RETURN g.name AS name, count(DISTINCT x) AS n ORDER BY n DESC, name LIMIT 3') AS w219_hub_fresh;
SELECT pdb_count_store_hits() - :w219_c0 AS w219_cs_1;
-- a pending edge at a walked group (g002 -> x3, a second edge to a
-- target it already has): the degree count declines, the multi-hop
-- expansion answers,
-- the counts unchanged, and the backend is still here
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917960002, 917910002, 917920003, 'W219B');
SELECT pdb_cypher('MATCH (h:W219H {id: 917901})-[:W219A]->(g:W219G)-[:W219B]->(x:W219X) RETURN g.name AS name, count(DISTINCT x) AS n ORDER BY n DESC, name LIMIT 3') AS w219_hub_at_group;
SELECT pdb_count_store_hits() - :w219_c0 AS w219_cs_still_1, pdb_csr_topo_hits() - :w219_t0 > 0 AS w219_collapse_served;
-- a group written since the build with four targets, hung on the hub:
-- the base holds no run for it, so the degree count must not count it as
-- a node with no edges; it declines and the new group leads the answer
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES (917910121, 'W219G', ARRAY['W219G'], '{"id": 917910121, "name": "g121"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (917930121, 917901, 917910121, 'W219A'), (917960003, 917910121, 917920001, 'W219B'), (917960004, 917910121, 917920002, 'W219B'), (917960005, 917910121, 917920003, 'W219B'), (917960006, 917910121, 917920004, 'W219B');
SELECT pdb_cypher('MATCH (h:W219H {id: 917901})-[:W219A]->(g:W219G)-[:W219B]->(x:W219X) RETURN g.name AS name, count(DISTINCT x) AS n ORDER BY n DESC, name LIMIT 3') AS w219_hub_new_group;
SELECT pdb_count_store_hits() - :w219_c0 AS w219_cs_still_1b;
-- with the store fast paths off, the general executor agrees
SET plexaridb.count_store_paths = off;
SET plexaridb.expand_csr_topology = off;
SELECT pdb_cypher('MATCH (h:W219H {id: 917901})-[:W219A]->(g:W219G)-[:W219B]->(x:W219X) RETURN g.name AS name, count(DISTINCT x) AS n ORDER BY n DESC, name LIMIT 3') AS w219_hub_rows;
RESET plexaridb.count_store_paths;
RESET plexaridb.expand_csr_topology;
-- after a rebuild the degree count answers the new group from the base
SELECT public.test_store_build() IS NOT NULL AS w219_rebuilt;
SELECT pdb_cypher('MATCH (h:W219H {id: 917901})-[:W219A]->(g:W219G)-[:W219B]->(x:W219X) RETURN g.name AS name, count(DISTINCT x) AS n ORDER BY n DESC, name LIMIT 3') AS w219_hub_rebuilt;
SELECT pdb_count_store_hits() - :w219_c0 AS w219_cs_2;
-- Cleanup (scoped)
DELETE FROM pdb_edges WHERE edge_type IN ('W219A', 'W219B');
DELETE FROM pdb_nodes WHERE node_type IN ('W219H', 'W219G', 'W219X');
SELECT public.test_store_build() IS NOT NULL AS w219_cleanup_rebuild;

-- ============================================================================
-- count(DISTINCT f) over a var-length hop with a destination predicate the
-- store's integer columns cannot decide alone: a caller's parameter (the
-- planner keeps it in a Filter above the expansion as well) and a string
-- property.  The frontier count (a count of the distinct nodes a
-- variable-length walk reaches) walks in the store, applies what the
-- columns decide, and tests each distinct destination once on its node
-- (plexaridb.count_frontier_record_filter); every answer equals the general
-- executor's.  pdb_count_store_hits() counts each frontier count the store
-- answered.
--
-- Fixture (labels W503P, W503Q; ids 950300xx): s knows a, b, x; a knows b,
-- c, d; b knows c, d, s (a second way back to s, so s is a two-hop
-- destination); x is a W503Q.  Genders: a female, b male, c female, d 1
-- (a number), e (written after the build) female.  Person.id is an int64
-- index.
-- ============================================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (95030001, 'W503P', ARRAY['W503P'], '{"id": 1, "gender": "male"}'),
 (95030002, 'W503P', ARRAY['W503P'], '{"id": 2, "gender": "female"}'),
 (95030003, 'W503P', ARRAY['W503P'], '{"id": 3, "gender": "male"}'),
 (95030004, 'W503P', ARRAY['W503P'], '{"id": 4, "gender": "female"}'),
 (95030005, 'W503P', ARRAY['W503P'], '{"id": 5, "gender": 1}'),
 (95030009, 'W503Q', ARRAY['W503Q'], '{"id": 9, "gender": "female"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (950310001, 95030001, 95030002, 'W503K'),
 (950310002, 95030001, 95030003, 'W503K'),
 (950310003, 95030001, 95030009, 'W503K'),
 (950310004, 95030002, 95030003, 'W503K'),
 (950310005, 95030002, 95030004, 'W503K'),
 (950310006, 95030002, 95030005, 'W503K'),
 (950310007, 95030003, 95030004, 'W503K'),
 (950310008, 95030003, 95030005, 'W503K'),
 (950310009, 95030003, 95030001, 'W503K');
SELECT pdb_store_register_node_index('W503P', 'id', 'int64');
SELECT public.test_store_build() IS NOT NULL AS w503_built;

-- each form: the count, then whether the store answered it, then the
-- general executor's count with the store fast paths off
CREATE TEMP TABLE w503_q (k int, q text, p jsonb);
INSERT INTO w503_q VALUES
 (1, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.id <> $seed RETURN count(DISTINCT f) AS c', '{"seed": 1}'),
 (2, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.id <> $seed AND f.gender = ''female'' RETURN count(DISTINCT f) AS c', '{"seed": 1}'),
 (3, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.gender = $g RETURN count(DISTINCT f) AS c', '{"seed": 1, "g": "female"}'),
 (4, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.gender STARTS WITH ''fe'' OR f.gender = 1 RETURN count(DISTINCT f) AS c', '{"seed": 1}'),
 (5, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.id <> $seed RETURN count(DISTINCT f) AS c', '{"seed": "1"}'),
 (6, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.gender IS NULL OR f.gender <> ''male'' RETURN count(DISTINCT f) AS c', '{"seed": 1}'),
 (7, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f:W503P) WHERE f.gender = s.gender RETURN count(DISTINCT f) AS c', '{"seed": 1}'),
 (8, 'MATCH (s:W503P {id: $seed})-[:W503K*1..2]-(f) WHERE f.gender = ''female'' RETURN count(DISTINCT f) AS c', '{"seed": 1}');
CREATE TEMP TABLE w503_r (phase text, k int, c text, served boolean, rows_c text);
CREATE FUNCTION pg_temp.w503_run(phase text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; h0 bigint; v text; w text;
BEGIN
  FOR r IN SELECT * FROM w503_q ORDER BY k LOOP
    h0 := plexaridb.pdb_count_store_hits();
    SELECT x::text INTO v FROM plexaridb.pdb_cypher(r.q, r.p) x;
    INSERT INTO w503_r VALUES (phase, r.k, v, plexaridb.pdb_count_store_hits() > h0, NULL);
    PERFORM set_config('plexaridb.count_frontier_record_filter', 'off', true);
    PERFORM set_config('plexaridb.count_store_paths', 'off', true);
    SELECT x::text INTO w FROM plexaridb.pdb_cypher(r.q, r.p) x;
    PERFORM set_config('plexaridb.count_frontier_record_filter', 'on', true);
    PERFORM set_config('plexaridb.count_store_paths', 'on', true);
    UPDATE w503_r SET rows_c = w WHERE w503_r.phase = w503_run.phase AND w503_r.k = r.k;
  END LOOP;
END $$;
SELECT pg_temp.w503_run('built');
-- the switch off: form 1, whose parameter predicate the columns cannot
-- decide alone, is not answered by the store
SET plexaridb.count_frontier_record_filter = off;
SELECT k, plexaridb.pdb_count_store_hits() AS h FROM w503_q WHERE k = 1 \gset w503_
SELECT pdb_cypher(q, p) AS w503_off_1 FROM w503_q WHERE k = 1;
SELECT plexaridb.pdb_count_store_hits() - :w503_h AS w503_off_served;
RESET plexaridb.count_frontier_record_filter;
-- a property written since the build (d becomes "female"): read through
-- the statement's view
UPDATE pdb_nodes SET properties = '{"id": 5, "gender": "female"}' WHERE node_id = 95030005;
SELECT pg_temp.w503_run('prop_written');
-- a node and an edge written since the build: e (female) known by c
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (95030006, 'W503P', ARRAY['W503P'], '{"id": 6, "gender": "female"}');
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
 (950310010, 95030003, 95030006, 'W503K');
SELECT pg_temp.w503_run('node_written');
SELECT phase, k, c, served, c = rows_c AS same FROM w503_r ORDER BY phase DESC, k;
-- Cleanup (scoped)
DROP TABLE w503_q, w503_r;
DELETE FROM pdb_edges WHERE edge_type = 'W503K';
DELETE FROM pdb_nodes WHERE node_type IN ('W503P', 'W503Q');
DELETE FROM pdb_store_node_columns WHERE node_type = 'W503P';
SELECT public.test_store_build() IS NOT NULL AS w503_cleanup_rebuild;
