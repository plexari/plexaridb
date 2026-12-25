-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- PlexariDB ANN Search API Tests
-- Tests explicit ANN search functions, masked similarity, configuration, and status
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- Before pgvector is installed in this database
-- ==============================================================================
-- There is no setting to configure yet.  The call says so and leaves
-- nothing behind, and the status reports no value where it once
-- reported numbers that were pgvector's defaults at the time.
SELECT 'Without pgvector' as test_description;
SELECT count(*) AS pgvector_extensions FROM pg_extension WHERE extname = 'vector';
SELECT count(*) AS settings_reported FROM pdb_pgvector_setting('hnsw.ef_search');
DO $$
BEGIN
    PERFORM pdb_ann_configure(p_ef_search := 100, p_probes := 10);
    RAISE NOTICE 'WRONG: configured a setting that does not exist';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END $$;
DO $$
BEGIN
    PERFORM pdb_ann_configure(p_probes := 10);
    RAISE NOTICE 'WRONG: configured a setting that does not exist';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END $$;
SELECT current_setting('hnsw.ef_search', true) IS NULL AS ef_search_left_unset,
       current_setting('ivfflat.probes', true) IS NULL AS probes_left_unset;
SELECT pgvector_installed, ef_search, probes FROM pdb_ann_status();

SET client_min_messages = warning;
-- Load pgvector explicitly so pdb_ann_status()->'pgvector_installed'
-- is 't' from here on.
-- pgvector in public, outside the extension functions' search path:
-- the suite proves every pgvector-dependent function names the type,
-- operators and operator classes through pgvector's schema.
CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;
RESET client_min_messages;

-- ==============================================================================
-- Setup: Create test graph with vector embeddings
-- ==============================================================================
DELETE FROM pdb_edges WHERE from_node >= 960000;
DELETE FROM pdb_nodes WHERE node_id >= 960000;

INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels) VALUES
    (960001, 'Person', '{"name":"Alice"}'::jsonb, ARRAY['Person']),
    (960002, 'Person', '{"name":"Bob"}'::jsonb, ARRAY['Person']),
    (960003, 'Article', '{"name":"Doc1","category":"science"}'::jsonb, ARRAY['Article']),
    (960004, 'Article', '{"name":"Doc2","category":"tech"}'::jsonb, ARRAY['Article']),
    (960005, 'Article', '{"name":"Doc3","category":"science"}'::jsonb, ARRAY['Article']);
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
    (960001, ARRAY[1.0, 0.0, 0.0, 0.0]::real[]),
    (960002, ARRAY[0.0, 1.0, 0.0, 0.0]::real[]),
    (960003, ARRAY[0.707, 0.707, 0.0, 0.0]::real[]),
    (960004, ARRAY[0.0, 0.0, 1.0, 0.0]::real[]),
    (960005, ARRAY[0.5, 0.5, 0.5, 0.5]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;

-- ==============================================================================
-- Test 1: pdb_ann_search - basic cosine search (brute-force without pgvector)
-- ==============================================================================
SELECT 'Test 1: ANN search cosine' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[], 3, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 2: pdb_ann_search - euclidean metric
-- ==============================================================================
SELECT 'Test 2: ANN search euclidean' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[], 3, 'euclidean')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 3: pdb_ann_search - with force_exact option
-- ==============================================================================
SELECT 'Test 3: ANN force exact' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[], 2, 'cosine',
    '{"force_exact": true}'::jsonb)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 4: pdb_ann_search_cypher - JSONB wrapper
-- ==============================================================================
SELECT 'Test 4: ANN search Cypher JSONB' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search_cypher('[0.9, 0.1, 0.0, 0.0]'::jsonb, 3, 'cosine')
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 5: CALL/YIELD pdb.ann_search_cypher from Cypher
-- ==============================================================================
SELECT 'Test 5: CALL ann_search_cypher' as test_description;
SELECT * FROM pdb_cypher(
    'CALL pdb.ann_search_cypher([0.9, 0.1, 0.0, 0.0], 2, ''cosine'') YIELD node_id, similarity RETURN node_id AS nid, similarity AS sim ORDER BY sim DESC'
);

-- ==============================================================================
-- Test 6: pdb_vector_similarity_masked - full vectors (no mask = SIMD path)
-- ==============================================================================
SELECT 'Test 6: Masked similarity no mask' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[],
    ARRAY[0.707, 0.707, 0.0, 0.0]::REAL[],
    NULL,
    'cosine'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 7: pdb_vector_similarity_masked - only first 2 dimensions
