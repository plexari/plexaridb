-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================
-- REMOVE inside MERGE ON MATCH / ON CREATE
-- Tests that MERGE ON CREATE SET, ON MATCH SET, ON CREATE REMOVE,
-- ON MATCH REMOVE all work correctly, including mixed operations.
-- Also tests MERGE null semantics (IS NULL vs equality).
-- ============================================================

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
RESET client_min_messages;

-- Setup: clean graph
SELECT * FROM pdb_cypher('MATCH (n:MergeRemTest) DETACH DELETE n RETURN count(n)');
SELECT * FROM pdb_cypher('MATCH (n:MREdgeTest) DETACH DELETE n RETURN count(n)');

-- ============================================================
-- Section 1: MERGE ON MATCH REMOVE property (basic)
-- ============================================================

-- Create initial node with properties
SELECT * FROM pdb_cypher('
  CREATE (n:MergeRemTest {name: ''Alice'', age: 30, temp: ''remove_me''})
  RETURN n.name, n.age, n.temp
');

-- MERGE finds Alice, ON MATCH REMOVE n.temp should remove the property
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Alice''})
  ON MATCH REMOVE n.temp
  RETURN n.name, n.age, n.temp
');

-- Verify temp is gone from the database
SELECT * FROM pdb_cypher('
  MATCH (n:MergeRemTest {name: ''Alice''})
  RETURN n.name, n.age, n.temp
');

-- ============================================================
-- Section 2: MERGE ON CREATE REMOVE property
-- ============================================================

-- MERGE with a new node — ON CREATE SET then ON CREATE REMOVE
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Bob'', score: 100})
  ON CREATE SET n.created = true
  ON CREATE REMOVE n.score
  RETURN n.name, n.created, n.score
');

-- Verify score is gone
SELECT * FROM pdb_cypher('
  MATCH (n:MergeRemTest {name: ''Bob''})
  RETURN n.name, n.created, n.score
');

-- ============================================================
-- Section 3: MERGE ON MATCH SET + ON MATCH REMOVE (mixed)
-- ============================================================

-- Add a property to Alice
SELECT * FROM pdb_cypher('
  MATCH (n:MergeRemTest {name: ''Alice''})
  SET n.status = ''active'', n.old_field = ''legacy''
  RETURN n.name, n.status, n.old_field
');

-- MERGE with mixed ON MATCH SET + ON MATCH REMOVE
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Alice''})
  ON MATCH SET n.updated = true
  ON MATCH REMOVE n.old_field
  RETURN n.name, n.updated, n.old_field
');

-- Verify final state
SELECT * FROM pdb_cypher('
  MATCH (n:MergeRemTest {name: ''Alice''})
  RETURN n.name, n.status, n.updated, n.old_field
');

-- ============================================================
-- Section 4: MERGE ON CREATE SET + ON MATCH REMOVE
-- ============================================================

-- New node (Charlie) — ON CREATE SET runs, ON MATCH REMOVE does not
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Charlie''})
  ON CREATE SET n.fresh = true
  ON MATCH REMOVE n.fresh
  RETURN n.name, n.fresh
');

-- Second MERGE for Charlie — now ON MATCH REMOVE runs
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Charlie''})
  ON CREATE SET n.fresh = true
  ON MATCH REMOVE n.fresh
  RETURN n.name, n.fresh
');

-- ============================================================
-- Section 5: MERGE ON MATCH REMOVE multiple properties
-- ============================================================

SELECT * FROM pdb_cypher('
  CREATE (n:MergeRemTest {name: ''Dave'', x: 1, y: 2, z: 3})
  RETURN n.name
');

SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Dave''})
  ON MATCH REMOVE n.x, n.y
  RETURN n.name, n.x, n.y, n.z
');

