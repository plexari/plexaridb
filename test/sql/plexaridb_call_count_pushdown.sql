-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
-- ============================================================================
-- A count over a standalone CALL is the procedure's row count:
-- `CALL proc(...) YIELD ... RETURN count(*)` runs
-- `SELECT count(*) FROM proc(...)` and emits one row instead of
-- building a Cypher row per yielded row to count them.  count(col)
-- counts the non-null values of that yielded column.  Any other
-- aggregate, a group key, a Filter between the CALL and the aggregate,
-- or a CALL fed by rows is not pushed down: the executor builds one row
-- per yielded row and aggregates them.
--
-- Setup: six V56N nodes (ids 956001-956006) whose V56E edges make node
-- 956001 a hub, projected into memory as v56_proj.
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type = 'V56E';
DELETE FROM pdb_nodes WHERE node_type = 'V56N';
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pdb_mem_project_list() WHERE projection_name = 'v56_proj') THEN
        PERFORM pdb_mem_project_drop('v56_proj');
    END IF;
END $$;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 956000 + i, 'V56N', ARRAY['V56N'], jsonb_build_object('id', 956000 + i)
FROM generate_series(1, 6) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 956000 + i, 956000 + i, 956001, 'V56E', '{}' FROM generate_series(2, 6) i;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (956010, 956001, 956002, 'V56E', '{}'), (956011, 956003, 956004, 'V56E', '{}');
SELECT pdb_mem_project('v56_proj', '{"node_types":"V56N","edge_types":"V56E"}'::jsonb) IS NOT NULL AS projected;
RESET client_min_messages;

-- Each query runs with plexaridb.count_store_paths on and off, and the
-- rows must match.  pdb_count_store_hits() advances by one when the count
-- was pushed down, and the helper prints that difference.
CREATE TEMP TABLE v56_tmp (x int);
CREATE OR REPLACE FUNCTION pg_temp.v56(q text) RETURNS TABLE(mode text, res jsonb)
LANGUAGE plpgsql AS $$
DECLARE before bigint; after bigint;
BEGIN
    PERFORM set_config('plexaridb.count_store_paths', 'on', true);
    before := pdb_count_store_hits();
    RETURN QUERY SELECT 'on'::text, r FROM pdb_cypher(q) r;
    after := pdb_count_store_hits();
    RETURN QUERY SELECT 'count_store_hits', to_jsonb(after - before);
    PERFORM set_config('plexaridb.count_store_paths', 'off', true);
    RETURN QUERY SELECT 'off'::text, r FROM pdb_cypher(q) r;
    PERFORM set_config('plexaridb.count_store_paths', 'on', true);
END $$;

-- (1) count(*) over the rows the PageRank procedure yields is pushed.
SELECT * FROM pg_temp.v56($$
    CALL pdb.mem_project_pagerank('v56_proj', 0.85, 20, 0.000001) YIELD node_id, score
    RETURN count(*) AS cnt$$);

-- (2) count(col) over a yielded column, with an alias, is pushed.
SELECT * FROM pg_temp.v56($$
    CALL pdb.mem_project_pagerank('v56_proj', 0.85, 20, 0.000001) YIELD node_id, score
    RETURN count(score) AS scored, count(*) AS cnt$$);

-- (3) a query with an aggregate other than count is not pushed: the rows
-- are identical and the hit count does not move.
SELECT * FROM pg_temp.v56($$
    CALL pdb.mem_project_pagerank('v56_proj', 0.85, 20, 0.000001) YIELD node_id, score
    RETURN count(*) AS cnt, round(sum(score) * 1000) AS total$$);

-- (4) a predicate between the CALL and the count is not pushed.
SELECT * FROM pg_temp.v56($$
    CALL pdb.mem_project_pagerank('v56_proj', 0.85, 20, 0.000001) YIELD node_id, score
    WHERE node_id <> 956001
    RETURN count(*) AS cnt$$);

-- (5) a grouping key is not pushed.
SELECT * FROM pg_temp.v56($$
    CALL pdb.mem_project_pagerank('v56_proj', 0.85, 20, 0.000001) YIELD node_id, score
    RETURN node_id % 2 AS parity, count(*) AS cnt ORDER BY parity$$);

-- (6) an unknown procedure still raises ProcedureNotFound.
SELECT pdb_cypher('CALL pdb.no_such_procedure(1) YIELD x RETURN count(*) AS cnt');

-- Cleanup (scoped; edges before nodes)
SELECT pdb_mem_project_drop('v56_proj') IS NOT NULL AS dropped;
DELETE FROM pdb_edges WHERE edge_type = 'V56E';
DELETE FROM pdb_nodes WHERE node_type = 'V56N';