-- cosine([1.0, 0.0], [1.0, 0.0]) = 1.0 (ignoring dims 3,4)
-- ==============================================================================
SELECT 'Test 7: Masked similarity dims 1,2' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[1.0, 0.0, 0.5, 0.5]::REAL[],
    ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[],
    ARRAY[1, 2],
    'cosine'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 8: pdb_vector_similarity_masked - euclidean metric
-- euclidean([1.0, 0.0], [0.0, 0.0]) = 1.0 (ignoring dims 3,4)
-- ==============================================================================
SELECT 'Test 8: Masked euclidean dims 1,2' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[1.0, 0.0, 5.0, 5.0]::REAL[],
    ARRAY[0.0, 0.0, 0.0, 0.0]::REAL[],
    ARRAY[1, 2],
    'euclidean'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 9: pdb_vector_similarity_masked - null input returns null
-- ==============================================================================
SELECT 'Test 9: Masked similarity null' as test_description;
SELECT pdb_vector_similarity_masked(
    NULL::REAL[],
    ARRAY[1.0, 0.0]::REAL[],
    ARRAY[1],
    'cosine'
) as similarity;

-- ==============================================================================
-- Test 10: pdb_ann_search_masked - search with dimension mask
-- ==============================================================================
SELECT 'Test 10: Masked ANN search' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search_masked(
    ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[],
    3,
    ARRAY[1, 2],
    'cosine'
)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 11: pdb_ann_search_masked - no mask delegates to optimized path
-- ==============================================================================
SELECT 'Test 11: Masked ANN no mask' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search_masked(
    ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[],
    2,
    NULL,
    'cosine'
)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 12: pdb_ann_status - diagnostic
-- ==============================================================================
SELECT 'Test 12: ANN status' as test_description;
SELECT pgvector_installed, pgvector_column_exists, hnsw_index_exists,
       ivfflat_index_exists, search_method
FROM pdb_ann_status();

-- ==============================================================================
-- Test 13: pdb_ann_configure - set ef_search
-- ==============================================================================
SELECT 'Test 13: ANN configure ef_search' as test_description;
-- The earlier value is pgvector's own, so it is read from the server
-- and compared, not written down: see Test 18.
SELECT current_setting('hnsw.ef_search', true) AS ef_before \gset
SELECT r - 'previous_ef_search' AS config_result,
       r->>'previous_ef_search' = :'ef_before' AS previous_is_the_setting_before
FROM (SELECT pdb_ann_configure(p_ef_search := 100) AS r) AS c;

-- ==============================================================================
-- Test 14: pdb_ann_configure - invalid ef_search should error
-- ==============================================================================
SELECT 'Test 14: ANN configure invalid' as test_description;
DO $$
BEGIN
    PERFORM pdb_ann_configure(p_ef_search := 99999);
    RAISE NOTICE 'ERROR: should have raised exception';
EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%ef_search must be between%' THEN
        RAISE NOTICE 'OK: invalid ef_search rejected';
    ELSE
        RAISE NOTICE 'UNEXPECTED: %', SQLERRM;
    END IF;
END $$;

-- ==============================================================================
-- Test 15: pdb_ann_search with k=1
-- ==============================================================================
SELECT 'Test 15: ANN search k=1' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0, 0.0]::REAL[], 1, 'cosine');

-- ==============================================================================
-- Test 16: pdb_vector_similarity_masked - only 3rd and 4th dimensions
-- cosine([1.0, 0.0], [0.707, 0.707]) ≈ 0.7071
-- ==============================================================================
SELECT 'Test 16: Masked similarity dims 3,4' as test_description;
SELECT round(pdb_vector_similarity_masked(
    ARRAY[0.0, 0.0, 1.0, 0.0]::REAL[],
    ARRAY[0.0, 0.0, 0.707, 0.707]::REAL[],
    ARRAY[3, 4],
    'cosine'
)::numeric, 4) as similarity;

-- ==============================================================================
-- Test 17: pdb_ann_search_masked - euclidean with mask
-- ==============================================================================
SELECT 'Test 17: Masked ANN euclidean' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search_masked(
    ARRAY[0.0, 0.0, 1.0, 0.0]::REAL[],
    3,
    ARRAY[3, 4],
    'euclidean'
)
ORDER BY similarity ASC;

