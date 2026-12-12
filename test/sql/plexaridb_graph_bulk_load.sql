-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- pdb_graph_bulk_load
--
-- Tests the SQL-to-graph bulk loader: the caller hands over source queries,
-- and the loader inserts their rows into pdb_nodes and pdb_edges and, when
-- asked, rebuilds the store's CSR (compressed sparse row) adjacency.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Scoped cleanup: the rows carry a node id prefix and an edge type of
-- their own, so they can be found without emptying pdb_nodes.
DELETE FROM pdb_edges WHERE edge_type IN ('GBL_LIKES','GBL_AUTHORED','GBL_AUTOSYNTH');
DELETE FROM pdb_node_graphs
 WHERE node_id BETWEEN 70000 AND 71000
    OR node_id BETWEEN 79000 AND 79100;
DELETE FROM pdb_nodes
 WHERE node_id BETWEEN 70000 AND 71000
    OR node_id BETWEEN 79000 AND 79100;
DROP TABLE IF EXISTS gbl_stage_nodes;
DROP TABLE IF EXISTS gbl_stage_edges;

-- ============================================================================
-- §1: replace mode loads nodes + edges from staging tables
-- ============================================================================
CREATE TABLE gbl_stage_nodes AS
SELECT (70000 + i) AS node_id,
       ARRAY['GBL_User']::text[] AS node_labels,
       NULL::text AS node_type,
       jsonb_build_object('name', 'u' || i) AS properties,
       NULL::real[] AS vector_embedding
FROM generate_series(1, 50) AS i;

CREATE TABLE gbl_stage_edges AS
SELECT (70000 + (i % 50) + 1) AS from_node,
       (70000 + ((i + 11) % 50) + 1) AS to_node,
       'GBL_LIKES' AS edge_type,
       NULL::bigint AS edge_id,
       jsonb_build_object('w', i) AS properties,
       (i::real / 100.0) AS weight
FROM generate_series(1, 120) AS i;

-- replace mode: scoped to this graph; rebuild_csr=false, because this
-- section checks the load itself (the rebuild has tests of its own).
SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges',
    nodes_query := 'SELECT * FROM gbl_stage_nodes',
    graph_name  := 'default',
    mode        := 'replace',
    rebuild_csr := false
) ->> 'nodes_loaded' AS nodes_loaded,
  pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges WHERE 1=0',
    nodes_query := 'SELECT * FROM gbl_stage_nodes WHERE 1=0',
    rebuild_csr := false
) ->> 'edges_loaded' AS edges_loaded_when_empty;

-- Counts
SELECT count(*) AS gbl_users FROM pdb_nodes WHERE 'GBL_User' = ANY(node_labels);
SELECT count(*) AS gbl_likes FROM pdb_edges WHERE edge_type = 'GBL_LIKES';

-- A property survived the round-trip
SELECT properties->>'name' AS first_name
FROM pdb_nodes WHERE node_id = 70001;

-- Cypher reads work over the loaded graph
SELECT * FROM pdb_cypher(
  'MATCH (a:GBL_User)-[:GBL_LIKES]->(b) WHERE id(a) = 70001 RETURN count(b) AS friends');

-- ============================================================================
-- §2: append mode adds without disturbing existing rows
-- ============================================================================
DROP TABLE gbl_stage_nodes;
DROP TABLE gbl_stage_edges;

CREATE TABLE gbl_stage_nodes AS
SELECT (70500 + i) AS node_id,
       ARRAY['GBL_Author']::text[] AS node_labels,
       NULL::text AS node_type,
       jsonb_build_object('handle', 'a' || i) AS properties,
       NULL::real[] AS vector_embedding
FROM generate_series(1, 10) AS i;

CREATE TABLE gbl_stage_edges AS
SELECT (70500 + (i % 10) + 1) AS from_node,
       (70000 + (i % 50) + 1) AS to_node,
       'GBL_AUTHORED' AS edge_type,
       NULL::bigint AS edge_id,
       NULL::jsonb AS properties,
       NULL::real AS weight
FROM generate_series(1, 25) AS i;

SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges',
    nodes_query := 'SELECT * FROM gbl_stage_nodes',
    rebuild_csr := false
) ->> 'mode' AS append_mode_label;

