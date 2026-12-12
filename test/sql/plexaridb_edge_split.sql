-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The edge row split: pdb_edges_topology + the sparse
-- pdb_edge_payload, with pdb_edges the updatable view over them.  This
-- holds what the view accepts and refuses and the invariants of the split.
CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public;

-- ---------------------------------------------------------------------------
-- Shape: pdb_edges is a view over the topology and payload tables.
-- ---------------------------------------------------------------------------
SELECT relkind FROM pg_class WHERE oid = 'pdb_edges'::regclass;
SELECT relkind FROM pg_class WHERE oid = 'pdb_edges_topology'::regclass;
SELECT relkind FROM pg_class WHERE oid = 'pdb_edge_payload'::regclass;
SELECT reloptions FROM pg_class WHERE oid = 'pdb_edges'::regclass;
-- The payload's key is the access method's index, not a constraint: the
-- graph store serves the payload, and uniqueness by edge id is the access
-- method's own rule.
SELECT indexname, indexdef LIKE '%pdb_graph_idx%(edge_id)' AS by_id_through_the_am
  FROM pg_indexes WHERE tablename = 'pdb_edge_payload' ORDER BY 1;
SELECT count(*) AS view_lacks_created_at
  FROM pg_attribute WHERE attrelid = 'pdb_edges'::regclass AND attname = 'created_at';

INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
SELECT 957000 + g, 'V157Node', jsonb_build_object('i', g), ARRAY['V157Node']
  FROM generate_series(1, 6) g;

-- ---------------------------------------------------------------------------
-- Payload sparsity: an edge without properties (and default weight) has no
-- payload row; the view reads '{}' and 1.0 for it.
-- ---------------------------------------------------------------------------
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, weight) VALUES
  (957001, 957001, 957002, 'V157_REL', '{}', 1.0),
  (957002, 957002, 957003, 'V157_REL', '{"k": 1}', 1.0),
  (957003, 957003, 957004, 'V157_REL', '{}', 2.5),
  (957004, 957004, 957005, 'V157_REL', NULL, NULL);
SELECT edge_id, properties, weight FROM pdb_edges
 WHERE edge_id BETWEEN 957001 AND 957004 ORDER BY 1;
SELECT edge_id, properties, weight FROM pdb_edge_payload
 WHERE edge_id BETWEEN 957001 AND 957004 ORDER BY 1;
SELECT count(*) AS topology_rows FROM pdb_edges_topology
 WHERE edge_id BETWEEN 957001 AND 957004;

-- The view allocates an edge_id when none is given.
INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (957005, 957006, 'V157_REL');
SELECT count(*) AS allocated_one FROM pdb_edges
 WHERE from_node = 957005 AND to_node = 957006 AND edge_id > 0;

-- A type written through the view is interned once; the count follows the
-- statement (the INSTEAD OF triggers buffer rows, the flush applies them
-- set-wise, so the topology statement triggers fire once).
SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'V157_REL';

-- ---------------------------------------------------------------------------
-- UPDATE through the view: a payload-only change leaves the topology row
-- alone (its address is unchanged: the store row was not rewritten), a
-- payload that empties out is removed, and an endpoint change rewrites
-- the topology row's endpoint.
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE v157_xmin AS
  SELECT edge_id, ctid AS before FROM pdb_edges_topology WHERE edge_id IN (957001, 957002, 957003);
UPDATE pdb_edges SET properties = '{"k": 2}' WHERE edge_id = 957002;
UPDATE pdb_edges SET weight = 1.0 WHERE edge_id = 957003;
UPDATE pdb_edges SET properties = '{"new": true}' WHERE edge_id = 957001;
SELECT t.edge_id, t.ctid = x.before AS topology_untouched
  FROM pdb_edges_topology t JOIN v157_xmin x USING (edge_id) ORDER BY 1;
SELECT edge_id, properties, weight FROM pdb_edge_payload
 WHERE edge_id BETWEEN 957001 AND 957003 ORDER BY 1;
