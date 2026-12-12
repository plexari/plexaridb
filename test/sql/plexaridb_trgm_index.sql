-- Copyright (c) The PlexariDB Authors
-- index-name-check: allow idx_pdb_nodes_node_type_text_gin
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Text indexes over node and edge properties: GIN trigram (gin_trgm_ops)
-- expression indexes, the pdb_create_text_index() helper (a full-text
-- index over a text column of a table of the caller's), the Cypher
-- TEXT, RANGE and POINT index forms, and the text predicates (CONTAINS,
-- STARTS WITH, ENDS WITH, fuzzyMatch, fuzzyScore) answered without them.
--
-- pdb_nodes is on the graph access method (rows in the store), which takes
-- only pdb_graph_idx indexes: every index this file builds over it -- raw
-- SQL and the Cypher TEXT, RANGE and POINT forms -- is refused, and the
-- predicates answer the same through the scan.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- ====================================================================
-- Setup: create test nodes with text-heavy properties
-- ====================================================================
SELECT pdb_cypher('CREATE (a:Trgm295 {name: "PostgreSQL Graph Extension", category: "database", description: "A powerful graph database extension for PostgreSQL with Cypher support"})');
SELECT pdb_cypher('CREATE (b:Trgm295 {name: "Neo4j Community Edition", category: "database", description: "Popular standalone graph database with native storage"})');
SELECT pdb_cypher('CREATE (c:Trgm295 {name: "Apache TinkerPop", category: "framework", description: "Graph computing framework with a step-based traversal language"})');
SELECT pdb_cypher('CREATE (d:Trgm295 {name: "Amazon Neptune", category: "cloud", description: "Fully managed cloud graph database service on AWS"})');
SELECT pdb_cypher('CREATE (e:Trgm295 {name: "GraphML Federation", category: "api", description: "Schema stitching for distributed graph APIs"})');
SELECT pdb_cypher('CREATE (f:Trgm295 {name: "Property Graph Model", category: "standard", description: "ISO GQL standard for labeled property graphs"})');

-- ====================================================================
-- Test 1: Manual expression index creation (raw SQL): refused on the
-- store-backed node table
-- ====================================================================
CREATE INDEX IF NOT EXISTS idx_trgm295_name
    ON pdb_nodes USING GIN ((properties->>'name') gin_trgm_ops);

-- Verify no index was built
SELECT indexname FROM pg_indexes
WHERE tablename = 'pdb_nodes' AND indexname = 'idx_trgm295_name';

-- ====================================================================
-- Test 2: pdb_create_text_index(table, column, index type) builds a
-- full-text index, to_tsvector('english', column), of the type given
-- ('gin', the default, or 'gist').  The table is found through the
-- helper's search path, which holds the extension's schema and the
-- session's temporary schema.
-- ====================================================================
CREATE TEMP TABLE trgm_docs (title text, body text);
INSERT INTO trgm_docs VALUES
    ('graphs', 'A graph database extension for PostgreSQL'),
    ('search', 'Full text search over documents'),
    ('empty', NULL);

SELECT pdb_create_text_index('trgm_docs', 'body') AS gin_index;
SELECT pdb_create_text_index('trgm_docs', 'title', 'gist') AS gist_index;

-- The two indexes, each of its access method over the column's text
SELECT c.relname AS index_name, am.amname,
       pg_get_indexdef(c.oid) LIKE
           '%(to_tsvector(''english''::regconfig, COALESCE(' || a.col || ', ''''::text)))' AS over_column_text
FROM (VALUES ('idx_trgm_docs_body_text_gin', 'body'),
             ('idx_trgm_docs_title_text_gist', 'title')) AS a (idx, col)
JOIN pg_class c ON c.relname = a.idx AND c.relnamespace = pg_my_temp_schema()
JOIN pg_am am ON am.oid = c.relam
ORDER BY 1;

-- A search over the indexed expression finds the matching row
SELECT title FROM trgm_docs
WHERE to_tsvector('english', COALESCE(body, '')) @@ to_tsquery('english', 'graph');

-- ====================================================================
-- Test 3: a second call returns the same name and builds no second index
-- ====================================================================
SELECT pdb_create_text_index('trgm_docs', 'body') AS gin_index_again;
SELECT count(*) AS table_indexes
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE i.indrelid = 'trgm_docs'::regclass;

-- ====================================================================
-- Test 4: over the store-backed node table the index is refused, as every
-- index but pdb_graph_idx is
-- ====================================================================
SELECT pdb_create_text_index('pdb_nodes', 'node_type');
SELECT count(*) AS node_text_indexes FROM pg_indexes
WHERE tablename = 'pdb_nodes' AND indexname = 'idx_pdb_nodes_node_type_text_gin';

-- ====================================================================
-- Test 5: CONTAINS answers through the scan
-- (no trigram index exists over pdb_nodes for it to use)
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Trgm295)
    WHERE n.name CONTAINS "Graph"
    RETURN n.name AS name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 6: STARTS WITH predicate, answered through the scan
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Trgm295)
    WHERE n.name STARTS WITH "Graph"
    RETURN n.name AS name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 7: ENDS WITH predicate, answered through the scan
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Trgm295)
    WHERE n.name ENDS WITH "Edition"
    RETURN n.name AS name
') AS result;

-- ====================================================================
-- Test 8: CONTAINS on the longer description property
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Trgm295)
    WHERE n.description CONTAINS "graph"
    RETURN n.name AS name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 9: fuzzyMatch, which compares by pg_trgm similarity(), finds the
-- misspelled name
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:Trgm295)
    WHERE fuzzyMatch(n.name, "PostgreSQL Grph Extension", 0.3)
    RETURN n.name AS name
') AS result;

-- ====================================================================
-- Test 10: fuzzyScore returns valid similarity scores
-- ====================================================================
SELECT result->>'name' AS name, result->>'score' AS score
FROM pdb_cypher('
    MATCH (n:Trgm295)
    RETURN n.name AS name, fuzzyScore(n.name, "graph database") AS score
') AS result
ORDER BY (result->>'score')::float DESC
LIMIT 3;

-- ====================================================================
-- Test 11: relationships for the edge-property predicate below
-- ====================================================================
SELECT pdb_cypher('MATCH (a:Trgm295 {name: "PostgreSQL Graph Extension"}), (b:Trgm295 {name: "Neo4j Community Edition"}) CREATE (a)-[:COMPETES {market: "enterprise graph analytics", notes: "Both target OLTP workloads"}]->(b)');
SELECT pdb_cypher('MATCH (a:Trgm295 {name: "Apache TinkerPop"}), (b:Trgm295 {name: "Neo4j Community Edition"}) CREATE (a)-[:COMPETES {market: "open source graph tools", notes: "Traversal steps vs Cypher language choice"}]->(b)');

-- ====================================================================
-- Test 12: CONTAINS on an edge property
-- ====================================================================
SELECT result->>'a' AS from_name, result->>'market' AS market
FROM pdb_cypher('
    MATCH (a:Trgm295)-[r:COMPETES]->(b:Trgm295)
    WHERE r.market CONTAINS "graph"
    RETURN a.name AS a, r.market AS market
') AS result
ORDER BY result->>'a';

-- ====================================================================
-- Test 13: Input validation: a table that does not exist
-- ====================================================================
SELECT pdb_create_text_index('trgm_missing_table', 'body');

-- ====================================================================
-- Test 14: Input validation: a name holding SQL is refused, as a table
-- name and as a column name
-- ====================================================================
SELECT pdb_create_text_index('trgm_docs; DROP TABLE pdb_nodes', 'body');
SELECT pdb_create_text_index('trgm_docs', 'body); DROP TABLE pdb_nodes; --');

-- ====================================================================
-- Test 15: Input validation: an index type other than 'gin' or 'gist'
-- is refused, 'trgm' and 'btree' among them
-- ====================================================================
SELECT pdb_create_text_index('trgm_docs', 'body', 'trgm');
SELECT pdb_create_text_index('trgm_docs', 'body', 'btree');

-- ====================================================================
-- Test 16: the refused calls built nothing: the temporary table holds
-- the two indexes of Test 2
-- ====================================================================
SELECT c.relname AS index_name
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE i.indrelid = 'trgm_docs'::regclass
ORDER BY 1;

-- ====================================================================
-- Test 17: with more rows and fresh statistics, a trigram index over
-- pdb_nodes is still refused, so LIKE has none to use
-- ====================================================================

-- Add 500 rows, a table large enough that an index scan would be worth
-- planning if an index existed
INSERT INTO pdb_nodes (node_id, node_type, properties, graph_id, node_labels)
SELECT nextval('pdb_node_id_seq'), 'Trgm295Bulk',
       jsonb_build_object('name', 'Item_' || i, 'description', 'Bulk test entry number ' || i),
       1, ARRAY['Trgm295Bulk']
FROM generate_series(1, 500) AS i;

ANALYZE pdb_nodes;

-- A trgm index on the bulk data property is refused as well
CREATE INDEX IF NOT EXISTS idx_trgm295_bulk_name
    ON pdb_nodes USING GIN ((properties->>'name') gin_trgm_ops);

ANALYZE pdb_nodes;

-- No trgm index exists on pdb_nodes for LIKE queries to use
SELECT count(*) AS trgm_indexes_on_nodes
FROM pg_indexes
WHERE tablename = 'pdb_nodes'
  AND indexdef LIKE '%gin_trgm_ops%';

-- ====================================================================
-- Test 18: CREATE TEXT INDEX via Cypher DDL declares the store's index,
-- and builds no trigram index
-- ====================================================================
SELECT pdb_cypher('CREATE (n:TxtIdx1772 {name: ''Alice Johnson'', bio: ''Software engineer in Portland''})');
SELECT pdb_cypher('CREATE (n:TxtIdx1772 {name: ''Bob Martinez'', bio: ''Data scientist in Seattle''})');
SELECT pdb_cypher('CREATE (n:TxtIdx1772 {name: ''Carol Johnson-Lee'', bio: ''Graph database researcher''})');

SELECT pdb_cypher('CREATE TEXT INDEX FOR (n:TxtIdx1772) ON (n.name)');

-- Verify no text index was built
SELECT indexname FROM pg_indexes
WHERE indexname = 'idx_pdb_text_TxtIdx1772_name'
  AND indexdef LIKE '%gin_trgm_ops%';

-- ====================================================================
-- Test 19: CREATE TEXT INDEX IF NOT EXISTS does nothing the second time
-- ====================================================================
SELECT pdb_cypher('CREATE TEXT INDEX IF NOT EXISTS FOR (n:TxtIdx1772) ON (n.name)');

-- ====================================================================
-- Test 20: CREATE RANGE INDEX via Cypher DDL, the same
-- ====================================================================
SELECT pdb_cypher('CREATE RANGE INDEX FOR (n:TxtIdx1772) ON (n.bio)');

-- Verify no range index was built
SELECT indexname FROM pg_indexes
WHERE indexname = 'idx_pdb_prop_TxtIdx1772_bio'
  AND indexdef LIKE '%btree%';

-- ====================================================================
-- Test 21: CONTAINS answers without the text index
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:TxtIdx1772)
    WHERE n.name CONTAINS ''Johnson''
    RETURN n.name AS name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 22: ENDS WITH answers without the text index
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:TxtIdx1772)
    WHERE n.name ENDS WITH ''Lee''
    RETURN n.name AS name
') AS result;

-- ====================================================================
-- Test 23: SHOW INDEXES lists the label's indexes
-- ====================================================================
SELECT result->'properties'->>0 AS prop, result->>'type' AS idx_type, result->>'state' AS state
FROM pdb_cypher('SHOW INDEXES') AS result
WHERE result->'labelsOrTypes' = '["TxtIdx1772"]'
ORDER BY 1;

-- ====================================================================
-- Test 24: A second name over a definition in use is an error
-- ====================================================================
SELECT pdb_cypher('CREATE TEXT INDEX my_custom_text_idx FOR (n:TxtIdx1772) ON (n.bio)');

SELECT indexname FROM pg_indexes
WHERE indexname = 'my_custom_text_idx'
  AND indexdef LIKE '%gin_trgm_ops%';

-- ====================================================================
-- Test 25: CREATE POINT INDEX via Cypher DDL: refused (the GiST index
-- for spatial queries would be built over pdb_nodes)
-- ====================================================================
SELECT pdb_cypher('CREATE (n:PtIdx1773 {name: ''Portland Office'', location: {latitude: 45.5231, longitude: -122.6765}})');
SELECT pdb_cypher('CREATE (n:PtIdx1773 {name: ''Seattle Office'', location: {latitude: 47.6062, longitude: -122.3321}})');
SELECT pdb_cypher('CREATE (n:PtIdx1773 {name: ''San Francisco Office'', location: {latitude: 37.7749, longitude: -122.4194}})');
SELECT pdb_cypher('CREATE (n:PtIdx1773Cart {name: ''Cartesian Point'', location: {x: 10.0, y: 20.0}})');

SELECT pdb_cypher('CREATE POINT INDEX FOR (n:PtIdx1773) ON (n.location)');

-- Verify no point index was built
SELECT indexname FROM pg_indexes
WHERE indexname = 'idx_pdb_point_PtIdx1773_location'
  AND indexdef LIKE '%gist%';

-- ====================================================================
-- Test 26: CREATE POINT INDEX IF NOT EXISTS: refused the same way
-- ====================================================================
SELECT pdb_cypher('CREATE POINT INDEX IF NOT EXISTS FOR (n:PtIdx1773) ON (n.location)');

-- ====================================================================
-- Test 27: Named point index on a different property: refused
-- ====================================================================
SELECT pdb_cypher('CREATE POINT INDEX my_spatial_idx FOR (n:PtIdx1773) ON (n.coords)');

SELECT indexname FROM pg_indexes
WHERE indexname = 'my_spatial_idx'
  AND indexdef LIKE '%gist%';

-- ====================================================================
-- Test 28: SHOW INDEXES lists no point index for the label
-- ====================================================================
SELECT result->>'name' AS idx_name, result->>'type' AS idx_type
FROM pdb_cypher('SHOW INDEXES') AS result
WHERE result->'labelsOrTypes' = '["PtIdx1773"]' OR result->>'name' = 'my_spatial_idx'
ORDER BY result->>'name';

-- ====================================================================
-- Test 29: Distance queries answer without the point index
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:PtIdx1773)
    WHERE point.distance(n.location, point({latitude: 45.5, longitude: -122.6})) < 50000
    RETURN n.name AS name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 30: withinBBox queries answer without the point index
-- ====================================================================
SELECT result->>'name' AS name
FROM pdb_cypher('
    MATCH (n:PtIdx1773)
    WHERE point.withinBBox(n.location, point({latitude: 37.0, longitude: -123.0}), point({latitude: 48.0, longitude: -122.0}))
    RETURN n.name AS name
') AS result
ORDER BY result->>'name';

-- ====================================================================
-- Test 31: DROP POINT INDEX: nothing was built, so IF EXISTS skips
-- ====================================================================
SELECT pdb_cypher('DROP INDEX idx_pdb_point_PtIdx1773_location IF EXISTS');
SELECT pdb_cypher('DROP INDEX my_spatial_idx IF EXISTS');

-- Verify no point index exists
SELECT count(*) AS cnt FROM pg_indexes
WHERE indexname IN ('idx_pdb_point_PtIdx1773_location', 'my_spatial_idx');

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_type = 'Trgm295Bulk';
SELECT pdb_cypher('MATCH (n:Trgm295) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:TxtIdx1772) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:PtIdx1773) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:PtIdx1773Cart) DETACH DELETE n');
DROP TABLE trgm_docs;