-- Verify
SELECT * FROM pdb_cypher('
  MATCH (n:MergeRemTest {name: ''Dave''})
  RETURN n.name, n.x, n.y, n.z
');

-- ============================================================
-- Section 6: REMOVE on relationship in MERGE
-- ============================================================

SELECT * FROM pdb_cypher('
  CREATE (a:MREdgeTest {name: ''X''}), (b:MREdgeTest {name: ''Y''})
  RETURN a.name, b.name
');

SELECT * FROM pdb_cypher('
  MATCH (a:MREdgeTest {name: ''X''}), (b:MREdgeTest {name: ''Y''})
  MERGE (a)-[r:KNOWS]->(b)
  ON CREATE SET r.since = 2020, r.temp = ''cleanup''
  RETURN r.since, r.temp
');

-- MERGE again — match path, remove temp
SELECT * FROM pdb_cypher('
  MATCH (a:MREdgeTest {name: ''X''}), (b:MREdgeTest {name: ''Y''})
  MERGE (a)-[r:KNOWS]->(b)
  ON MATCH REMOVE r.temp
  RETURN r.since, r.temp
');

-- ============================================================
-- Section 7: MERGE null semantics
-- ============================================================

-- Create node with no "status" property
SELECT * FROM pdb_cypher('
  CREATE (n:MergeRemTest {name: ''Eve''})
  RETURN n.name, n.status
');

-- MERGE on {name: "Eve"} should find the existing node
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Eve''})
  ON CREATE SET n.shouldNotExist = true
  ON MATCH SET n.found = true
  RETURN n.name, n.found, n.shouldNotExist
');

-- ============================================================
-- Section 8: REMOVE non-existent property (should be a no-op)
-- ============================================================

SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Eve''})
  ON MATCH REMOVE n.nonexistent_prop
  RETURN n.name, n.found
');

-- REMOVE of a label in an ON CREATE or ON MATCH action is refused, and the
-- message says so; a node may hold many labels, so the refusal is not
-- about a one-label rule.
SELECT * FROM pdb_cypher('
  MERGE (n:MergeRemTest {name: ''Eve''})
  ON MATCH REMOVE n:MergeRemTest
  RETURN n.name
');

-- ============================================================
-- MERGE matches each pattern property by Cypher equality.
-- On a node: the string '9' is not the number 9, a list or map value
-- must be equal (not merely present), and 9.0 is 9.  On a relationship:
-- the pattern's properties filter (an edge with more properties
-- matches), and lists compare as lists.  Each case runs on a fresh
-- pair, rolled back, and reports the merged value and how many
-- nodes or edges exist after.
-- ============================================================
CREATE TEMP TABLE m84 (k text, merged text, after_count bigint);
CREATE FUNCTION pg_temp.m84_node(k text, existing text, pattern text) RETURNS void
LANGUAGE plpgsql AS $F$
DECLARE merged text; cnt bigint;
BEGIN
  PERFORM count(*) FROM pdb_cypher(format('CREATE (:M84N %s)', existing));
  SELECT string_agg(r->>'k', ',') INTO merged
    FROM pdb_cypher(format('MERGE (n:M84N %s) RETURN n.k AS k', pattern)) r;
  SELECT count(*) INTO cnt FROM pdb_nodes WHERE node_type = 'M84N';
  INSERT INTO m84 VALUES (k, merged, cnt);
  DELETE FROM pdb_nodes WHERE node_type = 'M84N';
END $F$;
CREATE FUNCTION pg_temp.m84_rel(k text, existing text, pattern text) RETURNS void
LANGUAGE plpgsql AS $F$
DECLARE merged text; cnt bigint;
BEGIN
  PERFORM count(*) FROM pdb_cypher(format(
    'CREATE (:M84N {id: 1})-[:M84R %s]->(:M84N {id: 2})', existing));
  SELECT string_agg(r->>'p', ',') INTO merged
    FROM pdb_cypher(format(
      'MATCH (a:M84N {id: 1}), (b:M84N {id: 2}) MERGE (a)-[r:M84R %s]->(b) RETURN properties(r) AS p',
      pattern)) r;
  SELECT count(*) INTO cnt FROM pdb_edges WHERE edge_type = 'M84R';
  INSERT INTO m84 VALUES (k, merged, cnt);
  DELETE FROM pdb_edges WHERE edge_type = 'M84R';
  DELETE FROM pdb_nodes WHERE node_type = 'M84N';
END $F$;
SELECT pg_temp.m84_node('node: string pattern, number stored',  '{k: 9}',      $$ {k: '9'} $$);
SELECT pg_temp.m84_node('node: number pattern, string stored',  $$ {k: '9'} $$, '{k: 9}');
SELECT pg_temp.m84_node('node: 9.0 pattern, 9 stored',          '{k: 9}',      '{k: 9.0}');
SELECT pg_temp.m84_node('node: list pattern, scalar stored',    '{k: 1}',      '{k: [1, 2]}');
SELECT pg_temp.m84_node('node: list pattern, equal list',       '{k: [1, 2]}', '{k: [1.0, 2]}');
SELECT pg_temp.m84_node('node: map pattern, scalar stored',     '{k: 1}',      '{k: {a: 1}}');
SELECT pg_temp.m84_node('node: boolean pattern, equal',         '{k: true}',   '{k: true}');
SELECT pg_temp.m84_rel('rel: subset pattern, extra stored',     '{x: 1, y: 2}', '{x: 1}');
SELECT pg_temp.m84_rel('rel: string pattern, number stored',    '{x: 9}',       $$ {x: '9'} $$);
SELECT pg_temp.m84_rel('rel: list pattern, longer list stored', '{x: [1, 2, 2]}', '{x: [1, 2]}');
SELECT pg_temp.m84_rel('rel: list pattern, equal list',         '{x: [1, 2], z: 0}', '{x: [1, 2]}');
SELECT k, merged, after_count FROM m84 ORDER BY k;

-- ============================================================
-- A node MERGE that matches gives one row per match, each with its
-- ON MATCH; a node pattern may not name a variable in scope (after a
-- WITH too), but a name a WITH did not project is a new variable; and
-- a value only ON CREATE SET or ON MATCH SET reads is kept.  V349
-- labels are this section's own.
-- ============================================================
SELECT count(*) AS made FROM pdb_cypher('CREATE (:V349D {k: 1, i: 1}), (:V349D {k: 1, i: 2})');
SELECT r->>'i' AS i FROM pdb_cypher('MERGE (n:V349D {k: 1}) ON MATCH SET n.m = 1 RETURN n.i AS i') r ORDER BY 1;
SELECT r->>'i' AS i, r->>'m' AS m FROM pdb_cypher('MATCH (n:V349D) RETURN n.i AS i, n.m AS m') r ORDER BY 1;
-- later clauses see every match, per input row
SELECT r->>'c' AS rows_per_two_inputs FROM pdb_cypher('UNWIND [1, 2] AS x MERGE (n:V349D {k: 1}) RETURN count(*) AS c') r;
-- nothing matches: one node created, ON CREATE on it
SELECT r->>'c' AS created FROM pdb_cypher('MERGE (n:V349D {k: 2}) ON CREATE SET n.c = true RETURN count(*) AS c') r;
SELECT r->>'c' AS d_nodes FROM pdb_cypher('MATCH (n:V349D) RETURN count(*) AS c') r;

-- a variable in scope: refused, as Neo4j does (Variable already declared)
SELECT count(*) AS made FROM pdb_cypher('UNWIND range(1, 3) AS i CREATE (:V349L {i: i})');
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (n:V349L {i: 1}) WITH n MERGE (n) RETURN count(*) AS c');
SELECT * FROM pdb_cypher('MATCH (n:V349L {i: 1}) WITH n AS x, 1 AS one MERGE (x) RETURN count(*) AS c');
SELECT * FROM pdb_cypher('MATCH (n:V349L {i: 1}) WITH n MERGE (n:V349L) RETURN count(*) AS c');
SELECT * FROM pdb_cypher('MATCH (n:V349L {i: 1}) WITH n AS x CREATE (x) RETURN count(*) AS c');
\set VERBOSITY default
-- a name the WITH did not project is a new variable
SELECT r->>'c' AS fresh_merge_matches_all FROM pdb_cypher('MATCH (n:V349L {i: 1}) WITH n AS x MERGE (n:V349L) RETURN count(*) AS c') r;
SELECT r->>'c' AS fresh_create FROM pdb_cypher('MATCH (n:V349L {i: 1}) WITH n AS x CREATE (n:V349C) RETURN count(*) AS c') r;
SELECT r->>'c' AS c_nodes FROM pdb_cypher('MATCH (n:V349C) RETURN count(*) AS c') r;
-- a bound end of a relationship MERGE is still a reference
SELECT r->>'c' AS rel_merged FROM pdb_cypher('MATCH (a:V349L {i: 1}), (b:V349L {i: 2}) WITH a, b MERGE (a)-[:V349R]->(b) RETURN count(*) AS c') r;
SELECT r->>'c' AS l_nodes FROM pdb_cypher('MATCH (n:V349L) RETURN count(*) AS c') r;

-- a WITH item, or an end node's property, read only by ON CREATE SET or
-- ON MATCH SET
SELECT count(*) AS made FROM pdb_cypher('CREATE (:V349X {v: 7})-[:V349S]->(:V349Z {v: 9})');
SELECT r->>'v' AS on_create_item FROM pdb_cypher('MATCH (a:V349X) WITH a, a.v AS av MERGE (b:V349Y {k: 1}) ON CREATE SET b.v = av RETURN b.v AS v') r;
SELECT r->>'v' AS on_create_only_item FROM pdb_cypher('MATCH (a:V349X) WITH a.v AS av MERGE (b:V349Y2 {k: 1}) ON CREATE SET b.v = av RETURN b.v AS v') r;
SELECT r->>'w' AS on_match_item FROM pdb_cypher('MATCH (a:V349X) WITH a, a.v AS av MERGE (b:V349Y {k: 1}) ON MATCH SET b.w = av RETURN b.w AS w') r;
SELECT r->>'k' AS k FROM pdb_cypher('MATCH (a:V349X)-[:V349S]->(c) MERGE (b:V349Y3 {k: 1}) ON CREATE SET b.v = c.v RETURN b.k AS k') r;
SELECT r->>'v' AS on_create_end_prop FROM pdb_cypher('MATCH (b:V349Y3) RETURN b.v AS v') r;
SELECT r->>'k' AS k FROM pdb_cypher('MATCH (a:V349X)-[:V349S]->(c) WITH c MERGE (b:V349Y4 {k: 1}) ON CREATE SET b.v = c.v RETURN b.k AS k') r;
SELECT r->>'v' AS on_create_with_end_prop FROM pdb_cypher('MATCH (b:V349Y4) RETURN b.v AS v') r;

-- ============================================================
-- A MERGE on an indexed key finds its node through the store's pairs
-- (plexaridb.merge_key_pairs), as a MATCH's scan does, and answers as
-- reading the whole label does: nodes written or removed since the build
-- included, and what this statement wrote.
-- ============================================================
SELECT pdb_cypher('CREATE CONSTRAINT w459_k FOR (n:W459M) REQUIRE n.k IS UNIQUE') ->> 'status' AS created;
SELECT pdb_cypher('CREATE CONSTRAINT w459_s FOR (n:W459S) REQUIRE n.s IS UNIQUE') ->> 'status' AS created;
SELECT count(*) AS made FROM pdb_cypher(
  'UNWIND range(1, 40) AS i CREATE (:W459M {k: i, name: ''n'' + toString(i)}), (:W459S {s: ''s'' + toString(i)})');
-- a node with a second label goes on its own label: the store's pairs for a
-- label holding it cannot answer, so the lookup reads the label instead
SELECT count(*) AS made FROM pdb_cypher('CREATE (:W459T:W459X {k: 41, name: ''both''})');
SELECT public.test_store_build() AS built;
-- after the build: one node added, one written as a float, one removed
SELECT count(*) AS made FROM pdb_cypher('CREATE (:W459M {k: 1000, name: ''late''})');
SELECT count(*) AS made FROM pdb_cypher('CREATE (:W459M {k: 2000.0, name: ''float''})');
SELECT count(*) AS removed FROM pdb_cypher('MATCH (n:W459M {k: 3}) DETACH DELETE n');
-- and one written since with a value of every kind the match compares
SELECT count(*) AS made FROM pdb_cypher(
  'CREATE (:W459M {k: 3000, flag: true, w: 7.5, tags: [1, 2], q: "it''s"})');

-- Each statement twice, the switch on and off, each in a subtransaction rolled
-- back so a MERGE that creates leaves nothing for the other run; an error is
-- its answer.
CREATE FUNCTION pg_temp.w459_both(q text) RETURNS TABLE (switch_on jsonb, switch_off jsonb)
LANGUAGE plpgsql AS $$
DECLARE r_on jsonb; r_off jsonb;
BEGIN
    BEGIN
        PERFORM set_config('plexaridb.merge_key_pairs', 'on', true);
        BEGIN
            SELECT jsonb_agg(x ORDER BY x::text) INTO r_on FROM pdb_cypher(q) x;
        EXCEPTION WHEN OTHERS THEN
            r_on := to_jsonb('ERROR: ' || SQLERRM);
        END;
        RAISE EXCEPTION 'w459 rollback';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
        PERFORM set_config('plexaridb.merge_key_pairs', 'off', true);
        BEGIN
            SELECT jsonb_agg(x ORDER BY x::text) INTO r_off FROM pdb_cypher(q) x;
        EXCEPTION WHEN OTHERS THEN
            r_off := to_jsonb('ERROR: ' || SQLERRM);
        END;
        RAISE EXCEPTION 'w459 rollback';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    PERFORM set_config('plexaridb.merge_key_pairs', 'on', true);
    RETURN QUERY SELECT r_on, r_off;
END $$;

-- Found; 7.0 is 7; '7' is not 7 (creates); added and removed since the build;
-- a second label; a string key; not found (creates, so the name is null); and a
-- node this statement created.
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same
  FROM unnest(ARRAY[
    'MERGE (n:W459M {k: 7}) RETURN n.name AS name',
    'MERGE (n:W459M {k: 7.0}) RETURN n.name AS name',
    'MERGE (n:W459M {k: ''7''}) RETURN n.name AS name',
    'MERGE (n:W459M {k: 1000}) RETURN n.name AS name',
    'MERGE (n:W459M {k: 2000}) RETURN n.name AS name',
    'MERGE (n:W459M {k: 3}) RETURN n.name AS name',
    'MERGE (n:W459T:W459X {k: 41}) RETURN n.name AS name',
    'MERGE (n:W459T {k: 41}) RETURN n.name AS name',
    'MERGE (n:W459S {s: ''s7''}) RETURN n.s AS s',
    'MERGE (n:W459M {k: 99}) RETURN n.name AS name',
    'CREATE (a:W459M {k: 500}) WITH a MERGE (b:W459M {k: 500}) RETURN id(a) = id(b) AS same',
    'UNWIND [8, 8] AS x MERGE (n:W459M {k: x}) RETURN n.name AS name',
    'UNWIND [600, 600] AS x MERGE (n:W459M {k: x}) RETURN count(*) AS c',
    'MERGE (n:W459M {k: 7, name: ''n7''}) RETURN n.k AS k',
    'MERGE (n:W459M {k: 7, name: ''other''}) RETURN n.name AS name',
    'MERGE (n:W459M {k: 3000, flag: true, w: 7.5, tags: [1, 2], q: "it''s"}) RETURN n.k AS k',
    'MERGE (n:W459M {k: 3000, flag: false}) RETURN n.k AS k',
    'MERGE (n:W459M {k: 3000, w: 7.50}) RETURN n.k AS k',
    'MERGE (n:W459M {k: 3000, tags: [1, 2.0]}) RETURN n.k AS k',
    'MERGE (n:W459M {k: 3000, q: "it''s"}) RETURN n.q AS q',
    'MERGE (n:W459S {s: "it''s"}) RETURN n.s AS s'
  ]) AS q, LATERAL pg_temp.w459_both(q) b
 ORDER BY 1;

-- A node written as 2000.0 since the build is 2000 to a key's equality, as to
-- Cypher: the store's index compares the nodes written since the build by value.
SELECT pdb_cypher('MATCH (n:W459M {k: 2000}) RETURN n.name AS name');
SELECT pdb_cypher('MATCH (n:W459M) WHERE n.k = 2000 RETURN n.name AS name');

-- The pairs are what it reads: the statement's lookup is logged with the switch
-- on, and not with it off.
SET plexaridb.log_expand_sql = on;
SET client_min_messages = log;
SET plexaridb.merge_key_pairs = on;
SELECT pdb_cypher('MATCH (n:W459M {k: 7}) RETURN n.name AS name');
SELECT pdb_cypher('MERGE (n:W459M {k: 7}) RETURN n.name AS name');
-- a key no node holds: the pairs name none, and the match is not run
SELECT pdb_cypher('MERGE (n:W459M {k: 77777}) RETURN n.k AS k');
SET plexaridb.merge_key_pairs = off;
SELECT pdb_cypher('MERGE (n:W459M {k: 7}) RETURN n.name AS name');
RESET plexaridb.merge_key_pairs;
RESET client_min_messages;
RESET plexaridb.log_expand_sql;

SET client_min_messages = warning;
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w459_k');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w459_s');
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W459M OR n:W459S OR n:W459T DETACH DELETE n');
RESET client_min_messages;

-- ============================================================
-- A MERGE whose key the pairs resolve reads its nodes, checks the pattern
-- on each and takes the row lock itself (plexaridb.merge_match_native),
-- where the caller could run the locking read with nothing else in force;
-- merge_match_native in pdb_expand_cache_stats counts those.  The rows are
-- the locking statement's (the switch off), and wherever that statement
-- could answer differently -- a value compared another way, a scope, a
-- tenant, row security on the table in any form, a caller without UPDATE
-- -- the statement runs, so its refusal stays the answer.
-- ============================================================
SELECT pdb_cypher('CREATE CONSTRAINT w495_k FOR (n:W495M) REQUIRE n.k IS UNIQUE') ->> 'status' AS created;
SELECT pdb_cypher('CREATE CONSTRAINT w495_s FOR (n:W495S) REQUIRE n.s IS UNIQUE') ->> 'status' AS created;
SELECT count(*) AS made FROM pdb_cypher(
  'UNWIND range(1, 20) AS i CREATE (:W495M {k: i, name: ''n'' + toString(i)}), (:W495S {s: ''s'' + toString(i)})');
SELECT count(*) AS made FROM pdb_cypher('CREATE (:W495M:W495X {k: 30, name: ''both''})');
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT count(*) AS made FROM pdb_cypher(
  'CREATE (:W495M {k: 1000, name: ''late'', flag: true, w: 7.5, tags: [1, 2], q: "it''s"})');
SELECT count(*) AS removed FROM pdb_cypher('MATCH (n:W495M {k: 3}) DETACH DELETE n');

CREATE FUNCTION pg_temp.w495_native() RETURNS bigint LANGUAGE sql AS
  $$ SELECT (plexaridb.pdb_expand_cache_stats() ->> 'merge_match_native')::bigint $$;
