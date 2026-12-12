-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Pattern-CREATE endpoint derivation: an edge joins the rows it created
--
-- A pattern CREATE's edge connects the node rows the same statement
-- created, for every property payload.  Endpoint ids travel through the
-- builder-owned entity representation, whose system fields user
-- properties cannot shadow; reserved keys themselves are rejected
-- before this point.  Payloads below probe
-- the lookalike keys that can be mistaken for identity: id, ID, uid,
-- ref, numeric strings.
--
-- Label prefix WO5EP is reserved for this test.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;

SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type LIKE 'WO5EPR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'WO5EP%';
RESET client_min_messages;

SET plexaridb.current_graph = 'default';

SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO5EP1 {k: 1, id: 999111, ref: ''999112''})'
    '-[:WO5EPR1 {id: 999113}]->'
    '(b:WO5EP1 {k: 2, ID: ''999114'', uid: 999115}) RETURN a');

-- The edge's endpoints are exactly the two created node rows.
SELECT (e.from_node = a.node_id) AS from_is_created_a,
       (e.to_node   = b.node_id) AS to_is_created_b
FROM pdb_edges e,
     (SELECT node_id FROM pdb_nodes
       WHERE node_type = 'WO5EP1' AND (properties->>'k')::int = 1) a,
     (SELECT node_id FROM pdb_nodes
       WHERE node_type = 'WO5EP1' AND (properties->>'k')::int = 2) b
WHERE e.edge_type = 'WO5EPR1';

-- No dangling endpoints: both resolve to live node rows.
SELECT count(*) AS dangling
FROM pdb_edges e
WHERE e.edge_type = 'WO5EPR1'
  AND (NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node)
    OR NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node));

-- Multi-hop pattern in one statement: every hop binds to created rows.
SELECT count(*) AS created FROM pdb_cypher(
    'CREATE (a:WO5EP2 {k: 1})-[:WO5EPR2]->(b:WO5EP2 {k: 2})-[:WO5EPR2]->(c:WO5EP2 {k: 3}) '
    'RETURN a');
SELECT count(*) AS hops,
       bool_and(EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node)
            AND EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node))
       AS all_bound
FROM pdb_edges e WHERE e.edge_type = 'WO5EPR2';