-- Original §1 rows still here:
SELECT count(*) AS users_kept FROM pdb_nodes WHERE 'GBL_User' = ANY(node_labels);
-- New rows appended:
SELECT count(*) AS authors_added FROM pdb_nodes WHERE 'GBL_Author' = ANY(node_labels);
SELECT count(*) AS authored_edges FROM pdb_edges WHERE edge_type = 'GBL_AUTHORED';

-- ============================================================================
-- §3: edges-only load auto-synthesizes endpoint nodes
-- ============================================================================
DROP TABLE IF EXISTS gbl_stage_edges;
CREATE TABLE gbl_stage_edges AS
SELECT 79001::bigint AS from_node,
       79002::bigint AS to_node,
       'GBL_AUTOSYNTH' AS edge_type,
       NULL::bigint AS edge_id, NULL::jsonb AS properties, NULL::real AS weight
UNION ALL
SELECT 79002, 79003, 'GBL_AUTOSYNTH', NULL, NULL, NULL;

SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges',
    rebuild_csr := false
) ->> 'edges_loaded' AS edges_loaded;

SELECT count(*) AS autosynth_nodes
FROM pdb_nodes WHERE node_id BETWEEN 79001 AND 79003;
SELECT count(*) AS autosynth_edges
FROM pdb_edges WHERE edge_type = 'GBL_AUTOSYNTH';

-- ============================================================================
-- §4: invalid mode is rejected
-- ============================================================================
DO $$
BEGIN
  PERFORM pdb_graph_bulk_load(
      edges_query := 'SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X'' AS edge_type',
      mode := 'merge'
  );
  RAISE NOTICE 'expected error did not fire';
EXCEPTION WHEN invalid_parameter_value THEN
  RAISE NOTICE 'mode=merge correctly rejected';
END
$$;

-- ============================================================================
-- §5: rebuild_csr=true triggers a CSR refresh
-- ============================================================================
DROP TABLE IF EXISTS gbl_stage_edges;
CREATE TABLE gbl_stage_edges AS
SELECT 79001::bigint AS from_node, 79003::bigint AS to_node, 'GBL_AUTOSYNTH' AS edge_type,
       NULL::bigint AS edge_id, NULL::jsonb AS properties, NULL::real AS weight;

SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges',
    rebuild_csr := true
) ->> 'csr_rebuilt' AS csr_rebuilt;

-- ============================================================================
-- §6: the loader takes no index flag
-- ============================================================================
-- The loader has five arguments and no unsafe_no_indexes flag: under
-- pdb_graph_am no index is marked for dropping during a load, so such a
-- flag would have nothing to do.  A call that names it finds no function.
SELECT pg_get_function_identity_arguments(oid) AS bulk_load_arguments
  FROM pg_proc WHERE proname = 'pdb_graph_bulk_load';
DO $$
BEGIN
  PERFORM pdb_graph_bulk_load(
      edges_query := 'SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X'' AS edge_type',
      mode := 'replace',
      unsafe_no_indexes := true
  );
  RAISE NOTICE 'the flag was accepted';
EXCEPTION WHEN undefined_function THEN
  RAISE NOTICE 'a call naming unsafe_no_indexes finds no function';
END
$$;

-- ============================================================================
-- §7: an input vector_embedding is stored in pdb_node_embeddings
-- ============================================================================
-- The loader's input keeps the column name.  A non-NULL value lands in the
-- embedding table, never on the node row, and a later load that passes
-- NULL keeps the stored embedding.
DROP TABLE IF EXISTS gbl_stage_nodes;
CREATE TABLE gbl_stage_nodes AS
SELECT (70950 + i) AS node_id, ARRAY['GBL_Embedded']::text[] AS node_labels,
       NULL::text AS node_type,
       jsonb_build_object('name', 'e' || i) AS properties,
       ARRAY[i, 0, 0]::real[] AS vector_embedding
FROM generate_series(1, 3) AS i;

SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges WHERE 1=0',
    nodes_query := 'SELECT * FROM gbl_stage_nodes',
    rebuild_csr := false
) ->> 'nodes_loaded' AS embedded_nodes_loaded;
SELECT nid, embedding FROM pdb_node_embeddings
 WHERE nid BETWEEN 70951 AND 70953 ORDER BY nid;
SELECT count(*) AS embeddings_on_node_rows FROM pdb_nodes
 WHERE node_id BETWEEN 70951 AND 70953 AND vector_embedding IS NOT NULL;