-- Each statement with the switch on and off, each in a subtransaction rolled
-- back; an error is its answer.  native: the match answered with the switch on.
CREATE FUNCTION pg_temp.w495_both(q text)
RETURNS TABLE (switch_on jsonb, switch_off jsonb, native boolean)
LANGUAGE plpgsql AS $$
DECLARE r_on jsonb; r_off jsonb; c0 bigint := pg_temp.w495_native(); c1 bigint;
BEGIN
    BEGIN
        PERFORM set_config('plexaridb.merge_match_native', 'on', true);
        BEGIN
            SELECT jsonb_agg(x ORDER BY x::text) INTO r_on FROM plexaridb.pdb_cypher(q) x;
        EXCEPTION WHEN OTHERS THEN
            r_on := to_jsonb('ERROR: ' || SQLERRM);
        END;
        RAISE EXCEPTION 'w495 rollback';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    c1 := pg_temp.w495_native();
    BEGIN
        PERFORM set_config('plexaridb.merge_match_native', 'off', true);
        BEGIN
            SELECT jsonb_agg(x ORDER BY x::text) INTO r_off FROM plexaridb.pdb_cypher(q) x;
        EXCEPTION WHEN OTHERS THEN
            r_off := to_jsonb('ERROR: ' || SQLERRM);
        END;
        RAISE EXCEPTION 'w495 rollback';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    IF pg_temp.w495_native() <> c1 THEN
        RAISE EXCEPTION 'the match answered with the switch off';
    END IF;
    PERFORM set_config('plexaridb.merge_match_native', 'on', true);
    RETURN QUERY SELECT r_on, r_off, c1 > c0;
END $$;

-- Found; 7.0 is 7; written since the build, with a second pair; a second
-- label; a string key; ON MATCH writes the node it locked; a row matched
-- twice; a node this statement created, matched by its next row; removed
-- since the build (creates); a pair the node does not hold (the constraint
-- refuses the create); a label the node does not carry.
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same, b.native
  FROM unnest(ARRAY[
    'MERGE (n:W495M {k: 7}) RETURN n.name AS name',
    'MERGE (n:W495M {k: 7.0}) RETURN n.name AS name',
    'MERGE (n:W495M {k: 1000, flag: true}) RETURN n.name AS name, n.w AS w',
    'MERGE (n:W495M {k: 1000, q: "it''s", w: 7.5}) RETURN n.name AS name',
    'MERGE (n:W495X {k: 30}) RETURN n.name AS name, labels(n) AS l',
    'MERGE (n:W495S {s: "s4"}) RETURN n.s AS s',
    'MERGE (n:W495M {k: 8}) ON MATCH SET n.seen = 1 ON CREATE SET n.made = 1 RETURN n.name AS name, n.seen AS seen, n.made AS made',
    'UNWIND [9, 9.0, 10] AS i MERGE (n:W495M {k: i}) ON MATCH SET n.hits = coalesce(n.hits, 0) + 1 RETURN n.name AS name, n.hits AS hits',
    'UNWIND [1, 2] AS i MERGE (n:W495M {k: 5000}) ON CREATE SET n.made = i ON MATCH SET n.seen = i RETURN n.made AS made, n.seen AS seen',
    'MERGE (n:W495M {k: 3}) ON CREATE SET n.made = 1 RETURN n.name AS name, n.made AS made',
    'MERGE (n:W495M {k: 7, name: "other"}) RETURN n.name AS name',
    'MERGE (n:W495M {k: 1000, flag: false}) RETURN n.name AS name'
  ]) AS q, LATERAL pg_temp.w495_both(q) AS b;

-- What the match does not take, each the statement's answer: a list among
-- the pattern's values; a label scope; a tenant.
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same, b.native
  FROM unnest(ARRAY[
    'MERGE (n:W495M {k: 1000, tags: [1, 2]}) RETURN n.name AS name'
  ]) AS q, LATERAL pg_temp.w495_both(q) AS b;
SET plexaridb.allowed_labels = 'W495M';
SELECT b.switch_on, b.switch_on = b.switch_off AS same, b.native AS native_under_label_scope
  FROM pg_temp.w495_both('MERGE (n:W495M {k: 7}) RETURN n.name AS name') b;
RESET plexaridb.allowed_labels;
SET plexaridb.tenant_id = 'w495t';
SELECT b.switch_on = b.switch_off AS same, b.native AS native_under_tenant
  FROM pg_temp.w495_both('MERGE (n:W495M {k: 7}) RETURN n.name AS name') b;
RESET plexaridb.tenant_id;
-- Row security on the node table, though it does not bind its owner.
ALTER TABLE plexaridb.pdb_nodes ENABLE ROW LEVEL SECURITY;
SELECT b.switch_on, b.switch_on = b.switch_off AS same, b.native AS native_on_rls_table
  FROM pg_temp.w495_both('MERGE (n:W495M {k: 7}) RETURN n.name AS name') b;
ALTER TABLE plexaridb.pdb_nodes DISABLE ROW LEVEL SECURITY;
SELECT b.switch_on, b.native AS native_after_rls
  FROM pg_temp.w495_both('MERGE (n:W495M {k: 7}) RETURN n.name AS name') b;
-- A switched identity is a restricted session.
SELECT current_user AS w495_owner \gset
SET client_min_messages = warning;
DROP ROLE IF EXISTS w495_login;
RESET client_min_messages;
CREATE ROLE w495_login LOGIN;
SELECT pdb_grant_tenant_access('w495_login') IS NOT NULL AS granted;
SELECT pg_temp.w495_native() AS w495_n0 \gset
SET ROLE w495_login;
SELECT pdb_cypher('MERGE (n:W495M {k: 7}) RETURN n.name AS name');
RESET ROLE;
SELECT pg_temp.w495_native() - :w495_n0 AS native_under_set_role;
SELECT pdb_cypher('MERGE (n:W495M {k: 7}) RETURN n.name AS name');
SELECT pg_temp.w495_native() - :w495_n0 AS native_after_reset_role;

-- A role of its own, logged in: with SELECT and UPDATE on the node table the
-- match answers; without UPDATE the locking statement runs and refuses, as
-- FOR UPDATE does.
\connect - w495_login
SELECT pdb_cypher('MERGE (n:W495M {k: 7}) RETURN n.name AS name');
SELECT (pdb_expand_cache_stats() ->> 'merge_match_native')::bigint AS native_as_role;
\connect - :w495_owner
REVOKE UPDATE ON plexaridb.pdb_nodes FROM w495_login;
\connect - w495_login
\set VERBOSITY terse
SELECT pdb_cypher('MERGE (n:W495M {k: 7}) RETURN n.name AS name');
\set VERBOSITY default
SELECT (pdb_expand_cache_stats() ->> 'merge_match_native')::bigint AS native_without_update;
\connect - :w495_owner

SET client_min_messages = warning;
DROP OWNED BY w495_login;
DROP ROLE w495_login;
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w495_k');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w495_s');
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W495M OR n:W495S OR n:W495X DETACH DELETE n');
RESET client_min_messages;

-- ============================================================
-- A MERGE that creates writes the SET items directly above it into its
-- insert (plexaridb.merge_set_on_create) instead of inserting the node and
-- then updating it: the rows, the counters and the node as with the switch
-- off.  Where the update could differ -- ON CREATE between them, a value
-- that is not a plain scalar, a key of the pattern, several rows, a
-- required property -- the MERGE inserts and the SET updates, as with the switch off.
-- ============================================================
-- The change-capture module's triggers on the node table record an insert
-- and an update apart, so with them the MERGE never folds; this database
-- loads every module, and the section runs without them, as an install
-- without that module does (pinned below with and without).
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_trigger;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT pdb_cypher('CREATE CONSTRAINT w459f_u FOR (n:W459F) REQUIRE n.u IS UNIQUE') ->> 'status' AS created;
SELECT pdb_cypher('CREATE CONSTRAINT w459f_e FOR (n:W459E) REQUIRE n.name IS NOT NULL') ->> 'status' AS created;
SELECT count(*) AS made FROM pdb_cypher('CREATE (:W459F {k: 1, name: ''one'', u: 1})');

-- Each statement with the switch on and off, each in a subtransaction
-- rolled back: what it returned (or the error it raised), then every W459*
-- node.
CREATE FUNCTION pg_temp.w459f_both(q text, params jsonb DEFAULT NULL)
RETURNS TABLE (switch_on jsonb, switch_off jsonb)
LANGUAGE plpgsql AS $$
DECLARE r jsonb; n jsonb; res jsonb[] := ARRAY[]::jsonb[]; s text;
BEGIN
    FOREACH s IN ARRAY ARRAY['on', 'off'] LOOP
        BEGIN
            PERFORM set_config('plexaridb.merge_set_on_create', s, true);
            BEGIN
                IF params IS NULL THEN
                    SELECT jsonb_agg(x ORDER BY x::text) INTO r FROM pdb_cypher(q) x;
                ELSE
                    SELECT jsonb_agg(x ORDER BY x::text) INTO r FROM pdb_cypher(q, params) x;
                END IF;
            EXCEPTION WHEN OTHERS THEN
                r := to_jsonb('ERROR: ' || SQLERRM);
            END;
            SELECT jsonb_agg(x - '_id' ORDER BY x::text) INTO n
              FROM (SELECT (x -> 'n') - '_id' AS x
                      FROM pdb_cypher('MATCH (n) WHERE n:W459F OR n:W459E RETURN n {.*, labels: labels(n)} AS n') x) y;
            res := res || jsonb_build_object('result', r, 'nodes', n);
            RAISE EXCEPTION 'w459f rollback';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
    END LOOP;
    PERFORM set_config('plexaridb.merge_set_on_create', 'on', true);
    RETURN QUERY SELECT res[1], res[2];
END $$;

-- Creates (the counters, then the row); matches; several items with a key
-- set twice; a SET clause after another; the pattern's own key; null; a
-- list; a map; +=; ON CREATE before the SET; rows of an UNWIND, one key
-- twice; a uniqueness violation on the SET's key; a required property; a
-- named path; two labels; the node read back in the same statement.
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same
  FROM unnest(ARRAY[
    'MERGE (p:W459F {k: 2}) SET p.name = ''two''',
    'MERGE (p:W459F {k: 2}) SET p.name = ''two'' RETURN p {.*} AS p',
    'MERGE (p:W459F {k: 1}) SET p.name = ''uno'' RETURN p.name AS name',
    'MERGE (p:W459F {k: 3}) SET p.a = 1, p.b = true, p.a = 2.5 RETURN p {.*} AS p',
    'MERGE (p:W459F {k: 4}) SET p.name = ''a'' SET p.name = ''b'' RETURN p.name AS name',
    'MERGE (p:W459F {k: 5}) SET p.k = 50 RETURN p.k AS k',
    'MERGE (p:W459F {k: 6}) SET p.name = null RETURN p {.*} AS p',
    'MERGE (p:W459F {k: 7}) SET p.tags = [''a'', ''b''] RETURN p.tags AS tags',
    'MERGE (p:W459F {k: 8}) SET p.m = {a: 1} RETURN p.m AS m',
    'MERGE (p:W459F {k: 9}) SET p += {name: ''plus''} RETURN p.name AS name',
    'MERGE (p:W459F {k: 10}) ON CREATE SET p.c = 1 SET p.name = ''oc'' RETURN p {.*} AS p',
    'UNWIND [11, 11, 12] AS x MERGE (p:W459F {k: x}) SET p.name = ''u'' RETURN p.k AS k, p.name AS name',
    'MERGE (p:W459F {k: 13}) SET p.u = 1',
    'MERGE (p:W459E {k: 14}) SET p.name = ''required''',
    'MERGE path = (p:W459F {k: 15}) SET p.name = ''path'' RETURN length(path) AS len, p.name AS name',
    'MERGE (p:W459F:W459G {k: 16}) SET p.name = ''g'' RETURN labels(p) AS l, p.name AS name',
    'MERGE (p:W459F {k: 17}) SET p.name = ''x'' WITH p MATCH (q:W459F {k: 17}) RETURN q.name AS name, id(q) = id(p) AS same_node'
  ]) AS q, LATERAL pg_temp.w459f_both(q) b
 ORDER BY 1;

