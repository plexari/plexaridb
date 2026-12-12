-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Load extension
CREATE EXTENSION IF NOT EXISTS plexaridb;

-- ==============================================================================
-- MERGE error propagation — no silent swallowing
-- ==============================================================================
-- MERGE (Cypher's upsert) raises an error when its CREATE branch fails,
-- instead of returning empty or partial results.  A node MERGE whose
-- retries run out does not pass its input row on as if it were written; a
-- relationship MERGE or CREATE whose insert fails stops the statement
-- rather than continuing without the relationship; and an unexpected SPI
-- status in a retry loop is an error.  Test 7 shows a MERGE refused for a
-- null property value raising its error.
-- ==============================================================================

SET client_min_messages TO warning;

-- Clean slate
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;

RESET client_min_messages;

-- ==============================================================================
-- Test 1: Basic MERGE creates node when none exists
-- ==============================================================================
SELECT pdb_cypher('
  MERGE (n:TestMerge {name: "Alice"})
  RETURN n.name AS name
');

-- ==============================================================================
-- Test 2: MERGE finds existing node (ON MATCH path)
-- ==============================================================================
SELECT pdb_cypher('
  MERGE (n:TestMerge {name: "Alice"})
  RETURN n.name AS name
');

-- ==============================================================================
-- Test 3: MERGE with ON CREATE SET properly creates and sets
-- ==============================================================================
SELECT pdb_cypher('
  MERGE (n:TestMerge {name: "Bob"})
  ON CREATE SET n.status = "new"
  ON MATCH SET n.status = "existing"
  RETURN n.name AS name, n.status AS status
');

-- ==============================================================================
-- Test 4: MERGE with ON MATCH SET finds existing and sets
-- ==============================================================================
SELECT pdb_cypher('
  MERGE (n:TestMerge {name: "Bob"})
  ON CREATE SET n.status = "new"
  ON MATCH SET n.status = "existing"
  RETURN n.name AS name, n.status AS status
');

-- ==============================================================================
-- Test 5: MERGE relationship — creates edge between existing nodes
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:TestMerge {name: "Alice"})
  MATCH (b:TestMerge {name: "Bob"})
  MERGE (a)-[r:KNOWS]->(b)
  RETURN type(r) AS rel_type
');

-- ==============================================================================
-- Test 6: MERGE relationship — finds existing edge (ON MATCH path)
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:TestMerge {name: "Alice"})
  MATCH (b:TestMerge {name: "Bob"})
  MERGE (a)-[r:KNOWS]->(b)
  RETURN type(r) AS rel_type
');

-- ==============================================================================
-- Test 7: MERGE of a node with a null property value raises an error
-- ==============================================================================
SELECT pdb_cypher('
  MERGE (n:TestMerge {name: null})
  RETURN n.name AS name
');

-- ==============================================================================
-- Test 8: MERGE relationship with properties — creates with props
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:TestMerge {name: "Alice"})
  MATCH (b:TestMerge {name: "Bob"})
  MERGE (a)-[r:LIKES {weight: 0.5}]->(b)
  RETURN type(r) AS rel_type, r.weight AS w
');

-- ==============================================================================
-- Test 9: MERGE relationship with properties — matches existing
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:TestMerge {name: "Alice"})
  MATCH (b:TestMerge {name: "Bob"})
  MERGE (a)-[r:LIKES {weight: 0.5}]->(b)
  RETURN type(r) AS rel_type, r.weight AS w
');

-- ==============================================================================
-- Test 10: Verify data integrity — correct node count after merges
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (n:TestMerge)
  RETURN n.name AS name
  ORDER BY n.name
');

-- ==============================================================================
-- Test 11: Verify edge count — no duplicates from repeated merges
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:TestMerge)-[r]->(b:TestMerge)
  RETURN type(r) AS rel_type, a.name AS from_name, b.name AS to_name
  ORDER BY type(r)
');

-- ==============================================================================
-- Test 12: CREATE of a relationship with a null property value creates
-- the relationship without that property, as Cypher does, and returns
-- its row rather than skipping it
-- ==============================================================================
SELECT pdb_cypher('
  MATCH (a:TestMerge {name: "Alice"}), (b:TestMerge {name: "Bob"})
  CREATE (a)-[r:BROKEN {val: null}]->(b)
  RETURN type(r) AS t
');

-- ==============================================================================
-- MERGE runs only what it can match and create as written
-- ==============================================================================
-- A relationship MERGE with an endpoint not bound before it matches or
-- creates the whole pattern; a longer path is merged whole, not cut to its
-- first hop; comma patterns, label alternatives and an inline WHERE are
-- refused, not dropped; `<-` creates the relationship the way it points;
-- an endpoint bound to null and a null property are refused; and every
-- matched relationship gets its ON MATCH.  Each shape below either runs as
-- written, twice (create, then match), or is refused before anything is
-- written.  The V326* labels and their counts belong to this section.
SELECT count(*) AS fixture FROM pdb_cypher('
  CREATE (:V326M {i: 10})-[:V326R]->(:V326M {i: 11}), (:V326M {i: 20})');
SELECT count(*) AS fixture FROM pdb_cypher('
  MATCH (a:V326M {i: 10}), (b:V326M {i: 11})
  CREATE (a)-[:V326P]->(b), (a)-[:V326P]->(b)');
CREATE FUNCTION v326_counts() RETURNS text LANGUAGE sql AS $$
  SELECT 'nodes ' || (SELECT count(*) FROM pdb_nodes
                       WHERE EXISTS (SELECT 1 FROM unnest(node_labels) l WHERE l LIKE 'V326%'))
      || ', rels ' || (SELECT count(*) FROM pdb_edges WHERE edge_type LIKE 'V326%') $$;
SELECT v326_counts() AS before_refusals;

-- An endpoint not bound by an earlier clause (either end) and a path of
-- two relationships run as Neo4j's MERGE does: the first two match the
-- V326R relationship created above, and the path, which nothing matches whole,
-- is created whole (an unlabelled node and two relationships; see the path
-- MERGE section below).  Refused when planned: more than one pattern,
-- label alternatives, an inline WHERE.
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}) MERGE (a)-[r:V326R]->(b:V326M {i: 11}) RETURN b.i');
SELECT * FROM pdb_cypher('MATCH (b:V326M {i: 11}) MERGE (a:V326M {i: 10})-[r:V326R]->(b) RETURN a.i');
SELECT * FROM pdb_cypher('MERGE (a:V326X {k: 1}), (b:V326X {k: 2}) RETURN a');
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (c:V326M {i: 20}) MERGE (a)-[:V326R]->(b)-[:V326S]->(c) RETURN 1');
SELECT * FROM pdb_cypher('MERGE (n:V326M|V326X {i: 1}) RETURN n');
SELECT * FROM pdb_cypher('MERGE (n:V326M WHERE n.i = 1) RETURN n');
SELECT v326_counts() AS after_refusals;

-- Both ends bound: created once, then matched -- the second run answers
-- what the first created, and its ON MATCH runs, not its ON CREATE.
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (b:V326M {i: 20})
  MERGE p = (a)-[r:V326N {w: 1}]->(b) ON CREATE SET r.c = 1 ON MATCH SET r.m = 1
  RETURN r.w AS w, r.c AS c, r.m AS m, length(p) AS len, startNode(r).i AS from_i');
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (b:V326M {i: 20})
  MERGE p = (a)-[r:V326N {w: 1}]->(b) ON CREATE SET r.c = 1 ON MATCH SET r.m = 1
  RETURN r.w AS w, r.c AS c, r.m AS m, length(p) AS len, startNode(r).i AS from_i');
SELECT v326_counts() AS after_create_then_match;

-- Several matching relationships: one row each, each with its ON MATCH.
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (b:V326M {i: 11})
  MERGE (a)-[r:V326P]->(b) ON MATCH SET r.m = true RETURN r.m AS m');
SELECT count(*) AS parallel_rels_set FROM pdb_edges
 WHERE edge_type = 'V326P' AND properties ? 'm';

-- `<-` creates from the right-hand node to the left-hand one, and the
-- second run matches it: one relationship.  Undirected matches either way.
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (b:V326M {i: 20})
  MERGE (a)<-[r:V326L]-(b) RETURN startNode(r).i AS from_i, endNode(r).i AS to_i');
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (b:V326M {i: 20})
  MERGE (a)<-[r:V326L]-(b) RETURN startNode(r).i AS from_i, endNode(r).i AS to_i');
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 11}), (b:V326M {i: 20})
  MERGE (a)-[r:V326U]-(b) RETURN startNode(r).i AS from_i');
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 11}), (b:V326M {i: 20})
  MERGE (b)-[r:V326U]-(a) RETURN startNode(r).i AS from_i');