-- ==============================================================================
-- Test 18: pdb_ann_configure - set probes
-- ==============================================================================
SELECT 'Test 18: ANN configure probes' as test_description;
-- The value the setting had before the call is pgvector's own default,
-- which is not the same in every pgvector version.  It is read from the
-- server here and compared with what the function reports, not written
-- down as a literal.
SELECT current_setting('ivfflat.probes', true) AS probes_before \gset
SELECT r - 'previous_probes' AS config_result,
       r->>'previous_probes' = :'probes_before' AS previous_is_the_setting_before
FROM (SELECT pdb_ann_configure(p_probes := 10) AS r) AS c;

-- ==============================================================================
-- Test 19: pdb_ann_search - default metric (cosine when NULL)
-- ==============================================================================
SELECT 'Test 19: ANN search default metric' as test_description;
SELECT node_id, round(similarity::numeric, 4) as similarity, search_method
FROM pdb_ann_search(ARRAY[0.9, 0.1, 0.0, 0.0]::REAL[], 2)
ORDER BY similarity DESC;

-- ==============================================================================
-- Test 20: pdb_ann_configure - both ef_search and probes
-- ==============================================================================
SELECT 'Test 20: ANN configure both' as test_description;
SELECT pdb_ann_configure(p_ef_search := 200, p_probes := 5) AS config_result;

