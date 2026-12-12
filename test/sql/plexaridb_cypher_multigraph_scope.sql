-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- PlexariDB Cypher multi-graph scope regression test
--
-- Holds how a Cypher statement sees the graph it runs in:
--   - A node belongs to one or many graphs through pdb_node_graphs (a
--     junction table).  pdb_nodes.graph_id records the graph that created
--     the node; it is advisory, not the set of graphs that see the node.
--   - An edge is visible in graph X exactly when both its endpoints belong
--     to X.  pdb_edge_scope materializes that intersection;
--     pdb_edges.graph_id is advisory too.
--
-- Cypher's MATCH joins against pdb_node_graphs and pdb_edge_scope, never a
-- predicate such as
--   "n.graph_id = $current"   /   "e.graph_id = $current"
-- which would be wrong: a node added to a non-default graph still has
-- pdb_nodes.graph_id = 1, so that predicate would miss it.
--
-- Labels use the V922 prefix so they cannot collide with other tests' rows.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file

SET client_min_messages TO warning;

-- Scoped cleanup (do not touch other tests' data). Wrap in DO so the
-- drops swallow "graph does not exist" on first run cleanly.
DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922999 OR node_type = 'V922S';
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'v922_alpha') THEN
        PERFORM pdb_drop_graph('v922_alpha'::text, true);
    END IF;
    IF EXISTS (SELECT 1 FROM pdb_graphs WHERE graph_name = 'v922_beta') THEN
        PERFORM pdb_drop_graph('v922_beta'::text, true);
    END IF;
END $$;

-- Isolation: this test asserts that pdb_create_graph('v922_alpha') and
-- pdb_create_graph('v922_beta') return graph_id 2 and 3 (the first two
-- non-default graphs).  Drop any non-default graphs left over from prior
-- tests in the same schedule and resync the sequence so nextval starts
-- at 2.  Default graph (id=1) is preserved.
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT graph_name FROM pdb_graphs
              WHERE graph_id > 1 AND graph_name <> 'default'
    LOOP
        PERFORM pdb_drop_graph(r.graph_name::text, true);
    END LOOP;
END $$;
SELECT setval('pdb_graphs_graph_id_seq', 1);

RESET client_min_messages;

-- ----------------------------------------------------------------------------
-- Setup: two graphs with shared node identity
--
--   v922_alpha: Anna, Bob, Carol      (edges: anna_bob, bob_carol)
--   v922_beta:  Bob,  Carol, Dave     (edges: bob_carol, carol_dave)
--
-- Bob and Carol are in BOTH graphs (and default). Anna is only in alpha.
-- Dave is only in beta. The bob_carol edge is visible in BOTH because
-- both endpoints belong to both graphs.
-- ----------------------------------------------------------------------------

SELECT pdb_create_graph('v922_alpha') AS alpha_id;
SELECT pdb_create_graph('v922_beta')  AS beta_id;

INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
VALUES
    (922000, 'V922Person', '{"name":"Anna"}'::jsonb,  1, ARRAY['V922Person']),
    (922001, 'V922Person', '{"name":"Bob"}'::jsonb,   1, ARRAY['V922Person']),
    (922002, 'V922Person', '{"name":"Carol"}'::jsonb, 1, ARRAY['V922Person']),
    (922003, 'V922Person', '{"name":"Dave"}'::jsonb,  1, ARRAY['V922Person']);

-- Add the nodes to their graphs (pdb_add_node_to_graph also updates
-- pdb_edge_scope).
SELECT pdb_add_node_to_graph(922000, 'v922_alpha');
SELECT pdb_add_node_to_graph(922001, 'v922_alpha');
SELECT pdb_add_node_to_graph(922002, 'v922_alpha');
SELECT pdb_add_node_to_graph(922001, 'v922_beta');
SELECT pdb_add_node_to_graph(922002, 'v922_beta');
SELECT pdb_add_node_to_graph(922003, 'v922_beta');

-- Anna and Dave leave the default graph, so the default-graph counts
-- below are Bob and Carol alone.
SELECT pdb_remove_node_from_graph(922000, 'default');
SELECT pdb_remove_node_from_graph(922003, 'default');