-- Parameters, as a driver sends them: a scalar folds; a list and a map do not.
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same
  FROM (VALUES
    ('MERGE (p:W459F {k: $k}) SET p.name = $v RETURN p {.*} AS p', '{"k": 20, "v": "param"}'::jsonb),
    ('MERGE (p:W459F {k: $k}) SET p.l = $v RETURN p {.*} AS p', '{"k": 21, "v": [1, 2]}'::jsonb),
    ('MERGE (p:W459F {k: $k}) SET p.m = $v RETURN p {.*} AS p', '{"k": 22, "v": {"a": 1}}'::jsonb)
  ) AS t(q, params), LATERAL pg_temp.w459f_both(t.q, t.params) b
 ORDER BY 1;

-- The fold is what ran: a MERGE ... SET that creates fires no UPDATE
-- trigger with the switch on, one with it off.  A trigger on the node table
-- the fold does not know -- a new one of the extension's, a hook, a user's
-- -- makes it insert and update, so this pins that an install of the
-- extension's own triggers folds; with the change-capture triggers back it
-- does not.
CREATE FUNCTION pg_temp.w459f_update_triggers(k int, fold text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE c0 bigint; c1 bigint;
BEGIN
    SELECT coalesce(sum(calls), 0) INTO c0 FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_label_counts_maintain_upd';
    PERFORM set_config('plexaridb.merge_set_on_create', fold, true);
    PERFORM count(*) FROM pdb_cypher(format('MERGE (p:W459F {k: %s}) SET p.name = ''t''', k));
    PERFORM set_config('plexaridb.merge_set_on_create', 'on', true);
    SELECT coalesce(sum(calls), 0) INTO c1 FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_label_counts_maintain_upd';
    RETURN c1 - c0;
END $$;
BEGIN;
SET LOCAL track_functions = 'all';
SELECT pg_temp.w459f_update_triggers(30, 'on') AS update_triggers_on,
       pg_temp.w459f_update_triggers(31, 'off') AS update_triggers_off;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_trigger;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT pg_temp.w459f_update_triggers(32, 'on') AS with_change_capture_on,
       pg_temp.w459f_update_triggers(33, 'off') AS with_change_capture_off;
ROLLBACK;

-- A trigger of the user's on the node table: the MERGE inserts and the SET
-- updates, so the trigger sees an update, as with the switch off.
CREATE TABLE w459f_seen (op text, props jsonb);
CREATE FUNCTION pg_temp.w459f_seen() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO w459f_seen VALUES (TG_OP, NEW.properties - '_id');
    RETURN NULL;
END $$;
CREATE TRIGGER w459f_seen AFTER INSERT OR UPDATE ON pdb_nodes
    FOR EACH ROW WHEN (NEW.node_type = 'W459F') EXECUTE FUNCTION pg_temp.w459f_seen();
SELECT count(*) FROM pdb_cypher('MERGE (p:W459F {k: 40}) SET p.name = ''seen''');
SELECT op, props FROM w459f_seen ORDER BY op;
DROP TRIGGER w459f_seen ON pdb_nodes;
DROP TABLE w459f_seen;

-- A role that may insert nodes but not update them is refused the SET,
-- the switch on or off.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS w459f_insert;
RESET client_min_messages;
CREATE ROLE w459f_insert;
GRANT USAGE ON SCHEMA plexaridb TO w459f_insert;
GRANT SELECT, INSERT ON pdb_nodes TO w459f_insert;
SET ROLE w459f_insert;
\set VERBOSITY terse
SELECT count(*) FROM pdb_cypher('MERGE (p:W459F {k: 41}) SET p.name = ''ins''');
SET plexaridb.merge_set_on_create = off;
SELECT count(*) FROM pdb_cypher('MERGE (p:W459F {k: 41}) SET p.name = ''ins''');
RESET plexaridb.merge_set_on_create;
\set VERBOSITY default
RESET ROLE;
SET client_min_messages TO warning;
DROP OWNED BY w459f_insert;
DROP ROLE w459f_insert;
RESET client_min_messages;

-- A store-served property written by the fold reads as the update left it.
SELECT pdb_store_register_node_column('W459F', 'score', 'int64');
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same
  FROM unnest(ARRAY[
    'MERGE (p:W459F {k: 50}) SET p.score = 7 WITH p MATCH (q:W459F) WHERE q.score = 7 RETURN q.k AS k',
    'MERGE (p:W459F {k: 51}) SET p.score = 8 WITH count(*) AS c MATCH (q:W459F) WHERE q.score >= 8 RETURN count(q) AS n'
  ]) AS q, LATERAL pg_temp.w459f_both(q) b
 ORDER BY 1;
SELECT count(*) FROM pdb_cypher('MERGE (p:W459F {k: 52}) SET p.score = 9');
SELECT pdb_cypher('MATCH (q:W459F) WHERE q.score = 9 RETURN q.k AS k');
DELETE FROM pdb_store_node_columns WHERE node_type = 'W459F';

-- Over many rows the MERGE batch writes the SET items into the nodes it
-- creates, a value per row (an UNWIND's item, a parameter's field); and a
-- row whose node the MERGE matched, which no other row of the SET names, and
-- which already holds the value is passed on unwritten.  The answers with
-- the switch on and off: a later row of the key the first created (its SET
-- writes again, and the RETURN sees the last value), two items, a SET after
-- another reading the first, an item on the pattern's key, a null and a list
-- (not folded), a value read off another node, unchanged and changed values
-- on matched nodes, 1 against 1.0, a node two rows match, and a parameter.
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same
  FROM unnest(ARRAY[
    'UNWIND [{k: 60, n: "a"}, {k: 61, n: "b"}, {k: 60, n: "c"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n RETURN r.k AS k, p.name AS name',
    'UNWIND [{k: 62, n: "x", m: 1}, {k: 62, n: "y", m: 2}, {k: 63, n: "z", m: 3}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n, p.m = r.m * 10 RETURN r.k AS k, p {.*} AS p',
    'UNWIND [64, 65, 64] AS x MERGE (p:W459F {k: x}) SET p.v = x + 100 SET p.w = p.v RETURN x, p.v AS v, p.w AS w',
    'UNWIND [66, 67] AS x MERGE (p:W459F {k: x}) SET p.k2 = x, p.k = x RETURN x, p {.*} AS p',
    'UNWIND [{k: 68, n: null}, {k: 69, n: [1, 2]}, {k: 70, n: "s"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n RETURN r.k AS k, p {.*} AS p',
    'MATCH (q:W459F {k: 1}) UNWIND [71, 72] AS x MERGE (p:W459F {k: x}) SET p.from = q.name RETURN x, p.from AS f',
    'UNWIND [{k: 1, n: "one"}, {k: 1, n: "uno"}, {k: 73, n: "n"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n RETURN r.k AS k, p.name AS name',
    'UNWIND [{k: 1, n: "one"}, {k: 74, n: "n"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n RETURN r.k AS k, p.name AS name',
    'UNWIND [{k: 1, n: "changed"}, {k: 75, n: "n"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n RETURN r.k AS k, p.name AS name',
    'UNWIND [{k: 1, n: 1.0}, {k: 76, n: 1}] AS r MERGE (p:W459F {k: r.k}) SET p.u2 = r.n WITH p MATCH (q:W459F) WHERE q.k IN [1, 76] RETURN q.k AS k, q.u2 AS u2, toString(q.u2) AS t',
    'UNWIND [{k: 1, n: "one"}, {k: 1, n: "x"}, {k: 1, n: "one"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n WITH p MATCH (q:W459F {k: 1}) RETURN DISTINCT q.name AS name',
    -- an ON MATCH action of a later row writes the node an earlier row's SET
    -- names: that SET sees the write, as it does row by row
    'MATCH (a:W459F {k: 1}) UNWIND [1, 40] AS x MERGE (p:W459F {k: x}) ON MATCH SET a.name = CASE WHEN x = 40 THEN "z" ELSE a.name END SET p.name = "one" RETURN x, p.name AS name',
    -- the counters, a statement without RETURN answering them
    'UNWIND [{k: 1, n: "one"}, {k: 81, n: "a"}, {k: 81, n: "b"}, {k: 82, n: "c"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n, p.m = r.k',
    'UNWIND [{k: 1, n: "one"}, {k: 40, n: "seen"}, {k: 83, n: null}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n',
    -- a value that raises
    'UNWIND [{k: 84, n: 1}, {k: 85, n: 0}] AS r MERGE (p:W459F {k: r.k}) SET p.q = 10 / r.n RETURN r.k AS k',
    -- inside FOREACH and CALL
    'FOREACH (r IN [{k: 86, n: "f"}, {k: 1, n: "one"}, {k: 86, n: "g"}] | MERGE (p:W459F {k: r.k}) SET p.name = r.n)',
    'UNWIND [{k: 87, n: "c1"}, {k: 1, n: "one"}] AS r CALL { WITH r UNWIND [r, r] AS s MERGE (p:W459F {k: s.k}) SET p.name = s.n RETURN count(*) AS c } RETURN r.k AS k, c'
  ]) AS q, LATERAL pg_temp.w459f_both(q) b
 ORDER BY 1;
SELECT q, b.switch_on, b.switch_on = b.switch_off AS same
  FROM (VALUES
    ('UNWIND $rows AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n RETURN r.k AS k, p.name AS name',
     '{"rows": [{"k": 80, "n": "p"}, {"k": 1, "n": "one"}, {"k": 80, "n": "q"}]}'::jsonb)
  ) AS t(q, params), LATERAL pg_temp.w459f_both(t.q, t.params) b;

-- What ran: the UPDATE trigger's calls for a load of three new keys and the
-- same load again (every row matches a node holding its value), the switch
-- on and off.  On, neither updates; off, each does.
CREATE FUNCTION pg_temp.w459f_load_updates(q text, fold text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE c0 bigint; c1 bigint;
BEGIN
    SELECT coalesce(sum(calls), 0) INTO c0 FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_label_counts_maintain_upd';
    PERFORM set_config('plexaridb.merge_set_on_create', fold, true);
    PERFORM count(*) FROM pdb_cypher(q);
    PERFORM set_config('plexaridb.merge_set_on_create', 'on', true);
    SELECT coalesce(sum(calls), 0) INTO c1 FROM pg_stat_xact_user_functions
     WHERE funcname = '_pdb_label_counts_maintain_upd';
    RETURN c1 - c0;
END $$;
BEGIN;
SET LOCAL track_functions = 'all';
SELECT pg_temp.w459f_load_updates('UNWIND [{k: 90, n: "a"}, {k: 91, n: "b"}, {k: 92, n: "c"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n', 'on') AS creates_on,
       pg_temp.w459f_load_updates('UNWIND [{k: 90, n: "a"}, {k: 91, n: "b"}, {k: 92, n: "c"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n', 'on') AS unchanged_on,
       pg_temp.w459f_load_updates('UNWIND [{k: 90, n: "a"}, {k: 91, n: "b"}, {k: 92, n: "c"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n', 'off') AS unchanged_off,
       pg_temp.w459f_load_updates('UNWIND [{k: 93, n: "a"}, {k: 94, n: "b"}, {k: 95, n: "c"}] AS r MERGE (p:W459F {k: r.k}) SET p.name = r.n', 'off') AS creates_off;
ROLLBACK;

SET client_min_messages = warning;
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w459f_u');
SELECT count(*) FROM pdb_cypher('DROP CONSTRAINT w459f_e');
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W459F OR n:W459E DETACH DELETE n');
RESET client_min_messages;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_trigger;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_update_trigger;

-- ============================================================
-- A MERGE over many rows creates its nodes in one statement, and a SET of
-- one property over many rows, a value per row, updates them in one
-- (plexaridb.merge_node_batch, plexaridb.set_row_batch).  With both off, a
-- load such as UNWIND $rows AS r MERGE (p:L {id: r.id}) SET p.name = r.name
-- writes a row at a time.  The answers must match that: each shape below runs
-- with both switches on and with both off, in a rolled-back transaction,
-- and the two answers are compared -- repeated keys (a later row binds the
-- node an earlier row created), a number written 1.0, rows whose keys
-- differ, two labels, a null value, a value read off the node itself, a
-- node the row cannot see, and the counters.
-- ============================================================
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W489M OR n:W489K DETACH DELETE n');
SELECT count(*) FROM pdb_cypher('CREATE (n:W489M {id: 2, name: "pre"}) RETURN 1 AS x');
CREATE FUNCTION pg_temp.w489_shapes() RETURNS TABLE (q int, r jsonb) LANGUAGE plpgsql AS $F$
DECLARE i int; qs text[] := ARRAY[
 'UNWIND [1, 2, 1, 3, 1.0, 3] AS k MERGE (n:W489M {id: k}) RETURN k, n.id AS id',
 'UNWIND [{id: 4}, {id: 4, x: 1}, {id: 4}, {name: "pre"}, {id: 5}] AS m MERGE (n:W489M {id: coalesce(m.id, -1)}) RETURN m, n.id AS id',
 'UNWIND [{id: 6, name: "a"}, {id: 6}, {id: 6, name: "a"}] AS m MERGE (n:W489M {id: m.id, name: coalesce(m.name, "b")}) RETURN m, n.name AS name',
 'UNWIND [7, 8, 7] AS k MERGE (n:W489M:W489K {id: k}) RETURN k, labels(n) AS l',
 'UNWIND [{id: 9, v: "x"}, {id: 9, v: "y"}, {id: 10, v: null}, {id: 2, v: "z"}] AS r MERGE (n:W489M {id: r.id}) SET n.v = r.v RETURN r.id AS id, n.v AS v, n.name AS name',
 'UNWIND [1, 1, 3] AS k MATCH (n:W489M {id: k}) SET n.c = coalesce(n.c, 0) + 1 RETURN k, n.c AS c',
 'UNWIND [1, 99, 3] AS k OPTIONAL MATCH (n:W489M {id: k}) SET n.w = k RETURN k, n.w AS w',
 'UNWIND [20, 21, 20, 22.0, 22] AS k MERGE (n:W489M {id: k})',
 'UNWIND [1, 3] AS k MATCH (n:W489M {id: k}) SET n.id = k + 100 RETURN k, n.id AS id',
 'UNWIND [101, 1, 103] AS k MERGE (n:W489M {id: k}) RETURN k, n.id AS id, n.c AS c',
 'MATCH (n:W489M) RETURN n.id AS id, n.v AS v, n.w AS w, n.c AS c, n.name AS name, labels(n) AS l ORDER BY id'];
BEGIN
  FOR i IN 1..array_length(qs, 1) LOOP
    RETURN QUERY SELECT i, x FROM pdb_cypher(qs[i]) x;
  END LOOP;
END $F$;
CREATE FUNCTION pg_temp.w489_fresh() RETURNS void LANGUAGE plpgsql AS $F$
BEGIN
  PERFORM pdb_cypher('MATCH (n) WHERE n:W489M OR n:W489K DETACH DELETE n');
  PERFORM pdb_cypher('CREATE (n:W489M {id: 2, name: "pre"}) RETURN 1 AS x');
END $F$;
SELECT pg_temp.w489_fresh();
CREATE TEMP TABLE w489_batched AS SELECT row_number() OVER () AS n, * FROM pg_temp.w489_shapes();
SELECT pg_temp.w489_fresh();
SET plexaridb.merge_node_batch = off;
SET plexaridb.set_row_batch = off;
CREATE TEMP TABLE w489_row AS SELECT row_number() OVER () AS n, * FROM pg_temp.w489_shapes();
RESET plexaridb.merge_node_batch;
RESET plexaridb.set_row_batch;
SELECT (SELECT count(*) FROM w489_batched) AS w489_rows,
       (SELECT count(*) FROM (SELECT * FROM w489_batched EXCEPT SELECT * FROM w489_row) d) +
       (SELECT count(*) FROM (SELECT * FROM w489_row EXCEPT SELECT * FROM w489_batched) d) AS w489_differ;
SELECT q, r FROM w489_batched ORDER BY n;
-- A savepoint's rollback takes back the nodes the batch wrote after it,
-- and a later MERGE of the same keys creates them again, once.
SELECT pg_temp.w489_fresh();
BEGIN;
SELECT count(*) AS w489_sp_first FROM pdb_cypher('UNWIND range(1, 50) AS k MERGE (n:W489M {id: k}) RETURN n.id AS id');
SAVEPOINT w489_sp;
SELECT count(*) AS w489_sp_second FROM pdb_cypher('UNWIND range(40, 90) AS k MERGE (n:W489M {id: k}) SET n.s = k RETURN n.id AS id');
ROLLBACK TO SAVEPOINT w489_sp;
SELECT * FROM pdb_cypher('MATCH (n:W489M) RETURN count(n) AS nodes, count(n.s) AS with_s, max(n.id) AS top');
SELECT r FROM pdb_cypher('UNWIND range(45, 60) AS k MERGE (n:W489M {id: k})') r;
COMMIT;
SELECT * FROM pdb_cypher('MATCH (n:W489M) RETURN count(n) AS nodes, count(DISTINCT n.id) AS keys, max(n.id) AS top');
SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE n:W489M OR n:W489K DETACH DELETE n');
DROP TABLE w489_batched, w489_row;

-- ============================================================
-- An equality on a label the last build holds no node of.  The base half of
-- the store's answer is empty, so the value maps over the nodes written
-- since the build -- this transaction's included -- answer it, where a
-- uniqueness constraint's keys or every node of the label did.  Each read
-- runs with plexaridb.pairs_unbuilt_label on, then off with
-- plexaridb.store_key_section: `same` says the rows agree, `store` that the
-- store checked candidates (pdb_value_probe_evals) and the constraint's keys'
-- table was not read (pdb_constraint_key_lookups).  It is false where no
-- candidate holds the value (a miss) and where the build holds the label.
-- W547B is in the build; one of its nodes gains W547K after it.  The
-- constraint keeps its keys in the table (plexaridb.constraint_keys_in_store
-- off when it is made), so the switch off reads them; a later section moves
-- them into the store.
-- ============================================================
SELECT count(*) AS w547_base FROM pdb_cypher('CREATE (:W547B {id: 500, v: 5000})');
SELECT public.test_store_build() IS NOT NULL AS w547_built;
SET plexaridb.constraint_keys_in_store = off;
SELECT pdb_cypher('CREATE CONSTRAINT w547k_id FOR (n:W547K) REQUIRE n.id IS UNIQUE') ->> 'status' AS w547_constraint;
SELECT count(*) AS w547_created FROM pdb_cypher('UNWIND range(1, 40) AS i CREATE (:W547K {id: i, v: i * 10})');
SELECT count(*) AS w547_created FROM pdb_cypher('CREATE (:W547K {id: 60.0, v: 600}), (:W547K {id: ''61'', v: 610}), (:W547S {name: ''ann''}), (:W547S {name: ''bo''})');
SELECT count(*) AS w547_labelled FROM pdb_cypher('MATCH (b:W547B) SET b:W547K');
CREATE FUNCTION pg_temp.w547(q text) RETURNS TABLE (same boolean, store boolean, nrows bigint)
LANGUAGE plpgsql AS $f$
DECLARE
    e0 bigint; e1 bigint; k0 bigint; k1 bigint;
    r_on jsonb; r_off jsonb;
BEGIN
    e0 := plexaridb.pdb_value_probe_evals();
    k0 := plexaridb.pdb_constraint_key_lookups();
    SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO r_on FROM plexaridb.pdb_cypher(q) AS p(r);
    e1 := plexaridb.pdb_value_probe_evals();
    k1 := plexaridb.pdb_constraint_key_lookups();
    PERFORM set_config('plexaridb.pairs_unbuilt_label', 'off', true);
    PERFORM set_config('plexaridb.store_key_section', 'off', true);
    SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO r_off FROM plexaridb.pdb_cypher(q) AS p(r);
    PERFORM set_config('plexaridb.pairs_unbuilt_label', 'on', true);
    PERFORM set_config('plexaridb.store_key_section', 'on', true);
    RETURN QUERY SELECT r_on = r_off, e1 > e0 AND k1 = k0, jsonb_array_length(r_on)::bigint;
END $f$;
SELECT v.cell, w.* FROM (VALUES
    ('b01 map',              'MATCH (p:W547K {v: 70}) RETURN p.id AS id'),
    ('b02 where',            'MATCH (p:W547K) WHERE p.v = 70 RETURN p.id AS id'),
    ('b03 key, where',       'MATCH (p:W547K) WHERE p.id = 7 RETURN p.v AS v'),
    ('b04 float stored',     'MATCH (p:W547K) WHERE p.id = 60 RETURN p.v AS v'),
    ('b05 string stored',    'MATCH (p:W547K) WHERE p.id = 61 RETURN p.v AS v'),
    ('b06 string asked',     'MATCH (p:W547K) WHERE p.id = ''61'' RETURN p.v AS v'),
    ('b07 miss',             'MATCH (p:W547K) WHERE p.id = 999 RETURN p.v AS v'),
    ('b08 string key',       'MATCH (s:W547S {name: ''bo''}) RETURN s.name AS n'),
    ('b09 label gained',     'MATCH (p:W547K) WHERE p.id = 500 RETURN p.v AS v'),
    ('b10 label in build',   'MATCH (p:W547B {v: 5000}) RETURN p.id AS id'),
    ('b11 merge found',      'MERGE (p:W547K {id: 3}) RETURN p.v AS v'),
    ('b12 unwind',           'UNWIND [1, 2, 3, 999] AS x MATCH (p:W547K {id: x}) RETURN p.v AS v')
) AS v(cell, q), LATERAL pg_temp.w547(v.q) AS w ORDER BY v.cell;
-- A MERGE load whose rows create a key then match it, in one statement, and
-- a second load over the same keys and one more: the same rows and nodes with
-- the switch on and off (off with plexaridb.store_key_section), each rolled
-- back; on, no key of the constraint read.
BEGIN;
SET LOCAL plexaridb.pairs_unbuilt_label = on;
SELECT pdb_constraint_key_lookups() AS w547_k0 \gset
SELECT 'on' AS sw, r FROM pdb_cypher('UNWIND [5, 5, 900, 900, 901] AS x MERGE (p:W547K {id: x}) SET p.w = x RETURN p.id AS id, p.v AS v, p.w AS w') r ORDER BY r::text;
SELECT 'on' AS sw, r FROM pdb_cypher('UNWIND [5, 900, 901, 902] AS x MERGE (p:W547K {id: x}) RETURN p.id AS id, p.w AS w') r ORDER BY r::text;
SELECT 'on' AS sw, count(*) AS nodes, count(DISTINCT properties->>'id') AS keys
  FROM pdb_nodes WHERE 'W547K' = ANY (node_labels);
SELECT 'on' AS sw, pdb_constraint_key_lookups() - :w547_k0 AS key_reads;
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.pairs_unbuilt_label = off;
SET LOCAL plexaridb.store_key_section = off;
SELECT pdb_constraint_key_lookups() AS w547_k0 \gset
SELECT 'off' AS sw, r FROM pdb_cypher('UNWIND [5, 5, 900, 900, 901] AS x MERGE (p:W547K {id: x}) SET p.w = x RETURN p.id AS id, p.v AS v, p.w AS w') r ORDER BY r::text;
SELECT 'off' AS sw, r FROM pdb_cypher('UNWIND [5, 900, 901, 902] AS x MERGE (p:W547K {id: x}) RETURN p.id AS id, p.w AS w') r ORDER BY r::text;
SELECT 'off' AS sw, count(*) AS nodes, count(DISTINCT properties->>'id') AS keys
  FROM pdb_nodes WHERE 'W547K' = ANY (node_labels);
SELECT 'off' AS sw, pdb_constraint_key_lookups() - :w547_k0 AS key_reads;
ROLLBACK;
-- ============================================================
-- A uniqueness constraint's key read from the store's node-keys section.  The
-- build now holds W547K, and the pairs cannot answer for it: a node of
-- another type carries the label, and the id column holds a float and a
-- string.  So the key lookup reads the section (the digests of the base
-- nodes' keys), less the nodes written since, plus those that hold the value
-- now.  Each read runs with plexaridb.store_key_section on and off: `same`
-- says the rows agree; `reads_on` and `reads_off` are the reads of the keys'
-- table (pdb_constraint_key_lookups), none with the switch on.
-- ============================================================
SELECT public.test_store_build() IS NOT NULL AS w547_rebuilt;
CREATE FUNCTION pg_temp.w547c(q text) RETURNS TABLE (same boolean, reads_on bigint, reads_off bigint, nrows bigint)
LANGUAGE plpgsql AS $f$
DECLARE
    k0 bigint; k1 bigint; k2 bigint;
    r_on jsonb; r_off jsonb;
BEGIN
    k0 := plexaridb.pdb_constraint_key_lookups();
    SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO r_on FROM plexaridb.pdb_cypher(q) AS p(r);
    k1 := plexaridb.pdb_constraint_key_lookups();
    PERFORM set_config('plexaridb.store_key_section', 'off', true);
    SELECT coalesce(jsonb_agg(r ORDER BY r::text), '[]') INTO r_off FROM plexaridb.pdb_cypher(q) AS p(r);
    k2 := plexaridb.pdb_constraint_key_lookups();
    PERFORM set_config('plexaridb.store_key_section', 'on', true);
    RETURN QUERY SELECT r_on = r_off, k1 - k0, k2 - k1, jsonb_array_length(r_on)::bigint;
END $f$;
SELECT v.cell, w.* FROM (VALUES
    ('c01 key',              'MATCH (p:W547K {id: 7}) RETURN p.v AS v'),
    ('c02 float stored',     'MATCH (p:W547K {id: 60}) RETURN p.v AS v'),
    ('c03 string stored',    'MATCH (p:W547K {id: ''61''}) RETURN p.v AS v'),
    ('c04 miss',             'MATCH (p:W547K {id: 999}) RETURN p.v AS v'),
    ('c05 another type',     'MATCH (p:W547K {id: 500}) RETURN p.v AS v'),
    ('c06 merge found',      'MERGE (p:W547K {id: 3}) RETURN p.v AS v'),
    ('c07 unwind',           'UNWIND [1, 2, 500, 999] AS x MATCH (p:W547K {id: x}) RETURN p.v AS v')
) AS v(cell, q), LATERAL pg_temp.w547c(v.q) AS w ORDER BY v.cell;
-- Nodes written after the build, in one transaction, with the switch on and
-- then off: a key moved, a node deleted, the label removed, a new node, a
-- MERGE of a moved key and of a new one.  The two blocks give the same rows;
-- on, the keys' table is not read.
BEGIN;
SET LOCAL plexaridb.store_key_section = on;
SELECT pdb_constraint_key_lookups() AS w547_k0 \gset
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 7}) SET p.id = 7007');
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 8}) DETACH DELETE p');
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 9}) REMOVE p:W547K');
SELECT count(*) AS w547_written FROM pdb_cypher('CREATE (:W547K {id: 950, v: 9500})');
SELECT 'on' AS sw, r FROM pdb_cypher('UNWIND [7, 7007, 8, 9, 950, 10] AS x MATCH (p:W547K {id: x}) RETURN x, p.v AS v') r ORDER BY r::text;
SELECT 'on' AS sw, r FROM pdb_cypher('UNWIND [7, 9, 11] AS x MERGE (p:W547K {id: x}) RETURN x, p.v AS v') r ORDER BY r::text;
SELECT 'on' AS sw, count(*) AS nodes FROM pdb_nodes WHERE 'W547K' = ANY (node_labels);
SELECT 'on' AS sw, pdb_constraint_key_lookups() - :w547_k0 AS key_reads;
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.store_key_section = off;
SELECT pdb_constraint_key_lookups() AS w547_k0 \gset
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 7}) SET p.id = 7007');
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 8}) DETACH DELETE p');
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 9}) REMOVE p:W547K');
SELECT count(*) AS w547_written FROM pdb_cypher('CREATE (:W547K {id: 950, v: 9500})');
SELECT 'off' AS sw, r FROM pdb_cypher('UNWIND [7, 7007, 8, 9, 950, 10] AS x MATCH (p:W547K {id: x}) RETURN x, p.v AS v') r ORDER BY r::text;
SELECT 'off' AS sw, r FROM pdb_cypher('UNWIND [7, 9, 11] AS x MERGE (p:W547K {id: x}) RETURN x, p.v AS v') r ORDER BY r::text;
SELECT 'off' AS sw, count(*) AS nodes FROM pdb_nodes WHERE 'W547K' = ANY (node_labels);
SELECT 'off' AS sw, pdb_constraint_key_lookups() - :w547_k0 > 0 AS key_reads;
ROLLBACK;
-- ============================================================
-- The same constraint with its keys in the store
-- (pdb_graph_constraint_keys_home): the table's rows go, and a write claims
-- each key it gives a node.  The cells read the same rows with the section on
-- and off, neither reading the table (off, the label's scan answers); the
-- writes of the block above give the same rows; a key held is refused, in
-- one statement or across two, by a SET or a label added, and a key given up
-- is free.  Moved back, the table is rebuilt from the nodes.
-- ============================================================
SELECT pdb_graph_constraint_keys_home('w547k_id', true) AS w547_moved_keys;
SELECT keys_in_store, keys_complete,
       (SELECT count(*) FROM pdb_node_unique_keys WHERE constraint_name = 'w547k_id') AS table_keys
  FROM pdb_declared_constraints WHERE constraint_name = 'w547k_id';
SELECT v.cell, w.* FROM (VALUES
    ('e01 key',              'MATCH (p:W547K {id: 7}) RETURN p.v AS v'),
    ('e02 float stored',     'MATCH (p:W547K {id: 60}) RETURN p.v AS v'),
    ('e03 string stored',    'MATCH (p:W547K {id: ''61''}) RETURN p.v AS v'),
    ('e04 miss',             'MATCH (p:W547K {id: 999}) RETURN p.v AS v'),
    ('e05 another type',     'MATCH (p:W547K {id: 500}) RETURN p.v AS v'),
    ('e06 merge found',      'MERGE (p:W547K {id: 3}) RETURN p.v AS v'),
    ('e07 unwind',           'UNWIND [1, 2, 500, 999] AS x MATCH (p:W547K {id: x}) RETURN p.v AS v')
) AS v(cell, q), LATERAL pg_temp.w547c(v.q) AS w ORDER BY v.cell;
BEGIN;
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 7}) SET p.id = 7007');
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 8}) DETACH DELETE p');
SELECT count(*) AS w547_written FROM pdb_cypher('MATCH (p:W547K {id: 9}) REMOVE p:W547K');
SELECT count(*) AS w547_written FROM pdb_cypher('CREATE (:W547K {id: 950, v: 9500})');
SELECT 'store' AS sw, r FROM pdb_cypher('UNWIND [7, 7007, 8, 9, 950, 10] AS x MATCH (p:W547K {id: x}) RETURN x, p.v AS v') r ORDER BY r::text;
SELECT 'store' AS sw, r FROM pdb_cypher('UNWIND [7, 9, 11] AS x MERGE (p:W547K {id: x}) RETURN x, p.v AS v') r ORDER BY r::text;
SELECT 'store' AS sw, count(*) AS nodes FROM pdb_nodes WHERE 'W547K' = ANY (node_labels);
-- Terse: a refusal's context names the statement, and some name a node id.
\set VERBOSITY terse
SAVEPOINT w547_dup;
SELECT count(*) FROM pdb_cypher('CREATE (:W547K {id: 950})');
ROLLBACK TO w547_dup;
SELECT count(*) FROM pdb_cypher('UNWIND [4000, 4000.0] AS x CREATE (:W547K {id: x})');
ROLLBACK TO w547_dup;
SELECT count(*) FROM pdb_cypher('MATCH (p:W547K {id: 12}) SET p.id = ''61''');
ROLLBACK TO w547_dup;
SELECT count(*) FROM pdb_cypher('CREATE (:W547T {id: 13})');
SELECT count(*) FROM pdb_cypher('MATCH (p:W547T {id: 13}) SET p:W547K');
ROLLBACK TO w547_dup;
SELECT count(*) AS w547_freed FROM pdb_cypher('MATCH (p:W547K {id: 13}) DETACH DELETE p');
SELECT count(*) AS w547_taken FROM pdb_cypher('MATCH (p:W547K {id: 14}) SET p.id = 13');
SELECT count(*) AS w547_unkeyed FROM pdb_cypher('CREATE (:W547K {v: 1}), (:W547K {v: 2})');
-- The writers no statement trigger sees: the store's property primitive and
-- a replica session's row, each refused the key held and given a free one.
SAVEPOINT w547_dup;
SELECT pdb_node_props_write(n.node_id, '{"id": 950}') FROM pdb_nodes n
 WHERE 'W547K' = ANY (n.node_labels) AND n.properties ->> 'id' = '15';
