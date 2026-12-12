-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Graph, vector, full-text and relational search in one Cypher query
--
-- Vector search (pgvector or PlexariDB's own approximate nearest neighbour
-- (ANN) search), full-text search (pg_search or PostgreSQL's own) and
-- ordinary tables are read as peers of the graph, not as external
-- systems: a single Cypher query reaches all of them under one PostgreSQL
-- snapshot, with no joining in the application.
--
-- This test runs that end to end through pdb_sql(), which lets a Cypher
-- expression read the rows of a SQL query:
--   - relational filter:       pdb_sql('SELECT ... FROM purchases ...')
--   - full-text (tsvector):    pdb_sql('SELECT node_id FROM pdb_fulltext_search_nodes(...)')
--   - vector similarity:       pdb_sql('SELECT node_id FROM pdb_ann_search(...)')
--   - graph traversal:         MATCH (a)-[:KNOWS]->(b)
-- All inside a single pdb_cypher() invocation -> one operator tree,
-- one SPI session, one Postgres snapshot.
--
-- What this test holds:
--   1. Vector embeddings live in a table the PostgreSQL snapshot covers
--      (pdb_node_embeddings.embedding, a REAL[]).
--   2. ANN search runs in the middle of a traversal as a set-returning
--      function (pdb_ann_search), not as a separate index server.
--   3. Full-text search (FTS) over tsvector runs in the middle of a
--      traversal through pdb_fulltext_search_nodes, not as a separate
--      server.
--   4. Ordinary tables join through pdb_sql().

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- The data carries C3_ labels and tables of its own.
DELETE FROM pdb_edges WHERE edge_type = 'C3_KNOWS';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 92000 AND 92020;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 92000 AND 92020;
DROP TABLE IF EXISTS c3_purchases;

-- 6 Persons with a bio (FTS source) and a 3-D embedding (vector source).
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
VALUES
  (92001, 'C3_Person', ARRAY['C3_Person']::text[],
   jsonb_build_object('name', 'alice',
                      'bio',  'machine learning research engineer'), 1),
  (92002, 'C3_Person', ARRAY['C3_Person']::text[],
   jsonb_build_object('name', 'bob',
                      'bio',  'database systems and graph traversal'), 1),
  (92003, 'C3_Person', ARRAY['C3_Person']::text[],
   jsonb_build_object('name', 'carol',
                      'bio',  'product manager with engineering background'), 1),
  (92004, 'C3_Person', ARRAY['C3_Person']::text[],
   jsonb_build_object('name', 'dave',
                      'bio',  'frontend developer and UX enthusiast'), 1),
  (92005, 'C3_Person', ARRAY['C3_Person']::text[],
   jsonb_build_object('name', 'eve',
                      'bio',  'machine learning engineer at AI startup'), 1),
  (92006, 'C3_Person', ARRAY['C3_Person']::text[],
   jsonb_build_object('name', 'frank',
                      'bio',  'systems engineer kernel internals'), 1);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
  (92001, ARRAY[1.0, 0.0, 0.0]::REAL[]),
  (92002, ARRAY[0.9, 0.1, 0.0]::REAL[]),
  (92003, ARRAY[0.0, 1.0, 0.0]::REAL[]),
  (92004, ARRAY[0.0, 0.9, 0.1]::REAL[]),
  (92005, ARRAY[0.95, 0.05, 0.0]::REAL[]),
  (92006, ARRAY[0.1, 0.0, 0.9]::REAL[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- A friendship graph:
--   alice  -> bob, eve, dave
--   bob    -> carol
--   carol  -> dave
--   eve    -> frank
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id) VALUES
  (92100001, 92001, 92002, 'C3_KNOWS', 1),
  (92100002, 92001, 92005, 'C3_KNOWS', 1),
  (92100003, 92001, 92004, 'C3_KNOWS', 1),
  (92100004, 92002, 92003, 'C3_KNOWS', 1),
  (92100005, 92003, 92004, 'C3_KNOWS', 1),
  (92100006, 92005, 92006, 'C3_KNOWS', 1);

-- A relational side-table marking which users have recent purchases.
CREATE TABLE c3_purchases (user_id BIGINT PRIMARY KEY, recent BOOLEAN);
INSERT INTO c3_purchases VALUES
  (92002, TRUE),
  (92003, FALSE),
  (92004, TRUE),
  (92005, TRUE),
  (92006, FALSE);

-- ============================================================================
-- 1. Single hybrid operator tree:
--    starting from alice, follow KNOWS to friends whose bio matches
--    the FTS query "engineer", AND who have a recent purchase.
--    Result must come from one pdb_cypher() call.
-- ============================================================================
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid, cy ->> 'bname' AS bname
FROM pdb_cypher(
  'MATCH (a:C3_Person)-[:C3_KNOWS]->(b)
   WHERE a.name = "alice"
     AND id(b) IN pdb_sql("SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY[''bio''], ''engineer'')")
     AND id(b) IN pdb_sql("SELECT user_id FROM c3_purchases WHERE recent")
   RETURN id(a) AS aid, id(b) AS bid, b.name AS bname'
) AS cy
ORDER BY (cy ->> 'bid')::bigint;

-- The same set computed in three separate steps and joined by hand, as an
-- application without the one-query form would: the results agree.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid, cy ->> 'bname' AS bname
FROM pdb_cypher(
  'MATCH (a:C3_Person {name: "alice"})-[:C3_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid, b.name AS bname'
) AS cy
WHERE ((cy) ->> 'bid')::bigint IN
        (SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY['bio'], 'engineer'))
  AND ((cy) ->> 'bid')::bigint IN
        (SELECT user_id FROM c3_purchases WHERE recent)
ORDER BY (cy ->> 'bid')::bigint;

-- ============================================================================
-- 2. Add vector search: filter friends whose embedding is in
--    the top-3 nearest to a query vector pointing along axis 0
--    (alice/bob/eve cluster).  Combines: graph + ANN + relational.
-- ============================================================================
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid, cy ->> 'bname' AS bname
FROM pdb_cypher(
  'MATCH (a:C3_Person)-[:C3_KNOWS]->(b)
   WHERE a.name = "alice"
     AND id(b) IN pdb_sql("SELECT node_id FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0]::REAL[], 3, ''cosine'')")
     AND id(b) IN pdb_sql("SELECT user_id FROM c3_purchases WHERE recent")
   RETURN id(a) AS aid, id(b) AS bid, b.name AS bname'
) AS cy
ORDER BY (cy ->> 'bid')::bigint;

-- The same set in three separate steps.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid, cy ->> 'bname' AS bname
FROM pdb_cypher(
  'MATCH (a:C3_Person {name: "alice"})-[:C3_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid, b.name AS bname'
) AS cy
WHERE ((cy) ->> 'bid')::bigint IN
        (SELECT node_id FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0]::REAL[], 3, 'cosine'))
  AND ((cy) ->> 'bid')::bigint IN
        (SELECT user_id FROM c3_purchases WHERE recent)