-- ==============================================================================
-- Test 21: a node's embedding lives in pdb_node_embeddings
-- A write there is what a search reads, and an upsert replaces it without
-- touching the node row.  pdb_nodes.vector_embedding refuses a value, an
-- embedding with no node is refused, and a node's delete takes its
-- embedding with it.
-- ==============================================================================
SELECT 'Test 21: embedding round trip' as test_description;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (960101, 'AnnApiRoundTrip', '{"name":"rt"}'::jsonb, ARRAY['AnnApiRoundTrip']);
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (960101, ARRAY[0.1, 0.2, 0.3, 0.9]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search(ARRAY[0.1, 0.2, 0.3, 0.9]::REAL[], 1, 'cosine');

SELECT updated_at AS rt_updated_at FROM pdb_nodes WHERE node_id = 960101 \gset
INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (960101, ARRAY[0.9, 0.3, 0.2, 0.1]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
SELECT node_id, round(similarity::numeric, 4) as similarity
FROM pdb_ann_search(ARRAY[0.9, 0.3, 0.2, 0.1]::REAL[], 1, 'cosine');
SELECT updated_at = :'rt_updated_at' AS node_row_untouched
FROM pdb_nodes WHERE node_id = 960101;

-- pdb_nodes.vector_embedding refuses a value, on UPDATE and on INSERT, and
-- takes NULL.
UPDATE pdb_nodes SET vector_embedding = ARRAY[1, 0, 0, 0]::real[] WHERE node_id = 960101;
INSERT INTO pdb_nodes (node_id, node_type, properties, vector_embedding)
VALUES (960102, 'AnnApiRoundTrip', '{}'::jsonb, ARRAY[1, 0, 0, 0]::real[]);
UPDATE pdb_nodes SET vector_embedding = NULL WHERE node_id = 960101;

-- An embedding for a node that does not exist is refused.
INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (960199, ARRAY[1, 0, 0, 0]::real[]);

-- Deleting the node deletes its embedding, and the search stops finding it.
DELETE FROM pdb_nodes WHERE node_id = 960101;
SELECT count(*) AS embeddings_left FROM pdb_node_embeddings WHERE nid = 960101;
SELECT count(*) AS still_found
FROM pdb_ann_search(ARRAY[0.9, 0.3, 0.2, 0.1]::REAL[], 10, 'cosine')
WHERE node_id = 960101;

-- ==============================================================================
-- Test 22: the limits are pgvector's, read from the server
-- ==============================================================================
-- The most each setting accepts differs between pgvector versions, so
-- the test asks the server for it: that value is accepted, and one more
-- is refused with a message that names it.
SELECT 'Test 22: limits come from pgvector' as test_description;
DO $$
DECLARE
    top INTEGER;
    setting_name TEXT;
    arg TEXT;
BEGIN
    FOR setting_name, arg IN VALUES ('hnsw.ef_search', 'ef_search'), ('ivfflat.probes', 'probes') LOOP
        SELECT max_val::INTEGER INTO top FROM pg_settings WHERE name = setting_name;
        EXECUTE format('SELECT pdb_ann_configure(p_%s := %s)', arg, top);
        IF current_setting(setting_name)::INTEGER = top THEN
            RAISE NOTICE 'OK: % takes the most pgvector accepts', arg;
        ELSE
            RAISE NOTICE 'WRONG: % is % after setting it to %', arg, current_setting(setting_name), top;
        END IF;
        BEGIN
            EXECUTE format('SELECT pdb_ann_configure(p_%s := %s)', arg, top + 1);
            RAISE NOTICE 'WRONG: % took one more than pgvector accepts', arg;
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM = format('%s must be between 1 and %s, got %s', arg, top, top + 1) THEN
                RAISE NOTICE 'OK: % refuses one more, naming the limit', arg;
            ELSE
                RAISE NOTICE 'WRONG: %', SQLERRM;
            END IF;
        END;
        BEGIN
            EXECUTE format('SELECT pdb_ann_configure(p_%s := 0)', arg);
            RAISE NOTICE 'WRONG: % took 0', arg;
        EXCEPTION WHEN raise_exception THEN
            RAISE NOTICE 'OK: % refuses 0', arg;
        END;
    END LOOP;
END $$;

-- ==============================================================================
-- Test 23: a session that has not touched a vector yet
-- ==============================================================================
-- pgvector defines its settings when its library is loaded, which a new
-- session has not done: PostgreSQL does not know the settings there.
-- The status and the earlier value the configuration reports must still
-- be pgvector's own, so each is compared with the value pgvector's
-- settings start with, read from the server once the call has run.
SELECT 'Test 23: a session new to pgvector' as test_description;
\c -
SELECT current_setting('hnsw.ef_search', true) IS NULL AS ef_search_unknown_to_the_session,
       current_setting('ivfflat.probes', true) IS NULL AS probes_unknown_to_the_session;
SELECT ef_search AS status_ef_search, probes AS status_probes FROM pdb_ann_status() \gset
SELECT :status_ef_search = (SELECT boot_val::INTEGER FROM pg_settings WHERE name = 'hnsw.ef_search')
           AS status_ef_search_is_pgvectors,
       :status_probes = (SELECT boot_val::INTEGER FROM pg_settings WHERE name = 'ivfflat.probes')
           AS status_probes_is_pgvectors;
\c -
SELECT current_setting('hnsw.ef_search', true) IS NULL AS ef_search_unknown_to_the_session;
SELECT pdb_ann_configure(p_ef_search := 77, p_probes := 7) AS configured \gset
SELECT :'configured'::jsonb - 'previous_ef_search' - 'previous_probes' AS config_result,
       :'configured'::jsonb->>'previous_ef_search' = (SELECT boot_val FROM pg_settings WHERE name = 'hnsw.ef_search')
           AS previous_ef_search_is_pgvectors,
       :'configured'::jsonb->>'previous_probes' = (SELECT boot_val FROM pg_settings WHERE name = 'ivfflat.probes')
           AS previous_probes_is_pgvectors;

-- ==============================================================================
-- Test 24: a role that may not use the schema pgvector is in
-- ==============================================================================
-- Loading pgvector's library takes a read of the vector type, which
-- this role is refused.  The status still answers, with no value for
-- the two settings, and the configuration says why it sets nothing.
SELECT 'Test 24: no access to the schema of pgvector' as test_description;
SET client_min_messages = warning;
DROP ROLE IF EXISTS ann_api_no_vector_schema;
RESET client_min_messages;
CREATE ROLE ann_api_no_vector_schema NOLOGIN;
GRANT USAGE ON SCHEMA plexaridb TO ann_api_no_vector_schema;
REVOKE USAGE ON SCHEMA public FROM PUBLIC;
\c -
SET ROLE ann_api_no_vector_schema;
SELECT has_schema_privilege('public', 'USAGE') AS may_use_the_schema;
SELECT pgvector_installed, ef_search, probes FROM pdb_ann_status();
DO $$
BEGIN
    PERFORM pdb_ann_configure(p_ef_search := 100);
    RAISE NOTICE 'WRONG: configured a setting the session cannot load';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END $$;
-- PostgreSQL lets a session set hnsw.ef_search before the library that
-- defines it is loaded, and holds what it was given as text, with no
-- default and no range.  That text is not pgvector's answer: the status
-- still reports no value, and the configuration still refuses, where
-- accepting it would set a number pgvector never checked.
SET hnsw.ef_search = 'not a number';
SELECT count(*) AS rows_from_pgvector FROM pdb_pgvector_setting('hnsw.ef_search');
SELECT pgvector_installed, ef_search, probes FROM pdb_ann_status();
DO $$
BEGIN
    PERFORM pdb_ann_configure(p_ef_search := 99999999);
    RAISE NOTICE 'WRONG: configured a setting pgvector has not defined';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: %', SQLERRM;
END $$;
SELECT current_setting('hnsw.ef_search') AS left_as_it_was;
RESET ROLE;
\c -
GRANT USAGE ON SCHEMA public TO PUBLIC;
REVOKE USAGE ON SCHEMA plexaridb FROM ann_api_no_vector_schema;
DROP ROLE ann_api_no_vector_schema;

-- ==============================================================================
-- Test 25: an index scan returns as many rows as the search asks for
-- ==============================================================================
-- With iterative scans off, the default before pgvector 1.0, pgvector ends
-- an HNSW scan at hnsw.ef_search rows, 40 by default, and an IVFFlat scan
-- after ivfflat.probes lists, whatever the LIMIT is.  Every search has to
-- return its k rows all the same, and leave the session's settings as they
-- were.  Sequential scans and sorts are discouraged so
-- that the index is what answers; the exact answer comes from the search
-- that uses no index.
SELECT 'Test 25: k rows through an index' as test_description;
DELETE FROM pdb_nodes WHERE node_id >= 960000;
DO $$
DECLARE
    old_index TEXT;
BEGIN
    FOR old_index IN
        SELECT i.indexrelid::regclass::text FROM pg_index i
          JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am a ON a.oid = c.relam
         WHERE i.indrelid = 'pdb_node_embeddings'::regclass AND a.amname IN ('hnsw', 'ivfflat') LOOP
        EXECUTE 'DROP INDEX ' || old_index;
    END LOOP;
END $$;
-- The table starts over, and the column comes before the rows: PostgreSQL
-- leaves an index unused, while an older transaction runs anywhere on the
-- server, if the table held rows updated before the index was built.
TRUNCATE pdb_node_embeddings;
SELECT pdb_vector_setup(4);
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT 961000 + i, CASE WHEN i % 10 = 0 THEN 'ReachRare' ELSE 'ReachCommon' END, '{}'::jsonb,
       ARRAY[CASE WHEN i % 10 = 0 THEN 'ReachRare' ELSE 'ReachCommon' END]
  FROM generate_series(1, 2000) i;
INSERT INTO pdb_node_embeddings (nid, embedding)
SELECT 961000 + i, ARRAY[1 + sin(i), 1 + cos(i * 1.7), 1 + sin(i * 2.3), 1 + cos(i * 3.1)]::real[]
  FROM generate_series(1, 2000) i;
CREATE TEMP VIEW reach AS
SELECT 'pdb_vector_search' AS search, count(*) AS rows_returned,
       bool_and(ordered) AS nearest_first
  FROM (SELECT similarity <= lag(similarity, 1, similarity) OVER (ORDER BY o) AS ordered
          FROM pdb_vector_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300) WITH ORDINALITY t(node_id, similarity, o)) s
UNION ALL
SELECT 'pdb_vector_search_scoped', count(*), bool_and(ordered)
  FROM (SELECT similarity <= lag(similarity, 1, similarity) OVER (ORDER BY o) AS ordered
          FROM pdb_vector_search_scoped(ARRAY[1, 1.5, 0.5, 1]::real[], 150, ARRAY['ReachRare'])
               WITH ORDINALITY t(node_id, similarity, o)) s
UNION ALL
SELECT 'pdb_ann_search', count(*), bool_and(ordered)
  FROM (SELECT similarity <= lag(similarity, 1, similarity) OVER (ORDER BY o) AS ordered
          FROM pdb_ann_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300) WITH ORDINALITY t(node_id, similarity, method, o)) s
