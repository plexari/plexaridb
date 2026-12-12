-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- plexaridb_fulltext_search: Multi-property full-text search functions
-- ============================================================================

-- Setup
DELETE FROM pdb_edges WHERE from_node BETWEEN 35201 AND 35210;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 35201 AND 35210;

SELECT pdb_create_node(35201, 'FT352', '{"name": "Alice Smith", "bio": "Software engineer at Tech Corp", "city": "New York"}'::jsonb);
SELECT pdb_create_node(35202, 'FT352', '{"name": "Bob Johnson", "bio": "Data scientist specializing in machine learning", "city": "San Francisco"}'::jsonb);
SELECT pdb_create_node(35203, 'FT352', '{"name": "Carol Williams", "bio": "Product manager with engineering background", "city": "Seattle"}'::jsonb);
SELECT pdb_create_node(35204, 'FT352', '{"name": "Dave Brown", "bio": "Frontend developer and UX enthusiast", "city": "Austin"}'::jsonb);
SELECT pdb_create_node(35205, 'FT352', '{"name": "Eve Davis", "bio": "Machine learning engineer at AI startup", "city": "Boston"}'::jsonb);

SELECT pdb_create_edge(35201::bigint, 35202::bigint, 'FT352_COLLAB', '{"description": "Collaborated on machine learning project", "notes": "Strong partnership"}'::jsonb);
SELECT pdb_create_edge(35203::bigint, 35204::bigint, 'FT352_MENTOR', '{"description": "Technical mentorship in frontend development", "notes": "Weekly sessions"}'::jsonb);

-- Section 1: Single-property node search
SELECT node_id, properties->>'name' AS name
FROM pdb_fulltext_search_nodes(ARRAY['name'], 'Alice')
WHERE node_id BETWEEN 35201 AND 35210;

-- Section 2: Multi-property node search (name + bio)
SELECT node_id, properties->>'name' AS name
FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'engineer')
WHERE node_id BETWEEN 35201 AND 35210
ORDER BY node_id;

-- Section 3: Bio search for 'machine learning'
SELECT node_id, properties->>'name' AS name
FROM pdb_fulltext_search_nodes(ARRAY['bio'], 'machine learning')
WHERE node_id BETWEEN 35201 AND 35210
ORDER BY node_id;

-- Section 4: No results
SELECT COUNT(*)
FROM pdb_fulltext_search_nodes(ARRAY['name'], 'Zzzzzzz')
WHERE node_id BETWEEN 35201 AND 35210;

-- Section 5: Create and list fulltext index.  A node index is a registry row,
-- one document per node and a GIN over the documents, all beside pdb_nodes:
-- nothing is built on pdb_nodes itself.
SELECT pdb_fulltext_create_index('nodes', 'ft_352_test', ARRAY['name', 'bio']);
SELECT index_name, table_name FROM pdb_fulltext_list_indexes() WHERE index_name = 'ft_352_test';
-- pdb_list_fulltext_indexes lists it too: the registered index's GIN names
-- no tsvector, so the listing reads the registry, not the index text.
SELECT index_name, table_name, index_definition LIKE '%USING gin (document)%' AS gin_over_documents
FROM pdb_list_fulltext_indexes() WHERE index_name = 'ft_352_test';
SELECT config, property_names FROM pdb_node_fulltext_indexes WHERE index_name = 'ft_352_test';
SELECT count(*) AS documents FROM pdb_node_fulltext
 WHERE index_name = 'ft_352_test' AND nid BETWEEN 35201 AND 35210;
SELECT count(*) AS indexes_on_pdb_nodes FROM pg_indexes
 WHERE tablename = 'pdb_nodes' AND indexname = 'ft_352_test';
-- Creating it again leaves it as it is.
SELECT pdb_fulltext_create_index('nodes', 'ft_352_test', ARRAY['name', 'bio']);

