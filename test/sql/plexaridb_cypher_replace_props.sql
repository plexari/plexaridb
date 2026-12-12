-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: SET n = {map} — Full property replacement
-- Neo4j-compatible property replacement: SET n = {key: value} replaces ALL properties

SET client_min_messages TO warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Setup
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
ALTER SEQUENCE pdb_node_id_seq RESTART WITH 1;
ALTER SEQUENCE pdb_edge_id_seq RESTART WITH 1;
RESET client_min_messages;

-- ==============================================================================
-- Test 1: Basic full property replacement on node
-- ==============================================================================
SELECT 'Test 1: Basic SET n = {map} on node' AS test;
SELECT * FROM pdb_cypher('CREATE (n:Person {name: "Alice", age: 30, city: "NYC"}) RETURN n');
SELECT * FROM pdb_cypher('MATCH (n:Person {name: "Alice"}) SET n = {name: "Bob", role: "admin"} RETURN n');
-- Verify: age and city should be gone, name changed, role added
SELECT * FROM pdb_cypher('MATCH (n:Person {name: "Bob"}) RETURN n.name AS name, n.age AS age, n.city AS city, n.role AS role');

-- ==============================================================================
-- Test 2: SET n = {} — clear all properties
-- ==============================================================================
SELECT 'Test 2: SET n = {} clears all properties' AS test;
SELECT * FROM pdb_cypher('MATCH (n:Person {name: "Bob"}) SET n = {} RETURN n');
-- Verify: all user properties gone, internal fields preserved
SELECT * FROM pdb_cypher('MATCH (n:Person) RETURN n.name AS name, n.role AS role');

-- ==============================================================================
-- Test 3: SET n = {map} on edge
-- ==============================================================================
SELECT 'Test 3: SET r = {map} on edge' AS test;
-- Create edge with properties
SELECT * FROM pdb_cypher('
  MATCH (n:Person) SET n = {name: "Alice"}
  WITH n
  CREATE (n)-[r:KNOWS {since: 2020, trust: 0.9}]->(m:Person {name: "Bob"})
  RETURN r
');
-- Replace edge properties
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b:Person {name: "Bob"}) SET r = {weight: 5} RETURN r');
-- Verify: since and trust gone, weight added
SELECT * FROM pdb_cypher('MATCH (a:Person {name: "Alice"})-[r:KNOWS]->(b:Person {name: "Bob"}) RETURN r.since AS since, r.trust AS trust, r.weight AS weight');

-- ==============================================================================
-- Test 4: SET n = {map} with expression value
-- ==============================================================================
SELECT 'Test 4: SET n = expression that evaluates to map' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  SET n = {name: "Alice", updated: true, score: 1 + 2}
  RETURN n.name AS name, n.updated AS updated, n.score AS score
');

-- ==============================================================================
-- Test 5: SET n = {map} preserves labels
-- ==============================================================================
SELECT 'Test 5: Labels preserved after full replacement' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:Person {name: "Alice"})
  SET n = {x: 1}
  RETURN labels(n) AS labels, n.x AS x, n.name AS name
');

-- ==============================================================================
-- Test 6: SET n = {map} followed by property access in same query
-- ==============================================================================
SELECT 'Test 6: SET then RETURN in same query reflects new state' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:Person {x: 1})
  SET n = {greeting: "hello"}
  RETURN n.greeting AS g, n.x AS x
');

-- ==============================================================================
-- Test 7: Multiple SET replacements in one query
-- ==============================================================================
SELECT 'Test 7: Multiple SET replacements' AS test;
SELECT * FROM pdb_cypher('
  MATCH (a:Person {greeting: "hello"}), (b:Person {name: "Bob"})
  SET a = {status: "active"}, b = {status: "inactive"}
  RETURN a.status AS a_status, b.status AS b_status
');

-- ==============================================================================
-- Test 8: SET n = {map} on deleted entity → ERROR
-- ==============================================================================
SELECT 'Test 8: SET n = {map} on deleted entity errors' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:Person {status: "active"})
  DETACH DELETE n
  SET n = {x: 1}
  RETURN n
');

-- labels preserved after SET n = {}
SELECT 'Test 9: labels preserved after SET n = {}' AS test;
SELECT * FROM pdb_cypher('
  CREATE (n:ReplaceLabel98 {name: "Alice", age: 30})
  SET n = {}
  RETURN labels(n) AS l
');

-- in-memory update visible in RETURN
SELECT 'Test 10: in-memory update visible in RETURN' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:ReplaceLabel98)
  SET n = {greeting: "hello"}
  RETURN n.greeting AS g