UNION ALL
SELECT 'pdb_hybrid_search', count(*), NULL
  FROM pdb_hybrid_search('no such words', ARRAY[1, 1.5, 0.5, 1]::real[], 100)
 WHERE vector_score > 0;
CREATE TEMP VIEW scan_settings AS
SELECT name, setting FROM pg_settings
 WHERE name IN ('hnsw.ef_search', 'hnsw.iterative_scan', 'hnsw.max_scan_tuples',
                'hnsw.scan_mem_multiplier', 'ivfflat.probes', 'ivfflat.iterative_scan');
SELECT count(*) > 0 AS pgvector_loaded FROM pdb_pgvector_setting('hnsw.ef_search');
SET hnsw.iterative_scan = off;
SET ivfflat.iterative_scan = off;
SET ivfflat.probes = 1;
CREATE TEMP TABLE settings_before AS SELECT * FROM scan_settings;
SET enable_seqscan = off;
SET enable_sort = off;

CREATE INDEX reach_hnsw ON pdb_node_embeddings USING hnsw (pgvector_embedding public.vector_cosine_ops);
ANALYZE pdb_node_embeddings;
SELECT count(*) AS from_an_index_scan_by_itself
  FROM (SELECT nid FROM pdb_node_embeddings
         ORDER BY pgvector_embedding OPERATOR(public.<=>) '[1,1.5,0.5,1]'::public.vector LIMIT 300) s;