ROLLBACK TO w547_dup;
SELECT pdb_node_props_write(n.node_id, '{"id": 4015}') IS NOT NULL AS w547_props_written FROM pdb_nodes n
 WHERE 'W547K' = ANY (n.node_labels) AND n.properties ->> 'id' = '15';
SAVEPOINT w547_dup;
SET LOCAL session_replication_role = replica;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (pdb_next_node_id(), 'W547K', '{"id": 4015}', ARRAY['W547K']);
ROLLBACK TO w547_dup;
SET LOCAL session_replication_role = replica;
INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
VALUES (pdb_next_node_id(), 'W547K', '{"id": 4016}', ARRAY['W547K']);
SET LOCAL session_replication_role = origin;
SELECT r FROM pdb_cypher('UNWIND [15, 4015, 4016] AS x MATCH (p:W547K {id: x}) RETURN x') r ORDER BY r::text;
ROLLBACK;
\set VERBOSITY default
SELECT pdb_graph_constraint_keys_home('w547k_id', false) AS w547_moved_keys;
SELECT keys_in_store, keys_complete,
       (SELECT count(*) FROM pdb_node_unique_keys WHERE constraint_name = 'w547k_id') AS table_keys
  FROM pdb_declared_constraints WHERE constraint_name = 'w547k_id';