UPDATE pdb_edges SET to_node = 957006 WHERE edge_id = 957001;
-- (The row's address is its id, so an endpoint change does not move it;
-- the new endpoint is the witness.)
SELECT t.edge_id, t.to_node FROM pdb_edges_topology t WHERE t.edge_id = 957001;

-- Retyping through the view re-interns.
UPDATE pdb_edges SET edge_type = 'V157_OTHER' WHERE edge_id = 957004;
SELECT edge_type, count FROM pdb_edge_type_counts WHERE edge_type IN ('V157_REL', 'V157_OTHER') ORDER BY 1;

-- ---------------------------------------------------------------------------
-- DELETE through the view cascades the payload; the type count follows.
-- ---------------------------------------------------------------------------
DELETE FROM pdb_edges WHERE edge_id = 957002;
SELECT count(*) AS payload_gone FROM pdb_edge_payload WHERE edge_id = 957002;
SELECT count FROM pdb_edge_type_counts WHERE edge_type = 'V157_REL';
SELECT count(*) AS payload_orphans
  FROM pdb_edge_payload p
 WHERE NOT EXISTS (SELECT 1 FROM pdb_edges_topology t WHERE t.edge_id = p.edge_id);

-- ---------------------------------------------------------------------------
-- Cypher MERGE matches and locks through the topology table (the view's
-- payload side is nullable, so FOR UPDATE cannot be applied to it).
-- ---------------------------------------------------------------------------
SELECT pdb_cypher('MATCH (a:V157Node {i: 5}), (b:V157Node {i: 6}) MERGE (a)-[r:V157_REL]->(b) RETURN count(r) AS n');
SELECT pdb_cypher('MATCH (a:V157Node {i: 5}), (b:V157Node {i: 6}) MERGE (a)-[r:V157_REL {tag: "x"}]->(b) RETURN r.tag AS tag');
SELECT count(*) AS merged_with_props FROM pdb_edges
 WHERE from_node = 957005 AND to_node = 957006 AND properties @> '{"tag": "x"}';

-- ---------------------------------------------------------------------------
-- The type catalog is never deleted by a rebuild: ids are what the
-- topology rows point at.  A rebuild recounts in place.
-- ---------------------------------------------------------------------------
UPDATE pdb_edge_types SET count = 0 WHERE edge_type LIKE 'V157%';
SELECT scope, rows > 0 AS rebuilt FROM pdb_count_store_rebuild() ORDER BY scope;
SELECT edge_type, count FROM pdb_edge_type_counts WHERE edge_type IN ('V157_REL', 'V157_OTHER') ORDER BY 1;
SELECT count(*) AS edges_still_typed FROM pdb_edges
 WHERE edge_type LIKE 'V157%' AND edge_type_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- What the view refuses, and what it accepts: a conflict target is a
-- table feature; a bare DO NOTHING passes through.
-- ---------------------------------------------------------------------------
\set VERBOSITY terse
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (957099, 957001, 957002, 'V157_REL') ON CONFLICT (edge_id) DO NOTHING;
\set VERBOSITY default
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
VALUES (957099, 957001, 957002, 'V157_REL') ON CONFLICT DO NOTHING;
SELECT count(*) AS inserted_once FROM pdb_edges WHERE edge_id = 957099;

-- ---------------------------------------------------------------------------
-- The view's buffer holds a statement's rows in this backend's memory, one
-- buffer per subtransaction level, and is discarded with whatever
-- statement or subtransaction it was queued in.
-- ---------------------------------------------------------------------------
-- A savepoint takes back its own rows and no others.
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (957101, 957001, 957002, 'V157_BUF');
SAVEPOINT s1;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (957102, 957001, 957002, 'V157_BUF');
ROLLBACK TO s1;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (957103, 957001, 957002, 'V157_BUF');
COMMIT;
SELECT array_agg(edge_id ORDER BY edge_id) AS savepoint_kept_its_neighbours FROM pdb_edges
 WHERE edge_type = 'V157_BUF';