-- Section 5a: pdb_create_text_index's expression index, over a table of the
-- session's, is listed by both listings, and the two answer the same rows.
CREATE TEMP TABLE ft_352_docs (body text);
SELECT pdb_create_text_index('ft_352_docs', 'body') AS text_index;
SELECT index_name, table_name FROM pdb_fulltext_list_indexes()
 WHERE index_name IN ('ft_352_test', 'idx_ft_352_docs_body_text_gin') ORDER BY 1;
SELECT index_name, table_name FROM pdb_list_fulltext_indexes()
 WHERE index_name IN ('ft_352_test', 'idx_ft_352_docs_body_text_gin') ORDER BY 1;
SELECT count(*) AS listings_differ FROM (
    (SELECT * FROM pdb_fulltext_list_indexes() EXCEPT ALL SELECT * FROM pdb_list_fulltext_indexes())
    UNION ALL
    (SELECT * FROM pdb_list_fulltext_indexes() EXCEPT ALL SELECT * FROM pdb_fulltext_list_indexes())) d;
DROP TABLE ft_352_docs;

-- Section 5b: the indexed search answers exactly what the unindexed
-- expression computes, rows and ranks alike.
WITH indexed AS (
    SELECT node_id, rank
      FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'engineer')
     WHERE node_id BETWEEN 35201 AND 35210
), direct AS (
    SELECT n.node_id,
           ts_rank(to_tsvector('english', coalesce(n.properties->>'name', '') || ' ' ||
                                          coalesce(n.properties->>'bio', '')),
                   plainto_tsquery('english', 'engineer')) AS rank
      FROM pdb_nodes n
     WHERE n.node_id BETWEEN 35201 AND 35210
       AND to_tsvector('english', coalesce(n.properties->>'name', '') || ' ' ||
                                  coalesce(n.properties->>'bio', ''))
           @@ plainto_tsquery('english', 'engineer')
)
SELECT (SELECT count(*) FROM indexed) AS indexed_rows,
       (SELECT count(*) FROM (SELECT * FROM indexed EXCEPT SELECT * FROM direct) x) AS only_indexed,
       (SELECT count(*) FROM (SELECT * FROM direct EXCEPT SELECT * FROM indexed) x) AS only_direct;

-- Section 5c: the documents follow the node.  A new node is searchable, a
-- changed property is searched as changed, and a deleted node's documents
-- go with it.
SELECT pdb_create_node(35206, 'FT352', '{"name": "Fay Green", "bio": "Robotics engineer"}'::jsonb);
SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'robotics')
 WHERE node_id BETWEEN 35201 AND 35210;
UPDATE pdb_nodes SET properties = properties || '{"bio": "Landscape gardener"}' WHERE node_id = 35206;
SELECT count(*) AS still_robotics FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'robotics')
 WHERE node_id BETWEEN 35201 AND 35210;
SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'gardener')
 WHERE node_id BETWEEN 35201 AND 35210;
DELETE FROM pdb_nodes WHERE node_id = 35206;
SELECT count(*) AS documents_left FROM pdb_node_fulltext WHERE nid = 35206;

-- Section 5d: with plexaridb.skip_count_store on, the write triggers that
-- keep the count store and the search documents return without writing,
-- so the indexed search misses the new node (the unindexed expression
-- would find it).  pdb_count_store_rebuild writes the documents.
SET plexaridb.skip_count_store = on;
SELECT pdb_create_node(35207, 'FT352', '{"name": "Gil Hart", "bio": "Robotics researcher"}'::jsonb);
RESET plexaridb.skip_count_store;
SELECT count(*) AS found_before_rebuild
  FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'robotics')
 WHERE node_id BETWEEN 35201 AND 35210;
SELECT scope FROM pdb_count_store_rebuild() WHERE scope = 'node_fulltext';
SELECT node_id FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio'], 'robotics')
 WHERE node_id BETWEEN 35201 AND 35210;

-- Section 6: Edge search
SELECT edge_type, properties->>'description' AS description
FROM pdb_fulltext_search_edges(ARRAY['description', 'notes'], 'machine learning');

SELECT edge_type
FROM pdb_fulltext_search_edges(ARRAY['description'], 'frontend');