-- A constraint re-created under the same name on another property finds no
-- section of its old definition: the lookup reads the keys' table, and
-- answers the same.  Its keys cannot move into the store until a build
-- holds them.
SELECT pdb_cypher('DROP CONSTRAINT w547k_id') ->> 'status' AS w547_dropped;
SELECT pdb_cypher('CREATE CONSTRAINT w547k_id FOR (n:W547K) REQUIRE n.v IS UNIQUE') ->> 'status' AS w547_constraint;
SELECT v.cell, w.* FROM (VALUES
    ('d01 redefined',        'MATCH (p:W547K {v: 70}) RETURN p.id AS id')
) AS v(cell, q), LATERAL pg_temp.w547c(v.q) AS w ORDER BY v.cell;
SELECT pdb_graph_constraint_keys_home('w547k_id', true);
RESET plexaridb.constraint_keys_in_store;
SELECT count(*) AS w547_removed FROM pdb_cypher('MATCH (n) WHERE n:W547K OR n:W547S OR n:W547B DETACH DELETE n');
SELECT pdb_cypher('DROP CONSTRAINT w547k_id') ->> 'status' AS w547_dropped;

-- ============================================================
-- A base node read several times a row: the last one assembled is kept
-- (plexaridb.base_node_memo), stamped with the mapped base.  A SET over
-- built nodes answers the same with the memo on and off.  The isolation spec
-- base_node_memo checks the stamp against another session's build.
-- ============================================================
SELECT count(*) AS w548_nodes FROM pdb_cypher(
    'UNWIND range(1, 40) AS i CREATE (:W548M {id: 548000 + i, name: ''a'' + toString(i), n: i})');
