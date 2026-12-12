-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: ANN search plan generation
-- With plexaridb.optimizer_vector_search on, the optimizer routes
-- ORDER BY cosineSimilarity/euclideanDistance ... LIMIT k to the search over
-- the stored embeddings (pdb_vector_search).  The switch is off by default:
-- the search ranks each node's stored embedding, not the property the query
-- names.  Test 12 pins the defaults, where the property ranks.

-- Helper: strip est-rows from Cypher EXPLAIN output for deterministic tests.
-- Same shape used in plexaridb_cache_isolation.sql, plexaridb_array_index_opt.sql,
-- and others; declared per-test because pg_regress doesn't share session state.
CREATE OR REPLACE FUNCTION _test_cypher_explain(q text) RETURNS SETOF jsonb
LANGUAGE SQL AS $$
    SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g')::jsonb
    FROM pdb_cypher(q) AS r;
$$;

---------------------------------------------------
-- Setup: Create test nodes with vector embeddings
---------------------------------------------------
DELETE FROM pdb_edges WHERE from_node >= 950000;
DELETE FROM pdb_nodes WHERE node_id >= 950000;

INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES
    (950001, 'VecTest', '{"name":"alpha"}'::jsonb, ARRAY['VecTest']),
    (950002, 'VecTest', '{"name":"beta"}'::jsonb, ARRAY['VecTest']),
    (950003, 'VecTest', '{"name":"gamma"}'::jsonb, ARRAY['VecTest']),
    (950004, 'VecTest', '{"name":"delta"}'::jsonb, ARRAY['VecTest']),
    (950005, 'VecTest', '{"name":"epsilon"}'::jsonb, ARRAY['VecTest']);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (950001, ARRAY[1.0, 0.0, 0.0]::real[]),
    (950002, ARRAY[0.0, 1.0, 0.0]::real[]),
    (950003, ARRAY[0.0, 0.0, 1.0]::real[]),
    (950004, ARRAY[0.7, 0.7, 0.0]::real[]),
    (950005, ARRAY[0.5, 0.5, 0.5]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

---------------------------------------------------
-- Tests 1-11 are stored-embedding tests, run with the search switched on.
-- VecTest's nodes carry no vector property, so the search ranks them by
-- their stored embeddings alone; Vec293's and V328V's carry the same
-- vector as a property and as a stored embedding.
---------------------------------------------------
SET plexaridb.optimizer_vector_search = on;

---------------------------------------------------
-- Test 1: EXPLAIN shows AnnSearch plan node for cosine DESC
---------------------------------------------------
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [0.9, 0.1, 0.0]) DESC LIMIT 3');

---------------------------------------------------
-- Test 2: Cosine similarity - correct top-3 results
---------------------------------------------------
SELECT pdb_cypher('MATCH (n:VecTest) RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [0.9, 0.1, 0.0]) DESC LIMIT 3');

---------------------------------------------------
-- Test 3: EXPLAIN shows AnnSearch for euclidean ASC
---------------------------------------------------
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) RETURN n.name ORDER BY euclideanDistance(n.vector_embedding, [1.0, 0.0, 0.0]) ASC LIMIT 2');

---------------------------------------------------
-- Test 4: Limit 1 - single result (cosine)
---------------------------------------------------
SELECT pdb_cypher('MATCH (n:VecTest) RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [0.0, 1.0, 0.0]) DESC LIMIT 1');

---------------------------------------------------
-- Test 5: Different query vector
---------------------------------------------------
SELECT pdb_cypher('MATCH (n:VecTest) RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [0.0, 0.0, 1.0]) DESC LIMIT 2');

---------------------------------------------------
-- Test 6: Without LIMIT - should NOT use AnnSearch
---------------------------------------------------
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC');

---------------------------------------------------
-- Test 7: Wrong sort direction - should NOT use AnnSearch
-- (cosine ASC = least similar, not optimizable)
---------------------------------------------------
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) ASC LIMIT 3');