-- The membership of each person, as the setup intends.
SELECT n.properties->>'name' AS person,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_node_graphs_of(n.node_id) g) AS in_graphs
  FROM pdb_nodes n
  WHERE n.node_id BETWEEN 922000 AND 922999
  ORDER BY person;

-- Three edges.  A trigger on the edge table fills pdb_edge_scope.
SELECT pdb_create_edge(922000, 922001, 'V922_KNOWS', '{"label":"anna_bob"}'::jsonb);
SELECT pdb_create_edge(922001, 922002, 'V922_KNOWS', '{"label":"bob_carol"}'::jsonb);
SELECT pdb_create_edge(922002, 922003, 'V922_KNOWS', '{"label":"carol_dave"}'::jsonb);

-- The graphs each edge is visible in.
SELECT e.properties->>'label' AS edge,
       (SELECT string_agg(g, ',' ORDER BY g) FROM pdb_edge_graphs_of(e.edge_id) g) AS visible_in
  FROM pdb_edges e
  WHERE e.edge_type = 'V922_KNOWS'
  ORDER BY edge;

-- ----------------------------------------------------------------------------
-- Cypher MATCH scopes by pdb_node_graphs and pdb_edge_scope, not by
-- pdb_nodes.graph_id or pdb_edges.graph_id.
-- ----------------------------------------------------------------------------

-- ALPHA contract: Cypher MATCH (n:V922Person) should return Anna, Bob, Carol.
SET plexaridb.current_graph = 'v922_alpha';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) RETURN n.name AS name ORDER BY name'
);
-- Contract: 3 rows (Anna, Bob, Carol).
-- A MATCH that filtered on pdb_nodes.graph_id would return no rows.

-- ALPHA contract: 1-hop expand should return anna_bob and bob_carol.
SET plexaridb.current_graph = 'v922_alpha';
SELECT * FROM pdb_cypher(
    'MATCH (a:V922Person)-[r:V922_KNOWS]->(b:V922Person) '
    'RETURN a.name AS from_n, b.name AS to_n, r.label AS edge ORDER BY edge'
);
-- Contract: 2 rows (anna_bob, bob_carol).
-- A MATCH that filtered on pdb_edges.graph_id = 1 would return all three.

-- BETA contract: nodes should return Bob, Carol, Dave.
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) RETURN n.name AS name ORDER BY name'
);
-- Contract: 3 rows (Bob, Carol, Dave).

-- BETA contract: 1-hop expand returns bob_carol and carol_dave.
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (a:V922Person)-[r:V922_KNOWS]->(b:V922Person) '
    'RETURN a.name AS from_n, b.name AS to_n, r.label AS edge ORDER BY edge'
);
-- Contract: 2 rows (bob_carol, carol_dave).

-- ALPHA negative: anna_bob NOT visible in beta.
SET plexaridb.current_graph = 'v922_beta';
SELECT count(*) AS anna_bob_in_beta_count FROM pdb_cypher(
    'MATCH (a:V922Person)-[r:V922_KNOWS]->(b:V922Person) '
    'WHERE r.label = ''anna_bob'' RETURN r'
);
-- Contract: 0.

-- BETA negative: carol_dave NOT visible in alpha.
SET plexaridb.current_graph = 'v922_alpha';
SELECT count(*) AS carol_dave_in_alpha_count FROM pdb_cypher(
    'MATCH (a:V922Person)-[r:V922_KNOWS]->(b:V922Person) '
    'WHERE r.label = ''carol_dave'' RETURN r'
);
-- Contract: 0.

-- ----------------------------------------------------------------------------
-- Aggregation contract: count(*) honors scope
-- ----------------------------------------------------------------------------

-- ALPHA: 3 V922Person nodes
SET plexaridb.current_graph = 'v922_alpha';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) RETURN count(n) AS cnt'
);
-- Contract: {"cnt": 3}

-- BETA: 3 V922Person nodes (Bob and Carol overlap, but each is one membership)
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) RETURN count(n) AS cnt'
);
-- Contract: {"cnt": 3}

-- DEFAULT: only Bob and Carol (Anna was removed; Dave was removed)
SET plexaridb.current_graph = 'default';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) RETURN count(n) AS cnt'
);
-- Contract: {"cnt": 2}