SELECT public.test_store_build() IS NOT NULL AS w548_built;
BEGIN;
SET LOCAL plexaridb.base_node_memo = on;
SELECT jsonb_agg(r ORDER BY r::text) AS w548_on FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MERGE (p:W548M {id: 548000 + i}) SET p.name = ''b'' + toString(i) RETURN p.id AS id, p.name AS name, p.n AS n') r \gset
ROLLBACK;
BEGIN;
SET LOCAL plexaridb.base_node_memo = off;
SELECT jsonb_agg(r ORDER BY r::text) AS w548_off FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MERGE (p:W548M {id: 548000 + i}) SET p.name = ''b'' + toString(i) RETURN p.id AS id, p.name AS name, p.n AS n') r \gset
ROLLBACK;
SELECT jsonb_array_length(:'w548_on'::jsonb) AS w548_rows,
       :'w548_on'::jsonb = :'w548_off'::jsonb AS w548_same_answers,
       :'w548_on'::jsonb -> 0 AS w548_first;

-- A SET over many rows of nodes in the store's base, written as store
-- versions (plexaridb.set_row_version) and not by the UPDATE: the same
-- answers, and every reader of the transaction -- SQL, Cypher, the property
-- reader -- reads what was written; a null value removes the key; a second
-- SET writes over the first's versions.  set_row_versions counts the nodes.
-- This database captures changes (the change-capture trigger on the node
-- table), which a version would skip: with it, the UPDATE runs.
BEGIN;
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint AS w548v_c0 \gset
SELECT count(*) AS w548v_captured FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''v'' + toString(i)');
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - :w548v_c0 AS w548v_captured_versions;
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.set_row_version = on;
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint AS w548v_c0 \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w548v_on_ans FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = CASE WHEN i % 5 = 0 THEN null ELSE ''v'' + toString(i) END RETURN p.id AS id, p.name AS name, p.n AS n') r \gset
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - :w548v_c0 AS w548v_on_versions \gset
SELECT jsonb_agg(properties ORDER BY node_id) AS w548v_on_sql FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w548v_on_cy FROM pdb_cypher('MATCH (p:W548M) RETURN p.id AS id, p.name AS name, p.n AS n') r \gset
SELECT jsonb_agg(pdb_node_props_read(node_id) ORDER BY node_id) AS w548v_on_prim FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
SELECT count(*) AS w548v_again FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''w'' + toString(i)') \gset
SELECT jsonb_agg(properties ORDER BY node_id) AS w548v_on_sql2 FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.set_row_version = off;
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint AS w548v_c0 \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w548v_off_ans FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = CASE WHEN i % 5 = 0 THEN null ELSE ''v'' + toString(i) END RETURN p.id AS id, p.name AS name, p.n AS n') r \gset
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - :w548v_c0 AS w548v_off_versions \gset
SELECT jsonb_agg(properties ORDER BY node_id) AS w548v_off_sql FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w548v_off_cy FROM pdb_cypher('MATCH (p:W548M) RETURN p.id AS id, p.name AS name, p.n AS n') r \gset
SELECT jsonb_agg(pdb_node_props_read(node_id) ORDER BY node_id) AS w548v_off_prim FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
SELECT count(*) AS w548v_again FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''w'' + toString(i)') \gset
SELECT jsonb_agg(properties ORDER BY node_id) AS w548v_off_sql2 FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
ROLLBACK;
SELECT :w548v_on_versions AS w548v_on_versions, :w548v_off_versions AS w548v_off_versions,
       :'w548v_on_ans'::jsonb = :'w548v_off_ans'::jsonb AS w548v_same_answers,
       :'w548v_on_sql'::jsonb = :'w548v_off_sql'::jsonb AS w548v_same_sql,
       :'w548v_on_cy'::jsonb = :'w548v_off_cy'::jsonb AS w548v_same_cypher,
       :'w548v_on_prim'::jsonb = :'w548v_off_prim'::jsonb AS w548v_same_reader,
       :'w548v_on_sql2'::jsonb = :'w548v_off_sql2'::jsonb AS w548v_same_second,
       :'w548v_on_sql'::jsonb -> 4 AS w548v_fifth_no_name,
       :'w548v_on_sql'::jsonb -> 0 AS w548v_first;

-- A node named by several rows, written as versions: each earlier row passes
-- on the node with k at that row's value, as its own UPDATE would leave it
-- (the rows answer the same with the versions on and off).
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.set_row_version = on;
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint AS w548v_c0 \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w548v_rep_on FROM pdb_cypher(
    'UNWIND [1, 2, 1, 1] AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''r'' + toString(i) RETURN p.id AS id, p.name AS name') r \gset
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - :w548v_c0 AS w548v_rep_versions;
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.set_row_version = off;
SELECT jsonb_agg(r ORDER BY r::text) AS w548v_rep_off FROM pdb_cypher(
    'UNWIND [1, 2, 1, 1] AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''r'' + toString(i) RETURN p.id AS id, p.name AS name') r \gset
ROLLBACK;
SELECT :'w548v_rep_on'::jsonb = :'w548v_rep_off'::jsonb AS w548v_rep_same, :'w548v_rep_on'::jsonb AS w548v_rep_rows;

-- Committed: the versions are what every reader reads, and still after a build.
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.set_row_version = on;
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint AS w548v_c0 \gset
SELECT count(*) AS w548v_committed FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''c'' + toString(i)');
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - :w548v_c0 AS w548v_committed_versions;
ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_update_trigger;
COMMIT;
SELECT jsonb_agg(properties ->> 'name' ORDER BY node_id) AS w548v_c FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
SELECT public.test_store_build() IS NOT NULL AS w548v_rebuilt;
SELECT jsonb_agg(properties ->> 'name' ORDER BY node_id) AS w548v_c_built FROM pdb_nodes WHERE 'W548M' = ANY(node_labels) \gset
SELECT :'w548v_c'::jsonb ->> 0 AS w548v_c_first, :'w548v_c'::jsonb = :'w548v_c_built'::jsonb AS w548v_same_after_build,
       (SELECT count(*) FROM pdb_cypher('MATCH (p:W548M) WHERE p.name STARTS WITH ''c'' RETURN p')) AS w548v_cypher_reads;