-- ============================================================================
-- A write over a node bound to null
--
-- A node a CREATE names that is in scope -- bound by an earlier clause, an
-- import, a list subscript, a CASE or LET alias -- is that binding, never
-- a new node.  Bound to null, the relationship that names it raises 22004
-- (Neo4j: the relationship's node is missing), and a value that is no node
-- raises 42804, whatever form the null takes: an OPTIONAL MATCH miss, a WITH
-- projection, an UNWIND or FOREACH element, a CALL import, an aggregate's
-- null key.  A null never makes a fresh node, and an UNWIND null never
-- drops its relationship while keeping the statement's other nodes.
-- The statement's abort takes back what it wrote before the raise: no
-- failing form leaves a W378X node or a W378R relationship.
-- ============================================================================
SELECT count(*) FROM pdb_cypher('CREATE (:W378B {i: 1}), (:W378B {i: 3}), (:W378B {i: 9})-[:W378S]->(:W378B {i: 10})');

CREATE FUNCTION v378_try(q text, params jsonb DEFAULT '{}') RETURNS text
LANGUAGE plpgsql AS $$
DECLARE n0 bigint; e0 bigint; n1 bigint; e1 bigint; rows bigint;
BEGIN
  SELECT count(*) INTO n0 FROM pdb_nodes WHERE node_labels @> ARRAY['W378X'];
  SELECT count(*) INTO e0 FROM pdb_edges WHERE edge_type = 'W378R';
  BEGIN
    SELECT count(*) INTO rows FROM pdb_cypher(q, params);
  EXCEPTION WHEN others THEN
    RETURN SQLSTATE || ': ' || split_part(SQLERRM, ' at line', 1);
  END;
  SELECT count(*) INTO n1 FROM pdb_nodes WHERE node_labels @> ARRAY['W378X'];
  SELECT count(*) INTO e1 FROM pdb_edges WHERE edge_type = 'W378R';
  RETURN format('created %s nodes, %s relationships', n1 - n0, e1 - e0);
END $$;

CREATE TEMP TABLE v378_form (n int, form text, q text, params jsonb);
INSERT INTO v378_form VALUES
 (1, 'an OPTIONAL MATCH miss, a new end', 'OPTIONAL MATCH (z:W378None) CREATE (z)-[:W378R]->(:W378X)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (2, 'an OPTIONAL MATCH miss, a bound end', 'MATCH (b:W378B {i: 1}) OPTIONAL MATCH (z:W378None) CREATE (z)-[:W378R]->(b)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (3, 'an OPTIONAL MATCH miss, the other end', 'MATCH (b:W378B {i: 1}) OPTIONAL MATCH (z:W378None) CREATE (b)-[:W378R]->(z)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (4, 'a WITH projection', 'OPTIONAL MATCH (z:W378None) WITH z CREATE (z)-[:W378R]->(:W378X)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (5, 'an UNWIND element', 'UNWIND [null] AS x CREATE (x)-[:W378R]->(:W378X)', NULL),
 (6, 'an UNWIND element, a bound end', 'MATCH (b:W378B {i: 1}) UNWIND [null] AS x CREATE (b)-[:W378R]->(x)', NULL),
 (7, 'a FOREACH element', 'FOREACH (x IN [null] | CREATE (x)-[:W378R]->(:W378X))', NULL),
 (8, 'a FOREACH element, a bound end', 'MATCH (b:W378B {i: 1}) FOREACH (x IN [null] | CREATE (b)-[:W378R]->(x))', NULL),
 (9, 'a CALL import', 'OPTIONAL MATCH (z:W378None) CALL { WITH z CREATE (z)-[:W378R]->(:W378X) }', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (10, 'an aggregate''s null key', 'OPTIONAL MATCH (z:W378None) WITH z, count(*) AS c CREATE (z)-[:W378R]->(:W378X)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (11, 'a null list subscript', 'OPTIONAL MATCH (n:W378None) WITH [n][0] AS z CREATE (z)-[:W378R]->(:W378X)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (12, 'sixteen new nodes, then the null end',
  'OPTIONAL MATCH (z:W378None) CREATE (a1:W378X), (a2:W378X), (a3:W378X), (a4:W378X), (a5:W378X), (a6:W378X), (a7:W378X), (a8:W378X), (a9:W378X), (a10:W378X), (a11:W378X), (a12:W378X), (a13:W378X), (a14:W378X), (a15:W378X), (a16:W378X), (a1)-[:W378R]->(z)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (13, 'MERGE of a relationship', 'MATCH (b:W378B {i: 1}) OPTIONAL MATCH (z:W378None) MERGE (z)-[:W378R]->(b)', NULL),  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
 (14, 'a number', 'MATCH (b:W378B {i: 1}) UNWIND [1] AS x CREATE (b)-[:W378R]->(x)', NULL),
 (15, 'a map without an id', 'MATCH (b:W378B {i: 1}) UNWIND [{a: 1}] AS x CREATE (b)-[:W378R]->(x)', NULL),
 (16, 'a relationship', 'MATCH (b:W378B {i: 9})-[s:W378S]->() UNWIND [s] AS x CREATE (b)-[:W378R]->(x)', NULL),
 (17, 'a path', 'MATCH p = (:W378B {i: 9})-[:W378S]->() MATCH (b:W378B {i: 1}) UNWIND [p] AS x CREATE (b)-[:W378R]->(x)', NULL),
 (18, 'a parameter that is no node', 'WITH $x AS x MATCH (b:W378B {i: 1}) CREATE (b)-[:W378R]->(x)', '{"x": 5}'),
 (21, 'a bound node connects', 'MATCH (b:W378B {i: 1}) CREATE (b)-[:W378R]->(:W378X)', NULL),
 (22, 'a list subscript connects', 'MATCH (n:W378B {i: 1}) WITH [n][0] AS z CREATE (z)-[:W378R]->(:W378X)', NULL),
 (23, 'a CASE alias connects', 'MATCH (n:W378B {i: 1}) WITH CASE WHEN true THEN n END AS z CREATE (z)-[:W378R]->(:W378X)', NULL),
 (24, 'a LET alias connects', 'MATCH (n:W378B {i: 1}) LET z = n CREATE (z)-[:W378R]->(:W378X)', NULL),
 (25, 'MERGE through list subscripts', 'MATCH (n:W378B {i: 1}), (m:W378B {i: 3}) WITH [n][0] AS z, [m][0] AS y MERGE (z)-[:W378R]->(y)', NULL),
 (26, 'one node named twice', 'CREATE (a:W378X), (a)-[:W378R]->(:W378X)', NULL),
 (27, 'a name a WITH dropped is created', 'MATCH (n:W378B {i: 1}) WITH 1 AS one CREATE (n:W378X)-[:W378R]->(:W378X)', NULL),
 (28, 'a map with an id connects (the scope guard decides)', 'MATCH (b:W378B {i: 1}) UNWIND [{_id: $n}] AS x CREATE (b)-[:W378R]->(x)', NULL);
UPDATE v378_form SET params = jsonb_build_object('n', (SELECT node_id FROM pdb_nodes
  WHERE node_labels @> ARRAY['W378B'] AND (properties->>'i')::int = 3)) WHERE n = 28;
SELECT n, form, v378_try(q, coalesce(params, '{}')) AS answer FROM v378_form ORDER BY n;
-- every failing form left nothing: the W378X nodes and W378R relationships
-- are the ones the passing forms made
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_labels @> ARRAY['W378X']) AS w378x_nodes,
       (SELECT count(*) FROM pdb_edges WHERE edge_type = 'W378R') AS w378r_relationships;

-- the read side over an aggregate's null key: no match, as for any null
SELECT r FROM pdb_cypher('OPTIONAL MATCH (z:W378None) WITH z, count(*) AS c RETURN c, EXISTS { MATCH (z)-->() } AS e, COUNT { MATCH (z)-->() } AS k, [(z)-->(x) | x.i] AS l') r;  -- label-absent: the OPTIONAL MATCH misses, so its variable is null

-- a batch of CALL IN TRANSACTIONS: the failing batch is rolled back and
-- the others kept under ON ERROR CONTINUE; under ON ERROR FAIL the
-- statement fails (40000) and keeps nothing
SELECT v378_try('UNWIND [1, 2, 3] AS i CALL { WITH i OPTIONAL MATCH (b:W378B {i: i}) CREATE (:W378X {batch: i})-[:W378R]->(b) } IN TRANSACTIONS OF 1 ROWS ON ERROR CONTINUE RETURN count(*) AS n') AS on_error_continue;
SELECT array_agg((properties->>'batch')::int ORDER BY (properties->>'batch')::int) AS kept_batches
FROM pdb_nodes WHERE node_labels @> ARRAY['W378X'] AND properties ? 'batch';
SELECT v378_try('UNWIND [11, 12, 13] AS i CALL { WITH i OPTIONAL MATCH (b:W378B {i: i - 10}) CREATE (:W378X {batch: i})-[:W378R]->(b) } IN TRANSACTIONS OF 1 ROWS ON ERROR FAIL RETURN count(*) AS n') AS on_error_fail;
SELECT count(*) AS kept_after_fail FROM pdb_nodes
WHERE node_labels @> ARRAY['W378X'] AND (properties->>'batch')::int > 10;

-- LOAD CSV with an OPTIONAL MATCH endpoint: a row whose node is missing
-- fails the load; the filter the error's hint suggests loads the rest
COPY (SELECT l FROM (VALUES (0, 'i'), (1, '1'), (2, '2'), (3, '3')) v(o, l) ORDER BY o)
    TO '/tmp/plexaridb_v378.csv';
SELECT v378_try($q$LOAD CSV WITH HEADERS FROM 'file:///tmp/plexaridb_v378.csv' AS row OPTIONAL MATCH (b:W378B {i: toInteger(row.i)}) CREATE (:W378X {csv: row.i})-[:W378R]->(b)$q$) AS load_unfiltered;
SELECT v378_try($q$LOAD CSV WITH HEADERS FROM 'file:///tmp/plexaridb_v378.csv' AS row OPTIONAL MATCH (b:W378B {i: toInteger(row.i)}) WITH row, b WHERE b IS NOT NULL CREATE (:W378X {csv: row.i})-[:W378R]->(b)$q$) AS load_filtered;

-- uncaught, at the top level, then nothing of it is there
SELECT * FROM pdb_cypher('OPTIONAL MATCH (z:W378None) CREATE (:W378X {top: true})-[:W378R]->(z)');  -- label-absent: the OPTIONAL MATCH misses, so its variable is null
SELECT count(*) AS top_level_created FROM pdb_nodes
WHERE node_labels @> ARRAY['W378X'] AND properties ? 'top';

DROP TABLE v378_form;
DROP FUNCTION v378_try(text, jsonb);

-- ============================================================================
-- A relationship CREATE over many rows
--
-- Outside every scope, row-security restriction and edge-create hook, and
-- with properties built from values, the clause's rows are checked first,
-- then written in statements of many rows (plexaridb.create_edge_batch);
-- otherwise one statement a row.  Either way the answers are the same: ids
-- drawn in row order, past any id written explicitly, the rows bound in
-- order, nothing written when a row fails.  How the clause ran is read from
-- the topology's statement trigger: one call a statement.
--
-- Label prefix W459B is reserved for this section.
-- ============================================================================

SET client_min_messages TO warning;
DROP ROLE IF EXISTS w459b_rls;
RESET client_min_messages;
SET track_functions = 'all';
-- The statements a query's relationship inserts ran, and its answer.
CREATE FUNCTION pg_temp.w459b_run(q text, OUT statements bigint, OUT answer jsonb)
LANGUAGE plpgsql AS $$
DECLARE
    before bigint;
BEGIN
    SELECT coalesce(sum(calls), 0) INTO before FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_edge_type_counts_maintain_ins';
    SELECT jsonb_agg(r) INTO answer FROM pdb_cypher(q) r;
    SELECT coalesce(sum(calls), 0) - before INTO statements FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_edge_type_counts_maintain_ins';
END $$;

SELECT count(*) FROM pdb_cypher('UNWIND range(0, 9) AS i CREATE (:W459B {i: i})');

-- Six rows, in one statement: the ids ascend in row order, the map with a
-- null entry stored without it, a row whose map is all nulls has none
SELECT statements, answer FROM pg_temp.w459b_run($q$
    UNWIND range(1, 6) AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[e:W459B_R {w: CASE WHEN i % 2 = 0 THEN i * 10 END, k: i}]->(b)
    RETURN b.i AS i, e.w AS w, keys(e) AS keys$q$);
SELECT array_agg(i ORDER BY id) = array_agg(i ORDER BY i) AS ids_in_row_order,
       count(DISTINCT id) AS ids
FROM (SELECT (r->>'i')::int AS i, (r->>'id')::bigint AS id
        FROM pdb_cypher('MATCH (:W459B {i: 0})-[e:W459B_R]->(b) RETURN b.i AS i, id(e) AS id') r) s;
-- the same rows one at a time answer the same
SET plexaridb.create_edge_batch = off;
SELECT statements, answer FROM pg_temp.w459b_run($q$
    UNWIND range(1, 6) AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[e:W459B_S {w: CASE WHEN i % 2 = 0 THEN i * 10 END, k: i}]->(b)
    RETURN b.i AS i, e.w AS w, keys(e) AS keys$q$);
RESET plexaridb.create_edge_batch;
-- a payload row for each map with an entry, none for an empty one
SELECT count(*) AS payload_rows FROM pdb_edge_payload p JOIN pdb_edges_topology t USING (edge_id)
 WHERE t.edge_type_id = pdb_edge_type_id('W459B_R');
SELECT statements, answer FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i}) CREATE (a)-[:W459B_E {}]->(b)$q$);
SELECT count(*) AS empty_map_payload_rows FROM pdb_edge_payload p JOIN pdb_edges_topology t USING (edge_id)
 WHERE t.edge_type_id = pdb_edge_type_id('W459B_E');

-- An id written explicitly ahead of the sequence is passed over
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
SELECT last_value + 2, (SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['W459B'] LIMIT 1),
       (SELECT node_id FROM pdb_nodes WHERE node_labels @> ARRAY['W459B'] LIMIT 1), 'W459B_X'
  FROM pdb_edge_id_seq;
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND range(1, 4) AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i}) CREATE (a)-[:W459B_P]->(b)$q$);
SELECT count(*) AS written, count(DISTINCT edge_id) AS distinct_ids,
       bool_and(edge_id <> (SELECT edge_id FROM pdb_edges WHERE edge_type = 'W459B_X')) AS passed_over
  FROM pdb_edges WHERE edge_type = 'W459B_P';

-- A row that fails writes nothing of the clause
SELECT pdb_cypher('CREATE CONSTRAINT w459b_need_k FOR ()-[r:W459B_C]-() REQUIRE r.k IS NOT NULL')::jsonb->>'status' AS constraint_made;
DO $$ BEGIN
    PERFORM count(*) FROM pdb_cypher($q$
        UNWIND [1, 2, null, 4] AS k MATCH (a:W459B {i: 0}), (b:W459B {i: 1})
        CREATE (a)-[:W459B_C {k: k}]->(b)$q$);
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'refused: %', SQLERRM;
END $$;
SELECT count(*) AS constrained_written FROM pdb_edges WHERE edge_type = 'W459B_C';
SELECT pdb_cypher('DROP CONSTRAINT w459b_need_k')::jsonb->>'status' AS constraint_dropped;
DO $$ BEGIN
    PERFORM count(*) FROM pdb_cypher($q$
        UNWIND [1, 2, 99] AS i MATCH (a:W459B {i: 0}) OPTIONAL MATCH (b:W459B {i: i})
        CREATE (a)-[:W459B_N]->(b)$q$);
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'refused: %', SQLERRM;
END $$;
SELECT count(*) AS null_end_written FROM pdb_edges WHERE edge_type = 'W459B_N';