UPDATE gbl_stage_nodes SET vector_embedding = NULL;
SELECT pdb_graph_bulk_load(
    edges_query := 'SELECT * FROM gbl_stage_edges WHERE 1=0',
    nodes_query := 'SELECT * FROM gbl_stage_nodes',
    rebuild_csr := false
) ->> 'nodes_loaded' AS reloaded_without_embeddings;
SELECT count(*) AS embeddings_kept FROM pdb_node_embeddings
 WHERE nid BETWEEN 70951 AND 70953;

-- ============================================================================
-- §8: an optional column the source query leaves out takes its default
-- ============================================================================
-- The loader reads the source columns by name.  Each optional column is
-- left out on its own, then all of them together, and the graph loaded is
-- compared with two others: the same load with the column given as NULL,
-- and the same rows written with plain INSERTs that leave the column out
-- too (so the table's own default applies; node_type, which the table
-- requires, is written as its documented default, the first label or
-- 'Node').  Node ids: 70600 + 10 * case + row for the load that leaves the
-- columns out, 70700 + ... for the load that gives them as NULL, 70800 + ...
-- for the INSERTs.
CREATE TABLE gbl_opt_nodes (i int, node_labels text[], node_type text,
                            properties jsonb, vector_embedding real[]);
INSERT INTO gbl_opt_nodes VALUES
  (1, ARRAY['GBL_OptA', 'GBL_OptB'], 'GBL_OptT', '{"n": 1}', ARRAY[1, 0, 0]),
  (2, ARRAY['GBL_OptC'],             'GBL_OptT', '{"n": 2}', ARRAY[0, 1, 0]);
CREATE TABLE gbl_opt_node_cases (k int, omitted text[]);
INSERT INTO gbl_opt_node_cases VALUES
  (1, ARRAY['node_labels']), (2, ARRAY['node_type']), (3, ARRAY['properties']),
  (4, ARRAY['vector_embedding']),
  (5, ARRAY['node_labels', 'node_type', 'properties', 'vector_embedding']);

DO $$
DECLARE
    c record;
    v_kept text;
    v_nulls text;