SELECT * FROM reach ORDER BY search;
SELECT count(*) >= 285 AS nearly_all_of_the_true_nearest
  FROM (SELECT node_id FROM pdb_vector_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300)
        INTERSECT
        SELECT node_id FROM pdb_ann_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300, 'cosine', '{"force_exact": true}')) s;
-- More rows than the longest candidate list pgvector accepts, all of them,
-- and none.
SELECT 1500 > max_val::INTEGER AS past_the_longest_list FROM pg_settings WHERE name = 'hnsw.ef_search';
SELECT count(*) AS rows_returned, count(DISTINCT node_id) AS different_nodes
  FROM pdb_vector_search(ARRAY[1, 1.5, 0.5, 1]::real[], 1500);
-- The scan may use little memory when work_mem is small.
SET work_mem = '64kB';
SELECT count(*) AS with_little_memory FROM pdb_vector_search(ARRAY[1, 1.5, 0.5, 1]::real[], 1900);
RESET work_mem;
SELECT count(*) AS no_limit FROM pdb_vector_search(ARRAY[1, 1.5, 0.5, 1]::real[], NULL);
SELECT count(*) AS limit_zero FROM pdb_vector_search(ARRAY[1, 1.5, 0.5, 1]::real[], 0);
-- An option of the call's own lasts until the transaction ends, as
-- documented, and does not shorten the answer.
BEGIN;
SELECT count(*) AS with_a_short_list
  FROM pdb_ann_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300, 'cosine', '{"ef_search": 10}');
SHOW hnsw.ef_search;
ROLLBACK;
DROP INDEX reach_hnsw;

CREATE INDEX reach_ivfflat ON pdb_node_embeddings USING ivfflat (pgvector_embedding public.vector_cosine_ops)
  WITH (lists = 100);
ANALYZE pdb_node_embeddings;
SELECT count(*) < 300 AS an_index_scan_by_itself_is_short
  FROM (SELECT nid FROM pdb_node_embeddings
         ORDER BY pgvector_embedding OPERATOR(public.<=>) '[1,1.5,0.5,1]'::public.vector LIMIT 300) s;
SELECT * FROM reach ORDER BY search;
-- With every list read, the rows are the nearest ones too.
SELECT count(*) AS of_the_true_nearest
  FROM (SELECT node_id FROM pdb_ann_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300, 'cosine', '{"probes": 100}')
        INTERSECT
        SELECT node_id FROM pdb_ann_search(ARRAY[1, 1.5, 0.5, 1]::real[], 300, 'cosine', '{"force_exact": true}')) s;
DROP INDEX reach_ivfflat;

-- The settings are the session's own again, inside the transaction too,
-- and after a search that failed.
BEGIN;
SELECT * FROM reach ORDER BY search;
SELECT count(*) AS settings_changed
  FROM (SELECT * FROM scan_settings EXCEPT SELECT * FROM settings_before) s;
SAVEPOINT before_failure;
SELECT count(*) FROM pdb_vector_search(ARRAY[1, 1.5]::real[], 300);
ROLLBACK TO before_failure;
SELECT count(*) AS settings_changed
  FROM (SELECT * FROM scan_settings EXCEPT SELECT * FROM settings_before) s;
-- A caller's own larger value is not lowered, and stays.
SET LOCAL hnsw.ef_search = 700;
SELECT _pdb_ann_reach(300) ? 'hnsw.ef_search' AS lowers_the_callers_value;
SHOW hnsw.ef_search;
ROLLBACK;
RESET enable_seqscan;
RESET enable_sort;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
DELETE FROM pdb_nodes WHERE node_id >= 960000;
SELECT 'plexaridb_ann_search_api tests completed' as status;