-- One row at a time, and what each row then sees:
-- a property that reads the graph counts the rows before it
SELECT statements, answer FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[e:W459B_G {seen: COUNT { (a)-[:W459B_G]->() }}]->(b) RETURN e.seen AS seen$q$);
-- a function not known to read only values
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[:W459B_F {l: labels(b)}]->(b)$q$);
-- a value-only function: no user function can take its name (a user
-- function's name has a namespace), so the registration is refused and the
-- call is the built-in's
SELECT pdb_register_cypher_function('left', 'null', 2);
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[:W459B_F {s: left(toString(i * 10), 1)}]->(b)$q$);
-- a node predicate that caps a node's relationships holds the cap
SET plexaridb.acl_node_predicate = $$(SELECT count(*) FROM plexaridb.pdb_edges_topology t
    WHERE t.from_node = node_id AND t.edge_type_id = plexaridb.pdb_edge_type_id('W459B_A')) < 2$$;
DO $$ BEGIN
    PERFORM count(*) FROM pdb_cypher($q$
        UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 5}), (b:W459B {i: i})
        CREATE (a)-[:W459B_A]->(b)$q$);
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'refused: %', SQLERRM;
END $$;
RESET plexaridb.acl_node_predicate;
SELECT count(*) AS capped_written FROM pdb_edges WHERE edge_type = 'W459B_A';
-- an enabled edge-create hook
CREATE FUNCTION plexaridb.w459b_hook(ctx jsonb) RETURNS void LANGUAGE sql AS $$ SELECT $$;
SELECT pdb_register_hook('after_edge_create', 'W459B_H', 'w459b_hook') AS hook \gset
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i}) CREATE (a)-[:W459B_H]->(b)$q$);
SELECT pdb_enable_hook(:hook, false) AS hook_disabled;
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i}) CREATE (a)-[:W459B_H]->(b)$q$);
SELECT pdb_unregister_hook(:hook) AS hook_removed;
DROP FUNCTION plexaridb.w459b_hook(jsonb);
-- a trigger on the topology or the payload that is not the extension's
CREATE FUNCTION public.w459b_user_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RETURN NULL; END $$;
CREATE TRIGGER w459b_user AFTER INSERT ON pdb_edge_payload
    FOR EACH ROW EXECUTE FUNCTION public.w459b_user_trg();
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i}) CREATE (a)-[:W459B_UT {i: i}]->(b)$q$);
DROP TRIGGER w459b_user ON pdb_edge_payload;
DROP FUNCTION public.w459b_user_trg();
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i}) CREATE (a)-[:W459B_UT {i: i}]->(b)$q$);
-- a budget of 2 kB for maps of 600 bytes: three rows a statement
SET plexaridb.create_batch_max_kb = 2;
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND range(1, 6) AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[:W459B_BB {s: left(replace('xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx', 'x', 'yyyyyy'), 600)}]->(b)$q$);
RESET plexaridb.create_batch_max_kb;
SELECT count(*) AS budget_written FROM pdb_edges WHERE edge_type = 'W459B_BB';
-- a tenant
SET plexaridb.tenant_id = 'w459b';
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2] AS i CREATE (a:W459B_T {i: i})-[:W459B_T]->(b:W459B_T {i: i + 10})$q$);
RESET plexaridb.tenant_id;

-- The other callers: MERGE of a path (the rows that create written together
-- as a CREATE's are, or a statement a row with plexaridb.merge_path_batch
-- off), a CREATE of sixteen elements and more (its clauses unrolled), FOREACH
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2] AS i MERGE (:W459B_M {i: i})-[:W459B_M]->(:W459B_M {j: i})-[:W459B_M]->(:W459B_M {k: i})$q$);
SELECT count(*) AS merged FROM pdb_edges WHERE edge_type = 'W459B_M';
SET plexaridb.merge_path_batch = off;
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2] AS i MERGE (:W459B_MO {i: i})-[:W459B_MO]->(:W459B_MO {j: i})-[:W459B_MO]->(:W459B_MO {k: i})$q$);
RESET plexaridb.merge_path_batch;
SELECT count(*) AS merged_a_row FROM pdb_edges WHERE edge_type = 'W459B_MO';
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 0}), (b:W459B {i: i})
    CREATE (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b),
           (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b),
           (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b),
           (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b), (a)-[:W459B_U]->(b)$q$);
SELECT count(*) AS unrolled, count(DISTINCT to_node) AS ends FROM pdb_edges WHERE edge_type = 'W459B_U';
SELECT statements FROM pg_temp.w459b_run($q$
    MATCH (a:W459B {i: 0}) FOREACH (i IN [1, 2, 3] | CREATE (a)-[:W459B_FE {i: i}]->(a))$q$);
SELECT count(*) AS foreach_written FROM pdb_edges WHERE edge_type = 'W459B_FE';

-- A named graph: the relationships are its members, not the default's
SELECT pdb_create_graph('w459b_g') IS NOT NULL AS graph_made;
SET plexaridb.current_graph = 'w459b_g';
SELECT count(*) FROM pdb_cypher('UNWIND range(0, 3) AS i CREATE (:W459B_NG {i: i})');
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B_NG {i: 0}), (b:W459B_NG {i: i}) CREATE (a)-[:W459B_NG]->(b)$q$);
SELECT r FROM pdb_cypher('MATCH (:W459B_NG)-[e:W459B_NG]->() RETURN count(e) AS in_graph') r;
RESET plexaridb.current_graph;
SELECT count(*) AS named_written, bool_or(t.in_default) AS in_default,
       count(s.edge_id) AS scope_rows
  FROM pdb_edges_topology t
  LEFT JOIN pdb_edge_scope s ON s.edge_id = t.edge_id
         AND s.graph_id = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w459b_g')
 WHERE t.edge_type_id = pdb_edge_type_id('W459B_NG');

-- Runs of every size in one session: the kept plan turns generic
SELECT n, (pg_temp.w459b_run(format($q$
    UNWIND range(1, %s) AS i MATCH (a:W459B {i: 9}), (b:W459B {i: i}) CREATE (a)-[:W459B_Z]->(b)$q$, n))).statements
  FROM generate_series(2, 9) n ORDER BY n;
SELECT count(*) AS sized_written FROM pdb_edges WHERE edge_type = 'W459B_Z';

-- The counts the store keeps agree with a recount
SELECT bool_and(c.count = r.cnt) AS type_counts_agree, count(*) AS types
  FROM (SELECT edge_type_id AS type_id, count(*) AS cnt FROM pdb_edges_topology GROUP BY 1) r
  JOIN pdb_edge_type_counts c USING (type_id)
 WHERE c.edge_type LIKE 'W459B%';

SELECT bool_and(tc.count = r.cnt) AS triple_counts_agree, count(*) AS triples
  FROM (SELECT c.edge_type AS rel_type, count(*) AS cnt
          FROM pdb_edges_topology t
          JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id
          JOIN pdb_nodes a ON a.node_id = t.from_node
          JOIN pdb_nodes b ON b.node_id = t.to_node
         WHERE a.node_labels = ARRAY['W459B'] AND b.node_labels = ARRAY['W459B']
         GROUP BY 1) r
  JOIN pdb_triple_counts tc
    ON tc.rel_type = r.rel_type AND tc.src_label = 'W459B' AND tc.dst_label = 'W459B';

-- Row security on the graph's tables, after the batch's plan was kept: the
-- clause runs one row at a time, under the policies
CREATE ROLE w459b_rls;
SELECT pdb_grant_tenant_access('w459b_rls') IS NOT NULL AS granted;
GRANT EXECUTE ON FUNCTION pg_temp.w459b_run(text) TO w459b_rls;
ALTER TABLE pdb_edges_topology ENABLE ROW LEVEL SECURITY;
CREATE POLICY w459b_all ON pdb_edges_topology TO w459b_rls USING (true) WITH CHECK (true);
SET ROLE w459b_rls;
SELECT statements FROM pg_temp.w459b_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459B {i: 8}), (b:W459B {i: i}) CREATE (a)-[:W459B_L]->(b)$q$);
RESET ROLE;
SELECT count(*) AS rls_written FROM pdb_edges WHERE edge_type = 'W459B_L';
DROP POLICY w459b_all ON pdb_edges_topology;
ALTER TABLE pdb_edges_topology DISABLE ROW LEVEL SECURITY;
DROP OWNED BY w459b_rls;
DROP ROLE w459b_rls;

