-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Differential test for the top-down sort+limit Expand emitter
-- (plexaridb.expand_top_down_sort_limit GUC).  Verifies the optimizer
-- returns row-for-row identical results to the bottom-up emitter for
-- the shapes it covers, and that ineligible shapes fall through.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ====================================================================
-- Setup: 50 source Persons, each linked to one Post.  The top-down
-- emitter applies only from 32 source nodes up, so 50 sources qualify.
-- The labels are unique to this file.
-- ====================================================================
SELECT pdb_cypher('
    UNWIND range(1, 50) AS i
    CREATE (p:TopDown601Person {id: i, name: ''P'' + toString(i)})
') IS NOT NULL AS load_persons;

SELECT pdb_cypher('
    UNWIND range(1, 50) AS i
    CREATE (m:TopDown601Post {id: i, content: ''c'' + toString(i), creationDate: i})
') IS NOT NULL AS load_posts;

SELECT pdb_cypher('
    MATCH (p:TopDown601Person), (m:TopDown601Post)
    WHERE p.id = m.id
    CREATE (m)-[:TD601_HAS_CREATOR]->(p)
') IS NOT NULL AS load_edges;

-- A partial index on creationDate cannot be built on the store-backed
-- node table (only pdb_graph_idx): the build is refused, and the top-down
-- emitter sorts by the jsonb value itself.
CREATE INDEX idx_pdb_nodes_td601post_creationdate
    ON pdb_nodes (((properties->'creationDate'::text)))
    WHERE node_labels @> ARRAY['TopDown601Post']::text[];

ANALYZE pdb_nodes;
ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;

-- ====================================================================
-- Test 1: GUC OFF — bottom-up emitter (reference output)
-- ====================================================================
SET plexaridb.expand_top_down_sort_limit = off;

SELECT pdb_cypher('
    MATCH (p:TopDown601Person)<-[:TD601_HAS_CREATOR]-(m:TopDown601Post)
    RETURN p.id AS p_id, m.id AS m_id
    ORDER BY m.creationDate DESC
    LIMIT 5
');

-- ====================================================================
-- Test 2: GUC ON — top-down emitter must return identical rows
-- ====================================================================
SET plexaridb.expand_top_down_sort_limit = on;

SELECT pdb_cypher('
    MATCH (p:TopDown601Person)<-[:TD601_HAS_CREATOR]-(m:TopDown601Post)
    RETURN p.id AS p_id, m.id AS m_id
    ORDER BY m.creationDate DESC
    LIMIT 5
');

-- ====================================================================
-- Test 3: ASC ordering (covers the non-DESC branch in the emitter)
-- ====================================================================
SELECT pdb_cypher('
    MATCH (p:TopDown601Person)<-[:TD601_HAS_CREATOR]-(m:TopDown601Post)
    RETURN p.id AS p_id, m.id AS m_id
    ORDER BY m.creationDate ASC
    LIMIT 5
');

-- ====================================================================
-- Test 4: LIMIT larger than result set — returns all rows
-- ====================================================================
SELECT count(*) AS cnt
FROM pdb_cypher('
    MATCH (p:TopDown601Person)<-[:TD601_HAS_CREATOR]-(m:TopDown601Post)
    RETURN p.id AS p_id, m.id AS m_id
    ORDER BY m.creationDate DESC
    LIMIT 1000
') AS r;

-- ====================================================================
-- Test 5: A sort key on the source node, not on the Expand's destination,
-- is a shape the top-down emitter does not handle, so the bottom-up
-- emitter answers it and returns the same rows.
-- ====================================================================
SELECT pdb_cypher('
    MATCH (p:TopDown601Person)<-[:TD601_HAS_CREATOR]-(m:TopDown601Post)
    RETURN p.id AS p_id, m.id AS m_id
    ORDER BY p.id DESC
    LIMIT 3
');

-- ====================================================================
-- Test 6: With fewer than 32 source nodes the top-down emitter does not
-- apply, and the bottom-up emitter returns the rows.
-- ====================================================================
SELECT pdb_cypher('
    UNWIND range(101, 110) AS i
    CREATE (p:TopDown601SmallPerson {id: i})
') IS NOT NULL AS load_small;

SELECT pdb_cypher('
    UNWIND range(101, 110) AS i
    CREATE (m:TopDown601SmallPost {id: i, creationDate: i})
') IS NOT NULL AS load_small_posts;

SELECT pdb_cypher('
    MATCH (p:TopDown601SmallPerson), (m:TopDown601SmallPost)
    WHERE p.id = m.id
    CREATE (m)-[:TD601_HAS_CREATOR]->(p)
') IS NOT NULL AS load_small_edges;

SELECT pdb_cypher('
    MATCH (p:TopDown601SmallPerson)<-[:TD601_HAS_CREATOR]-(m:TopDown601SmallPost)
    RETURN p.id AS p_id, m.id AS m_id
    ORDER BY m.creationDate DESC
    LIMIT 3
');

-- ====================================================================
-- Test 7: Differential row-by-row equality.  Run the same query under
-- GUC OFF and GUC ON, hash the result, compare.  Must be identical.
-- ====================================================================
DO $$
DECLARE
    hash_off text;
    hash_on  text;
    q text := '
        MATCH (p:TopDown601Person)<-[:TD601_HAS_CREATOR]-(m:TopDown601Post)
        RETURN p.id AS p_id, m.id AS m_id
        ORDER BY m.creationDate DESC
        LIMIT 20
    ';
BEGIN
    SET LOCAL plexaridb.expand_top_down_sort_limit = off;
    SELECT md5(string_agg(pdb_cypher::text, '|' ORDER BY pdb_cypher::text))
      INTO hash_off
    FROM pdb_cypher(q);

    SET LOCAL plexaridb.expand_top_down_sort_limit = on;
    SELECT md5(string_agg(pdb_cypher::text, '|' ORDER BY pdb_cypher::text))
      INTO hash_on
    FROM pdb_cypher(q);

    IF hash_off IS DISTINCT FROM hash_on THEN
        RAISE EXCEPTION 'top-down emitter produced different rows: off=% on=%',
            hash_off, hash_on;
    END IF;
    RAISE NOTICE 'differential check: OK';
END $$;

-- ====================================================================
-- Test 8: Edge-variable sort key.  Adds an edge property `weight`
-- to each HAS_CREATOR, sorts by it, and confirms the bottom-up
-- emitter handles the alias correctly (e.properties->'weight').
-- ====================================================================
SELECT pdb_cypher('
    MATCH (p:TopDown601Person)<-[r:TD601_HAS_CREATOR]-(m:TopDown601Post)
    WHERE r.weight IS NULL
    SET r.weight = m.id
    RETURN count(r) AS updated
');

SET plexaridb.expand_top_down_sort_limit = off;
SELECT pdb_cypher('
    MATCH (p:TopDown601Person)<-[r:TD601_HAS_CREATOR]-(m:TopDown601Post)
    RETURN p.id AS p_id, m.id AS m_id, r.weight AS w
    ORDER BY r.weight DESC
    LIMIT 5
');

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_edges WHERE from_node IN (
    SELECT node_id FROM pdb_nodes
    WHERE node_labels && ARRAY['TopDown601Person','TopDown601Post',
                               'TopDown601SmallPerson','TopDown601SmallPost']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY[
    'TopDown601Person','TopDown601Post',
    'TopDown601SmallPerson','TopDown601SmallPost'];

RESET plexaridb.expand_top_down_sort_limit;

-- ====================================================================
-- A labeled scan's ORDER BY <key> LIMIT k returns Cypher's order: a JSON
-- null and a missing key are both null, last ascending and first
-- descending.  The nodes hold numbers, a JSON null and a missing key.  The
-- queries ask for fewer rows than there are, then more than there are
-- non-null values, with SKIP, in both directions; the answers with
-- plexaridb.scan_topk_index on and off must be the same.
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_type = 'W81N';
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
 (810501,'W81N',ARRAY['W81N'],'{"name":"n30","cd":30}'),
 (810502,'W81N',ARRAY['W81N'],'{"name":"n10","cd":10}'),
 (810503,'W81N',ARRAY['W81N'],'{"name":"njn","cd":null}'),
 (810504,'W81N',ARRAY['W81N'],'{"name":"n20","cd":20}'),
 (810505,'W81N',ARRAY['W81N'],'{"name":"nmiss"}'),
 (810506,'W81N',ARRAY['W81N'],'{"name":"n40","cd":40}');
-- The partial index cannot be built on the store-backed node table
-- (only pdb_graph_idx).  The 'idx' arm runs with plexaridb.scan_topk_index
-- on (the store's value-sorted pairs when the key is a registered numeric
-- column, the plain scan otherwise), the 'plain' arm with it off: both
-- arms must return the same order.
CREATE INDEX w81_cd_idx ON pdb_nodes (((properties->>'cd')::bigint) DESC)
  WHERE (node_labels @> ARRAY['W81N'::text]);
ANALYZE pdb_nodes;
CREATE TEMP TABLE w81 (q text, mode text, ord int, r jsonb);
DO $D$
DECLARE m text; qn text; q text;
BEGIN
  FOREACH qn IN ARRAY ARRAY['desc3','asc3','desc6','asc6','desc_skip','asc_skip'] LOOP
    FOREACH m IN ARRAY ARRAY['idx','plain'] LOOP
      IF m = 'idx' THEN SET plexaridb.scan_topk_index = on;
      ELSE SET plexaridb.scan_topk_index = off; END IF;
      q := CASE qn
        WHEN 'desc3' THEN $Q$MATCH (n:W81N) RETURN n.name AS name, n.cd AS cd ORDER BY n.cd DESC LIMIT 3$Q$
        WHEN 'asc3' THEN $Q$MATCH (n:W81N) RETURN n.name AS name, n.cd AS cd ORDER BY n.cd ASC LIMIT 3$Q$
        WHEN 'desc6' THEN $Q$MATCH (n:W81N) RETURN n.name AS name, n.cd AS cd ORDER BY n.cd DESC LIMIT 6$Q$
        WHEN 'asc6' THEN $Q$MATCH (n:W81N) RETURN n.name AS name, n.cd AS cd ORDER BY n.cd ASC LIMIT 6$Q$
        WHEN 'desc_skip' THEN $Q$MATCH (n:W81N) RETURN n.name AS name, n.cd AS cd ORDER BY n.cd DESC SKIP 2 LIMIT 3$Q$
        ELSE $Q$MATCH (n:W81N) RETURN n.name AS name, n.cd AS cd ORDER BY n.cd ASC SKIP 1 LIMIT 2$Q$ END;
      INSERT INTO w81 SELECT qn, m, row_number() OVER (), r FROM pdb_cypher(q) AS r;
    END LOOP;
  END LOOP;
END $D$;
SET plexaridb.scan_topk_index = on;
-- For each query, the two arms must return the names in the same order.
SELECT q,
       (SELECT string_agg(r->>'name', ',' ORDER BY ord) FROM w81 d WHERE d.q = x.q AND mode = 'idx') AS idx_order,
       (SELECT string_agg(r->>'name', ',' ORDER BY ord) FROM w81 d WHERE d.q = x.q AND mode = 'plain') AS plain_order,
       (SELECT string_agg(r->>'name', ',' ORDER BY ord) FROM w81 d WHERE d.q = x.q AND mode = 'idx')
         = (SELECT string_agg(r->>'name', ',' ORDER BY ord) FROM w81 d WHERE d.q = x.q AND mode = 'plain') AS same
FROM (SELECT DISTINCT q FROM w81) x ORDER BY q;
DELETE FROM pdb_nodes WHERE node_type = 'W81N';