ORDER BY (cy ->> 'bid')::bigint;

-- ============================================================================
-- 3. Three searches on the same side of one Expand: ANN, FTS and a table
--    all filter the same destination.  The planner gives one pdb_sql()
--    predicate the Expand's id subquery (id_subquery_sql); the others stay
--    in the destination's WHERE expression and are written into the SQL by
--    append_pushed_where_sql.  All three are ANDed.
-- ============================================================================
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid, cy ->> 'bname' AS bname
FROM pdb_cypher(
  'MATCH (a:C3_Person)-[:C3_KNOWS]->(b)
   WHERE a.name = "alice"
     AND id(b) IN pdb_sql("SELECT node_id FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0]::REAL[], 3, ''cosine'')")
     AND id(b) IN pdb_sql("SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY[''bio''], ''engineer'')")
     AND id(b) IN pdb_sql("SELECT user_id FROM c3_purchases WHERE recent")
   RETURN id(a) AS aid, id(b) AS bid, b.name AS bname'
) AS cy
ORDER BY (cy ->> 'bid')::bigint;

-- The same intersection computed in separate steps, as an application would.
SELECT cy ->> 'aid' AS aid, cy ->> 'bid' AS bid, cy ->> 'bname' AS bname
FROM pdb_cypher(
  'MATCH (a:C3_Person {name: "alice"})-[:C3_KNOWS]->(b) RETURN id(a) AS aid, id(b) AS bid, b.name AS bname'
) AS cy
WHERE ((cy) ->> 'bid')::bigint IN
        (SELECT node_id FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0]::REAL[], 3, 'cosine'))
  AND ((cy) ->> 'bid')::bigint IN
        (SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY['bio'], 'engineer'))
  AND ((cy) ->> 'bid')::bigint IN
        (SELECT user_id FROM c3_purchases WHERE recent)
ORDER BY (cy ->> 'bid')::bigint;

-- ============================================================================
-- Cleanup
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type = 'C3_KNOWS';
DELETE FROM pdb_node_graphs WHERE node_id BETWEEN 92000 AND 92020;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 92000 AND 92020;
DROP TABLE c3_purchases;