-- ============================================================================
-- A node CREATE over many rows
--
-- Outside every scope, row-security restriction, node-create hook and
-- trigger of the user's, and with properties built from values, the
-- clause's rows are checked first, then written in statements of many rows
-- (plexaridb.create_node_batch); otherwise one statement a row.  Either way
-- the answers are the same: ids drawn in row order past every id a node
-- holds, the stored rows bound in order, nothing written when a row fails.
-- (An id another transaction is still inserting sends a statement's rows
-- one at a time: isolation spec node_create_batch_held_id.)  How the clause
-- ran is read from the nodes' statement trigger: one call a statement.
--
-- Label prefix W459C is reserved for this section.
-- ============================================================================

SET client_min_messages TO warning;
DROP ROLE IF EXISTS w459c_rls;
RESET client_min_messages;
SET track_functions = 'all';
-- The statements a query's node inserts ran, and its answer.
CREATE FUNCTION pg_temp.w459c_run(q text, OUT statements bigint, OUT answer jsonb)
LANGUAGE plpgsql AS $$
DECLARE
    before bigint;
BEGIN
    SELECT coalesce(sum(calls), 0) INTO before FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_label_counts_maintain_ins';
    SELECT jsonb_agg(r) INTO answer FROM pdb_cypher(q) r;
    SELECT coalesce(sum(calls), 0) - before INTO statements FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_label_counts_maintain_ins';
END $$;

-- Six rows, in one statement: the ids ascend in row order, a null entry is
-- stored without its key
SELECT statements, answer FROM pg_temp.w459c_run($q$
    UNWIND range(1, 6) AS i
    CREATE (n:W459C {i: i, w: CASE WHEN i % 2 = 0 THEN i * 10 END})
    RETURN n.i AS i, n.w AS w, keys(n) AS keys$q$);
SELECT array_agg(i ORDER BY id) = array_agg(i ORDER BY i) AS ids_in_row_order,
       count(DISTINCT id) AS ids
FROM (SELECT (r->>'i')::int AS i, (r->>'id')::bigint AS id
        FROM pdb_cypher('MATCH (n:W459C) RETURN n.i AS i, id(n) AS id') r) s;
-- the same rows one at a time answer the same
SET plexaridb.create_node_batch = off;
SELECT statements, answer FROM pg_temp.w459c_run($q$
    UNWIND range(1, 6) AS i
    CREATE (n:W459C_S {i: i, w: CASE WHEN i % 2 = 0 THEN i * 10 END})
    RETURN n.i AS i, n.w AS w, keys(n) AS keys$q$);
RESET plexaridb.create_node_batch;
-- two labels and no map, an empty map, a map of nulls: the rows as stored
SELECT statements, answer FROM pg_temp.w459c_run($q$
    UNWIND [1, 2, 3] AS i CREATE (n:W459C_A:W459C_B) RETURN labels(n) AS l, keys(n) AS k$q$);
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2] AS i CREATE (:W459C_E {})$q$);
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2] AS i CREATE (:W459C_E {z: null})$q$);
SELECT node_type, node_labels, properties, in_default, count(*) FROM pdb_nodes
 WHERE node_labels && ARRAY['W459C_A', 'W459C_E'] GROUP BY 1, 2, 3, 4 ORDER BY 1;
-- a bound variable creates nothing; the new end of each row's relationship
-- is written in one statement
SELECT statements, answer FROM pg_temp.w459c_run($q$
    UNWIND [1, 2, 3] AS i MATCH (a:W459C {i: i})
    CREATE (a)-[:W459C_R]->(b:W459C_P {i: i}) RETURN a.i AS a, b.i AS b$q$);

-- A key repeated within the clause, and one an existing node holds: the
-- same refusal at both switch values, nothing of the clause written
-- keys in the table, which the count below reads: the store holds them
-- instead when the setting is on and a store base is already published
SET plexaridb.constraint_keys_in_store = off;
SELECT pdb_cypher('CREATE CONSTRAINT w459c_key FOR (n:W459C_K) REQUIRE n.k IS UNIQUE')::jsonb->>'status' AS constraint_made;
RESET plexaridb.constraint_keys_in_store;
SELECT keys_in_store FROM pdb_declared_constraints WHERE constraint_name = 'w459c_key';
SELECT count(*) FROM pdb_cypher('CREATE (:W459C_K {k: 1})');
DO $$
DECLARE
    b text;
BEGIN
    FOREACH b IN ARRAY ARRAY['on', 'off'] LOOP
        PERFORM set_config('plexaridb.create_node_batch', b, true);
        BEGIN
            PERFORM count(*) FROM pdb_cypher('UNWIND [2, 3, 2] AS k CREATE (:W459C_K {k: k})');
        EXCEPTION WHEN OTHERS THEN RAISE NOTICE '% within: % (%)', b, SQLERRM, SQLSTATE;
        END;
        BEGIN
            PERFORM count(*) FROM pdb_cypher('UNWIND [4, 1] AS k CREATE (:W459C_K {k: k})');
        EXCEPTION WHEN OTHERS THEN RAISE NOTICE '% existing: % (%)', b, SQLERRM, SQLSTATE;
        END;
    END LOOP;
END $$;
-- A statement of 64 keys or more writes them with a plain INSERT: a
-- duplicate is refused the same way, inside the batch or against a node,
-- and nothing of the statement is kept; a batch without one is written.
DO $$
BEGIN
    BEGIN
        PERFORM count(*) FROM pdb_cypher('UNWIND range(100, 199) + [150] AS k CREATE (:W459C_K {k: k})');
    EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'large within: % (%)', SQLERRM, SQLSTATE;
    END;
    BEGIN
        PERFORM count(*) FROM pdb_cypher('UNWIND range(200, 299) + [1] AS k CREATE (:W459C_K {k: k})');
    EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'large existing: % (%)', SQLERRM, SQLSTATE;
    END;
END $$;
SELECT count(*) AS large_batch FROM pdb_cypher('UNWIND range(300, 399) AS k CREATE (:W459C_K {k: k})');
SELECT count(*) AS key_nodes FROM pdb_nodes WHERE node_labels @> ARRAY['W459C_K'];
SELECT count(*) AS keys_written FROM pdb_node_unique_keys WHERE constraint_name = 'w459c_key';
SELECT pdb_cypher('DROP CONSTRAINT w459c_key')::jsonb->>'status' AS constraint_dropped;

-- An id written explicitly ahead of the sequence: the batch's ids pass over
-- it, as one row's insert would, and the rows are written in one
-- statement, each once, in row order
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT last_value + 2, 'W459C_X', ARRAY['W459C_X'], '{}'::jsonb FROM pdb_node_id_seq;
SELECT statements FROM pg_temp.w459c_run($q$UNWIND range(1, 4) AS i CREATE (:W459C_Y {i: i})$q$);
SELECT count(*) AS written, count(DISTINCT node_id) AS distinct_ids,
       bool_and(node_id <> (SELECT node_id FROM pdb_nodes WHERE node_type = 'W459C_X')) AS passed_over,
       array_agg((properties->>'i')::int ORDER BY node_id) AS i_by_id
  FROM pdb_nodes WHERE node_type = 'W459C_Y';

-- One row at a time, and what each row then sees:
-- a property that reads the graph counts the rows before it
SELECT statements, answer FROM pg_temp.w459c_run($q$
    UNWIND [1, 2, 3] AS i CREATE (n:W459C_G {seen: COUNT { (:W459C_G) }}) RETURN n.seen AS seen$q$);
-- a value-only function: no user function can take its name, so the
-- registration is refused and the call is the built-in's
SELECT pdb_register_cypher_function('left', 'null', 2);
SELECT statements FROM pg_temp.w459c_run($q$
    UNWIND [1, 2] AS i CREATE (:W459C_F {s: left(toString(i * 10), 1)})$q$);
-- an enabled node-create hook
CREATE FUNCTION plexaridb.w459c_hook(ctx jsonb) RETURNS void LANGUAGE sql AS $$ SELECT $$;
SELECT pdb_register_hook('after_node_create', 'W459C_H', 'w459c_hook') AS hook \gset
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2, 3] AS i CREATE (:W459C_H {i: i})$q$);
SELECT pdb_enable_hook(:hook, false) AS hook_disabled;
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2, 3] AS i CREATE (:W459C_H {i: i})$q$);
SELECT pdb_unregister_hook(:hook) AS hook_removed;
DROP FUNCTION plexaridb.w459c_hook(jsonb);
-- a tenant: each node stamped with it
SET plexaridb.tenant_id = 'w459c';
SELECT statements, answer FROM pg_temp.w459c_run($q$
    UNWIND [1, 2] AS i CREATE (n:W459C_T {i: i}) RETURN n.i AS i, n.tenant_id AS t$q$);