-- ----------------------------------------------------------------------------
-- Property-filter pushdown contract: WHERE clause honors scope
-- ----------------------------------------------------------------------------

-- ALPHA: Anna by name is reachable
SET plexaridb.current_graph = 'v922_alpha';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) WHERE n.name = ''Anna'' RETURN n.name AS name'
);
-- Contract: 1 row {"name": "Anna"}

-- BETA: Anna is NOT in beta — should return 0 rows
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) WHERE n.name = ''Anna'' RETURN n.name AS name'
);
-- Contract: 0 rows

-- DEFAULT: Anna is NOT in default — should return 0 rows
SET plexaridb.current_graph = 'default';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person) WHERE n.name = ''Anna'' RETURN n.name AS name'
);
-- Contract: 0 rows

-- ----------------------------------------------------------------------------
-- Inline-pattern property contract: MATCH (n {name:'X'}) honors scope
-- ----------------------------------------------------------------------------

-- BETA: Bob via inline pattern (Bob is in beta — should find him)
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person {name: ''Bob''}) RETURN n.name AS name'
);
-- Contract: 1 row {"name": "Bob"}

-- BETA: Anna via inline pattern (Anna is NOT in beta)
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (n:V922Person {name: ''Anna''}) RETURN n.name AS name'
);
-- Contract: 0 rows

-- ----------------------------------------------------------------------------
-- Variable-length expand contract: -[*N..M]-> honors scope
-- ----------------------------------------------------------------------------
-- Edge layout reminder:
--   anna_bob   visible only in alpha
--   bob_carol  visible in alpha AND beta (and default)
--   carol_dave visible only in beta
-- So Anna-->Bob-->Carol is a valid 2-hop chain in alpha.
-- And Bob-->Carol-->Dave is a valid 2-hop chain in beta.

-- ALPHA: 2-hop from Anna reaches Carol (via Bob)
SET plexaridb.current_graph = 'v922_alpha';
SELECT * FROM pdb_cypher(
    'MATCH (a:V922Person {name:''Anna''})-[:V922_KNOWS*2..2]->(c:V922Person) '
    'RETURN c.name AS reached'
);
-- Contract: {"reached": "Carol"}

-- BETA: 2-hop from Bob reaches Dave (via Carol)
SET plexaridb.current_graph = 'v922_beta';
SELECT * FROM pdb_cypher(
    'MATCH (a:V922Person {name:''Bob''})-[:V922_KNOWS*2..2]->(d:V922Person) '
    'RETURN d.name AS reached'
);
-- Contract: {"reached": "Dave"}