-- Section 7: Edge index create/list/drop -- refused:
-- the edge payload is served by the graph store and no index can be built
-- over it (edge search stays, unindexed: Section 6).  Nothing is created,
-- nothing is listed, the drop skips.
SELECT pdb_fulltext_create_index('edges', 'ft_352_edge', ARRAY['description', 'notes']);
SELECT index_name FROM pdb_fulltext_list_indexes() WHERE index_name = 'ft_352_edge';
SELECT pdb_fulltext_drop_index('ft_352_edge');
SELECT COUNT(*) FROM pdb_fulltext_list_indexes() WHERE index_name = 'ft_352_edge';

-- Section 8: Drop node index.  Its documents and its GIN go with it.
SELECT pdb_fulltext_drop_index('ft_352_test');
SELECT COUNT(*) FROM pdb_fulltext_list_indexes() WHERE index_name = 'ft_352_test';
SELECT COUNT(*) AS listed_after_drop FROM pdb_list_fulltext_indexes() WHERE index_name = 'ft_352_test';
SELECT count(*) AS documents_left FROM pdb_node_fulltext WHERE index_name = 'ft_352_test';
SELECT to_regclass('ft_352_test') IS NULL AS gin_gone;

-- Section 9: Custom search config
SELECT node_id
FROM pdb_fulltext_search_nodes(ARRAY['name'], 'alice', 'simple')
WHERE node_id BETWEEN 35201 AND 35210;

-- Section 10: Three-property search (name + bio + city)
SELECT node_id, properties->>'name' AS name
FROM pdb_fulltext_search_nodes(ARRAY['name', 'bio', 'city'], 'New York')
WHERE node_id BETWEEN 35201 AND 35210;

-- ==============================================================================
-- Scored search
-- ==============================================================================
SELECT node_id, matched_keys, properties->>'name' AS name
FROM pdb_search_scored('Alice', ARRAY['name'], 'FT352', 10) ORDER BY node_id;

-- ==============================================================================
-- Highlighted search
-- ==============================================================================
SELECT length(pdb_highlight('hello world', 'world', '<b>', '</b>')) > 0 AS highlight_ok;
SELECT node_id, highlights
FROM pdb_search_highlighted('Alice'::text, ARRAY['name']::text[], 'FT352'::text, 10, '<b>'::text, '</b>'::text)
ORDER BY node_id;

-- A full-text index is registered when it is created and gone when it is
-- dropped.  pdb_list_fulltext_indexes() is not read here: it lists
-- tsvector expression indexes from pg_indexes, and an index built by
-- pdb_fulltext_create_index is held in pdb_node_fulltext_indexes instead,
-- so the listing misses it (a known fault, reported for its own fix).
SELECT pdb_fulltext_create_index('nodes', 'w585_ft_bio', ARRAY['bio']) IS NOT NULL AS ft_created;
SELECT index_name, property_names FROM pdb_node_fulltext_indexes
 WHERE index_name IN ('ft_352_test', 'w585_ft_bio') ORDER BY 1;
SELECT pdb_fulltext_drop_index('w585_ft_bio') IS NOT NULL AS ft_dropped;
SELECT count(*) AS w585_registered_after_drop FROM pdb_node_fulltext_indexes WHERE index_name = 'w585_ft_bio';

-- No fuzzy index can be built (the node and edge tables are served by the
-- graph store, and pdb_create_fuzzy_index refuses both), so the listing
-- is empty.
SELECT index_name, table_name FROM pdb_list_fuzzy_indexes() ORDER BY 1;