RESET plexaridb.tenant_id;
-- a node predicate
SET plexaridb.acl_node_predicate = 'true';
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2] AS i CREATE (:W459C_Q {i: i})$q$);
RESET plexaridb.acl_node_predicate;

-- The other callers: FOREACH (its body runs once an element), a CREATE of a
-- path (its clauses unrolled: a statement each), a MERGE of a path (as the
-- CREATE, or one a row with plexaridb.merge_path_batch off)
SELECT statements FROM pg_temp.w459c_run($q$FOREACH (i IN [1, 2, 3] | CREATE (:W459C_FE {i: i}))$q$);
SELECT statements FROM pg_temp.w459c_run($q$
    UNWIND [1, 2] AS i CREATE (:W459C_U {i: i})-[:W459C_U]->(:W459C_U {j: i})$q$);
SELECT count(*) AS unrolled FROM pdb_nodes WHERE node_type = 'W459C_U';
SELECT statements FROM pg_temp.w459c_run($q$
    UNWIND [1, 2] AS i MERGE (:W459C_M {i: i})-[:W459C_M]->(:W459C_M {j: i})$q$);
SELECT count(*) AS merged FROM pdb_nodes WHERE node_type = 'W459C_M';
SET plexaridb.merge_path_batch = off;
SELECT statements FROM pg_temp.w459c_run($q$
    UNWIND [1, 2] AS i MERGE (:W459C_MO {i: i})-[:W459C_MO]->(:W459C_MO {j: i})$q$);
RESET plexaridb.merge_path_batch;
SELECT count(*) AS merged_a_row FROM pdb_nodes WHERE node_type = 'W459C_MO';

-- A named graph: the nodes are its members, not the default's
SELECT pdb_create_graph('w459c_g') IS NOT NULL AS graph_made;
SET plexaridb.current_graph = 'w459c_g';
SELECT statements FROM pg_temp.w459c_run($q$UNWIND range(1, 3) AS i CREATE (:W459C_NG {i: i})$q$);
SELECT r FROM pdb_cypher('MATCH (n:W459C_NG) RETURN count(n) AS in_graph') r;
RESET plexaridb.current_graph;
SELECT count(*) AS named_written, bool_or(n.in_default) AS in_default, count(g.node_id) AS member_rows
  FROM pdb_nodes n
  LEFT JOIN pdb_node_graphs g ON g.node_id = n.node_id
         AND g.graph_id = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w459c_g')
 WHERE n.node_labels @> ARRAY['W459C_NG'];

-- Runs of every size in one session: the kept plan turns generic; past
-- 10,000 rows a second statement
SELECT n, (pg_temp.w459c_run(format($q$UNWIND range(1, %s) AS i CREATE (:W459C_Z {i: i})$q$, n))).statements
  FROM generate_series(2, 9) n ORDER BY n;
SELECT statements FROM pg_temp.w459c_run($q$UNWIND range(1, 10005) AS i CREATE (:W459C_W {i: i})$q$);
SELECT count(*) AS chunked_written, count(DISTINCT node_id) AS ids,
       min((properties->>'i')::int) AS lo, max((properties->>'i')::int) AS hi
  FROM pdb_nodes WHERE node_type = 'W459C_W';

-- A constraint's keys: one row a node, each found by its key
-- keys in the table, which the count below reads: the store holds them
-- instead when the setting is on and a store base is already published
SET plexaridb.constraint_keys_in_store = off;
SELECT pdb_cypher('CREATE CONSTRAINT w459c_ukey FOR (n:W459C_UK) REQUIRE n.k IS UNIQUE')::jsonb->>'status' AS constraint_made;
RESET plexaridb.constraint_keys_in_store;
SELECT keys_in_store FROM pdb_declared_constraints WHERE constraint_name = 'w459c_ukey';
SELECT statements FROM pg_temp.w459c_run($q$UNWIND range(1, 5) AS k CREATE (:W459C_UK {k: k})$q$);
SELECT count(*) AS key_rows FROM pdb_node_unique_keys
 WHERE constraint_name = 'w459c_ukey';
SELECT r FROM pdb_cypher('UNWIND range(1, 5) AS k MATCH (n:W459C_UK {k: k}) RETURN count(n) AS found') r;
SELECT pdb_cypher('DROP CONSTRAINT w459c_ukey')::jsonb->>'status' AS constraint_dropped;

-- A trigger on the nodes that is not the extension's: one statement a row,
-- as without the batch; with the trigger disabled, the batch again
CREATE FUNCTION public.w459c_user_trg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RETURN NULL; END $$;
CREATE TRIGGER w459c_user AFTER INSERT ON pdb_nodes
    FOR EACH STATEMENT EXECUTE FUNCTION public.w459c_user_trg();
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2, 3] AS i CREATE (:W459C_UT {i: i})$q$);
ALTER TABLE pdb_nodes DISABLE TRIGGER w459c_user;
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2, 3] AS i CREATE (:W459C_UT {i: i})$q$);
DROP TRIGGER w459c_user ON pdb_nodes;
DROP FUNCTION public.w459c_user_trg();
-- maps of 600 bytes and a budget of 1 kB: a statement a row; 2 kB: six
-- rows in two statements
SET plexaridb.create_batch_max_kb = 1;
SELECT statements FROM pg_temp.w459c_run($q$
    UNWIND range(1, 6) AS i CREATE (:W459C_BB {i: i, s: left(replace('xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx', 'x', 'yyyyyy'), 600)})$q$);
SET plexaridb.create_batch_max_kb = 2;
SELECT statements FROM pg_temp.w459c_run($q$
    UNWIND range(7, 12) AS i CREATE (:W459C_BB {i: i, s: left(replace('xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx', 'x', 'yyyyyy'), 600)})$q$);
RESET plexaridb.create_batch_max_kb;
SELECT count(*) AS budget_written, min(length(properties->>'s')) AS len
  FROM pdb_nodes WHERE node_type = 'W459C_BB';

-- The label counts agree with a recount
SELECT bool_and(c.count = r.cnt) AS label_counts_agree, count(*) AS labels
  FROM (SELECT l, count(*) AS cnt FROM pdb_nodes, unnest(node_labels) l
         WHERE l LIKE 'W459C%' GROUP BY 1) r
  JOIN pdb_label_counts c ON c.label = r.l;

-- Row security on the nodes, after the batch's plan was kept: the clause
-- runs one row at a time, under the policies
CREATE ROLE w459c_rls;
SELECT pdb_grant_tenant_access('w459c_rls') IS NOT NULL AS granted;
GRANT EXECUTE ON FUNCTION pg_temp.w459c_run(text) TO w459c_rls;
ALTER TABLE pdb_nodes ENABLE ROW LEVEL SECURITY;
CREATE POLICY w459c_all ON pdb_nodes TO w459c_rls USING (true) WITH CHECK (true);
SET ROLE w459c_rls;
SELECT statements FROM pg_temp.w459c_run($q$UNWIND [1, 2, 3] AS i CREATE (:W459C_L {i: i})$q$);
RESET ROLE;
SELECT count(*) AS rls_written FROM pdb_nodes WHERE node_type = 'W459C_L';
DROP POLICY w459c_all ON pdb_nodes;
ALTER TABLE pdb_nodes DISABLE ROW LEVEL SECURITY;
DROP OWNED BY w459c_rls;
DROP ROLE w459c_rls;

-- ============================================================================
-- The node batch written without its INSERT statement
-- (plexaridb.create_node_batch_direct): the rows, the triggers' work and the
-- refusals are the statement's.  Label prefix W551 is reserved for this
-- section.
-- ============================================================================
SET client_min_messages TO warning;
DROP ROLE IF EXISTS w551_ro;
RESET client_min_messages;
CREATE FUNCTION pg_temp.w551_direct() RETURNS bigint LANGUAGE sql AS
$$ SELECT (pdb_expand_cache_stats() ->> 'create_node_batch_direct')::bigint $$;
-- one shape of rows, written directly (W551) and by the statement (W551_S)
CREATE FUNCTION pg_temp.w551_batch(label text, OUT stmts bigint, OUT direct bigint)
LANGUAGE plpgsql AS $$
DECLARE
    d0 bigint := pg_temp.w551_direct();
    n bigint;
BEGIN
    SELECT r.statements INTO stmts FROM pg_temp.w459c_run(format(
        'UNWIND range(1, 5) AS i CREATE (:%s {i: i, w: CASE WHEN i %% 2 = 0 THEN i END})', label)) r;
    SELECT r.statements INTO n FROM pg_temp.w459c_run(format(
        'UNWIND range(1, 3) AS i CREATE (:%s:W551_B)', label)) r;
    stmts := stmts + n;
    direct := pg_temp.w551_direct() - d0;