-- BETA negative: 2-hop from Bob in beta does NOT reach Anna
-- (Anna is unreachable from Bob in beta — anna_bob edge isn't in beta scope)
SET plexaridb.current_graph = 'v922_beta';
SELECT count(*) AS reaches_anna FROM pdb_cypher(
    'MATCH (a:V922Person {name:''Bob''})-[:V922_KNOWS*1..3]->(p:V922Person) '
    'WHERE p.name = ''Anna'' RETURN p'
);
-- Contract: 0

-- ALPHA negative: 2-hop from Bob in alpha does NOT reach Dave
-- (Dave isn't in alpha at all)
SET plexaridb.current_graph = 'v922_alpha';
SELECT count(*) AS reaches_dave FROM pdb_cypher(
    'MATCH (a:V922Person {name:''Bob''})-[:V922_KNOWS*1..3]->(p:V922Person) '
    'WHERE p.name = ''Dave'' RETURN p'
);
-- Contract: 0

-- ----------------------------------------------------------------------------
-- The store under a named graph: the same answers with the store and without
--
-- The graph store holds every row of the database, whatever graph it belongs
-- to.  Each store tier must therefore decline, or filter by membership, when
-- the statement runs in a named graph.  This section runs each graph
-- algorithm and the Cypher shapes that store tiers serve in a named graph
-- that holds a strict subset of the stored rows, once with the store built
-- (as the superuser) and once with every store reader declining (as a role
-- that row security applies to, through policies that admit every row), and
-- requires the two runs to agree.  A store tier that answered for the whole
-- stored graph would differ here.
--
-- The default graph holds a directed four-cycle of V922S nodes; the named
-- graph v922_sub holds two of them, the one edge between them, and two
-- nodes of its own.
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SELECT pdb_create_graph('v922_sub') IS NOT NULL AS sub_created;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (922901, 'V922S', ARRAY['V922S'], '{"id": 1}'),
  (922902, 'V922S', ARRAY['V922S'], '{"id": 2}'),
  (922903, 'V922S', ARRAY['V922S'], '{"id": 3}'),
  (922904, 'V922S', ARRAY['V922S'], '{"id": 4}');
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES
  (922901, 922902, 'V922_RING'), (922902, 922903, 'V922_RING'),
  (922903, 922904, 'V922_RING'), (922904, 922901, 'V922_RING');
INSERT INTO pdb_node_graphs (node_id, graph_id)
  SELECT n, (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'v922_sub')
  FROM unnest(ARRAY[922901, 922902]::bigint[]) AS n;
INSERT INTO pdb_edge_scope (edge_id, graph_id)
  SELECT e.edge_id, g.graph_id
  FROM pdb_edges e, pdb_graphs g
  WHERE g.graph_name = 'v922_sub'
    AND e.from_node = 922901 AND e.to_node = 922902
    AND NOT EXISTS (SELECT 1 FROM pdb_edge_scope s
                    WHERE s.edge_id = e.edge_id AND s.graph_id = g.graph_id);
SET plexaridb.current_graph = 'v922_sub';
SELECT * FROM pdb_cypher(
    'CREATE (:V922S {id: 5})-[:V922_OWN]->(:V922S {id: 6})');
SET plexaridb.current_graph = 'default';
SELECT public.test_store_build() IS NOT NULL AS sub_store_built;

-- Each probe is a statement whose rows are folded into one text value.
-- Every probe must answer something, so a probe that errors or returns
-- nothing in both runs cannot pass by comparing two empty answers.
CREATE TABLE v922_store_probe (name text PRIMARY KEY, sql text NOT NULL);
INSERT INTO v922_store_probe VALUES
  ('cypher nodes',      $q$SELECT * FROM pdb_cypher('MATCH (n) RETURN count(n) AS c')$q$),
  ('cypher rels',       $q$SELECT * FROM pdb_cypher('MATCH ()-[r]->() RETURN count(r) AS c')$q$),
  ('cypher typed',      $q$SELECT * FROM pdb_cypher('MATCH (a)-[:V922_RING]->(b) RETURN count(*) AS c')$q$),
  ('cypher label',      $q$SELECT * FROM pdb_cypher('MATCH (n:V922S) RETURN count(n) AS c')$q$),
  ('cypher label hop',  $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-->(b) RETURN count(b) AS c')$q$),
  ('cypher undirected', $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-[r]-(b) RETURN count(*) AS c')$q$),
  ('cypher two hops',   $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-->()-->(c) RETURN count(*) AS c')$q$),
  ('cypher distinct',   $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-->()-->(c) RETURN count(DISTINCT c) AS c')$q$),
  ('cypher var length', $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-[*1..3]->(b) RETURN count(DISTINCT b) AS c')$q$),
  ('cypher var rows',   $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-[:V922_RING*1..4]->(b) RETURN count(*) AS c')$q$),
  ('cypher comprehension', $q$SELECT * FROM pdb_cypher('MATCH (a:V922S) RETURN sum(size([(a)-->(x) | x])) AS c')$q$),
  ('cypher exists',     $q$SELECT * FROM pdb_cypher('MATCH (a:V922S) WHERE EXISTS { (a)-->() } RETURN count(a) AS c')$q$),
  ('cypher count sub',  $q$SELECT * FROM pdb_cypher('MATCH (a:V922S) RETURN sum(COUNT { (a)-->() }) AS c')$q$),
  ('cypher optional',   $q$SELECT * FROM pdb_cypher('MATCH (a:V922S) OPTIONAL MATCH (a)-->(b)-->(c) RETURN count(a) AS a, count(c) AS c')$q$),
  ('cypher degree',     $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-[r]->() RETURN a.id AS k, count(r) AS d ORDER BY d DESC, k LIMIT 5')$q$),
  ('cypher top k',      $q$SELECT * FROM pdb_cypher('MATCH (a:V922S)-->(b) RETURN b.id AS b ORDER BY b DESC LIMIT 3')$q$),
  ('cypher shortest',   $q$SELECT * FROM pdb_cypher('MATCH (a:V922S {id: 1}), (b:V922S) WHERE b.id <> 1 OPTIONAL MATCH p = shortestPath((a)-[*]->(b)) RETURN b.id AS b, length(p) AS l ORDER BY b')$q$),
  ('cypher bound walk', $q$SELECT * FROM pdb_cypher('MATCH (a:V922S {id: 1})-[*1..4]->(b) RETURN count(*) AS c')$q$),
  ('cypher type count', $q$SELECT * FROM pdb_cypher('MATCH ()-[r:V922_RING]->() RETURN count(r) AS c')$q$),
  ('cypher label pair', $q$SELECT * FROM pdb_cypher('MATCH (n:V922S)-[:V922_RING]->(m:V922S) RETURN count(*) AS c')$q$),
  ('cypher id probe',   $q$SELECT n, c FROM generate_series(1, 6) AS n, LATERAL pdb_cypher('MATCH (x:V922S {id: $n}) RETURN count(x) AS c', jsonb_build_object('n', n)) AS c$q$),
  ('cypher id hop',     $q$SELECT * FROM pdb_cypher('MATCH (a:V922S {id: 1})-->(b) RETURN b.id AS b')$q$),
  ('pageRank',          $q$SELECT count(*), round(sum(pagerank_score)::numeric, 4) FROM pdb_pagerank(0.85, 20, 100)$q$),
  ('wcc',               $q$SELECT count(*), count(DISTINCT component_id) FROM pdb_connected_components()$q$),
  ('articleRank',       $q$SELECT count(*), round(sum(article_rank)::numeric, 4) FROM pdb_article_rank()$q$),
  ('degree',            $q$SELECT count(*), round(sum(degree_score)::numeric, 4) FROM pdb_degree_centrality('both', 100)$q$),
  ('betweenness',       $q$SELECT count(*), round(sum(centrality_score)::numeric, 4) FROM pdb_betweenness_centrality(100)$q$),
  ('closeness',         $q$SELECT count(*), round(sum(centrality_score)::numeric, 4) FROM pdb_closeness_centrality(100)$q$),
  ('triangleCount',     $q$SELECT pdb_triangle_count(), 'counted'$q$),
  ('knn',               $q$SELECT count(*), count(DISTINCT node_id) FROM pdb_knn_graph(5)$q$),
  ('node2vec',          $q$SELECT count(DISTINCT node_id), min(node_id) FROM pdb_node2vec_walks()$q$),
  ('scc',               $q$SELECT count(*), count(DISTINCT component_id) FROM pdb_strongly_connected_components(ARRAY[922901, 922902, 922903, 922904]::bigint[])$q$),
  ('eigenvector',       $q$SELECT count(*), round(sum(centrality)::numeric, 3) FROM pdb_eigenvector_centrality(ARRAY[922901, 922902, 922903, 922904]::bigint[])$q$),
  ('labelPropagation',  $q$SELECT count(*), count(DISTINCT community_id) FROM pdb_label_propagation_communities(ARRAY[922901, 922902, 922903, 922904]::bigint[])$q$),
  ('harmonic',          $q$SELECT count(*), round(sum(harmonic_centrality)::numeric, 3) FROM pdb_harmonic_centrality(ARRAY[922901, 922902, 922903, 922904]::bigint[])$q$),
  ('louvain',           $q$SELECT count(*), count(DISTINCT community_id) FROM pdb_louvain_communities(ARRAY[922901, 922902, 922903, 922904]::bigint[])$q$),
  ('leiden',            $q$SELECT count(*), count(DISTINCT community_id) FROM pdb_leiden_communities(ARRAY[922901, 922902, 922903, 922904]::bigint[])$q$);

CREATE TABLE v922_store_answer (run text, name text, answer text,
                                PRIMARY KEY (run, name));
-- Runs every probe in the caller's role, keeping the error text as the
-- answer when a probe raises, so that both runs are always recorded.
CREATE FUNCTION v922_store_run(p_run text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE
  p record;
  a text;
BEGIN
  FOR p IN SELECT name, sql FROM v922_store_probe ORDER BY name LOOP
    BEGIN
      EXECUTE format('SELECT string_agg(x::text, %L ORDER BY x::text) FROM (%s) AS x',
                     ' | ', p.sql) INTO a;
    EXCEPTION WHEN OTHERS THEN
      a := 'ERROR: ' || SQLERRM;
    END;
    INSERT INTO v922_store_answer VALUES (p_run, p.name, coalesce(a, '(no rows)'));
  END LOOP;
END $f$;

SET client_min_messages TO warning;
DROP ROLE IF EXISTS v922_store_off;
RESET client_min_messages;
CREATE ROLE v922_store_off;
GRANT USAGE ON SCHEMA plexaridb TO v922_store_off;
GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO v922_store_off;
GRANT INSERT ON v922_store_answer TO v922_store_off;
GRANT SELECT ON v922_store_probe TO v922_store_off;

SET plexaridb.current_graph = 'v922_sub';
SELECT loaded AS store_serves_named_graph_run
FROM pdb_graph_store_health();
SELECT v922_store_run('store');
-- The trail estimator reads only the store, which holds the default
-- graph's adjacency: in a named graph it declines (answers NULL), as
-- graph_store_is_loaded() compares the store's graph with the current one.
SELECT pdb_varexpand_trail_floor(922901, 1, 3, 'out', NULL) IS NULL
  AS trail_floor_declines_in_named_graph;

-- Row security that admits every row: the answers cannot change, but every
-- store reader now declines for the role, so the SQL forms answer.
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload ENABLE ROW LEVEL SECURITY;
CREATE POLICY v922_every_row ON pdb_nodes USING (true);
CREATE POLICY v922_every_row ON pdb_edges_topology USING (true);
CREATE POLICY v922_every_row ON pdb_edge_payload USING (true);
SET ROLE v922_store_off;
-- The store refuses this role outright.
SELECT count(*) FROM pdb_graph_store_bfs(922901, 1);
SELECT v922_store_run('sql');
RESET ROLE;
DROP POLICY v922_every_row ON pdb_nodes;
DROP POLICY v922_every_row ON pdb_edges_topology;
DROP POLICY v922_every_row ON pdb_edge_payload;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
ALTER TABLE pdb_edge_payload DISABLE ROW LEVEL SECURITY;

-- The answers in the named graph, as the store gave them.
SELECT name, answer FROM v922_store_answer WHERE run = 'store' ORDER BY name;
-- Every probe ran in both runs and answered something.
SELECT count(*) AS probes,
       count(*) FILTER (WHERE s.answer LIKE 'ERROR:%' OR s.answer = '(no rows)')
         AS probes_without_answer
FROM v922_store_answer s WHERE s.run = 'store';
-- The store and the SQL forms agree on every probe.
SELECT s.name, s.answer AS with_store, q.answer AS without_store
FROM v922_store_answer s
FULL JOIN (SELECT * FROM v922_store_answer WHERE run = 'sql') q USING (name)
WHERE s.run = 'store' AND s.answer IS DISTINCT FROM q.answer
ORDER BY 1;
-- Contract: no rows

DROP FUNCTION v922_store_run(text);
DROP TABLE v922_store_answer;
DROP TABLE v922_store_probe;
DROP OWNED BY v922_store_off;
DROP ROLE v922_store_off;

-- ----------------------------------------------------------------------------
-- Cleanup
-- ----------------------------------------------------------------------------
SET plexaridb.current_graph = 'default';
SET client_min_messages TO warning;

DELETE FROM pdb_edges WHERE edge_type IN ('V922_KNOWS', 'V922_RING', 'V922_OWN');
DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922999 OR node_type = 'V922S';
SELECT pdb_drop_graph('v922_alpha'::text, true);
SELECT pdb_drop_graph('v922_beta'::text, true);
SELECT pdb_drop_graph('v922_sub'::text, true);

RESET client_min_messages;