SELECT edge_type, count(*) AS rels FROM pdb_edges
 WHERE edge_type IN ('V326L', 'V326U') GROUP BY edge_type ORDER BY edge_type;

-- An endpoint bound to null, and a null property value (a literal or a
-- parameter, on a node or a relationship): refused, nothing written.
SELECT v326_counts() AS before_null_refusals;
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}) OPTIONAL MATCH (b:V326M {i: 99})
  MERGE (a)-[r:V326Z]->(b) RETURN r');
SELECT * FROM pdb_cypher('MERGE (n:V326M {i: null}) RETURN n');
SELECT * FROM pdb_cypher('MERGE (n:V326M {i: $p}) RETURN n', '{"p": null}');
SELECT * FROM pdb_cypher('MATCH (a:V326M {i: 10}), (b:V326M {i: 11})
  MERGE (a)-[r:V326Z {w: null}]->(b) RETURN r');
SELECT v326_counts() AS after_null_refusals;

-- A node MERGE: created once, then matched.
SELECT * FROM pdb_cypher('MERGE (n:V326Q {k: 5}) ON CREATE SET n.c = 1 ON MATCH SET n.m = 1
  RETURN n.c AS c, n.m AS m');
SELECT * FROM pdb_cypher('MERGE (n:V326Q {k: 5}) ON CREATE SET n.c = 1 ON MATCH SET n.m = 1
  RETURN n.c AS c, n.m AS m');
DROP FUNCTION v326_counts();

-- ==============================================================================
-- MERGE's lock: one per pattern, in the extension's own lock space
-- ==============================================================================
-- Every MERGE locks its pattern before it matches (cypher_merge_lock.c).
-- The pattern is canonical -- the labels in any order and repetition, the
-- properties by value (1 = 1.0), a relationship's endpoints either way
-- round -- so its spellings take one lock.  The lock is an advisory lock in
-- the extension's field 5 (pg_locks.objsubid), never the user's
-- pg_advisory space (1 and 2), on one of 256 stripes: a MERGE of 3000
-- patterns holds at most 256.  The relationship's type is new, and its
-- registration's lock is the extension's own too.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9350101, 'W350A', ARRAY['W350A'], '{"i": 1}'),
  (9350102, 'W350A', ARRAY['W350A'], '{"i": 2}');
RESET client_min_messages;
CREATE FUNCTION pg_temp.w350_locks(OUT merge_locks bigint, OUT user_locks bigint)
LANGUAGE sql AS $$
  SELECT count(*) FILTER (WHERE objsubid = 5), count(*) FILTER (WHERE objsubid IN (1, 2))
  FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid() $$;
BEGIN;
SELECT count(*) AS created FROM pdb_cypher('MERGE (n:W350K:W350J {k: 1}) RETURN n');
SELECT * FROM pg_temp.w350_locks();
-- The same pattern spelt otherwise: it matches, under the same lock.
SELECT count(*) AS matched FROM pdb_cypher('MERGE (n:W350J:W350K:W350J {k: 1.0}) RETURN n');
SELECT * FROM pg_temp.w350_locks();
-- A relationship by ->, <- and undirected: one more lock, one edge.
SELECT count(*) AS created FROM pdb_cypher('MATCH (a:W350A {i: 1}), (b:W350A {i: 2})
  MERGE (a)-[r:W350T {w: 1}]->(b) RETURN r');
SELECT count(*) AS matched FROM pdb_cypher('MATCH (a:W350A {i: 1}), (b:W350A {i: 2})
  MERGE (b)<-[r:W350T {w: 1}]-(a) RETURN r');
SELECT count(*) AS matched FROM pdb_cypher('MATCH (a:W350A {i: 1}), (b:W350A {i: 2})
  MERGE (a)-[r:W350T {w: 1}]-(b) RETURN r');
SELECT * FROM pg_temp.w350_locks();
ROLLBACK;
BEGIN;
SELECT count(*) AS merged FROM pdb_cypher('UNWIND range(1, 3000) AS i MERGE (n:W350L {k: i}) RETURN n');
SELECT merge_locks BETWEEN 200 AND 256 AS striped, user_locks FROM pg_temp.w350_locks();
ROLLBACK;

-- apoc.merge.node and apoc.merge.relationship take the same lock, and match
-- and create in the statement's graph, as Cypher's MERGE does: the
-- session's (plexaridb.current_graph) ...
SELECT pdb_create_graph('w350g') > 1 AS w350g_created;
SET plexaridb.current_graph = 'w350g';
SELECT node->'_labels' AS labels, node->'k' AS k
  FROM apoc_merge_node('["W350G"]'::jsonb, '{"k": 1}'::jsonb);
SELECT count(*) AS matched FROM apoc_merge_node('["W350G"]'::jsonb, '{"k": 1}'::jsonb);
SELECT count(*) AS created FROM apoc_merge_node('["W350G"]'::jsonb, '{"k": 2}'::jsonb);
SELECT rel->'_type' AS type
  FROM apoc_merge_relationship(
         (SELECT to_jsonb(node_id) FROM pdb_nodes WHERE node_type = 'W350G' AND properties->>'k' = '1'),
         'W350E', '{}'::jsonb, '{}'::jsonb,
         (SELECT to_jsonb(node_id) FROM pdb_nodes WHERE node_type = 'W350G' AND properties->>'k' = '2'));
SELECT * FROM pdb_cypher('MATCH (a:W350G)-[r:W350E]->(b:W350G) RETURN a.k AS a, b.k AS b');
SELECT * FROM pdb_cypher('MERGE (n:W350G {k: 1}) RETURN count(n) AS matched');
RESET plexaridb.current_graph;
-- ... or a statement's USE, with the session in the default graph: the
-- merge matches w350g's node, and creates the next one there.
SELECT * FROM pdb_cypher('USE w350g CALL apoc.merge.node(["W350G"], {k: 1}) YIELD node
  RETURN node.k AS k');
SELECT * FROM pdb_cypher('USE w350g CALL apoc.merge.node(["W350G"], {k: 3}) YIELD node
  RETURN node.k AS k');
SELECT count(*) AS in_default FROM pdb_cypher('MATCH (n:W350G) RETURN n');
SELECT count(*) FILTER (WHERE pdb_node_in_graph_id(n.node_id, g.graph_id)) AS in_w350g,
       count(*) AS nodes
  FROM pdb_nodes n, pdb_graphs g
 WHERE n.node_type = 'W350G' AND g.graph_name = 'w350g';

-- ==============================================================================
-- The batch upserts merge as MERGE does
-- ==============================================================================
-- pdb_merge_upsert(label, key, items): each item is a MERGE on the label and
-- the key's value, then SET += item.  The value compares by jsonb equality
-- (1 and "1" are two values, 1 and 1.0 one); a new node takes its id from
-- pdb_node_id_seq and lands in the statement's graph; the upsert takes the
-- lock a Cypher MERGE of the pattern takes.
SET client_min_messages = warning;
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (9368900, 'W368U', ARRAY['W368U'], '{"k": "1", "note": "string"}');
RESET client_min_messages;
SELECT pdb_merge_upsert('W368U', 'k', '[{"k": 1, "note": "number"}]') - 'elapsed_ms' AS upsert;
SELECT properties -> 'k' AS k, properties ->> 'note' AS note,
       node_id = currval('pdb_node_id_seq') AS id_from_sequence
  FROM pdb_nodes WHERE node_type = 'W368U' ORDER BY node_id;
-- 1.0 is the value 1: it updates that node, and the string's is untouched.
SELECT pdb_merge_upsert('W368U', 'k', '[{"k": 1.0, "note": "again"}]') - 'elapsed_ms' AS upsert;
-- The changed variant writes only what changes.
SELECT pdb_merge_upsert_changed('W368U', 'k',
  '[{"k": 1, "note": "again"}, {"k": "1", "note": "changed"}]') - 'elapsed_ms' AS upsert;
SELECT properties -> 'k' AS k, properties ->> 'note' AS note
  FROM pdb_nodes WHERE node_type = 'W368U' ORDER BY node_id;
-- A key compares whole: a list holding the value is not the value.
SELECT pdb_merge_upsert('W368U', 'k', '[{"k": [1], "note": "list"}]') - 'elapsed_ms' AS upsert;
-- A batch takes each key's MERGE lock once, and a Cypher MERGE of one of
-- its patterns takes no other.
BEGIN;
SELECT pdb_merge_upsert('W368V', 'k', '[{"k": 2}, {"k": 1}, {"k": 2}]') - 'elapsed_ms' AS upsert;
SELECT * FROM pg_temp.w350_locks();
SELECT count(*) AS matched FROM pdb_cypher('MERGE (n:W368V {k: 1}) RETURN n');
SELECT * FROM pg_temp.w350_locks();
ROLLBACK;
-- The statement's graph: under w368g the node lands there; back in the
-- default graph the key is unmatched, and its node lands in the default.
SELECT pdb_create_graph('w368g') > 1 AS w368g_created;
SET plexaridb.current_graph = 'w368g';
SELECT pdb_merge_upsert('W368G', 'k', '[{"k": 1}]') - 'elapsed_ms' AS upsert;
SELECT pdb_merge_upsert('W368G', 'k', '[{"k": 1, "seen": true}]') - 'elapsed_ms' AS upsert;
RESET plexaridb.current_graph;
SELECT pdb_merge_upsert('W368G', 'k', '[{"k": 1}]') - 'elapsed_ms' AS upsert;
SELECT count(*) FILTER (WHERE pdb_node_in_graph_id(n.node_id, g.graph_id)) AS in_w368g,
       count(*) AS nodes
  FROM pdb_nodes n, pdb_graphs g
 WHERE n.node_type = 'W368G' AND g.graph_name = 'w368g';
-- A key missing from an item, or null, refuses the batch before any write.
SELECT pdb_merge_upsert('W368U', 'k', '[{"k": 5}, {"note": "no key"}]');
SELECT pdb_merge_upsert('W368U', 'k', '[{"k": null}]');
SELECT count(*) AS w368u_nodes FROM pdb_nodes WHERE node_type = 'W368U';

-- The MERGE lock's SQL entry points: only a role that could write what
-- the MERGE writes -- INSERT and UPDATE on the table -- takes the lock
-- every MERGE of the pattern waits on.  A role that may only read, or only
-- insert, is refused; a writer takes it.  The w436_* roles are this
-- section's.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS w436_ml_read;
DROP ROLE IF EXISTS w436_ml_insert;
DROP ROLE IF EXISTS w436_ml_write;
RESET client_min_messages;
CREATE ROLE w436_ml_read;
CREATE ROLE w436_ml_insert;
CREATE ROLE w436_ml_write;
GRANT USAGE ON SCHEMA plexaridb TO w436_ml_read, w436_ml_insert, w436_ml_write;
GRANT SELECT ON pdb_nodes, pdb_edges_topology TO w436_ml_read, w436_ml_insert, w436_ml_write;
GRANT INSERT ON pdb_nodes, pdb_edges_topology TO w436_ml_insert, w436_ml_write;
GRANT UPDATE ON pdb_nodes, pdb_edges_topology TO w436_ml_write;
\set VERBOSITY terse
SET ROLE w436_ml_read;
SELECT pdb_merge_lock_node(ARRAY['W436M'], '{"k": 1}'::jsonb) IS NOT NULL;
SELECT pdb_merge_lock_relationship(1, 2, 'W436R', '{}'::jsonb) IS NOT NULL;
RESET ROLE;
SET ROLE w436_ml_insert;
SELECT pdb_merge_lock_node(ARRAY['W436M'], '{"k": 1}'::jsonb) IS NOT NULL;
SELECT pdb_merge_lock_relationship(1, 2, 'W436R', '{}'::jsonb) IS NOT NULL;
RESET ROLE;
\set VERBOSITY default
SET ROLE w436_ml_write;
SELECT pdb_merge_lock_node(ARRAY['W436M'], '{"k": 1}'::jsonb) IS NOT NULL AS writer_takes_node_lock;
SELECT pdb_merge_lock_relationship(1, 2, 'W436R', '{}'::jsonb) IS NOT NULL AS writer_takes_rel_lock;
RESET ROLE;
SET client_min_messages TO warning;
DROP OWNED BY w436_ml_read, w436_ml_insert, w436_ml_write;
DROP ROLE w436_ml_read;
DROP ROLE w436_ml_insert;
DROP ROLE w436_ml_write;
RESET client_min_messages;

-- Cleanup
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;

-- ==============================================================================
-- MERGE of a path, as Neo4j's: the whole pattern, the variables bound before
-- fixed, is matched, or else every element not bound before is created --
-- once.  A partial match does not count.  The W62* labels belong to this
-- section.
-- ==============================================================================
CREATE FUNCTION w62_counts() RETURNS text LANGUAGE sql AS $$
  SELECT 'nodes ' || (SELECT count(*) FROM pdb_nodes
                       WHERE EXISTS (SELECT 1 FROM unnest(node_labels) l WHERE l LIKE 'W62%'))
      || ', rels ' || (SELECT count(*) FROM pdb_edges WHERE edge_type LIKE 'W62%') $$;
-- created, then matched: ON CREATE the first time, ON MATCH the second
SELECT * FROM pdb_cypher('MERGE (a:W62A {k: 1})-[:W62R]->(b:W62B {k: 2})-[:W62S]->(c:W62C {k: 3})
  ON CREATE SET a.made = true ON MATCH SET a.seen = true
  RETURN a.k AS a, b.k AS b, c.k AS c, a.made AS made, a.seen AS seen');
SELECT * FROM pdb_cypher('MERGE (a:W62A {k: 1})-[:W62R]->(b:W62B {k: 2})-[:W62S]->(c:W62C {k: 3})
  ON CREATE SET a.made = true ON MATCH SET a.seen = true
  RETURN a.k AS a, b.k AS b, c.k AS c, a.made AS made, a.seen AS seen');
SELECT w62_counts() AS w62_once;
-- a partial match creates the whole path: a second W62A {k: 1}
SELECT * FROM pdb_cypher('MERGE (a:W62A {k: 1})-[:W62R]->(b:W62B {k: 9}) RETURN a.k AS a, b.k AS b');
SELECT w62_counts() AS w62_partial;
-- one end bound: each bound node gets its own new end, matched next time
SELECT * FROM pdb_cypher('MATCH (a:W62A {k: 1}) MERGE (a)-[:W62T]->(z:W62Z) RETURN count(*) AS rows');
SELECT * FROM pdb_cypher('MATCH (a:W62A {k: 1}) MERGE (a)-[:W62T]->(z:W62Z) RETURN count(*) AS rows');
SELECT w62_counts() AS w62_bound_end;
-- a key repeated in one statement: created by its first row, matched by
-- the second
SELECT * FROM pdb_cypher('UNWIND [5, 5, 6] AS x MERGE (a:W62U {k: x})-[:W62R]->(:W62V) RETURN a.k AS k');
SELECT w62_counts() AS w62_unwind;
-- a named path, created and then matched, and an anonymous middle node
SELECT * FROM pdb_cypher('MERGE p = (:W62P)-[:W62R]->(:W62Q)-[:W62S]->(:W62P2) RETURN length(p) AS len');
SELECT * FROM pdb_cypher('MERGE p = (:W62P)-[:W62R]->(:W62Q)-[:W62S]->(:W62P2) RETURN length(p) AS len');
SELECT * FROM pdb_cypher('EXPLAIN MERGE (a:W62A)-[:W62R]->(:W62B)');
-- CREATE p = ... binds the path, so length(p) is not null
SELECT * FROM pdb_cypher('CREATE p = (a:W62C1)-[:W62R]->(:W62C2)-[:W62S]->(c) RETURN length(p) AS len, size(nodes(p)) AS n');
SELECT * FROM pdb_cypher('CREATE p = (:W62C3) RETURN length(p) AS len');
-- MERGE refuses a variable-length or untyped relationship
SELECT * FROM pdb_cypher('MERGE (a:W62A)-[:W62R*2]->(b:W62B) RETURN a');
SELECT w62_counts() AS w62_end;

-- A path MERGE over many rows writes the paths it creates together
-- (plexaridb.merge_path_batch), where nothing a row creates can be reached
-- from another row's creation; each row is still matched in its turn, and a
-- row whose pattern repeats an unwritten one waits for that write.  Each
-- load runs twice, on labels of its own: with the switch on (%s becomes N)
-- and off (F).  same: the two return the same rows in the same order and
-- leave the same number of nodes and relationships.  together: the rows the
-- first run created in a write of more than one row; 0 where the pattern
-- keeps the row-at-a-time path.  counted: the label counts agree with the
-- node table for the first run's labels.
CREATE FUNCTION w699_load(q text, OUT same boolean, OUT together bigint,
                          OUT nodes bigint, OUT rels bigint, OUT counted boolean,
                          OUT returned jsonb)
LANGUAGE plpgsql AS $$
DECLARE
    before bigint := (pdb_expand_cache_stats() ->> 'merge_path_batch_rows')::bigint;
    off_rows jsonb;
BEGIN
    PERFORM set_config('plexaridb.merge_path_batch', 'on', true);
    SELECT coalesce(jsonb_agg(r), '[]') INTO returned FROM pdb_cypher(replace(q, '%s', 'N')) r;
    together := (pdb_expand_cache_stats() ->> 'merge_path_batch_rows')::bigint - before;
    PERFORM set_config('plexaridb.merge_path_batch', 'off', true);
    SELECT coalesce(jsonb_agg(r), '[]') INTO off_rows FROM pdb_cypher(replace(q, '%s', 'F')) r;
    PERFORM set_config('plexaridb.merge_path_batch', 'on', true);
    nodes := (SELECT count(*) FROM pdb_nodes WHERE node_type LIKE 'W699%N');
    rels := (SELECT count(*) FROM pdb_edges WHERE edge_type LIKE 'W699%N');
    same := returned = off_rows
        AND nodes = (SELECT count(*) FROM pdb_nodes WHERE node_type LIKE 'W699%F')
        AND rels = (SELECT count(*) FROM pdb_edges WHERE edge_type LIKE 'W699%F')
        AND NOT EXISTS (
            (SELECT left(node_type, -1), properties FROM pdb_nodes WHERE node_type LIKE 'W699%N'
             EXCEPT ALL
             SELECT left(node_type, -1), properties FROM pdb_nodes WHERE node_type LIKE 'W699%F')
            UNION ALL
            (SELECT left(node_type, -1), properties FROM pdb_nodes WHERE node_type LIKE 'W699%F'
             EXCEPT ALL
             SELECT left(node_type, -1), properties FROM pdb_nodes WHERE node_type LIKE 'W699%N'));
    counted := NOT EXISTS (
        SELECT 1 FROM (SELECT node_type, count(*) AS n FROM pdb_nodes
                       WHERE node_type LIKE 'W699%N' GROUP BY 1) t
        WHERE t.n <> (SELECT (c ->> 'n')::bigint
                      FROM pdb_cypher(format('MATCH (x:`%s`) RETURN count(x) AS n', t.node_type)) c));
END $$;
-- repeats, a path reversed, a path sharing one end, an integer against its
-- float: five paths of two new nodes each; the same again matches them all
SELECT * FROM w699_load($q$UNWIND [[1,2],[2,1],[1,2],[3,4],[1,2.0],[3,5],[3,4],[7,7]] AS r
    MERGE (a:W699A%s {k: r[0]})-[e:W699R%s]->(b:W699B%s {k: r[1]})
    RETURN r, a.k AS a, b.k AS b, type(e) = 'W699R' || right(labels(a)[0], 1) AS typed$q$);
SELECT same, together, nodes, rels FROM w699_load($q$UNWIND [[1,2],[2,1],[3,5],[8,8]] AS r
    MERGE (a:W699A%s {k: r[0]})-[e:W699R%s]->(b:W699B%s {k: r[1]}) RETURN a.k AS a, b.k AS b$q$);
-- numbers the match holds equal share a key, at any size: an integer and
-- the float of its value are one path, the integer one above them another
SELECT same, together, nodes, rels FROM w699_load($q$
    UNWIND [9007199254740993, 9007199254740992.0, 9007199254740992, 1e18, 1000000000000000000] AS x
    MERGE (a:W699E%s {k: x})-[:W699EE%s]->(b:W699E2%s) RETURN x, a.k AS k$q$);
-- several matches a row: every match is a row, between the rows that create
SELECT count(*) FROM pdb_cypher($q$UNWIND ['N', 'F'] AS s UNWIND [1, 2] AS i
    CREATE (:W699C {s: s})-[:W699S {s: s}]->(:W699D {s: s})$q$);
SELECT same, together, jsonb_array_length(returned) AS rows FROM w699_load($q$UNWIND [1, 0, 2, 0, 1] AS i
    MERGE (a:W699C {s: CASE i WHEN 0 THEN '%s' ELSE '%s' + i END})-[:W699S {s: '%s'}]->(b:W699D {s: '%s'})
    RETURN i$q$);
-- three elements and a relationship property, over keys that repeat
SELECT same, together, nodes, rels, counted FROM w699_load($q$UNWIND range(1, 300) AS i
    MERGE (a:W699G%s {k: i % 120})<-[:W699T%s {w: i % 7}]-(b:W699H%s {k: i % 40})-[:W699U%s]->(:W699I%s)
    RETURN a.k AS a, b.k AS b$q$);
-- keys that repeat every other row: the writes carry under two rows each,
-- and the rest of the rows are created each in its turn
SELECT same, together < 20 AS gave_up, nodes, rels FROM w699_load($q$UNWIND range(1, 200) AS i
    MERGE (a:W699J%s {k: (i + i % 2) / 2})-[:W699V%s]->(b:W699K%s) RETURN a.k AS a$q$);
-- the patterns that keep the row-at-a-time path, each with the answer a
-- row at a time gives.  An undirected relationship: the reversed row
-- matches what the first created
SELECT same, together, nodes, rels FROM w699_load($q$UNWIND [[1,2],[2,1],[3,3]] AS r
    MERGE (a:W699L%s {k: r[0]})-[:W699W%s]-(b:W699L%s {k: r[1]}) RETURN a.k AS a$q$);
-- a node bound before, inside the pattern: the third row matches through it
-- from the first row's creation into the second's
SELECT count(*) FROM pdb_cypher($q$UNWIND ['N', 'F'] AS s CREATE (:W699M {s: s})$q$);
SELECT same, together, nodes, rels FROM w699_load($q$MATCH (m:W699M {s: '%s'})
    UNWIND [[1,1],[2,2],[1,2]] AS r
    MERGE (a:W699O%s {k: r[0]})-[:W699X%s]->(m)-[:W699Y%s]->(c:W699P%s {k: r[1]})
    RETURN a.k AS a, c.k AS c$q$);
-- an action, a function in a property map, a variable named twice, a path
-- variable
SELECT same, together, nodes FROM w699_load($q$UNWIND [1, 2, 1] AS i
    MERGE (a:W699Q%s {k: i})-[:W699Z%s]->(b:W699Q2%s) ON CREATE SET a.made = i RETURN a.made AS made$q$);
SELECT same, together, nodes FROM w699_load($q$UNWIND ['1', '2', '1'] AS i
    MERGE (a:W699S%s {k: toInteger(i)})-[:W699ZA%s]->(b:W699S2%s) RETURN a.k AS a$q$);
SELECT same, together, nodes, rels FROM w699_load($q$UNWIND [1, 2, 1] AS i
    MERGE (a:W699T1%s {k: i})-[:W699ZB%s]->(a) RETURN a.k AS a$q$);
SELECT same, together, nodes FROM w699_load($q$UNWIND [1, 2, 1] AS i
    MERGE p = (a:W699U1%s {k: i})-[:W699ZC%s]->(b:W699U2%s) RETURN length(p) AS len$q$);
-- a spread map: its keys vary by row, and the second row, with fewer,
-- matches the node the first made with more
SELECT same, together, nodes FROM w699_load($q$UNWIND [{x: 1, y: 2}, {x: 1}, {x: 2}, {x: 3}] AS r
    MERGE (a:W699V1%s {...r})-[:W699ZD%s]->(b:W699V2%s) RETURN a.x AS x$q$);
-- a property that reads another variable of the pattern
SELECT same, together, nodes FROM w699_load($q$UNWIND [1, 2, 3] AS i
    MERGE (a:W699W1%s {k: i})-[:W699ZE%s]->(b:W699W2%s {k: CASE WHEN a.k IS NULL THEN i ELSE 5 END})
    RETURN b.k AS k$q$);
-- a null value: the pattern matches nothing, row after row, and is created
-- without the key
SELECT same, together, nodes FROM w699_load($q$UNWIND [{x: 1, y: null}, {x: 1, y: 2}, {x: 1, y: null}, {x: 1, y: 2}] AS r
    MERGE (a:W699X1%s {x: r.x, y: r.y})-[:W699ZF%s]->(b:W699X2%s) RETURN a.y AS y$q$);
-- an error at a later row, while rows wait: nothing of the statement stays
SELECT * FROM pdb_cypher($q$UNWIND [1, 2, 0, 4] AS i
    MERGE (a:W699Err1 {k: 10 / i})-[:W699ErrR]->(b:W699Err2) RETURN a.k AS k$q$);
SELECT count(*) AS left_by_the_error FROM pdb_nodes WHERE node_type LIKE 'W699Err%';
-- the plan names the shape whose creates may be written together
SELECT * FROM pdb_cypher('EXPLAIN UNWIND [1, 2] AS i MERGE (a:W699A {k: i})-[:W699R]->(b:W699B)');
SELECT * FROM pdb_cypher('EXPLAIN UNWIND [1, 2] AS i MERGE (a:W699A {k: i})-[:W699R]-(b:W699B)');