---------------------------------------------------
-- Test 8: Euclidean DESC - should NOT use AnnSearch
-- (euclidean DESC = farthest, not optimizable)
---------------------------------------------------
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) RETURN n.name ORDER BY euclideanDistance(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3');

---------------------------------------------------
-- Test 9: the vector search replaces the scan only when the Sort's n is
-- the scanned n.  A WITH that hands n on keeps AnnSearch; one that renames
-- it (the scanned node becomes d, n a map with its own vector) does not,
-- and the rows are ranked by the map's vector: gamma, beta, delta (the
-- nodes' own embeddings would rank alpha, delta, epsilon first).
---------------------------------------------------
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) WITH n RETURN n.name ORDER BY cosineSimilarity(n.vector_embedding, [0.9, 0.1, 0.0]) DESC LIMIT 3');
SELECT _test_cypher_explain('EXPLAIN MATCH (n:VecTest) WITH n AS d, {vector_embedding: CASE n.name WHEN ''beta'' THEN [1.0, 0.0, 0.0] WHEN ''gamma'' THEN [0.9, 0.1, 0.0] WHEN ''delta'' THEN [0.5, 0.5, 0.0] ELSE [0.0, 0.0, 1.0] END} AS n RETURN d.name ORDER BY cosineSimilarity(n.vector_embedding, [0.9, 0.1, 0.0]) DESC LIMIT 3');
SELECT pdb_cypher('MATCH (n:VecTest) WITH n AS d, {vector_embedding: CASE n.name WHEN ''beta'' THEN [1.0, 0.0, 0.0] WHEN ''gamma'' THEN [0.9, 0.1, 0.0] WHEN ''delta'' THEN [0.5, 0.5, 0.0] ELSE [0.0, 0.0, 1.0] END} AS n RETURN d.name ORDER BY cosineSimilarity(n.vector_embedding, [0.9, 0.1, 0.0]) DESC LIMIT 3');

---------------------------------------------------
-- Test 10: a Filter between the Sort and the scan.  The vector search
-- returns the k nearest whatever their score, so it stands in for the scan
-- only under a Filter that keeps a prefix of the Sort's order -- the same
-- call and arguments against a constant, on the near side -- and that
-- Filter stays above it.  Any other Filter keeps the scan.  The nodes
-- carry the vector as a property (what the Filter and the Sort read) and
-- as an embedding (what the search reads): alpha 1.0, delta 0.707,
-- epsilon 0.577, beta and gamma 0 by cosine to [-1, 0, 0]; by distance
-- alpha 0, delta 0.76, epsilon 0.87, beta and gamma 1.41.  They lie away
-- from VecTest's vectors, so the k nearest are this test's nodes.
---------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (950101, 'Vec293', ARRAY['Vec293'], '{"name":"alpha","vector_embedding":[-1.0,0.0,0.0]}'::jsonb),
    (950102, 'Vec293', ARRAY['Vec293'], '{"name":"beta","vector_embedding":[0.0,-1.0,0.0]}'::jsonb),
    (950103, 'Vec293', ARRAY['Vec293'], '{"name":"gamma","vector_embedding":[0.0,0.0,-1.0]}'::jsonb),
    (950104, 'Vec293', ARRAY['Vec293'], '{"name":"delta","vector_embedding":[-0.7,-0.7,0.0]}'::jsonb),
    (950105, 'Vec293', ARRAY['Vec293'], '{"name":"epsilon","vector_embedding":[-0.5,-0.5,-0.5]}'::jsonb);
INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT node_id, ARRAY(SELECT jsonb_array_elements_text(properties->'vector_embedding')::real)
  FROM pdb_nodes WHERE node_id BETWEEN 950101 AND 950105
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
-- the Sort's own score over a threshold: searched, the Filter kept; alpha
SELECT _test_cypher_explain('EXPLAIN MATCH (n:Vec293) WHERE cosineSimilarity(n.vector_embedding, [-1.0, 0.0, 0.0]) > 0.9 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [-1.0, 0.0, 0.0]) DESC LIMIT 3');
SELECT pdb_cypher('MATCH (n:Vec293) WHERE cosineSimilarity(n.vector_embedding, [-1.0, 0.0, 0.0]) > 0.9 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [-1.0, 0.0, 0.0]) DESC LIMIT 3');
-- a threshold on another vector: scanned; beta
SELECT _test_cypher_explain('EXPLAIN MATCH (n:Vec293) WHERE cosineSimilarity(n.vector_embedding, [0.0, -1.0, 0.0]) > 0.9 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [-1.0, 0.0, 0.0]) DESC LIMIT 3');
SELECT pdb_cypher('MATCH (n:Vec293) WHERE cosineSimilarity(n.vector_embedding, [0.0, -1.0, 0.0]) > 0.9 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [-1.0, 0.0, 0.0]) DESC LIMIT 3');
-- the far side of the Sort's distance: scanned; beta, gamma
SELECT _test_cypher_explain('EXPLAIN MATCH (n:Vec293) WHERE euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) > 1.0 RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) ASC, n.name ASC LIMIT 3');
SELECT pdb_cypher('MATCH (n:Vec293) WHERE euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) > 1.0 RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) ASC, n.name ASC LIMIT 3');
-- the near side: searched, the Filter kept; alpha, delta
SELECT _test_cypher_explain('EXPLAIN MATCH (n:Vec293) WHERE euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) < 0.8 RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) ASC LIMIT 3');
SELECT pdb_cypher('MATCH (n:Vec293) WHERE euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) < 0.8 RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) ASC LIMIT 3');
-- Written with literal vectors, each call's vector becomes cache
-- parameters of its own (cypher_lit_normalize), and a cached plan must hold
-- for any values they take, so the same-score cases above keep the scan.
-- One parameter in both calls, or the literals kept as written, is the
-- same score provably: searched, the Filter kept; alpha.
SELECT regexp_replace(r::text, '\[est-rows=[0-9]+\]', '[est-rows=N]', 'g') AS v293_param_plan
  FROM pdb_cypher('EXPLAIN MATCH (n:Vec293) WHERE cosineSimilarity(n.vector_embedding, $v) > 0.9 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, $v) DESC LIMIT 3', '{"v": [-1.0, 0.0, 0.0]}'::jsonb) r;