-- A statement that fails queues nothing for the next one: the row triggers
-- ran, the flush did not.
CREATE FUNCTION v157_fail(i int) RETURNS bigint LANGUAGE plpgsql AS $f$
BEGIN
    IF i = 3 THEN RAISE EXCEPTION 'v157 refuses row %', i; END IF;
    RETURN 957110 + i;
END $f$;
BEGIN;
SAVEPOINT s2;
\set VERBOSITY terse
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT v157_fail(g), 957001, 957002, 'V157_BUF' FROM generate_series(1, 4) g;
\set VERBOSITY default
ROLLBACK TO s2;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (957119, 957001, 957002, 'V157_BUF');
COMMIT;
SELECT count(*) AS only_the_next_statements_row FROM pdb_edges
 WHERE edge_id BETWEEN 957111 AND 957119;
-- A nested statement in a subtransaction that fails after its own flush takes
-- back its own row, and the outer statement's rows queued before it stay
-- queued: its flush never took them.
CREATE FUNCTION v157_nested(i int) RETURNS bigint LANGUAGE plpgsql AS $f$
BEGIN
    IF i = 2 THEN
        BEGIN
            INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
            VALUES (957129, 957001, 957002, 'V157_BUF');
            RAISE EXCEPTION 'v157 takes it back';
        EXCEPTION WHEN raise_exception THEN
            NULL;
        END;
    END IF;
    RETURN 957120 + i;
END $f$;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT v157_nested(g), 957001, 957002, 'V157_BUF' FROM generate_series(1, 3) g;
SELECT array_agg(edge_id ORDER BY edge_id) AS outer_rows_survive_a_nested_failure FROM pdb_edges
 WHERE edge_id BETWEEN 957120 AND 957129;
-- An update and a delete go the same way, and RETURNING sees the resolved row.
UPDATE pdb_edges SET properties = '{"v": 1}' WHERE edge_id = 957101 RETURNING edge_id, properties;
SELECT edge_id, properties FROM pdb_edges WHERE edge_id = 957101;
DELETE FROM pdb_edges WHERE edge_id = 957103 RETURNING edge_id;
-- Past work_mem the rows spill to a temporary file, and all of them, payloads
-- included, reach the tables.
SET work_mem = '64kB';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
SELECT 957200000 + g, 957001, 957002, 'V157_SPILL', jsonb_build_object('pad', repeat('x', 200))
FROM generate_series(1, 5000) g;
RESET work_mem;
SELECT count(*) AS spilled_rows, count(*) FILTER (WHERE length(properties->>'pad') = 200) AS with_payload
FROM pdb_edges WHERE edge_type = 'V157_SPILL';
DELETE FROM pdb_edges WHERE edge_type = 'V157_SPILL';
-- A prepared transaction may write through the view: the view's buffer
-- uses no temporary object, which PREPARE TRANSACTION would refuse.
BEGIN;
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
VALUES (957131, 957001, 957002, 'V157_BUF', '{"prepared": true}');
PREPARE TRANSACTION 'v157_prepared';
SELECT count(*) AS not_visible_while_prepared FROM pdb_edges WHERE edge_id = 957131;
COMMIT PREPARED 'v157_prepared';
SELECT properties AS committed_prepared FROM pdb_edges WHERE edge_id = 957131;
DROP FUNCTION v157_fail(int);
DROP FUNCTION v157_nested(int);

-- ---------------------------------------------------------------------------
-- The planner removes the payload join when a query reads no payload column,
-- because it learns the payload's edge_id is unique (graph_tam.c's
-- relation-info hook); a read of properties or weight keeps the join, and
-- the answers are the base tables' own.
-- ---------------------------------------------------------------------------
CREATE FUNCTION pg_temp.v627_plan(q text, p_verbose boolean DEFAULT false) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    line text;
    plan text := '';
BEGIN
    FOR line IN EXECUTE format('EXPLAIN (COSTS OFF, VERBOSE %s) ', CASE WHEN p_verbose THEN 'true' ELSE 'false' END) || q LOOP
        plan := plan || line || E'\n';
    END LOOP;
    RETURN plan;