-- Where a trigger or a registry the UPDATE would answer to names the write,
-- the UPDATE runs (no versions) and answers: a uniqueness constraint on the
-- key refuses two nodes one value; a typed column registered for the key
-- and label; an immutable property, the extension's optional trigger, is
-- refused by it.
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT count(*) FROM pdb_cypher('CREATE CONSTRAINT w548v_name FOR (n:W548M) REQUIRE n.name IS UNIQUE');
SELECT count(*) FROM pdb_cypher(
    'UNWIND range(1, 2) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = CASE WHEN i > 0 THEN ''same'' END');
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint AS w548v_c0 \gset
SELECT pdb_store_register_node_column('W548M', 'n') IS NULL AS w548v_column;
SELECT count(*) AS w548v_column_set FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.n = i * 2');
SELECT (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - :w548v_c0 AS w548v_column_versions,
       (SELECT sum((properties ->> 'n')::int) FROM pdb_nodes WHERE 'W548M' = ANY(node_labels)) AS w548v_column_sum;
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT pdb_add_immutable_constraint('node', 'W548M', 'name') IS NOT NULL AS w548v_immutable;
SELECT pdb_enable_immutable_checks() IS NOT NULL AS w548v_immutable_on;
SELECT count(*) FROM pdb_cypher(
    'UNWIND range(1, 40) AS i MATCH (p:W548M {id: 548000 + i}) SET p.name = ''x'' + toString(i)');
ROLLBACK;
SELECT count(*) AS w548_removed FROM pdb_cypher('MATCH (n:W548M) DETACH DELETE n');
-- ============================================================
-- UNWIND $rows MERGE (n:L {k: r.k}) SET n.p = r.p, every key naming one
-- node or none under a uniqueness constraint on L.k, run as passes over the
-- batch (plexaridb.merge_batch_operator): the keys looked up together, the
-- nodes held written as store versions, one node created for each key no
-- node holds.  The answer is that of running a row at a time: a repeated key's last row
-- is the value, a null removes the key, every row counts.  Any other batch
-- runs a row at a time, the operator's count (merge_batch_operator)
-- unmoved.
-- ============================================================
SELECT pdb_cypher('CREATE CONSTRAINT w550_k FOR (n:W550M) REQUIRE n.k IS UNIQUE') ->> 'status' AS w550_created;
SELECT count(*) AS w550_made FROM pdb_cypher(
    'UNWIND range(1, 30) AS i CREATE (:W550M {k: i, name: ''n'' + toString(i)})');
SELECT public.test_store_build() IS NOT NULL AS w550_built;
CREATE FUNCTION pg_temp.w550_runs() RETURNS bigint LANGUAGE sql AS
$$ SELECT (pdb_expand_cache_stats() ->> 'merge_batch_operator')::bigint $$;
CREATE FUNCTION pg_temp.w550_props() RETURNS jsonb LANGUAGE sql AS
$$ SELECT jsonb_agg(properties ORDER BY (properties ->> 'k')::int) FROM pdb_nodes
   WHERE 'W550M' = ANY(node_labels) $$;
\set w550_q 'UNWIND $rows AS r MERGE (n:W550M {k: r.k}) SET n.name = r.v'
\set w550_rows '{"rows": [{"k": 1, "v": "a"}, {"k": 2, "v": null}, {"k": 1, "v": "b"}, {"k": 3, "v": 7}, {"k": 4, "v": [1, 2]}]}'

-- Every key names a node: the operator, then the same batch a row at a time.
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT pg_temp.w550_runs() AS w550_r0 \gset
SELECT r AS w550_on_stats FROM pdb_cypher(:'w550_q', :'w550_rows') r \gset
SELECT pg_temp.w550_runs() - :w550_r0 AS w550_on_runs;
SELECT pg_temp.w550_props() AS w550_on_props \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w550_on_cy FROM pdb_cypher(
    'MATCH (n:W550M) WHERE n.k <= 4 RETURN n.k AS k, n.name AS name') r \gset
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.merge_batch_operator = off;
SELECT pg_temp.w550_runs() AS w550_r0 \gset
SELECT r AS w550_off_stats FROM pdb_cypher(:'w550_q', :'w550_rows') r \gset
SELECT pg_temp.w550_runs() - :w550_r0 AS w550_off_runs;
SELECT pg_temp.w550_props() AS w550_off_props \gset
SELECT jsonb_agg(r ORDER BY r::text) AS w550_off_cy FROM pdb_cypher(
    'MATCH (n:W550M) WHERE n.k <= 4 RETURN n.k AS k, n.name AS name') r \gset
ROLLBACK;
SELECT :'w550_on_stats'::jsonb = :'w550_off_stats'::jsonb AS w550_same_stats,
       :'w550_on_props'::jsonb = :'w550_off_props'::jsonb AS w550_same_nodes,
       :'w550_on_cy'::jsonb = :'w550_off_cy'::jsonb AS w550_same_reads,
       :'w550_on_stats'::jsonb ->> 'properties_set' AS w550_props_set,
       :'w550_on_cy'::jsonb AS w550_written;

-- Keys no node holds, created by the operator (`runs` is 1), with the answer and
-- the nodes of the switch off: every key new, a mix, a new key on several
-- rows (its last row's value), values of each kind the create folds, and
-- (below) the string "1", which no node holds beside the integer 1.
-- Then the batches the operator does not take, each answered a row at a time as with the
-- switch off: a new key whose row has a value the create does not fold (a
-- null, a list), an ON CREATE, a RETURN after the SET, a SET of the MERGE's
-- own key, a key that is not a string or an exact integer (1.0), and change
-- capture on the table (a trigger the versions would skip).
CREATE FUNCTION pg_temp.w550_both(q text, rows jsonb, capture bool DEFAULT false)
RETURNS TABLE (runs bigint, same_answer bool, same_nodes bool, answer jsonb)
LANGUAGE plpgsql AS $$
DECLARE a_on jsonb; a_off jsonb; p_on jsonb; p_off jsonb; r0 bigint; r1 bigint;
BEGIN
    BEGIN
        IF NOT capture THEN
            EXECUTE 'ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger';
        END IF;
        r0 := pg_temp.w550_runs();
        SELECT jsonb_agg(x ORDER BY x::text) INTO a_on FROM pdb_cypher(q, rows) x;
        r1 := pg_temp.w550_runs();
        p_on := pg_temp.w550_props();
        RAISE EXCEPTION 'w550 rollback';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    BEGIN
        IF NOT capture THEN
            EXECUTE 'ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger';
        END IF;
        PERFORM set_config('plexaridb.merge_batch_operator', 'off', true);
        SELECT jsonb_agg(x ORDER BY x::text) INTO a_off FROM pdb_cypher(q, rows) x;
        p_off := pg_temp.w550_props();
        PERFORM set_config('plexaridb.merge_batch_operator', 'on', true);
        RAISE EXCEPTION 'w550 rollback';
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
    RETURN QUERY SELECT r1 - r0, a_on = a_off, p_on = p_off, a_on;
END $$;
SELECT 'creates' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 1, "v": "a"}, {"k": 99, "v": "new"}]}');
SELECT 'all new' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 101, "v": "a"}, {"k": 102, "v": 2}, {"k": 103, "v": true}]}');
SELECT 'new twice' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 99, "v": "a"}, {"k": 1, "v": null}, {"k": 99, "v": 2.5}, {"k": 1, "v": "c"}]}');
SELECT 'new null' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 99, "v": null}, {"k": 1, "v": "a"}]}');
SELECT 'new list' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 99, "v": [1, 2]}, {"k": 1, "v": "a"}]}');
SELECT 'new, null after' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 99, "v": "a"}, {"k": 99, "v": null}]}');
SELECT 'on create' AS w550_case, * FROM pg_temp.w550_both(
    'UNWIND $rows AS r MERGE (n:W550M {k: r.k}) ON CREATE SET n.c = true SET n.name = r.v',
    '{"rows": [{"k": 99, "v": "a"}, {"k": 98, "v": "b"}]}');
SELECT 'returns' AS w550_case, * FROM pg_temp.w550_both(
    'UNWIND $rows AS r MERGE (n:W550M {k: r.k}) SET n.name = r.v RETURN count(*) AS c',
    '{"rows": [{"k": 1, "v": "a"}, {"k": 2, "v": "b"}]}');
SELECT 'own key' AS w550_case, * FROM pg_temp.w550_both(
    'UNWIND $rows AS r MERGE (n:W550M {k: r.k}) SET n.k = r.v',
    '{"rows": [{"k": 1, "v": 101}, {"k": 2, "v": 102}]}');
SELECT 'float key' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 1.0, "v": "a"}, {"k": 2, "v": "b"}]}');
SELECT 'string key' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": "1", "v": "a"}, {"k": 2, "v": "b"}]}');
SELECT 'capture' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 1, "v": "a"}, {"k": 2, "v": "b"}]}', true);
SELECT 'one row' AS w550_case, * FROM pg_temp.w550_both(:'w550_q',
    '{"rows": [{"k": 1, "v": "a"}]}');

-- A value the SET refuses: the same error either way, nothing written.
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT pdb_cypher(:'w550_q', '{"rows": [{"k": 1, "v": "a"}, {"k": 2, "v": [[1], 2]}]}');
ROLLBACK;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SET LOCAL plexaridb.merge_batch_operator = off;
SELECT pdb_cypher(:'w550_q', '{"rows": [{"k": 1, "v": "a"}, {"k": 2, "v": [[1], 2]}]}');
ROLLBACK;

-- The gates are asked at each run: the same statement in one session, under
-- a switched identity (a restricted session) and then as its owner.
SET client_min_messages TO warning;
DROP ROLE IF EXISTS w550_login;
RESET client_min_messages;
CREATE ROLE w550_login;
SELECT pdb_grant_tenant_access('w550_login') IS NOT NULL AS w550_granted;
BEGIN;
ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger;
SELECT pg_temp.w550_runs() AS w550_r0 \gset
SET LOCAL ROLE w550_login;
SELECT count(*) AS w550_as_role FROM pdb_cypher(:'w550_q', '{"rows": [{"k": 5, "v": "x"}, {"k": 6, "v": "y"}]}');
RESET ROLE;
SELECT pg_temp.w550_runs() - :w550_r0 AS w550_runs_as_role;
-- (other nodes: the role's run wrote 5 and 6 through the table, so this
-- transaction holds them as records, and the versions leave such nodes to
-- the UPDATE)
SELECT count(*) AS w550_as_owner FROM pdb_cypher(:'w550_q', '{"rows": [{"k": 7, "v": "x"}, {"k": 8, "v": "y"}]}');
SELECT pg_temp.w550_runs() - :w550_r0 AS w550_runs_as_owner;
ROLLBACK;
DROP OWNED BY w550_login;
DROP ROLE w550_login;
SELECT count(*) AS w550_removed FROM pdb_cypher('MATCH (n:W550M) DETACH DELETE n');
SELECT pdb_cypher('DROP CONSTRAINT w550_k') ->> 'status' AS w550_dropped;


-- ============================================================
-- Ids past 2^53: an id is read exactly, never through a double (a double
-- holds 2^53 + 1 as 2^53, so the node next to the one matched was written).
-- ============================================================
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (9007199254740992, 'W549Big', ARRAY['W549Big'], '{"k": 2}'),
    (9007199254740993, 'W549Big', ARRAY['W549Big'], '{"k": 1}'),
    (9007199254740994, 'W549Big', ARRAY['W549Big'], '{"k": 3}');
SELECT * FROM pdb_cypher('MATCH (a:W549Big {k: 1}), (b:W549Big {k: 2}) CREATE (a)-[:W549R]->(b)');
SELECT * FROM pdb_cypher('MATCH (a:W549Big {k: 3}), (b:W549Big {k: 1}) CREATE (a)-[:W549R]->(b)');
SELECT * FROM pdb_cypher('MATCH (n:W549Big {k: 1}) SET n.x = 7 RETURN id(n) AS i');
SELECT * FROM pdb_cypher('MATCH (n:W549Big {k: 1}) RETURN toString(id(n)) AS s, n.x AS x');
SELECT * FROM pdb_cypher('MATCH (n:W549Big) RETURN n.k AS k, n.x AS x ORDER BY k');
SELECT * FROM pdb_cypher('UNWIND [1, 2, 3] AS k MATCH (n:W549Big {k: k}) SET n.y = k RETURN k, id(n) AS i ORDER BY k');
SELECT * FROM pdb_cypher('MATCH (n:W549Big {k: 2}) REMOVE n.y RETURN id(n) AS i');
SELECT * FROM pdb_cypher('MATCH (n:W549Big) RETURN n.k AS k, n.y AS y ORDER BY k');
SELECT * FROM pdb_cypher('MERGE (n:W549Big {k: 1}) ON MATCH SET n.m = true RETURN id(n) AS i');
SELECT * FROM pdb_cypher('MATCH (n:W549Big) WHERE n.m RETURN n.k AS k');
SELECT * FROM pdb_cypher('MATCH (a:W549Big)-[:W549R]->(b) RETURN a.k AS from, b.k AS to ORDER BY from');
SELECT * FROM pdb_cypher('MATCH (a:W549Big {k: 1}) MATCH (a)-[:W549R]-(b) RETURN b.k AS k ORDER BY k');
SELECT * FROM pdb_cypher('RETURN range(9007199254740993, 9007199254740995) AS r');
SELECT * FROM pdb_cypher('RETURN toInteger(9007199254740993) AS i, toInteger(2.7) AS t');
SELECT * FROM pdb_cypher('MATCH (n:W549Big {k: 3}) DETACH DELETE n RETURN count(*) AS c');
SELECT node_id, properties->>'k' AS k FROM pdb_nodes WHERE node_type = 'W549Big' ORDER BY node_id;
SELECT count(*) AS w549_removed FROM pdb_cypher('MATCH (n:W549Big) DETACH DELETE n');

-- ============================================================
-- Cleanup
-- ============================================================
SELECT * FROM pdb_cypher('MATCH (n:MergeRemTest) DETACH DELETE n RETURN count(n)');
SELECT * FROM pdb_cypher('MATCH (n:MREdgeTest) DETACH DELETE n RETURN count(n)');

-- No statement of this file takes a row out of the default graph: its
-- deletes delete.  A departure recorded here would turn the store's
-- single-graph tiers off for the rest of the database's life.
SELECT count(*) AS departure_marker FROM pdb_default_graph_partial;
SELECT default_graph_partial FROM pdb_graph_store_health();