SELECT pdb_cypher('MATCH (n:Vec293) WHERE cosineSimilarity(n.vector_embedding, $v) > 0.9 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, $v) DESC LIMIT 3', '{"v": [-1.0, 0.0, 0.0]}'::jsonb);
SET plexaridb.cypher_lit_normalize = off;
SELECT _test_cypher_explain('EXPLAIN MATCH (n:Vec293) WHERE euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) < 0.85 RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) ASC LIMIT 3');
SELECT pdb_cypher('MATCH (n:Vec293) WHERE euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) < 0.85 RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [-1.0, 0.0, 0.0]) ASC LIMIT 3');
RESET plexaridb.cypher_lit_normalize;
DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 950101 AND 950105;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 950101 AND 950105;

---------------------------------------------------
-- Test 11: the search applies the scan's label and conditions before it
-- chooses the k.  Sixty V328Other nodes lie nearer [1, 0, 0] than every
-- V328V node but alpha, so the first batch of candidates is theirs and the
-- search must take wider batches until k V328V nodes pass.  Every shape is
-- compared with the search off (plexaridb.optimizer_vector_search): the
-- scan and the Sort as written.  A shape too narrow for k to pass runs out
-- the ranking and leaves the answer to the scan; under a tenant or allowed
-- labels the search is not used and the scan answers.
---------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (950201, 'V328V', ARRAY['V328V'], '{"name":"alpha","vector_embedding":[1.0,0.0,0.0],"tenant_id":"t2"}'::jsonb),
    (950202, 'V328V', ARRAY['V328V'], '{"name":"beta","vector_embedding":[0.1,1.0,0.0],"tenant_id":"t1"}'::jsonb),
    (950203, 'V328V', ARRAY['V328V'], '{"name":"gamma","vector_embedding":[0.0,0.1,1.0],"tenant_id":"t1"}'::jsonb),
    (950204, 'V328V', ARRAY['V328V'], '{"name":"delta","vector_embedding":[0.7,0.7,0.0],"tenant_id":"t2"}'::jsonb),
    (950205, 'V328V', ARRAY['V328V'], '{"name":"epsilon","vector_embedding":[0.5,0.5,0.5],"tenant_id":"t1"}'::jsonb);
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 950300 + i, 'V328Other', ARRAY['V328Other'],
       jsonb_build_object('name', 'o' || i, 'vector_embedding', jsonb_build_array(1.0, 0.04 + i * 0.004, 0.0))
  FROM generate_series(1, 60) i;
INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT node_id, ARRAY(SELECT jsonb_array_elements_text(properties->'vector_embedding')::real)
  FROM pdb_nodes WHERE node_id BETWEEN 950201 AND 950205 OR node_id BETWEEN 950301 AND 950360
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
CREATE TEMP TABLE v328_case (n int, shape text, q text);
INSERT INTO v328_case VALUES
 (1, 'plain', $c$MATCH (n:V328V) RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3$c$),
 (2, 'where', $c$MATCH (n:V328V) WHERE n.name <> 'alpha' RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3$c$),
 (3, 'inline', $c$MATCH (n:V328V {name: 'beta'}) RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3$c$),
 (4, 'in_list', $c$MATCH (n:V328V) WHERE n.name IN ['gamma', 'delta'] RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 2$c$),
 (5, 'label_or', $c$MATCH (n:V328V|V328Other) WHERE n.name <> 'o1' RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3$c$),
 (6, 'euclidean', $c$MATCH (n:V328V) WHERE n.name <> 'alpha' RETURN n.name AS name ORDER BY euclideanDistance(n.vector_embedding, [1.0, 0.0, 0.0]) ASC LIMIT 2$c$),
 (7, 'threshold', $c$MATCH (n:V328V) WHERE cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) > 0.6 RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 3$c$);