-- ==============================================================================
-- Index maintenance in a session that has already written nodes.  The write
-- triggers ask whether any index is registered and keep the answer; the
-- first write below asks, with none.  An index created after it is
-- maintained from the next write on, one whose creation rolled back is not,
-- and a dropped one no longer is.
-- ==============================================================================
UPDATE pdb_nodes SET properties = properties || '{"bio": "Gardener"}' WHERE node_id = 35204;
SELECT count(*) AS w462_documents_before FROM pdb_node_fulltext WHERE nid BETWEEN 35201 AND 35210;
BEGIN;
SELECT pdb_fulltext_create_index('nodes', 'w462_ft_rolled_back', ARRAY['bio']);
ROLLBACK;
UPDATE pdb_nodes SET properties = properties || '{"bio": "Beekeeper"}' WHERE node_id = 35204;
SELECT count(*) AS w462_documents_rolled_back FROM pdb_node_fulltext WHERE nid BETWEEN 35201 AND 35210;
SELECT pdb_fulltext_create_index('nodes', 'w462_ft_bio', ARRAY['bio']);
UPDATE pdb_nodes SET properties = properties || '{"bio": "Lighthouse keeper"}' WHERE node_id = 35204;
SELECT pdb_create_node(35206, 'FT352', '{"name": "Frank Moore", "bio": "Lighthouse historian"}'::jsonb);
SELECT nid FROM pdb_node_fulltext
 WHERE index_name = 'w462_ft_bio' AND document @@ to_tsquery('english', 'lighthouse')
 ORDER BY nid;
SELECT count(*) AS w462_stale_document FROM pdb_node_fulltext
 WHERE index_name = 'w462_ft_bio' AND document @@ to_tsquery('english', 'beekeeper');
-- A role that writes nodes through a view, with no privilege on the
-- extension's schema, has its documents written too: the trigger asks the
-- writer for nothing a trigger's firing does not.
CREATE VIEW public.w462_ft_view AS
    SELECT node_id, properties FROM plexaridb.pdb_nodes WHERE node_type = 'FT352';
SET client_min_messages = warning;
DROP ROLE IF EXISTS w462_ft_writer;
RESET client_min_messages;
CREATE ROLE w462_ft_writer;
GRANT SELECT, UPDATE ON public.w462_ft_view TO w462_ft_writer;
SELECT has_schema_privilege('w462_ft_writer', 'plexaridb', 'USAGE') AS w462_writer_schema_usage;
SET ROLE w462_ft_writer;
UPDATE public.w462_ft_view SET properties = properties || '{"bio": "Lighthouse painter"}'
 WHERE node_id = 35205;
RESET ROLE;
SELECT nid FROM pdb_node_fulltext
 WHERE index_name = 'w462_ft_bio' AND document @@ to_tsquery('english', 'painter')
 ORDER BY nid;
DROP VIEW public.w462_ft_view;
DROP ROLE w462_ft_writer;
SELECT pdb_fulltext_drop_index('w462_ft_bio');
UPDATE pdb_nodes SET properties = properties || '{"bio": "Cartographer"}' WHERE node_id = 35204;
SELECT count(*) AS w462_documents_after_drop FROM pdb_node_fulltext WHERE nid BETWEEN 35201 AND 35210;
-- The trigger functions refuse any other firing.
CREATE TEMP TABLE w462_ft_t (node_id bigint, properties jsonb);
CREATE TRIGGER w462_bad AFTER UPDATE ON w462_ft_t FOR EACH ROW
    EXECUTE FUNCTION plexaridb._pdb_node_fulltext_maintain_upd();
INSERT INTO w462_ft_t VALUES (1, '{}');
UPDATE w462_ft_t SET properties = '{"k": 1}';
DROP TRIGGER w462_bad ON w462_ft_t;
CREATE TRIGGER w462_bad AFTER DELETE ON w462_ft_t REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_node_fulltext_maintain_ins();
DELETE FROM w462_ft_t;
DROP TRIGGER w462_bad ON w462_ft_t;
CREATE TRIGGER w462_bad AFTER INSERT ON w462_ft_t REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION plexaridb._pdb_node_fulltext_maintain_ins();
INSERT INTO w462_ft_t VALUES (2, '{}');
DROP TABLE w462_ft_t;

-- Cleanup
DELETE FROM pdb_edges WHERE from_node BETWEEN 35201 AND 35210;
DELETE FROM pdb_nodes WHERE node_id BETWEEN 35201 AND 35210;