BEGIN
    FOR c IN SELECT * FROM gbl_opt_node_cases ORDER BY k LOOP
        -- The columns kept, and every column with the left-out ones as NULL.
        SELECT string_agg(format('%I', col), ', ' ORDER BY ord)
                   FILTER (WHERE NOT col = ANY (c.omitted)),
               string_agg(CASE WHEN col = ANY (c.omitted)
                               THEN format('NULL::%s AS %I', typ, col)
                               ELSE format('%I', col) END, ', ' ORDER BY ord)
          INTO v_kept, v_nulls
          FROM (VALUES (1, 'node_labels', 'text[]'), (2, 'node_type', 'text'),
                       (3, 'properties', 'jsonb'), (4, 'vector_embedding', 'real[]'))
               AS t(ord, col, typ);
        PERFORM pdb_graph_bulk_load(
            edges_query := 'SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X''::text AS edge_type WHERE false',
            nodes_query := format('SELECT 70600 + 10 * %s + i AS node_id%s FROM gbl_opt_nodes',
                                  c.k, COALESCE(', ' || v_kept, '')),
            rebuild_csr := false);
        PERFORM pdb_graph_bulk_load(
            edges_query := 'SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X''::text AS edge_type WHERE false',
            nodes_query := format('SELECT 70700 + 10 * %s + i AS node_id, %s FROM gbl_opt_nodes',
                                  c.k, v_nulls),
            rebuild_csr := false);
        -- The plain INSERTs: the columns kept, node_type always.
        EXECUTE format(
            'INSERT INTO pdb_nodes (node_id, node_type%s) SELECT 70800 + 10 * %s + i, %s%s FROM gbl_opt_nodes',
            (SELECT COALESCE(string_agg(', ' || col, ''), '')
               FROM unnest(ARRAY['node_labels', 'properties']) AS col
              WHERE NOT col = ANY (c.omitted)),
            c.k,
            CASE WHEN 'node_type' = ANY (c.omitted)
                 THEN CASE WHEN 'node_labels' = ANY (c.omitted) THEN '''Node'''
                           ELSE 'node_labels[1]' END
                 ELSE 'node_type' END,
            (SELECT COALESCE(string_agg(', ' || col, ''), '')
               FROM unnest(ARRAY['node_labels', 'properties']) AS col
              WHERE NOT col = ANY (c.omitted)));
        IF NOT 'vector_embedding' = ANY (c.omitted) THEN
            EXECUTE format('INSERT INTO pdb_node_embeddings (nid, embedding)
                            SELECT 70800 + 10 * %s + i, vector_embedding FROM gbl_opt_nodes', c.k);
        END IF;
    END LOOP;
END $$;

-- Each node of each case, read back the three ways and compared: the rows
-- that differ between the left-out load and the other two.
CREATE TEMP VIEW gbl_opt_node_rows AS
SELECT (n.node_id / 100) * 100 AS base, n.node_id % 100 AS key, n.node_type, n.node_labels,
       n.properties, e.embedding::text AS embedding
  FROM pdb_nodes n LEFT JOIN pdb_node_embeddings e ON e.nid = n.node_id
 WHERE n.node_id BETWEEN 70610 AND 70859;
SELECT c.k, c.omitted,
       (SELECT count(*) FROM gbl_opt_node_rows WHERE base = 70600 AND key / 10 = c.k) AS rows,
       (SELECT count(*) FROM (
          (SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70600 AND key / 10 = c.k
           EXCEPT SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70700 AND key / 10 = c.k)
          UNION ALL
          (SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70700 AND key / 10 = c.k
           EXCEPT SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70600 AND key / 10 = c.k)) d) AS differ_from_nulls,
       (SELECT count(*) FROM (
          (SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70600 AND key / 10 = c.k
           EXCEPT SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70800 AND key / 10 = c.k)
          UNION ALL
          (SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70800 AND key / 10 = c.k
           EXCEPT SELECT key, node_type, node_labels, properties, embedding FROM gbl_opt_node_rows
            WHERE base = 70600 AND key / 10 = c.k)) d) AS differ_from_inserts
  FROM gbl_opt_node_cases c ORDER BY c.k;
-- What the left-out columns became, case by case.
SELECT key / 10 AS k, key % 10 AS i, node_type, node_labels, properties, embedding
  FROM gbl_opt_node_rows WHERE base = 70600 ORDER BY key;

-- The relationships: endpoints 70890 to 70892 written first, so the loads
-- and the INSERTs meet the same nodes.  Each way and case has an edge
-- type of its own: GBL_OPT_L (left out), GBL_OPT_N (given as NULL) and
-- GBL_OPT_S (plain INSERT), followed by the case.  An edge id, when
-- given, is 70600000 + 1000 * way + 10 * case + row.
INSERT INTO pdb_nodes (node_id, node_type, node_labels)
SELECT g, 'GBL_OptEnd', ARRAY['GBL_OptEnd'] FROM generate_series(70890, 70892) g;
CREATE TABLE gbl_opt_edges (i int, from_node bigint, to_node bigint,
                            properties jsonb, weight real);
INSERT INTO gbl_opt_edges VALUES
  (1, 70890, 70891, '{"w": 1}', 2.5),
  (2, 70891, 70892, '{}',       1.0);
CREATE TABLE gbl_opt_edge_cases (k int, omitted text[]);
INSERT INTO gbl_opt_edge_cases VALUES
  (1, ARRAY['edge_id']), (2, ARRAY['properties']), (3, ARRAY['weight']),
  (4, ARRAY['edge_id', 'properties', 'weight']);

DO $$
DECLARE
    c record;
    v_way record;
    v_cols text;
BEGIN
    FOR c IN SELECT * FROM gbl_opt_edge_cases ORDER BY k LOOP
        FOR v_way IN SELECT * FROM (VALUES (1, 'L'), (2, 'N'), (3, 'S')) AS w(n, code) LOOP
            -- The optional columns, kept, given as NULL, or left out.
            SELECT string_agg(
                     CASE WHEN NOT col = ANY (c.omitted)
                          THEN CASE WHEN col = 'edge_id'
                                    THEN format('70600000 + 1000 * %s + 10 * %s + i AS edge_id',
                                                v_way.n, c.k)
                                    ELSE format('%I', col) END
                          WHEN v_way.code = 'N' THEN format('NULL::%s AS %I', typ, col)
                     END, ', ' ORDER BY ord)
              INTO v_cols
              FROM (VALUES (1, 'edge_id', 'bigint'), (2, 'properties', 'jsonb'),
                           (3, 'weight', 'real')) AS t(ord, col, typ);
            IF v_way.code = 'S' THEN
                EXECUTE format(
                    'INSERT INTO pdb_edges (from_node, to_node, edge_type%s)
                     SELECT from_node, to_node, %L%s FROM gbl_opt_edges',
                    (SELECT COALESCE(string_agg(', ' || col, ''), '')
                       FROM unnest(ARRAY['edge_id', 'properties', 'weight']) AS col
                      WHERE NOT col = ANY (c.omitted)),
                    'GBL_OPT_S' || c.k,
                    COALESCE(', ' || v_cols, ''));
            ELSE
                PERFORM pdb_graph_bulk_load(
                    edges_query := format('SELECT from_node, to_node, %L AS edge_type%s FROM gbl_opt_edges',
                                          'GBL_OPT_' || v_way.code || c.k,
                                          COALESCE(', ' || v_cols, '')),
                    rebuild_csr := false);
            END IF;
        END LOOP;
    END LOOP;
END $$;

-- The rows that differ between the left-out load and the other two,
-- compared without the edge id (a left-out id is assigned), and how many
-- distinct ids each case's left-out load holds.
CREATE TEMP VIEW gbl_opt_edge_rows AS
SELECT substr(edge_type, 9, 1) AS way, substr(edge_type, 10)::int AS k, edge_id,
       from_node, to_node, properties, weight
  FROM pdb_edges WHERE edge_type LIKE 'GBL\_OPT\_%';
SELECT c.k, c.omitted,
       (SELECT count(DISTINCT edge_id) FROM gbl_opt_edge_rows WHERE way = 'L' AND k = c.k) AS edge_ids,
       (SELECT count(*) FROM (
          (SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'L' AND k = c.k
           EXCEPT SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'N' AND k = c.k)
          UNION ALL
          (SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'N' AND k = c.k
           EXCEPT SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'L' AND k = c.k)) d)
         AS differ_from_nulls,
       (SELECT count(*) FROM (
          (SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'L' AND k = c.k
           EXCEPT SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'S' AND k = c.k)
          UNION ALL
          (SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'S' AND k = c.k
           EXCEPT SELECT from_node, to_node, properties, weight FROM gbl_opt_edge_rows WHERE way = 'L' AND k = c.k)) d)
         AS differ_from_inserts
  FROM gbl_opt_edge_cases c ORDER BY c.k;
SELECT k, from_node, to_node, properties, weight
  FROM gbl_opt_edge_rows WHERE way = 'L' ORDER BY k, from_node;

-- The order's example: an edges query of the three required columns and
-- a nodes query of node_id alone.
SELECT pdb_graph_bulk_load(
  'SELECT 70897::bigint AS from_node, 70898::bigint AS to_node, ''GBL_MINLOAD'' AS edge_type',
  'SELECT g::bigint AS node_id FROM generate_series(70897, 70898) g',
  rebuild_csr => false) - 'elapsed_ms' AS minimal_load;

-- A required column left out is named; so is a column name the query
-- returns twice; and the edges query cannot be NULL.
SELECT pdb_graph_bulk_load('SELECT 1::bigint AS from_node, ''X'' AS edge_type');
SELECT pdb_graph_bulk_load('SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X'' AS edge_type',
                           'SELECT 1::bigint AS id');
SELECT pdb_graph_bulk_load('SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X'' AS edge_type, 1, 2');
SELECT pdb_graph_bulk_load(NULL);
-- A query of no columns lacks every required column.
SELECT pdb_graph_bulk_load('SELECT FROM generate_series(1, 2)');
SELECT pdb_graph_bulk_load('SELECT 1::bigint AS from_node, 1::bigint AS to_node, ''X'' AS edge_type',
                           'SELECT FROM generate_series(1, 2)');


-- ============================================================================
-- Cleanup
-- ============================================================================
DELETE FROM pdb_edges WHERE edge_type IN ('GBL_LIKES','GBL_AUTHORED','GBL_AUTOSYNTH','GBL_MINLOAD')
    OR edge_type LIKE 'GBL\_OPT\_%';
DELETE FROM pdb_node_graphs
 WHERE node_id BETWEEN 70000 AND 71000
    OR node_id BETWEEN 79000 AND 79100;
DELETE FROM pdb_nodes
 WHERE node_id BETWEEN 70000 AND 71000
    OR node_id BETWEEN 79000 AND 79100;
DROP TABLE gbl_stage_edges;
DROP TABLE gbl_opt_nodes, gbl_opt_node_cases, gbl_opt_edges, gbl_opt_edge_cases;