');

-- cleanup label test
SELECT * FROM pdb_cypher('MATCH (n:ReplaceLabel98) DETACH DELETE n RETURN count(*) AS deleted');

-- ==============================================================================
-- Whole-entity copy: SET target = entity / SET target += entity
--
-- When m is a node or relationship, the right-hand side of SET n = m
-- evaluates to the entity's JSON form, system fields
-- (_id/_labels/_type/_start/_end) included.  Those fields are dropped
-- before the check for reserved keys, so a whole-entity copy follows
-- openCypher (user properties copy; labels, relationship type and
-- endpoints do not), while a literal map that names a reserved key is
-- still refused with an error.
-- ==============================================================================

SELECT 'Test 11: SET n = m copies user properties (TCK Merge6/Merge7 shape)' AS test;
SELECT * FROM pdb_cypher('
  CREATE (a:CopySrc97 {name: "src", age: 30})
  CREATE (b:CopyDst97 {name: "dst"})
  RETURN a.name AS a, b.name AS b
');
SELECT * FROM pdb_cypher('
  MATCH (a:CopySrc97), (b:CopyDst97)
  SET b = a
  RETURN b.name AS name, b.age AS age
');

-- labels are structural: SET b = a copies properties, never labels
SELECT 'Test 12: SET n = m does not copy labels' AS test;
SELECT * FROM pdb_cypher('MATCH (b:CopyDst97) RETURN labels(b) AS l');

-- The copy does not carry the SOURCE's id into the destination: b._id
-- reads b's own system id (a system field wins over a property of the
-- same name), never a's.
SELECT 'Test 13: whole-entity copy does not transplant the source id' AS test;
SELECT * FROM pdb_cypher('
  MATCH (a:CopySrc97), (b:CopyDst97)
  RETURN (id(b) = b._id) AS dst_id_is_own, (b._id = a._id) AS copied_src_id
');

SELECT 'Test 14: SET n += m merges user properties, keeps existing' AS test;
SELECT * FROM pdb_cypher('
  CREATE (c:CopyMerge97 {name: "keepme", keep: "yes"})
  RETURN c.keep AS k
');
SELECT * FROM pdb_cypher('
  MATCH (a:CopySrc97), (c:CopyMerge97)
  SET c += a
  RETURN c.keep AS keep, c.age AS age, c.name AS name
');

-- MERGE ... ON MATCH SET m = a, the SET inside a MERGE (the openCypher
-- TCK's Merge7 shape).
SELECT 'Test 15: MERGE ON MATCH SET r = a copies properties' AS test;
SELECT * FROM pdb_cypher('
  MATCH (a:CopySrc97)
  MERGE (m:CopySrc97 {name: "src"})
  ON MATCH SET m = a
  RETURN m.age AS age
');

-- Negative cases: the reservation is unchanged for user-supplied maps.
SELECT 'Test 16: literal map with _id still rejects (SET =)' AS test;
SELECT * FROM pdb_cypher('MATCH (b:CopyDst97) SET b = {_id: 5} RETURN b');

SELECT 'Test 17: literal map with _labels still rejects (SET +=)' AS test;
SELECT * FROM pdb_cypher('MATCH (b:CopyDst97) SET b += {_labels: ["X"]} RETURN b');

-- The inline SET path (MERGE ... ON MATCH SET) rejects literals too.
-- It uses a node of its own, matched on a property no earlier case
-- rewrites, so the ON MATCH arm is sure to run; a MERGE that created the
-- node instead would skip the check without a sign.
SELECT 'Test 18: literal map with _id still rejects (MERGE ON MATCH SET)' AS test;
SELECT * FROM pdb_cypher('CREATE (z:CopyOnMatch97 {tag: "fixed"}) RETURN z.tag AS t');
SELECT * FROM pdb_cypher('
  MERGE (z:CopyOnMatch97 {tag: "fixed"})
  ON MATCH SET z = {_id: 9}
  RETURN z
');

-- ------------------------------------------------------------------
-- Alias-bound maps stay under the full reservation.
--
-- An alias is an identifier too, so `WITH {_id: 1} AS m ... SET n = m`
-- looks the same as an entity copy.  Reserved keys are allowed only when
-- the identifier is BOUND to a node or relationship, never because of how
-- the expression is written.  These cases check that distinction, and
-- each is paired with its inline form above.
-- ------------------------------------------------------------------
SELECT 'Test 19: WITH-aliased map with _id still rejects (SET =)' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:CopyDst97)
  WITH n, {_id: 999999, evil: "yes"} AS m
  SET n = m
  RETURN n
');

SELECT 'Test 20: WITH-aliased map with _labels still rejects (SET +=)' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:CopyDst97)
  WITH n, {_labels: ["Hacked"], evil: "yes"} AS m
  SET n += m
  RETURN n
');

SELECT 'Test 21: UNWIND-bound map with _id still rejects' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:CopyDst97)
  UNWIND [{_id: 777777, evil: "yes"}] AS m
  SET n = m
  RETURN n
');

SELECT 'Test 22: FOREACH over an aliased map with _id still rejects' AS test;
SELECT * FROM pdb_cypher('
  MATCH (n:CopyDst97)
  WITH collect(n) AS ns, {_id: 555555, evil: "yes"} AS m
  FOREACH (x IN ns | SET x = m)
  RETURN size(ns) AS n
');

-- None of the refused writes changed the node.
SELECT 'Test 23: no rejected payload reached the node' AS test;
SELECT * FROM pdb_cypher('MATCH (n:CopyDst97) RETURN n.evil AS evil, labels(n) AS l');

-- The check still admits a real copy: an entity bound through WITH is a
-- node variable, so SET dst = src is a whole-entity copy.
SELECT 'Test 24: WITH-aliased ENTITY copy still works' AS test;
SELECT * FROM pdb_cypher('
  MATCH (a:CopySrc97), (b:CopyDst97)
  WITH a AS src, b AS dst
  SET dst = src
  RETURN dst.name AS name, dst.age AS age
');

-- scoped cleanup for the whole-entity copy cases
SELECT * FROM pdb_cypher('MATCH (n:CopySrc97) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:CopyDst97) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:CopyMerge97) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:CopyOnMatch97) DETACH DELETE n RETURN count(*) AS deleted');

-- ==============================================================================
-- A top-level property set to null is removed on every write path
-- ==============================================================================
-- Each case writes its own entity (property c) and reads back the keys the
-- write returned, the keys a later MATCH sees, and the stored properties.
-- A top-level null is never stored; a null inside a map-valued property (m)
-- is data, stored as written and kept by writes that do not name it.
SELECT 'Null removes the key: setup' AS test;
SELECT * FROM pdb_cypher('UNWIND [1, 2, 3, 4, 5, 6, 7, 8, 13, 14, 15, 16, 17, 19] AS c
  CREATE (:V395 {c: c, k: 1, m: {a: null, b: 1}}) RETURN count(*) AS nodes');
SELECT * FROM pdb_cypher('UNWIND [21, 22, 23, 24, 25, 29, 30, 31, 32] AS c
  CREATE (:V395E {c: c})-[:V395R {c: c, k: 1, m: {a: null, b: 1}}]->(:V395E {c: c + 100})
  RETURN count(*) AS rels');
SELECT * FROM pdb_cypher('UNWIND [26, 27, 28, 33] AS c
  CREATE (:V395E {c: c}), (:V395E {c: c + 100}) RETURN count(*) AS pairs');

CREATE TEMP TABLE v395_cases (n int, kind text, what text, stmt text, params jsonb);
INSERT INTO v395_cases (n, kind, what, stmt, params) VALUES
  (1, 'node', 'SET b += map',
      'MATCH (b:V395 {c: 1}) SET b += {k: null, j: 2} RETURN keys(b) AS ks', '{}'),
  (2, 'node', 'SET b = map',
      'MATCH (b:V395 {c: 2}) SET b = {c: 2, k: null, j: 2, m: {a: null, b: 1}} RETURN keys(b) AS ks', '{}'),
  (3, 'node', 'SET b.k = null, one value for every row',
      'MATCH (b:V395 {c: 3}) SET b.k = null RETURN keys(b) AS ks', '{}'),
  (4, 'node', 'SET b.k = null, a value per row',
      'MATCH (b:V395 {c: 4}) SET b.k = CASE WHEN b.c > 0 THEN null ELSE 1 END RETURN keys(b) AS ks', '{}'),
  (5, 'node', 'SET b += $map',
      'MATCH (b:V395 {c: 5}) SET b += $m RETURN keys(b) AS ks', '{"m": {"k": null, "j": 2}}'),
  (6, 'node', 'MERGE ON MATCH SET b += map',
      'MERGE (b:V395 {c: 6}) ON MATCH SET b += {k: null, j: 2} RETURN keys(b) AS ks', '{}'),
  (7, 'node', 'MERGE ON MATCH SET b = map',
      'MERGE (b:V395 {c: 7}) ON MATCH SET b = {c: 7, k: null, j: 2, m: {a: null, b: 1}} RETURN keys(b) AS ks', '{}'),
  (8, 'node', 'MERGE ON MATCH SET b.k = null',
      'MERGE (b:V395 {c: 8}) ON MATCH SET b.k = null RETURN keys(b) AS ks', '{}'),
  (9, 'node', 'MERGE ON CREATE SET b += map',
      'MERGE (b:V395 {c: 9}) ON CREATE SET b += {k: null, j: 2} RETURN keys(b) AS ks', '{}'),
  (10, 'node', 'MERGE ON CREATE SET b = map',
      'MERGE (b:V395 {c: 10}) ON CREATE SET b = {c: 10, k: null, j: 2} RETURN keys(b) AS ks', '{}'),
  (11, 'node', 'MERGE ON CREATE SET b.k = null',
      'MERGE (b:V395 {c: 11}) ON CREATE SET b.j = 2, b.k = null RETURN keys(b) AS ks', '{}'),
  (12, 'node', 'CREATE with a null in the map',
      'CREATE (b:V395 {c: 12, k: null, j: 2}) RETURN keys(b) AS ks', '{}'),
  (13, 'node', 'apoc.atomic.update to null',
      'MATCH (b:V395 {c: 13}) CALL apoc.atomic.update(b, ''k'', ''null'') YIELD container RETURN keys(container) AS ks', '{}'),
  (14, 'node', 'SET b += map that leaves m alone',
      'MATCH (b:V395 {c: 14}) SET b += {j: 2} RETURN keys(b) AS ks', '{}'),
  (15, 'node', 'FOREACH SET b += map',
      'MATCH (b:V395 {c: 15}) FOREACH (x IN [1] | SET b += {k: null, j: 2}) RETURN count(*) AS done', '{}'),
  (16, 'node', 'MERGE ON MATCH SET b += $map',
      'MERGE (b:V395 {c: 16}) ON MATCH SET b += $m RETURN keys(b) AS ks', '{"m": {"k": null, "j": 2}}'),
  (17, 'node', 'SET b += $map holding a map with a null',
      'MATCH (b:V395 {c: 17}) SET b += $p RETURN keys(b) AS ks',
      '{"p": {"k": null, "j": 2, "m": {"a": null, "b": 2}}}'),
  (18, 'node', 'apoc.create.node with a null',
      'CALL apoc.create.node([''V395''], {c: 18, k: null, j: 2}) YIELD node RETURN keys(node) AS ks', '{}'),
  (19, 'node', 'apoc.create.setProperties to null',
      'MATCH (b:V395 {c: 19}) CALL apoc.create.setProperties(b, [''k'', ''j''], [null, 2]) YIELD node RETURN keys(node) AS ks', '{}'),
  (21, 'rel', 'SET r += map',
      'MATCH ()-[r:V395R {c: 21}]->() SET r += {k: null, j: 2} RETURN keys(r) AS ks', '{}'),
  (22, 'rel', 'SET r = map',
      'MATCH ()-[r:V395R {c: 22}]->() SET r = {c: 22, k: null, j: 2, m: {a: null, b: 1}} RETURN keys(r) AS ks', '{}'),
  (23, 'rel', 'SET r.k = null',
      'MATCH ()-[r:V395R {c: 23}]->() SET r.k = null RETURN keys(r) AS ks', '{}'),
  (24, 'rel', 'MERGE ON MATCH SET r += map',
      'MATCH (a:V395E {c: 24}), (z:V395E {c: 124}) MERGE (a)-[r:V395R {c: 24}]->(z) ON MATCH SET r += {k: null, j: 2} RETURN keys(r) AS ks', '{}'),
  (25, 'rel', 'MERGE ON MATCH SET r = map',
      'MATCH (a:V395E {c: 25}), (z:V395E {c: 125}) MERGE (a)-[r:V395R {c: 25}]->(z) ON MATCH SET r = {c: 25, k: null, j: 2, m: {a: null, b: 1}} RETURN keys(r) AS ks', '{}'),
  (26, 'rel', 'MERGE ON CREATE SET r += map',
      'MATCH (a:V395E {c: 26}), (z:V395E {c: 126}) MERGE (a)-[r:V395R {c: 26}]->(z) ON CREATE SET r += {k: null, j: 2} RETURN keys(r) AS ks', '{}'),
  (27, 'rel', 'MERGE ON CREATE SET r = map',
      'MATCH (a:V395E {c: 27}), (z:V395E {c: 127}) MERGE (a)-[r:V395R {c: 27}]->(z) ON CREATE SET r = {c: 27, k: null, j: 2} RETURN keys(r) AS ks', '{}'),
  (28, 'rel', 'CREATE with a null in the map',
      'MATCH (a:V395E {c: 28}), (z:V395E {c: 128}) CREATE (a)-[r:V395R {c: 28, k: null, j: 2}]->(z) RETURN keys(r) AS ks', '{}'),
  (29, 'rel', 'apoc.atomic.update to null',
      'MATCH ()-[r:V395R {c: 29}]->() CALL apoc.atomic.update(r, ''k'', ''null'') YIELD container RETURN keys(container) AS ks', '{}'),
  (30, 'rel', 'MERGE ON MATCH SET r.k = null',
      'MATCH (a:V395E {c: 30}), (z:V395E {c: 130}) MERGE (a)-[r:V395R {c: 30}]->(z) ON MATCH SET r.k = null RETURN keys(r) AS ks', '{}'),
  (31, 'rel', 'SET r += map that leaves m alone',
      'MATCH ()-[r:V395R {c: 31}]->() SET r += {j: 2} RETURN keys(r) AS ks', '{}'),
  (32, 'rel', 'SET r += $map',
      'MATCH ()-[r:V395R {c: 32}]->() SET r += $p RETURN keys(r) AS ks', '{"p": {"k": null, "j": 2}}'),
  (33, 'rel', 'apoc.create.relationship with a null',
      'MATCH (a:V395E {c: 33}), (z:V395E {c: 133}) CALL apoc.create.relationship(a, ''V395R'', {c: 33, k: null, j: 2}, z) YIELD rel RETURN keys(rel) AS ks', '{}');

CREATE FUNCTION pg_temp.v395_keys(res jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(x, ',' ORDER BY x) FROM jsonb_array_elements_text(res -> 'ks') x
$$;
CREATE FUNCTION pg_temp.v395_run(kind text, c int, stmt text, params jsonb)
RETURNS TABLE (written text, matched text, stored jsonb) LANGUAGE plpgsql AS $$
DECLARE
    w jsonb;
    r jsonb;
BEGIN
    SELECT x INTO w FROM pdb_cypher(stmt, params) x LIMIT 1;
    IF kind = 'node' THEN
        SELECT x INTO r FROM pdb_cypher('MATCH (b:V395 {c: $c}) RETURN keys(b) AS ks',
                                        jsonb_build_object('c', c)) x;
        SELECT p.properties INTO stored FROM pdb_nodes p
         WHERE p.node_labels @> ARRAY['V395'] AND p.properties -> 'c' = to_jsonb(c);
    ELSE
        SELECT x INTO r FROM pdb_cypher('MATCH ()-[b:V395R {c: $c}]->() RETURN keys(b) AS ks',
                                        jsonb_build_object('c', c)) x;
        SELECT e.properties INTO stored FROM pdb_edges e
         WHERE e.edge_type = 'V395R' AND e.properties -> 'c' = to_jsonb(c);
    END IF;
    written := pg_temp.v395_keys(w);
    matched := pg_temp.v395_keys(r);
    RETURN NEXT;
END;
$$;

SELECT 'Null removes the key: every write path, nodes and relationships' AS test;
SELECT c.n, c.what, r.written, r.matched, r.stored
  FROM v395_cases c CROSS JOIN LATERAL pg_temp.v395_run(c.kind, c.n, c.stmt, c.params) r
 ORDER BY c.n;

-- No entity of the section holds a top-level null; every one that kept m
-- kept its nested null.
SELECT 'Null removes the key: no top-level null stored, nested nulls kept' AS test;
SELECT kind, count(*) AS entities,
       count(*) FILTER (WHERE EXISTS (SELECT 1 FROM jsonb_each(props) e
                                       WHERE jsonb_typeof(e.value) = 'null')) AS top_level_nulls,
       count(*) FILTER (WHERE props ? 'm') AS with_m,
       count(*) FILTER (WHERE jsonb_typeof(props #> '{m,a}') = 'null') AS m_null_kept
  FROM (SELECT 'node' AS kind, properties AS props FROM pdb_nodes WHERE node_labels @> ARRAY['V395']
        UNION ALL
        SELECT 'rel', properties FROM pdb_edges WHERE edge_type = 'V395R') s
 GROUP BY kind ORDER BY kind;

-- scoped cleanup for the null cases
SELECT * FROM pdb_cypher('MATCH (n:V395) DETACH DELETE n RETURN count(*) AS deleted');
SELECT * FROM pdb_cypher('MATCH (n:V395E) DETACH DELETE n RETURN count(*) AS deleted');
DROP TABLE v395_cases;

-- ==============================================================================
-- A property key is one path element, whatever characters it holds
-- ==============================================================================
-- Each key below goes through each write path on a node of its own; the
-- stored properties and keys() must hold exactly that key, under exactly
-- its name: a comma, a brace, padding, the word NULL, the empty string or
-- a dot never splits, trims or nulls it, nor moves the write into another
-- property.
SELECT 'Key paths: every key under its own name' AS test;
CREATE TEMP TABLE v397_keys (k text);
INSERT INTO v397_keys VALUES (','), ('a,b'), ('{'), ('}'), ('{q}'), ('d"q'), (E'b\\s'),
    (' x '), ('x '), (' x'), ('NULL'), ('null'), (''), ('.'), ('p.q'), ('a b');
CREATE TEMP TABLE v397_paths (path text, base text, stmt text, want text, static boolean);
-- base: the node's properties before the write (k is the key, c the node);
-- want: what they must be after.  %s in stmt is the backtick-quoted key.
INSERT INTO v397_paths VALUES
  ('SET n[$k]', 'plain', 'MATCH (n:V397 {c: $c}) SET n[$k] = 1', 'set', false),
  ('SET n.`k` (batched)', 'plain', 'MATCH (n:V397 {c: $c}) SET n.%s = 1', 'set', true),
  ('SET n += $m', 'plain', 'MATCH (n:V397 {c: $c}) SET n += $m', 'set', false),
  ('SET n = $m', 'plain', 'MATCH (n:V397 {c: $c}) SET n = $m', 'set', false),
  ('CREATE (n {`k`: 1})', 'none', 'CREATE (n:V397 {c: $c, keep: 1, %s: 1})', 'set', true),
  ('MERGE ON MATCH SET n[$k]', 'plain', 'MERGE (n:V397 {c: $c}) ON MATCH SET n[$k] = 1', 'set', false),
  ('MERGE ON MATCH SET n.`k`', 'plain', 'MERGE (n:V397 {c: $c}) ON MATCH SET n.%s = 1', 'set', true),
  ('SET n.m[$k] (nested)', 'map', 'MATCH (n:V397 {c: $c}) SET n.m[$k] = 1', 'nested', false),
  ('SET n.m.`k` (nested)', 'map', 'MATCH (n:V397 {c: $c}) SET n.m.%s = 1', 'nested', true),
  ('MERGE ON MATCH SET n.m[$k] (nested)', 'map', 'MERGE (n:V397 {c: $c}) ON MATCH SET n.m[$k] = 1', 'nested', false),
  ('REMOVE n[$k]', 'with', 'MATCH (n:V397 {c: $c}) REMOVE n[$k]', 'removed', false),
  ('REMOVE n.`k`', 'with', 'MATCH (n:V397 {c: $c}) REMOVE n.%s', 'removed', true),
  ('MERGE ON MATCH REMOVE n[$k]', 'with', 'MERGE (n:V397 {c: $c}) ON MATCH REMOVE n[$k]', 'removed', false),
  ('REMOVE n.m[$k] (nested)', 'mapwith', 'MATCH (n:V397 {c: $c}) REMOVE n.m[$k]', 'map', false),
  ('apoc.create.setProperty', 'plain', 'MATCH (n:V397 {c: $c}) CALL apoc.create.setProperty(n, $k, 1) YIELD node RETURN count(*) AS x', 'set', false);

CREATE FUNCTION pg_temp.v397_props(kind text, c int, k text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT CASE kind
        WHEN 'plain'   THEN jsonb_build_object('c', c, 'keep', 1)
        WHEN 'set'     THEN jsonb_build_object('c', c, 'keep', 1, k, 1)
        WHEN 'with'    THEN jsonb_build_object('c', c, 'keep', 1, k, 'v')
        WHEN 'removed' THEN jsonb_build_object('c', c, 'keep', 1)
        WHEN 'map'     THEN jsonb_build_object('c', c, 'keep', 1, 'm', jsonb_build_object('z', 2))
        WHEN 'mapwith' THEN jsonb_build_object('c', c, 'keep', 1, 'm', jsonb_build_object('z', 2, k, 1))
        WHEN 'nested'  THEN jsonb_build_object('c', c, 'keep', 1, 'm', jsonb_build_object('z', 2, k, 1))
    END
$$;
CREATE FUNCTION pg_temp.v397_check(path text, base text, stmt text, want text, static boolean,
                                   k text, c int) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    expect jsonb := pg_temp.v397_props(want, c, k);
    got jsonb;
    ks jsonb;
BEGIN
    IF base <> 'none' THEN
        PERFORM pdb_cypher('CREATE (n:V397) SET n = $m',
                           jsonb_build_object('m', pg_temp.v397_props(base, c, k)));
    END IF;
    IF static THEN
        stmt := format(stmt, '`' || replace(k, '`', '``') || '`');
    END IF;
    -- a write that raises is as wrong as one that lands elsewhere
    BEGIN
        PERFORM pdb_cypher(stmt, jsonb_build_object('c', c, 'k', k, 'm', expect));
    EXCEPTION WHEN OTHERS THEN
        RETURN false;
    END;
    SELECT p.properties INTO got FROM pdb_nodes p
     WHERE p.node_labels @> ARRAY['V397'] AND p.properties -> 'c' = to_jsonb(c);
    SELECT r -> 'ks' INTO ks FROM pdb_cypher('MATCH (n:V397 {c: $c}) RETURN keys(n) AS ks',
                                             jsonb_build_object('c', c)) r;
    RETURN got = expect
       AND (SELECT array_agg(x ORDER BY x) FROM jsonb_array_elements_text(ks) x)
         = (SELECT array_agg(x ORDER BY x) FROM jsonb_object_keys(expect) x);
END;
$$;

WITH cases AS (
    SELECT p.*, k.k, (row_number() OVER (ORDER BY p.path, k.k))::int AS c
      FROM v397_paths p CROSS JOIN v397_keys k
     WHERE NOT (p.static AND k.k = '')
), run AS MATERIALIZED (
    SELECT path, k, pg_temp.v397_check(path, base, stmt, want, static, k, c) AS ok FROM cases
)
SELECT path, count(*) AS keys, count(*) FILTER (WHERE ok) AS right,
       coalesce(array_agg(k ORDER BY k) FILTER (WHERE NOT ok), '{}') AS wrong
  FROM run GROUP BY path ORDER BY path COLLATE "C";

-- The empty key is a key on every read that lists them, as properties() has it.
SELECT 'Key paths: the empty key is listed' AS test;
SELECT * FROM pdb_cypher('CREATE (n:V397 {c: 0}) SET n[$k] = 1
  RETURN keys(n) AS ks, size(values(n)) AS nv, n {.*} AS m, properties(n) AS p', '{"k": ""}');

-- A key that names a system field is refused on REMOVE as on SET, whatever
-- form names it (the ERROR is the assertion).
SELECT 'Key paths: REMOVE refuses a reserved key' AS test;
SELECT * FROM pdb_cypher('MATCH (n:V397 {c: 0}) REMOVE n[$k] RETURN 1 AS x', '{"k": "_id"}');

-- scoped cleanup for the key-path cases
SELECT * FROM pdb_cypher('MATCH (n:V397) DETACH DELETE n RETURN count(*) AS deleted');
DROP TABLE v397_keys;
DROP TABLE v397_paths;

-- ==============================================================================
-- Cleanup
-- ==============================================================================
SET client_min_messages TO warning;
DELETE FROM pdb_edges;
DELETE FROM pdb_nodes;
RESET client_min_messages;