END $$;
SELECT * FROM pg_temp.w551_batch('W551');
SET plexaridb.create_node_batch_direct = off;
SELECT * FROM pg_temp.w551_batch('W551_S');
RESET plexaridb.create_node_batch_direct;
-- A query's refusal, and which write raised it: the batch's statement, one
-- row's statement, or neither (the batch written directly).
CREATE FUNCTION pg_temp.w551_try(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    m text;
    c text;
BEGIN
    PERFORM count(*) FROM pdb_cypher(q);
    RETURN 'written';
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, c = PG_EXCEPTION_CONTEXT;
    RETURN m || ' -- ' || CASE WHEN c LIKE '%FROM ROWS FROM (pg_catalog.unnest($1)%' THEN 'the batch statement'
                               WHEN c LIKE '%INSERT INTO%' THEN 'one row''s statement'
                               ELSE 'no statement' END;
END $$;
-- each column as the statement writes it, the defaults included
CREATE VIEW pg_temp.w551_rows AS
SELECT node_labels[1] AS label, properties, node_labels[2:] AS more, graph_id, in_default,
       vector_embedding IS NULL AS no_embedding, created_at IS NOT NULL AS created,
       updated_at = created_at AS updated
  FROM pdb_nodes WHERE node_labels[1] LIKE 'W551%';
SELECT count(*) AS rows_differ FROM (
    (SELECT properties, more, graph_id, in_default, no_embedding, created, updated
       FROM pg_temp.w551_rows WHERE label = 'W551'
     EXCEPT ALL
     SELECT properties, more, graph_id, in_default, no_embedding, created, updated
       FROM pg_temp.w551_rows WHERE label = 'W551_S')
    UNION ALL
    (SELECT properties, more, graph_id, in_default, no_embedding, created, updated
       FROM pg_temp.w551_rows WHERE label = 'W551_S'
     EXCEPT ALL
     SELECT properties, more, graph_id, in_default, no_embedding, created, updated
       FROM pg_temp.w551_rows WHERE label = 'W551')) x;
SELECT label, properties, more, graph_id, in_default, no_embedding, created, updated
  FROM pg_temp.w551_rows ORDER BY label, properties::text, more;
-- the statement triggers' work: the label counts
SELECT label, count FROM pdb_label_counts WHERE label LIKE 'W551%' ORDER BY label;
-- a key the uniqueness constraint holds, inside the batch and against a
-- node: refused both ways, nothing written
SELECT pdb_cypher('CREATE CONSTRAINT w551_key FOR (n:W551_K) REQUIRE n.k IS UNIQUE')::jsonb->>'status' AS constraint_made;
SELECT count(*) FROM pdb_cypher('CREATE (:W551_K {k: 1})');
DO $$
DECLARE
    b text;
BEGIN
    FOREACH b IN ARRAY ARRAY['on', 'off'] LOOP
        PERFORM set_config('plexaridb.create_node_batch_direct', b, true);
        BEGIN
            PERFORM count(*) FROM pdb_cypher('UNWIND [2, 3, 2] AS k CREATE (:W551_K {k: k})');
        EXCEPTION WHEN OTHERS THEN RAISE NOTICE '% within: % (%)', b, SQLERRM, SQLSTATE;
        END;
        BEGIN
            PERFORM count(*) FROM pdb_cypher('UNWIND [4, 1] AS k CREATE (:W551_K {k: k})');
        EXCEPTION WHEN OTHERS THEN RAISE NOTICE '% existing: % (%)', b, SQLERRM, SQLSTATE;
        END;
    END LOOP;
END $$;
SELECT count(*) AS keys_kept FROM pdb_nodes WHERE node_type = 'W551_K';
-- a tenant: the batch goes a row at a time before this path (row
-- security), the guard's stamp on each row both ways
SET plexaridb.tenant_id = 'w551';
SELECT * FROM pg_temp.w551_batch('W551_T');
SET plexaridb.create_node_batch_direct = off;
SELECT * FROM pg_temp.w551_batch('W551_TS');
RESET plexaridb.create_node_batch_direct;
RESET plexaridb.tenant_id;
SELECT label, properties, more FROM pg_temp.w551_rows
 WHERE label IN ('W551_T', 'W551_TS') ORDER BY properties::text, label, more;
-- a named graph: the nodes are its members, both ways
SELECT pdb_create_graph('w551_g') IS NOT NULL AS graph_made;
SET plexaridb.current_graph = 'w551_g';
SELECT * FROM pg_temp.w551_batch('W551_G');
SET plexaridb.create_node_batch_direct = off;
SELECT * FROM pg_temp.w551_batch('W551_GS');
RESET plexaridb.create_node_batch_direct;
SELECT r FROM pdb_cypher('MATCH (n) WHERE n:W551_G OR n:W551_GS RETURN labels(n)[0] AS l, count(n) AS in_graph ORDER BY l') r;
RESET plexaridb.current_graph;
SELECT label, graph_id = (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w551_g') AS its_graph,
       in_default, count(*)
  FROM pg_temp.w551_rows WHERE label IN ('W551_G', 'W551_GS') GROUP BY 1, 2, 3 ORDER BY 1;
-- a CHECK constraint on the table: the statement writes the batch
ALTER TABLE pdb_nodes ADD CONSTRAINT w551_check CHECK (graph_id > 0);
SELECT * FROM pg_temp.w551_batch('W551_C');
ALTER TABLE pdb_nodes DROP CONSTRAINT w551_check;
SELECT count(*) AS check_written FROM pdb_nodes WHERE node_type = 'W551_C';
-- a rule on the table is refused when it is created (the section on rules
-- below holds the rest)
CREATE RULE w551_rule AS ON INSERT TO pdb_nodes DO ALSO NOTIFY w551;
-- a role without INSERT on the nodes: the statement's refusal, both ways
CREATE ROLE w551_ro;
SELECT pdb_grant_tenant_access('w551_ro') IS NOT NULL AS granted;
REVOKE INSERT ON pdb_nodes FROM w551_ro;
GRANT EXECUTE ON FUNCTION pg_temp.w551_try(text) TO w551_ro;
SET SESSION AUTHORIZATION w551_ro;
SELECT pg_temp.w551_try('UNWIND [1, 2, 3] AS i CREATE (:W551_RO {i: i})') AS no_insert_on;
SET plexaridb.create_node_batch_direct = off;
SELECT pg_temp.w551_try('UNWIND [1, 2, 3] AS i CREATE (:W551_RO {i: i})') AS no_insert_off;
RESET plexaridb.create_node_batch_direct;
RESET SESSION AUTHORIZATION;
SELECT count(*) AS ro_written FROM pdb_nodes WHERE node_type = 'W551_RO';
DROP OWNED BY w551_ro;
DROP ROLE w551_ro;

-- ============================================================================
-- The batch's cheaper reads: a plain map's one-pass check, a created node
-- no clause reads, a key's claim read from its canonical text, the id
-- sequence's privilege asked once.  Each answers as the row-at-a-time path
-- (plexaridb.create_node_batch off).  Label prefix W551P is reserved for
-- this section.
-- ============================================================================
CREATE FUNCTION pg_temp.w551p_both(q text) RETURNS TABLE (batch text, outcome text)
LANGUAGE plpgsql AS $$
DECLARE
    b text;
    m text;
BEGIN
    FOREACH b IN ARRAY ARRAY['on', 'off'] LOOP
        PERFORM set_config('plexaridb.create_node_batch', b, true);
        BEGIN
            SELECT string_agg(r::text, ' ') INTO m FROM pdb_cypher(replace(q, '$b', b)) r;
            batch := b; outcome := m;
        EXCEPTION WHEN OTHERS THEN
            batch := b; outcome := SQLSTATE || ' ' || SQLERRM;
        END;
        PERFORM set_config('plexaridb.create_node_batch', 'on', true);
        RETURN NEXT;
    END LOOP;
END $$;
-- a null value is dropped; an engine key and a reserved key are refused; a
-- map value and a list value are kept
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS i CREATE (:W551P_N {i: i, z: null, b: "$b"})');
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS i CREATE (:W551P_E {_meta_i: i})');
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS i CREATE (:W551P_E {_id: i})');
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS i CREATE (:W551P_E {m: {a: i}})');
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS i CREATE (:W551P_L {l: [i, i], b: "$b"})');
-- a value null in one row only, from the rows themselves
SELECT * FROM pg_temp.w551p_both('UNWIND [{i: 1, z: 1}, {i: 2}, {i: 3, z: null}] AS r CREATE (:W551P_R {i: r.i, z: r.z, b: "$b"})');
SELECT node_type, properties FROM pdb_nodes WHERE node_type LIKE 'W551P%'
 ORDER BY node_type, properties::text;
-- a created node no clause reads: the counts and the nodes as when it is
-- read; read by a RETURN, a WITH or a path, its value is there
SELECT * FROM pg_temp.w551p_both('UNWIND range(1, 3) AS i CREATE (p:W551P_V {i: i, b: "$b"})');
SELECT * FROM pg_temp.w551p_both('UNWIND range(1, 2) AS i CREATE (p:W551P_W {i: i}) RETURN p.i AS i, labels(p) AS l');
SELECT * FROM pg_temp.w551p_both('UNWIND range(1, 2) AS i CREATE (p:W551P_W {i: i}) WITH p RETURN p.i AS i');
SELECT * FROM pg_temp.w551p_both('UNWIND range(1, 2) AS i CREATE q = (p:W551P_W {i: i}) RETURN length(q) AS len, nodes(q)[0].i AS i');
SELECT * FROM pg_temp.w551p_both('UNWIND range(1, 2) AS i CREATE (p:W551P_W {i: i}), (p)-[:W551P_WR]->(:W551P_W {i: i + 10})');
SELECT properties->>'b' AS batch, count(*) FROM pdb_nodes WHERE node_type = 'W551P_V' GROUP BY 1 ORDER BY 1;
SELECT count(*) AS w_nodes, count(*) FILTER (WHERE (properties->>'i')::int > 10) AS w_ends
  FROM pdb_nodes WHERE node_type = 'W551P_W';
-- a map literal of field reads, the fields taken as they sit when the read
-- would return them: a missing field is null (dropped), a map field whole,
-- a duration's fields its computed accessors (seconds = 7200, not the
-- stored 0), a null row null, a number's field a TypeError, a node deleted
-- in the statement an EntityNotFound
SELECT * FROM pg_temp.w551p_both('UNWIND [{i: 1, m: {a: 1}}, {i: 2}] AS r CREATE (:W551P_F {i: r.i, m: r.m, x: r.missing, b: "$b"})');
SELECT properties FROM pdb_nodes WHERE node_type = 'W551P_F' ORDER BY properties::text;
SELECT r FROM pdb_cypher('WITH duration({days: 3, hours: 2}) AS d UNWIND [1, 2] AS i RETURN {h: d.hours, s: d.seconds, dd: d.days} AS m') r;
SELECT r FROM pdb_cypher('UNWIND [null, {i: 1}] AS r RETURN {i: r.i} AS m') r;
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS r CREATE (:W551P_X {i: r.i})');
SELECT count(*) FROM pdb_cypher('CREATE (:W551P_DEL {i: 1}), (:W551P_DEL {i: 2})');
SELECT * FROM pg_temp.w551p_both('MATCH (n:W551P_DEL) DELETE n WITH n RETURN {i: n.i} AS m');
SELECT r FROM pdb_cypher('MATCH (n:W551P_DEL) RETURN {i: n.i, l: labels(n)} AS m ORDER BY m.i') r;
-- a key's claim from its canonical text: a string holding the text's own
-- separators, and a number written two ways, refused within the batch and
-- against a node; a different string of the same length is a different key
SELECT pdb_cypher('CREATE CONSTRAINT w551p_key FOR (n:W551P_K) REQUIRE n.k IS UNIQUE')::jsonb->>'status' AS constraint_made;
SELECT count(*) FROM pdb_cypher('CREATE (:W551P_K {k: "s1:|;"}), (:W551P_K {k: 7})');
SELECT * FROM pg_temp.w551p_both('UNWIND ["a:b|", "a:b|"] AS k CREATE (:W551P_K {k: k})');
SELECT * FROM pg_temp.w551p_both('UNWIND [2, 2.0] AS k CREATE (:W551P_K {k: k})');
SELECT * FROM pg_temp.w551p_both('UNWIND ["x", "s1:|;"] AS k CREATE (:W551P_K {k: k})');
SELECT * FROM pg_temp.w551p_both('UNWIND [8, 7.0] AS k CREATE (:W551P_K {k: k})');
SELECT * FROM pg_temp.w551p_both('UNWIND [2.5, 2.50] AS k CREATE (:W551P_K {k: k})');
SELECT * FROM pg_temp.w551p_both('UNWIND ["$b:1", "$b:2|", "$b s1:|"] AS k CREATE (:W551P_K {k: k})');
SELECT (r::jsonb)->>'nodes_created' AS distinct_written
  FROM pdb_cypher('UNWIND ["s1:|", "s1:"] AS k CREATE (:W551P_K {k: k})') r;
SELECT properties->>'k' AS k FROM pdb_nodes WHERE node_type = 'W551P_K' ORDER BY 1;
-- a role with INSERT but not the id sequence: nextval's own refusal, both ways
SET client_min_messages TO warning;
DROP ROLE IF EXISTS w551p_ro;
RESET client_min_messages;
CREATE ROLE w551p_ro;
SELECT pdb_grant_tenant_access('w551p_ro') IS NOT NULL AS granted;
REVOKE USAGE, UPDATE ON SEQUENCE pdb_node_id_seq FROM w551p_ro;
GRANT EXECUTE ON FUNCTION pg_temp.w551p_both(text) TO w551p_ro;
SET SESSION AUTHORIZATION w551p_ro;
SELECT * FROM pg_temp.w551p_both('UNWIND [1, 2] AS i CREATE (:W551P_RO {i: i})');
RESET SESSION AUTHORIZATION;
SELECT count(*) AS ro_written FROM pdb_nodes WHERE node_type = 'W551P_RO';
DROP OWNED BY w551p_ro;
DROP ROLE w551p_ro;

-- ============================================================================
-- Rules on the graph tables.  The extension writes its tables through
-- data-modifying statements in WITH, where PostgreSQL refuses a DO ALSO rule
-- and an INSTEAD rule writes elsewhere or nowhere: a rule on any of them is
-- refused when it is created, naming the table.  A rule put in place past
-- that refusal (here: written into pg_rewrite under allow_system_table_mods)
-- makes a Cypher write raise an error naming the table and the rule.  An
-- audit is an AFTER trigger, which every write runs.  Label prefix W557 is
-- reserved for this section.
-- ============================================================================
CREATE TABLE w557_host (x int);
CREATE FUNCTION pg_temp.w557_ddl(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE q;
    RETURN 'created';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ' ' || SQLERRM;
END $$;
-- every kind of rule on each table the Cypher writes go through
SELECT t, k, pg_temp.w557_ddl(format('CREATE RULE w557_r AS ON %s TO %I %s', e, t, a)) AS outcome
  FROM unnest(ARRAY['pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload']) AS t,
       (VALUES ('insert also', 'INSERT', 'DO ALSO NOTIFY w557'),
               ('insert instead', 'INSERT', 'DO INSTEAD NOTIFY w557'),
               ('insert instead nothing', 'INSERT', 'DO INSTEAD NOTHING'),
               ('update also', 'UPDATE', 'DO ALSO NOTIFY w557'),
               ('update instead nothing', 'UPDATE', 'DO INSTEAD NOTHING'),
               ('delete also', 'DELETE', 'DO ALSO NOTIFY w557'),
               ('delete instead nothing', 'DELETE', 'DO INSTEAD NOTHING'),
               ('conditional', 'INSERT', 'WHERE NEW IS NOT NULL DO ALSO INSERT INTO w557_host VALUES (1)')) AS r (k, e, a)
 ORDER BY 1, 2;
SELECT pg_temp.w557_ddl('CREATE OR REPLACE RULE w557_r AS ON INSERT TO pdb_nodes DO ALSO NOTIFY w557') AS or_replace;
-- an INSTEAD rule that redirects the insert, whose RETURNING would answer
-- for nodes that are not in the graph
SELECT pg_temp.w557_ddl('CREATE RULE w557_r AS ON INSERT TO pdb_nodes DO INSTEAD '
                        'INSERT INTO w557_host VALUES (1) RETURNING 0::bigint, ''''::text, '
                        '''{}''::jsonb, NULL::real[], 1, NULL::timestamp, NULL::timestamp, '
                        '''{}''::text[], true') AS redirect;
-- the other tables the extension writes so, and the edge view
SELECT t, pg_temp.w557_ddl(format('CREATE RULE w557_r AS ON INSERT TO %I DO ALSO NOTIFY w557', t)) AS outcome
  FROM unnest(ARRAY['pdb_declared_constraints', 'pdb_node_graphs', 'pdb_label_count_deltas',
                    'pdb_edges']) AS t ORDER BY 1;
-- replica mode does not let one through
SET session_replication_role = replica;
SELECT pg_temp.w557_ddl('CREATE RULE w557_r AS ON INSERT TO pdb_nodes DO ALSO NOTIFY w557') AS replica;
RESET session_replication_role;
SELECT count(*) AS rules_on_graph_tables FROM pg_rewrite
 WHERE ev_class IN ('pdb_nodes'::regclass, 'pdb_edges_topology'::regclass, 'pdb_edge_payload'::regclass);
-- a user table, and a table of the same name in another schema, take rules
SELECT pg_temp.w557_ddl('CREATE RULE w557_u AS ON INSERT TO w557_host DO ALSO NOTIFY w557') AS user_table;
SELECT pg_temp.w557_ddl('CREATE OR REPLACE RULE w557_u AS ON INSERT TO w557_host DO INSTEAD NOTHING') AS user_replace;
CREATE SCHEMA w557_other;
CREATE TABLE w557_other.pdb_nodes (x int);
SELECT pg_temp.w557_ddl('CREATE RULE w557_o AS ON INSERT TO w557_other.pdb_nodes DO ALSO NOTIFY w557') AS other_schema;
DROP SCHEMA w557_other CASCADE;
DROP RULE w557_u ON w557_host;
-- A rule past the refusal: one on the user table, moved onto a graph table
-- in pg_rewrite.  Each call undoes the move.
CREATE FUNCTION pg_temp.w557_past(tbl text, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    m text;
BEGIN
    PERFORM set_config('allow_system_table_mods', 'on', true);
    CREATE RULE w557_past AS ON INSERT TO w557_host DO ALSO NOTIFY w557;
    UPDATE pg_rewrite SET ev_class = tbl::regclass WHERE rulename = 'w557_past';
    UPDATE pg_class SET relhasrules = true WHERE oid = tbl::regclass;
    BEGIN
        EXECUTE q;
        m := 'written';
    EXCEPTION WHEN OTHERS THEN
        m := SQLSTATE || ' ' || SQLERRM;
    END;
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = m;
EXCEPTION WHEN raise_exception THEN
    RETURN SQLERRM;
END $$;
SELECT t, k, pg_temp.w557_past(t, q) AS outcome
  FROM (VALUES
    ('pdb_nodes', 'one node', 'SELECT count(*) FROM pdb_cypher(''CREATE (:W557P)'')'),
    ('pdb_nodes', 'node merge', 'SELECT count(*) FROM pdb_cypher(''MERGE (:W557P {k: 1})'')'),
    ('pdb_nodes', 'node batch', 'SELECT count(*) FROM pdb_cypher(''UNWIND range(1, 3) AS i CREATE (:W557P {i: i})'')'),
    ('pdb_nodes', 'merge batch', 'SELECT count(*) FROM pdb_cypher(''UNWIND range(1, 3) AS i MERGE (:W557P {m: i})'')'),
    ('pdb_edges_topology', 'one edge', 'SELECT count(*) FROM pdb_cypher(''CREATE (:W557P)-[:W557R]->(:W557P)'')'),
    ('pdb_edges_topology', 'edge batch', 'SELECT count(*) FROM pdb_cypher(''UNWIND range(1, 3) AS i CREATE (:W557P)-[:W557R]->(:W557P)'')'),
    ('pdb_edge_payload', 'edge with properties', 'SELECT count(*) FROM pdb_cypher(''CREATE (:W557P)-[:W557R {w: 1}]->(:W557P)'')'),
    ('pdb_edge_payload', 'edge batch with properties', 'SELECT count(*) FROM pdb_cypher(''UNWIND range(1, 3) AS i CREATE (:W557P)-[:W557R {w: i}]->(:W557P)'')'),
    ('pdb_edge_payload', 'pdb_create_edge', 'SELECT pdb_create_node(955701, ''W557P''), pdb_create_node(955702, ''W557P''), pdb_create_edge(955701, 955702, ''W557R'', ''{"w": 1}'')')
  ) AS c (t, k, q) ORDER BY 1, 2;
SELECT count(*) AS past_written FROM pdb_nodes WHERE node_type = 'W557P';
SELECT count(*) AS past_rules_left FROM pg_rewrite WHERE rulename = 'w557_past';
-- with the rule gone, the session writes again
SELECT r FROM pdb_cypher('CREATE (:W557P)-[:W557R {w: 1}]->(:W557P) RETURN 1 AS ok') r;
-- CREATE OR REPLACE over a rule already on a graph table reaches the
-- refusal; a table with rules is not renamed back into the set
CREATE FUNCTION pg_temp.w557_replace() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('allow_system_table_mods', 'on', true);
    CREATE RULE w557_past AS ON INSERT TO w557_host DO ALSO NOTIFY w557;
    UPDATE pg_rewrite SET ev_class = 'pdb_nodes'::regclass WHERE rulename = 'w557_past';
    UPDATE pg_class SET relhasrules = true WHERE oid = 'pdb_nodes'::regclass;
    PERFORM set_config('allow_system_table_mods', 'off', true);
    CREATE OR REPLACE RULE w557_past AS ON INSERT TO pdb_nodes DO ALSO NOTIFY w557b;
    RETURN 'replaced';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ' ' || SQLERRM;
END $$;
SELECT pg_temp.w557_replace() AS replace_existing;
SELECT pg_temp.w557_ddl('ALTER TABLE pdb_declared_constraints RENAME TO w557_dc; '
                        'CREATE RULE w557_dc_r AS ON INSERT TO w557_dc DO ALSO NOTIFY w557; '
                        'ALTER TABLE w557_dc RENAME TO pdb_declared_constraints') AS renamed_back;
SELECT count(*) AS declared_constraints_kept FROM pg_class
 WHERE relname = 'pdb_declared_constraints' AND NOT relhasrules;
-- An audit by an AFTER trigger: every Cypher write lands and is audited.
CREATE TABLE w557_audit (tbl text, op text);
CREATE FUNCTION w557_audit_row() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO w557_audit VALUES (TG_TABLE_NAME, TG_OP);
    RETURN NULL;
END $$;
CREATE TRIGGER w557_audit AFTER INSERT OR UPDATE ON pdb_nodes
    FOR EACH ROW EXECUTE FUNCTION w557_audit_row();
CREATE TRIGGER w557_audit AFTER INSERT OR UPDATE ON pdb_edges_topology
    FOR EACH ROW EXECUTE FUNCTION w557_audit_row();
CREATE TRIGGER w557_audit AFTER INSERT OR UPDATE ON pdb_edge_payload
    FOR EACH ROW EXECUTE FUNCTION w557_audit_row();
CREATE FUNCTION pg_temp.w557_audited(q text) RETURNS TABLE (tbl text, op text, n bigint)
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM w557_audit;
    PERFORM count(*) FROM pdb_cypher(q);
    RETURN QUERY SELECT a.tbl, a.op, count(*) FROM w557_audit a GROUP BY 1, 2 ORDER BY 1, 2;
END $$;
SELECT 'one node' AS w, a.* FROM pg_temp.w557_audited('CREATE (:W557A {k: 0})') a;
SELECT 'node merge' AS w, a.* FROM pg_temp.w557_audited('MERGE (:W557A {k: 1})') a;
SELECT 'node batch' AS w, a.* FROM pg_temp.w557_audited('UNWIND range(1, 3) AS i CREATE (:W557A {i: i})') a;
SELECT 'merge batch' AS w, a.* FROM pg_temp.w557_audited('UNWIND range(1, 3) AS i MERGE (:W557A {m: i})') a;
SELECT 'set' AS w, a.* FROM pg_temp.w557_audited('MATCH (n:W557A) WHERE n.i IS NOT NULL SET n.s = 1') a;
SELECT 'one edge' AS w, a.* FROM pg_temp.w557_audited('CREATE (:W557A)-[:W557R]->(:W557A)') a;
SELECT 'edge with properties' AS w, a.* FROM pg_temp.w557_audited('CREATE (:W557A)-[:W557R {w: 1}]->(:W557A)') a;
SELECT 'edge batch' AS w, a.* FROM pg_temp.w557_audited('UNWIND range(1, 3) AS i CREATE (:W557A)-[:W557R {w: i}]->(:W557A)') a;
SELECT 'merge edge' AS w, a.* FROM pg_temp.w557_audited('MATCH (a:W557A {k: 0}), (b:W557A {k: 1}) MERGE (a)-[:W557M {w: 2}]->(b)') a;
SELECT count(*) AS audited_nodes FROM pdb_nodes WHERE node_type = 'W557A';
SELECT r FROM pdb_cypher('MATCH (:W557A)-[r]->(:W557A) RETURN type(r) AS t, count(*) AS n ORDER BY t') r;
DROP TRIGGER w557_audit ON pdb_nodes;
DROP TRIGGER w557_audit ON pdb_edges_topology;
DROP TRIGGER w557_audit ON pdb_edge_payload;

RESET track_functions;

-- Cleanup
SET client_min_messages TO warning;
DELETE FROM pdb_edges WHERE edge_type LIKE 'WO5EPR%';
DELETE FROM pdb_nodes WHERE node_type LIKE 'WO5EP%';
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W378B OR n:W378X DETACH DELETE n');
RESET client_min_messages;