CREATE FUNCTION pg_temp.v328_rows(q text) RETURNS text LANGUAGE sql AS
$$ SELECT coalesce(string_agg(r->>'name', ', ' ORDER BY o), '') FROM pdb_cypher(q) WITH ORDINALITY t(r, o) $$;
CREATE TEMP TABLE v328_run (n int, shape text, searched bool, rows_on text, rows_off text);
INSERT INTO v328_run
SELECT n, shape, pdb_cypher_explain(q) LIKE '%AnnSearch%', pg_temp.v328_rows(q), NULL FROM v328_case;
SET plexaridb.optimizer_vector_search = off;
UPDATE v328_run r SET rows_off = pg_temp.v328_rows(c.q) FROM v328_case c WHERE c.n = r.n;
SET plexaridb.optimizer_vector_search = on;
SELECT shape, searched, rows_on, rows_on = rows_off AS v328_same_as_scan FROM v328_run ORDER BY n;
-- Under a tenant, and under allowed labels, the scan answers, not the search.
SET plexaridb.tenant_id = 't1';
SELECT pg_temp.v328_rows($c$MATCH (n:V328V) RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 2$c$) AS v328_tenant_t1;
RESET plexaridb.tenant_id;
SET plexaridb.allowed_labels = 'V328Other';
SELECT pg_temp.v328_rows($c$MATCH (n:V328V|V328Other) RETURN n.name AS name ORDER BY cosineSimilarity(n.vector_embedding, [1.0, 0.0, 0.0]) DESC LIMIT 2$c$) AS v328_allowed_other;
RESET plexaridb.allowed_labels;
DROP TABLE v328_case, v328_run;
DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 950201 AND 950205 OR nid BETWEEN 950301 AND 950360;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 950201 AND 950205 OR node_id BETWEEN 950301 AND 950360;
RESET plexaridb.optimizer_vector_search;

---------------------------------------------------
-- Test 12: at the defaults the property ranks.  The search is off by
-- default because it ranks the stored embedding whatever property the
-- query names, and nothing keeps the two equal.  P336's nodes hold them
-- apart: p1's property is [1,0,0] and its stored embedding [0,1,0]; p2 the
-- reverse; p3 has only the property; p4 only the stored embedding; p5 is
-- created through Cypher, with only the property.  By the property's
-- cosine to [1,0,0]: p1 1.0, p3 0.99, p5 0.97, p2 0, p4 none (null, first
-- under DESC and last under ASC, as Cypher orders null).  The search, on,
-- would rank p2 and p4 among the nearest by their stored rows.  The
-- explicit search over the stored embeddings is CALL
-- pdb.vector_search_cypher.
---------------------------------------------------
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (950401, 'P336', ARRAY['P336'], '{"name":"p1","v":[1.0,0.0,0.0]}'::jsonb),
    (950402, 'P336', ARRAY['P336'], '{"name":"p2","v":[0.0,1.0,0.0]}'::jsonb),
    (950403, 'P336', ARRAY['P336'], '{"name":"p3","v":[0.9,0.1,0.0]}'::jsonb),
    (950404, 'P336', ARRAY['P336'], '{"name":"p4"}'::jsonb);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (950401, ARRAY[0.0, 1.0, 0.0]::real[]),
    (950402, ARRAY[1.0, 0.0, 0.0]::real[]),
    (950404, ARRAY[1.0, 0.0, 0.0]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT pdb_cypher('CREATE (:P336 {name: ''p5'', v: [0.8, 0.2, 0.0]})') IS NOT NULL AS p336_created;
SHOW plexaridb.optimizer_vector_search;
CREATE TEMP TABLE p336_case (n int, shape text, q text, want text);
INSERT INTO p336_case VALUES
 (1, 'cosine desc', $c$MATCH (n:P336) RETURN n.name AS name ORDER BY cosineSimilarity(n.v, [1.0, 0.0, 0.0]) DESC LIMIT 3$c$, 'p4, p1, p3'),
 (2, 'euclidean asc', $c$MATCH (n:P336) RETURN n.name AS name ORDER BY euclideanDistance(n.v, [1.0, 0.0, 0.0]) ASC LIMIT 3$c$, 'p1, p3, p5'),
 (3, 'param', $c$MATCH (n:P336) RETURN n.name AS name ORDER BY cosineSimilarity(n.v, $q) DESC LIMIT 3$c$, 'p4, p1, p3'),
 (4, 'with', $c$MATCH (n:P336) WITH n RETURN n.name AS name ORDER BY euclideanDistance(n.v, [1.0, 0.0, 0.0]) ASC LIMIT 2$c$, 'p1, p3');
SELECT n, shape, pdb_cypher_explain(q) NOT LIKE '%AnnSearch%' AS p336_scanned,
       rows, rows = want AS p336_by_property
  FROM (SELECT n, shape, q, want,
               (SELECT coalesce(string_agg(r->>'name', ', ' ORDER BY o), '')
                  FROM pdb_cypher(q, '{"q": [1.0, 0.0, 0.0]}'::jsonb) WITH ORDINALITY t(r, o)) AS rows
          FROM p336_case) c
 ORDER BY n;
DROP TABLE p336_case;
DELETE FROM pdb_node_embeddings WHERE nid BETWEEN 950401 AND 950404;
DELETE FROM pdb_nodes WHERE 'P336' = ANY(node_labels);

-- ====================================================================
-- pdb_vector_search ranking
-- Verifies vector search returns the correct top K sorted by similarity.
-- ====================================================================

-- Setup: 6 nodes with 3D vectors
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
SELECT v.* FROM (VALUES
    (50801, 'V', ARRAY['Vec508'], '{"name":"A"}'::jsonb, 1),
    (50802, 'V', ARRAY['Vec508'], '{"name":"B"}'::jsonb, 1),
    (50803, 'V', ARRAY['Vec508'], '{"name":"C"}'::jsonb, 1),
    (50804, 'V', ARRAY['Vec508'], '{"name":"D"}'::jsonb, 1),
    (50805, 'V', ARRAY['Vec508'], '{"name":"E"}'::jsonb, 1),
    (50806, 'V', ARRAY['Vec508'], '{"name":"F"}'::jsonb, 1))
    AS v (node_id, node_type, node_labels, properties, graph_id)
WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = v.node_id);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (50801, ARRAY[1.0, 0.0, 0.0]::real[]),
    (50802, ARRAY[0.9, 0.1, 0.0]::real[]),
    (50803, ARRAY[0.0, 1.0, 0.0]::real[]),
    (50804, ARRAY[0.0, 0.0, 1.0]::real[]),
    (50805, ARRAY[0.95, 0.05, 0.0]::real[]),
    (50806, ARRAY[0.5, 0.5, 0.0]::real[])