END $$;
SELECT pg_temp.v627_plan('SELECT count(*) FROM pdb_edges') !~ 'pdb_edge_payload'
       AS topology_only_count_reads_no_payload,
       pg_temp.v627_plan('SELECT edge_id, from_node, to_node, edge_type FROM pdb_edges') !~ 'pdb_edge_payload'
       AS topology_columns_read_no_payload,
       pg_temp.v627_plan('SELECT edge_id, properties FROM pdb_edges') ~ 'pdb_edge_payload'
       AS properties_read_the_payload,
       pg_temp.v627_plan('SELECT sum(weight) FROM pdb_edges') ~ 'pdb_edge_payload'
       AS weight_reads_the_payload;
SELECT (SELECT count(*) FROM pdb_edges) = (SELECT count(*) FROM pdb_edges_topology) AS count_is_topology,
       (SELECT array_agg(ROW(edge_id, properties, weight) ORDER BY edge_id) FROM pdb_edges
         WHERE edge_type LIKE 'V157%')
     = (SELECT array_agg(ROW(t.edge_id, coalesce(p.properties, '{}'::jsonb), coalesce(p.weight, 1.0::real))
                         ORDER BY t.edge_id)
          FROM pdb_edges_topology t
          JOIN pdb_edge_types c ON c.type_id = t.edge_type_id
          LEFT JOIN pdb_edge_payload p ON p.edge_id = t.edge_id
         WHERE c.edge_type LIKE 'V157%') AS payload_rows_unchanged;

-- A join to the nodes by id is known to match at most one node.
SELECT pg_temp.v627_plan('SELECT e.edge_id, n.node_type FROM pdb_edges_topology e
                          JOIN pdb_nodes n ON n.node_id = e.to_node', true)
       ~ 'Inner Unique: true' AS node_join_is_unique;

-- The proof is planner-only: a range or a cross-type comparison on the key
-- answers as before, and a self-join on the key (which PostgreSQL 18 may
-- remove, now that the key is known unique) keeps one row per node.
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'V157Node'
          AND node_id > 957000 AND node_id < 957003) AS range_rows,
       (SELECT count(*) FROM pdb_nodes WHERE node_id = 957001::int4) AS int4_key_rows,
       (SELECT count(*) FROM pdb_nodes a JOIN pdb_nodes b ON a.node_id = b.node_id
         WHERE a.node_type = 'V157Node')
     = (SELECT count(*) FROM pdb_nodes WHERE node_type = 'V157Node') AS node_self_join,
       (SELECT count(*) FROM pdb_edge_payload a JOIN pdb_edge_payload b ON a.edge_id = b.edge_id)
     = (SELECT count(*) FROM pdb_edge_payload) AS payload_self_join;

-- The two graph-scope functions do not keep a query serial:
-- pdb_edge_in_graph_id reads only its arguments and two tables (parallel
-- safe); pdb_statement_graph_id reads the leader's running statement
-- (parallel restricted).
SELECT proname, proparallel FROM pg_proc
WHERE pronamespace = 'plexaridb'::regnamespace
  AND proname IN ('pdb_edge_in_graph_id', 'pdb_statement_graph_id')
ORDER BY proname;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SELECT pg_temp.v627_plan('SELECT count(*) FROM pdb_edges e WHERE pdb_edge_in_graph_id(e.edge_id, 1)')
       ~ 'Gather' AS graph_filter_runs_parallel;
SELECT (SELECT count(*) FROM pdb_edges e WHERE pdb_edge_in_graph_id(e.edge_id, 1))
     = (SELECT count(*) FROM pdb_edges_topology WHERE in_default) AS parallel_filter_answer;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;

-- Cleanup (scoped).
DELETE FROM pdb_edges WHERE edge_type LIKE 'V157%';
DELETE FROM pdb_nodes WHERE node_type = 'V157Node';
DELETE FROM pdb_edge_type_counts WHERE edge_type LIKE 'V157%';
DROP TABLE v157_xmin;