ON CONFLICT (nid) DO NOTHING;

-- vector_search returns top-K results
SELECT count(*) AS topk_count FROM pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 3, 'cosine');

-- Exact match is top result.  Earlier sections of this file hold embeddings
-- too, and more than one node can hold the query vector, so the pin is the top
-- result's embedding, not which of the tied nodes comes first.
SELECT e.embedding = ARRAY[1.0, 0.0, 0.0]::real[] AS top_result_exact
FROM pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 1, 'cosine') r
JOIN pdb_node_embeddings e ON e.nid = r.node_id;

-- The euclidean branch and the unknown-metric guard.
--
-- These live in the TAIL of pdb_vector_search, past the cosine branch
-- every other query here takes.  A function body split across two
-- sql/extension/ files, or truncated mid-function, still builds when the
-- concatenation happens to splice it back together; only a call that
-- reaches the tail shows the body is whole.  Without these two calls
-- nothing would catch a change to the concatenation order or to the
-- text between the halves.
SELECT count(*) AS euclidean_count
FROM pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 3, 'euclidean');

-- The ELSE arm of that same tail.
SELECT pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 3, 'v20_no_such_metric');

-- Results sorted by descending similarity
SELECT CASE
    WHEN (SELECT similarity FROM pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 3, 'cosine') LIMIT 1 OFFSET 0)
      >= (SELECT similarity FROM pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 3, 'cosine') LIMIT 1 OFFSET 1)
    THEN true ELSE false
END AS sorted_desc;

-- Euclidean metric works
SELECT count(*) AS euclidean_count FROM pdb_vector_search(ARRAY[1.0, 0.0, 0.0]::real[], 3, 'euclidean');

-- Cleanup of the 6 nodes
DELETE FROM pdb_nodes WHERE node_id BETWEEN 50801 AND 50806;

-- ==============================================================================
-- pgvector integration
-- ==============================================================================
SELECT pdb_has_pgvector() IS NOT NULL AS has_pgvector_fn;
SELECT pdb_vector_similarity(ARRAY[1,0,0]::real[], ARRAY[1,0,0]::real[], 'cosine') >= 0.99 AS identical_vecs_sim;

---------------------------------------------------
-- Cleanup
---------------------------------------------------
DELETE FROM pdb_nodes WHERE node_id >= 950000;
