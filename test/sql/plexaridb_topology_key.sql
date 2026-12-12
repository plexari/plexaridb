-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- A filter on a topology graph's key.
--
-- An equality on the source table's key narrows the node scan to the nodes the
-- key map names for that key, and the filter still decides each row.  A wrong
-- narrowed list could therefore only lose rows, so every case here runs with the
-- key lookup on and off (plexaridb.scan_topology_key) and the two answers must
-- agree; the lookups column says whether the lookup ran.  The lookup runs for a
-- role the source table allows, and for no other.

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET search_path = plexaridb, public;
SET client_min_messages = warning;

CREATE SCHEMA tk;
CREATE TABLE tk.ints (k bigint PRIMARY KEY, name text);
CREATE TABLE tk.smalls (k smallint PRIMARY KEY, name text);
CREATE TABLE tk.texts (k text PRIMARY KEY, name text);
CREATE TABLE tk.chars (k varchar(8) PRIMARY KEY, name text);
CREATE TABLE tk.uuids (k uuid PRIMARY KEY, name text);
CREATE TABLE tk.nums (k numeric PRIMARY KEY, name text);
CREATE TABLE tk.padded (k char(3) PRIMARY KEY, name text);
CREATE TABLE tk.pairs (a int NOT NULL, b int NOT NULL, name text, PRIMARY KEY (a, b));
CREATE TABLE tk.under (_id int PRIMARY KEY, name text);
CREATE TABLE tk.unlisted (k int PRIMARY KEY, name text);
CREATE TABLE tk.left_half (k int PRIMARY KEY, name text);
CREATE TABLE tk.right_half (k int PRIMARY KEY, name text);
CREATE TABLE tk.by_k (k int PRIMARY KEY, name text);
CREATE TABLE tk.by_other (other int PRIMARY KEY, k int, name text);
CREATE TABLE tk.retyped (k text PRIMARY KEY, name text);
CREATE TABLE tk.links (id int PRIMARY KEY, src bigint NOT NULL, name text);
INSERT INTO tk.ints VALUES (42, 'answer'), (43, 'next'), (44, 'last');
INSERT INTO tk.smalls VALUES (5, 'five');
INSERT INTO tk.texts VALUES ('abc', 'letters'), ('5', 'digit'), ('05', 'padded digit');
INSERT INTO tk.chars VALUES ('abc', 'varchar');
INSERT INTO tk.uuids VALUES ('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'uuid');
INSERT INTO tk.nums VALUES (1.0, 'one'), (2.50, 'two and a half');
INSERT INTO tk.padded VALUES ('ab', 'blanks');
INSERT INTO tk.pairs VALUES (1, 2, 'pair');
INSERT INTO tk.under VALUES (5, 'underscore');
INSERT INTO tk.unlisted VALUES (1, 'unlisted');
INSERT INTO tk.left_half VALUES (1, 'left'), (2, 'left only');
INSERT INTO tk.right_half VALUES (1, 'right');
INSERT INTO tk.by_k VALUES (1, 'by key');
INSERT INTO tk.by_other VALUES (9, 1, 'by value');
INSERT INTO tk.retyped VALUES ('05', 'retyped');
INSERT INTO tk.links VALUES (1, 42, 'a'), (2, 43, 'b');

SELECT count(*) AS registered FROM (VALUES
    ('tk.ints', 'TInt', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.smalls', 'TSmall', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.texts', 'TText', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.chars', 'TChar', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.uuids', 'TUuid', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.nums', 'TNum', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.pairs', 'TPair', ARRAY['a', 'b'], ARRAY['a', 'b', 'name']),
    ('tk.under', 'TUnder', ARRAY['_id'], ARRAY['name']),
    ('tk.unlisted', 'TUnlisted', ARRAY['k'], NULL),
    ('tk.left_half', 'TTwo', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.right_half', 'TTwo', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.by_k', 'TMixed', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.by_other', 'TMixed', ARRAY['other'], ARRAY['k', 'name']),
    ('tk.retyped', 'TRetyped', ARRAY['k'], ARRAY['k', 'name']),
    ('tk.links', 'TLink', ARRAY['id'], ARRAY['id', 'name'])
) v(src, label, keys, props), LATERAL pdb_mapped_graph_create_topology('default', src, keys, label, props) r;
SELECT pdb_mapped_graph_add_relation('default', 'tk.links', ARRAY['src'], 'tk.ints', 'FROM_INT') AS relations;
SELECT public.test_store_build() IS NOT NULL AS built;

-- tk.both runs one query with the lookup on and then off, and returns whether
-- the two answers agree, how many rows they hold, and how many lookups ran.
CREATE FUNCTION tk.both(q text, OUT same boolean, OUT row_count bigint, OUT lookups bigint)
LANGUAGE plpgsql AS $$
DECLARE
    v_on jsonb;
    v_off jsonb;
    v_before bigint := pdb_topology_key_lookups();
BEGIN
    PERFORM set_config('plexaridb.scan_topology_key', 'on', true);
    EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)), ''[]'') FROM pdb_cypher(%L) t', q) INTO v_on;
    lookups := pdb_topology_key_lookups() - v_before;
    v_before := pdb_topology_key_lookups();
    PERFORM set_config('plexaridb.scan_topology_key', 'off', true);
    EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)), ''[]'') FROM pdb_cypher(%L) t', q) INTO v_off;
    PERFORM set_config('plexaridb.scan_topology_key', 'on', true);
    IF pdb_topology_key_lookups() <> v_before THEN
        RAISE EXCEPTION 'the lookup ran with its switch off';
    END IF;
    same := v_on = v_off;
    row_count := jsonb_array_length(v_on);
END $$;

CREATE FUNCTION tk.report(qs text[]) RETURNS TABLE (query text, same boolean, row_count bigint, lookups bigint)
LANGUAGE sql AS $$
    SELECT q, b.same, b.row_count, b.lookups FROM unnest(qs) WITH ORDINALITY u(q, o), LATERAL tk.both(u.q) b ORDER BY o
$$;
RESET client_min_messages;

-- An integer key: a hit, a miss, and an integer no column of the type could hold.
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TInt {k: 42}) RETURN n.name AS name',
    'MATCH (n:TInt {k: 7}) RETURN n.name AS name',
    'MATCH (n:TInt) WHERE n.k = 42 RETURN n.name AS name',
    'MATCH (n:TInt) WHERE 42 = n.k RETURN n.name AS name',
    'MATCH (n:TInt {k: 42, name: ''answer''}) RETURN n.name AS name',
    'MATCH (n:TInt {k: 42, name: ''wrong''}) RETURN n.name AS name',
    'MATCH (n:TInt) WHERE n.k = 42 AND n.name = ''answer'' RETURN n.name AS name',
    'MATCH (n:TInt) WHERE n.k = 42 OR n.k = 43 RETURN n.name AS name',
    'MATCH (n:TInt) WHERE NOT n.k = 42 RETURN n.name AS name',
    'MATCH (n:TSmall {k: 5}) RETURN n.name AS name',
    'MATCH (n:TSmall {k: 70000}) RETURN n.name AS name',
    'MATCH (n:TInt {k: 9223372036854775807}) RETURN n.name AS name',
    'MATCH (n:TInt {k: -1}) RETURN n.name AS name'
]);

-- A value of the wrong kind makes the lookup decline (no lookup runs), and the
-- predicate answers as it does with the lookup off.
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TInt {k: ''42''}) RETURN n.name AS name',
    'MATCH (n:TInt) WHERE n.k = ''42'' RETURN n.name AS name',
    'MATCH (n:TText {k: 5}) RETURN n.name AS name',
    'MATCH (n:TText) WHERE n.k = 5 RETURN n.name AS name',
    'MATCH (n:TInt {k: null}) RETURN n.name AS name',
    'MATCH (n:TInt {k: 42.5}) RETURN n.name AS name',
    'MATCH (n:TInt) WHERE n.k = 42.5 RETURN n.name AS name'
]);

-- A number is a key by its value: 42.0 is 42 (one lookup, the node found),
-- in the pattern or in WHERE, on either side of the equality.
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TInt {k: 42.0}) RETURN n.name AS name',
    'MATCH (n:TInt) WHERE n.k = 42.0 RETURN n.name AS name',
    'MATCH (n:TInt) WHERE 42.00 = n.k RETURN n.name AS name'
]);

-- Text, varchar and uuid keys match on their own text form, so a key spelled
-- differently finds nothing.
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TText {k: ''abc''}) RETURN n.name AS name',
    'MATCH (n:TText {k: ''ABC''}) RETURN n.name AS name',
    'MATCH (n:TText {k: ''05''}) RETURN n.name AS name',
    'MATCH (n:TText) WHERE n.k = ''5'' RETURN n.name AS name',
    'MATCH (n:TChar {k: ''abc''}) RETURN n.name AS name',
    'MATCH (n:TUuid {k: ''a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11''}) RETURN n.name AS name',
    'MATCH (n:TUuid {k: ''A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11''}) RETURN n.name AS name'
]);

-- A numeric key does not: the map holds 1.0 as '1.0', which the text of 1
-- would miss, so the lookup declines and the predicate finds the row.
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TNum {k: 1}) RETURN n.name AS name',
    'MATCH (n:TNum {k: 2.5}) RETURN n.name AS name'
]);

-- A char(n) key cannot key a graph at all: the change log spells it with
-- its blanks and the node map without them, so a deleted row would keep
-- its node.
SELECT * FROM pdb_mapped_graph_create_topology('default', 'tk.padded', ARRAY['k'], 'TPad',
                                                 ARRAY['k', 'name']);

-- The lookup runs only for a whole key of every table mapped to the label.  It
-- declines for a composite key, and for a key that is another table's plain
-- property; for the label over two tables it finds both rows.  A key not listed
-- as a property answers no rows, with the lookup or without it.
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TPair {a: 1, b: 2}) RETURN n.name AS name',
    'MATCH (n:TPair {a: 1}) RETURN n.name AS name',
    'MATCH (n:TTwo {k: 1}) RETURN n.name AS name',
    'MATCH (n:TTwo {k: 2}) RETURN n.name AS name',
    'MATCH (n:TMixed {k: 1}) RETURN n.name AS name',
    'MATCH (n:TUnlisted {k: 1}) RETURN n.name AS name',
    'MATCH (n:TNoSuchLabel {k: 1}) RETURN n.name AS name',  -- label-absent: a key lookup on a label no node carries
    'MATCH (n {k: 42}) RETURN n.name AS name'
]);

-- A predicate reads _id as the node id, not as the source's column.
SELECT * FROM tk.report(ARRAY['MATCH (n:TUnder) WHERE n._id = 5 RETURN n.name AS name']);

-- Filters inside a pattern.  The far end of a variable-length relationship, an
-- OPTIONAL MATCH and a key taken from UNWIND use the lookup; a single hop
-- renders its filter another way and does not use it, so there the answers
-- only have to agree.
SELECT * FROM tk.report(ARRAY[
    'MATCH (l:TLink)-[:FROM_INT]->(n:TInt {k: 42}) RETURN l.name AS name',
    'MATCH (n:TInt {k: 42})<-[:FROM_INT]-(l:TLink) RETURN l.name AS name',
    'MATCH (l:TLink)-[:FROM_INT*1..2]->(n:TInt {k: 43}) RETURN l.name AS name',
    'MATCH (l:TLink {id: 1})-[:FROM_INT]->(n:TInt) RETURN n.name AS name',
    'MATCH (n:TInt {k: 42}) OPTIONAL MATCH (m:TInt {k: 7}) RETURN n.name AS a, m.name AS b',
    'OPTIONAL MATCH (m:TInt {k: 7}) RETURN m.name AS b',
    'UNWIND [42, 7] AS x MATCH (n:TInt {k: x}) RETURN n.name AS name'
]);

-- An equality on another column the source indexes: the source's index finds
-- the rows, the map their nodes, and the predicate still decides each one.  A
-- column with no index, a value of the wrong kind, and a label one of whose
-- tables lacks the index all make the lookup decline, and the scan reads every
-- node of the label.
CREATE TABLE tk.vals (k int PRIMARY KEY, name text, n int, plain text);
CREATE INDEX vals_name ON tk.vals (name);
CREATE INDEX vals_n ON tk.vals (n);
INSERT INTO tk.vals VALUES (1, 'a', 1, 'p'), (2, 'b', 2, 'q'), (3, 'b', 2, 'q'), (4, 'c', NULL, NULL);
CREATE TABLE tk.vals_half (k int PRIMARY KEY, name text);
INSERT INTO tk.vals_half VALUES (10, 'b');
CREATE INDEX left_half_name ON tk.left_half (name);
SELECT count(*) AS registered FROM (VALUES
    ('tk.vals', 'TVal', ARRAY['k'], NULL::text[]),
    ('tk.vals_half', 'TValHalf', ARRAY['k'], NULL::text[])
) v(src, label, keys, props), LATERAL pdb_mapped_graph_create_topology('default', src, keys, label, props) r;
SELECT public.test_store_build() IS NOT NULL AS built;
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TVal) WHERE n.name = ''b'' RETURN n.n AS n',
    'MATCH (n:TVal {name: ''a''}) RETURN n.n AS n',
    'MATCH (n:TVal) WHERE n.name = ''zzz'' RETURN n.n AS n',
    'MATCH (n:TVal) WHERE n.n = 2 RETURN n.name AS name',
    'MATCH (n:TVal) WHERE n.name = ''b'' AND n.n = 2 RETURN n.plain AS plain',
    'MATCH (n:TVal) WHERE n.plain = ''q'' RETURN n.name AS name',
    'MATCH (n:TVal) WHERE n.name = 5 RETURN n.n AS n',
    'MATCH (n:TVal) WHERE n.n = ''2'' RETURN n.name AS name',
    'MATCH (n:TVal) WHERE n.name = ''b'' OR n.name = ''a'' RETURN n.n AS n',
    'MATCH (n:TValHalf) WHERE n.name = ''b'' RETURN n.name AS name',
    'MATCH (n:TTwo) WHERE n.name = ''left'' RETURN n.name AS name'
]);
-- A change to the source table shows at once, because the source's index
-- answers under the statement's own snapshot.
UPDATE tk.vals SET name = 'b' WHERE k = 1;
SELECT * FROM tk.report(ARRAY['MATCH (n:TVal) WHERE n.name = ''b'' RETURN n.n AS n']);
UPDATE tk.vals SET name = 'a' WHERE k = 1;

-- A source table changed since the last refresh answers as it would without the
-- lookup: deleted, added and re-keyed rows all agree.
DELETE FROM tk.ints WHERE k = 44;
INSERT INTO tk.ints VALUES (45, 'not refreshed');
INSERT INTO tk.ints VALUES (46, 'to move');
SET client_min_messages = warning;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
RESET client_min_messages;
DELETE FROM tk.ints WHERE k = 42;
INSERT INTO tk.ints VALUES (47, 'added');
UPDATE tk.ints SET k = 48 WHERE k = 46;
SELECT * FROM tk.report(ARRAY[
    'MATCH (n:TInt {k: 42}) RETURN n.name AS deleted',
    'MATCH (n:TInt {k: 44}) RETURN n.name AS deleted_and_refreshed',
    'MATCH (n:TInt {k: 45}) RETURN n.name AS refreshed_in',
    'MATCH (n:TInt {k: 47}) RETURN n.name AS added',
    'MATCH (n:TInt {k: 46}) RETURN n.name AS old_key',
    'MATCH (n:TInt {k: 48}) RETURN n.name AS new_key'
]);
INSERT INTO tk.ints VALUES (42, 'back');
SELECT * FROM tk.report(ARRAY['MATCH (n:TInt {k: 42}) RETURN n.name AS back']);
-- Inside a transaction, the lookup and the scan both see its own writes.
BEGIN;
INSERT INTO tk.ints VALUES (49, 'own write');
SET LOCAL client_min_messages = warning;
SELECT count(*) > 0 AS refreshed FROM pdb_mapped_graph_refresh('default');
SET LOCAL client_min_messages = notice;
SELECT * FROM tk.report(ARRAY['MATCH (n:TInt {k: 49}) RETURN n.name AS own']);
ROLLBACK;

-- A key's column cannot change type: the map holds the key's text, and a new
-- type would give every node a new identity.  The source's anchor refuses the
-- change, and bind refuses it after a release, so the lookup keeps answering.
SELECT * FROM tk.report(ARRAY['MATCH (n:TRetyped {k: ''05''}) RETURN n.name AS name']);
ALTER TABLE tk.retyped ALTER COLUMN k TYPE int USING k::int;
BEGIN;
SELECT pdb_mapped_source_release('default', 'tk.retyped');
ALTER TABLE tk.retyped ALTER COLUMN k TYPE int USING k::int;
SELECT pdb_mapped_source_bind('default', 'tk.retyped');
ROLLBACK;
SELECT * FROM tk.report(ARRAY['MATCH (n:TRetyped {k: ''05''}) RETURN n.name AS still_found']);

-- A role the source refuses gets the same error for a key that exists and one that
-- does not, so the map tells it nothing.
SET client_min_messages = warning;
DROP ROLE IF EXISTS tk_reader;
CREATE ROLE tk_reader NOLOGIN;
SELECT pdb_grant_tenant_access('tk_reader') IS NOT NULL AS granted;
RESET client_min_messages;
\set VERBOSITY terse
GRANT USAGE ON SCHEMA tk TO tk_reader;
GRANT EXECUTE ON FUNCTION pdb_topology_key_lookups() TO tk_reader;
SELECT pdb_topology_key_lookups() AS l0 \gset
SET ROLE tk_reader;
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 43}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 7}) RETURN n.name AS name');
-- A filter on the key reads a value, so a statement that returns only the
-- node's identity is refused the same way; one that filters on no value
-- lists the nodes, which the store's own grants decide.
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 43}) RETURN id(n) IS NOT NULL AS found');
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 7}) RETURN id(n) IS NOT NULL AS found');
SELECT * FROM pdb_cypher('MATCH (n:TInt) WHERE n.k = 43 RETURN count(n) AS found');
SELECT * FROM pdb_cypher('MATCH (n:TInt) RETURN count(n) > 0 AS listed');
SELECT node_labels AS listed_at_the_root FROM pdb_nodes
 WHERE node_id = (SELECT min(node_id) FROM pdb_nodes WHERE node_labels @> ARRAY['TInt']::text[]);
RESET ROLE;
SELECT pdb_topology_key_lookups() - :l0 AS lookups_for_a_refused_role;
-- A grant on the key alone is not the grant a value read needs.
GRANT SELECT (k) ON tk.ints TO tk_reader;
SET ROLE tk_reader;
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 43}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 7}) RETURN n.name AS name');
RESET ROLE;
SELECT pdb_topology_key_lookups() - :l0 AS lookups_for_a_key_only_grant;
-- With the full grant the role reads the value, through the key lookup.
GRANT SELECT ON tk.ints TO tk_reader;
SET ROLE tk_reader;
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 43}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 7}) RETURN n.name AS name');
RESET ROLE;
SELECT pdb_topology_key_lookups() - :l0 AS lookups_for_a_full_grant;

-- A label over two tables needs both: a key the first holds is refused all the same.
GRANT SELECT ON tk.left_half TO tk_reader;
SET ROLE tk_reader;
SELECT * FROM pdb_cypher('MATCH (n:TTwo {k: 2}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TTwo {k: 7}) RETURN n.name AS name');
RESET ROLE;
GRANT SELECT ON tk.right_half TO tk_reader;
SET ROLE tk_reader;
SELECT * FROM pdb_cypher('MATCH (n:TTwo {k: 2}) RETURN n.name AS name');
RESET ROLE;

-- A definer does not lift a caller.
SELECT pdb_topology_key_lookups() AS l1 \gset
REVOKE SELECT ON tk.ints FROM tk_reader;
CREATE FUNCTION tk.lift(k bigint) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v bigint;
BEGIN
    EXECUTE format('SELECT count(*) FROM pdb_cypher(%L) t', 'MATCH (n:TInt {k: ' || k || '}) RETURN n.name AS name') INTO v;
    RETURN v;
END $$;
GRANT EXECUTE ON FUNCTION tk.lift(bigint) TO tk_reader;
SET ROLE tk_reader;
SELECT tk.lift(43);
SELECT tk.lift(7);
RESET ROLE;
-- A caller does not lift a definer, nor an administrator a materialized view's owner.
GRANT CREATE ON SCHEMA tk TO tk_reader;
SET ROLE tk_reader;
CREATE FUNCTION tk.keep(k bigint) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER AS $$
DECLARE v bigint;
BEGIN
    EXECUTE format('SELECT count(*) FROM pdb_cypher(%L) t', 'MATCH (n:TInt {k: ' || k || '}) RETURN n.name AS name') INTO v;
    RETURN v;
END $$;
CREATE MATERIALIZED VIEW tk.kept AS
    SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 7}) RETURN n.name AS name') WITH NO DATA;
RESET ROLE;
SELECT tk.keep(43);
SELECT tk.keep(7);
REFRESH MATERIALIZED VIEW tk.kept;
SELECT pdb_topology_key_lookups() - :l1 AS lookups_for_a_refused_definer;

-- Row security is refused for the role it applies to, hit or miss.
GRANT SELECT ON tk.ints TO tk_reader;
ALTER TABLE tk.ints ENABLE ROW LEVEL SECURITY;
CREATE POLICY tk_reader_none ON tk.ints TO tk_reader USING (false);
SET ROLE tk_reader;
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 43}) RETURN n.name AS name');
SELECT * FROM pdb_cypher('MATCH (n:TInt {k: 7}) RETURN n.name AS name');
RESET ROLE;
ALTER TABLE tk.ints DISABLE ROW LEVEL SECURITY;
DROP POLICY tk_reader_none ON tk.ints;

-- Two topology graphs that share a label.  Membership is a join above the
-- node scan, so the scan meets the other graph's nodes first; their values
-- are not read from the other graph's source.  A role granted only graph
-- tkxa's source reads tkxa, and is refused in tkxb as before.
CREATE TABLE tk.xa (id INT PRIMARY KEY, name TEXT);
CREATE TABLE tk.xb (id INT PRIMARY KEY, name TEXT);
INSERT INTO tk.xa VALUES (1, 'a1'), (2, 'a2');
INSERT INTO tk.xb VALUES (1, 'b1');
SET client_min_messages = warning;
DROP ROLE IF EXISTS tk_x;
CREATE ROLE tk_x NOLOGIN;
RESET client_min_messages;
SELECT pdb_grant_tenant_access('tk_x') IS NOT NULL AS granted;
GRANT USAGE ON SCHEMA tk TO tk_x;
GRANT SELECT ON tk.xa TO tk_x;
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tkxa', 'tk.xa', ARRAY['id'], 'XCust');
SELECT nodes_synced FROM pdb_mapped_graph_create_topology('tkxb', 'tk.xb', ARRAY['id'], 'XCust');
SET plexaridb.current_graph = 'tkxa';
SET ROLE tk_x;
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN c.name AS name ORDER BY name');
SELECT * FROM pdb_cypher('MATCH (c:XCust) WHERE c.name = ''a2'' RETURN c.name AS name');
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN count(c) AS n');
SELECT * FROM pdb_cypher('MATCH (a:XCust), (b:XCust) WHERE a.name < b.name RETURN a.name AS a, b.name AS b');
SELECT * FROM pdb_cypher('MATCH (a:XCust) OPTIONAL MATCH (b:XCust) WHERE b.name > a.name RETURN a.name AS a, b.name AS b ORDER BY a');
SET plexaridb.current_graph = 'tkxb';
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN c.name AS name');
-- An error rolled back to a savepoint leaves no answer behind for the next
-- statement of the transaction, which shares its snapshot.
BEGIN ISOLATION LEVEL REPEATABLE READ;
SAVEPOINT s;
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN c.name AS name');
ROLLBACK TO s;
SET LOCAL plexaridb.current_graph = 'tkxa';
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN c.name AS name ORDER BY name');
COMMIT;
RESET ROLE;
-- A parallel plan reads tkxa as the serial one does.  A role that bypasses
-- the membership table's row security gets one: the node scan in the workers
-- (and in the leader, which takes part), and the membership join inside the
-- Gather, or above it.  Neither reads tkxb's source.
INSERT INTO tk.xa SELECT g, 'a' || g FROM generate_series(3, 2000) g;
INSERT INTO tk.xb SELECT g, 'b' || g FROM generate_series(2, 2000) g;
SELECT pdb_mapped_graph_refresh('tkxa') IS NOT NULL AS refreshed_a,
       pdb_mapped_graph_refresh('tkxb') IS NOT NULL AS refreshed_b;
SET client_min_messages = warning;
DROP ROLE IF EXISTS tk_par;
RESET client_min_messages;
CREATE ROLE tk_par NOLOGIN BYPASSRLS;
GRANT USAGE ON SCHEMA plexaridb, tk TO tk_par;
GRANT SELECT ON pdb_nodes, pdb_node_graphs TO tk_par;
GRANT SELECT ON tk.xa TO tk_par;
SELECT graph_id AS tkxa_id FROM pdb_graphs WHERE graph_name = 'tkxa' \gset
SELECT graph_id AS tkxb_id FROM pdb_graphs WHERE graph_name = 'tkxb' \gset
ANALYZE pdb_nodes, pdb_node_graphs;
CREATE FUNCTION pg_temp.tk_plan(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE l text; out text := '';
BEGIN
    FOR l IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
        IF l ~ 'Gather|Parallel Seq Scan on pdb_nodes|Join' THEN
            out := out || regexp_replace(trim(l), '^-> *', '') || '; ';
        END IF;
    END LOOP;
    RETURN out;
END $$;
SET parallel_setup_cost = 0;
SET parallel_tuple_cost = 0;
SET min_parallel_table_scan_size = 0;
SET max_parallel_workers_per_gather = 2;
SET enable_nestloop = off;
SET enable_mergejoin = off;
SET enable_indexscan = off;
SET enable_bitmapscan = off;
SET ROLE tk_par;
-- First plan: the membership join runs inside the Gather.
SELECT pg_temp.tk_plan(format('SELECT count(n.properties->>''name'') FROM pdb_nodes n JOIN pdb_node_graphs g ON g.node_id = n.node_id AND g.graph_id = %s WHERE n.node_labels @> ARRAY[''XCust'']', :tkxa_id)) AS plan;
SELECT count(n.properties->>'name') AS names FROM pdb_nodes n
  JOIN pdb_node_graphs g ON g.node_id = n.node_id AND g.graph_id = :tkxa_id
 WHERE n.node_labels @> ARRAY['XCust'];
-- The same plan with only the workers scanning, the leader not taking part.
SET parallel_leader_participation = off;
SELECT count(n.properties->>'name') AS names FROM pdb_nodes n
  JOIN pdb_node_graphs g ON g.node_id = n.node_id AND g.graph_id = :tkxa_id
 WHERE n.node_labels @> ARRAY['XCust'];
RESET parallel_leader_participation;
-- Second plan: the join runs above the Gather and the node scan in the
-- workers.  The workers' plan holds no membership join, so the leader passes
-- the workers the graph it worked out for the statement.
CREATE FUNCTION pg_temp.tk_keep(i bigint) RETURNS boolean LANGUAGE plpgsql STABLE PARALLEL RESTRICTED
    AS 'BEGIN RETURN true; END';
SET cpu_operator_cost = 1;
SET cpu_tuple_cost = 1;
SELECT pg_temp.tk_plan(format('SELECT count(n.properties->>''name'') FROM pdb_nodes n JOIN pdb_node_graphs g ON g.node_id = n.node_id AND g.graph_id = %s AND pg_temp.tk_keep(g.node_id) WHERE n.node_labels @> ARRAY[''XCust'']', :tkxa_id)) AS plan;
SELECT count(n.properties->>'name') AS names FROM pdb_nodes n
  JOIN pdb_node_graphs g ON g.node_id = n.node_id AND g.graph_id = :tkxa_id AND pg_temp.tk_keep(g.node_id)
 WHERE n.node_labels @> ARRAY['XCust'];
RESET cpu_operator_cost;
RESET cpu_tuple_cost;
-- Third plan: the membership table scan runs under the Gather, and the join and
-- the node scan run in the leader.
SET enable_parallel_hash = off;
SET min_parallel_index_scan_size = '8GB';
SELECT pg_temp.tk_plan(format('SELECT count(nm) FROM (SELECT n.properties->>''name'' AS nm FROM pdb_nodes n WHERE n.node_labels @> ARRAY[''XCust''] AND n.node_id IN (SELECT g.node_id FROM pdb_node_graphs g WHERE g.graph_id = %s OFFSET 0)) x', :tkxa_id)) AS plan;
SELECT count(nm) AS names FROM (SELECT n.properties->>'name' AS nm FROM pdb_nodes n
  WHERE n.node_labels @> ARRAY['XCust']
    AND n.node_id IN (SELECT g.node_id FROM pdb_node_graphs g WHERE g.graph_id = :tkxa_id OFFSET 0)) x;
-- The role is still refused tkxb's nodes in a parallel plan.
\set VERBOSITY terse
SELECT count(n.properties->>'name') FROM pdb_nodes n
  JOIN pdb_node_graphs g ON g.node_id = n.node_id AND g.graph_id = :tkxb_id
 WHERE n.node_labels @> ARRAY['XCust'];
\set VERBOSITY default
RESET ROLE;
RESET parallel_setup_cost;
RESET parallel_tuple_cost;
RESET min_parallel_table_scan_size;
RESET min_parallel_index_scan_size;
RESET max_parallel_workers_per_gather;
RESET enable_nestloop;
RESET enable_mergejoin;
RESET enable_parallel_hash;
RESET parallel_leader_participation;
RESET enable_indexscan;
RESET enable_bitmapscan;
DELETE FROM tk.xa WHERE id > 2;
DELETE FROM tk.xb WHERE id > 1;
SELECT pdb_mapped_graph_refresh('tkxa') IS NOT NULL AS refreshed_a,
       pdb_mapped_graph_refresh('tkxb') IS NOT NULL AS refreshed_b;
-- A node of tkxb added to tkxa is tkxa's member, read from its own source:
-- the owner reads it there, and the role is refused for it.
SET plexaridb.current_graph = 'tkxb';
SELECT pdb_add_node_to_graph((r->>'id')::bigint, 'tkxa') AS edges_joined
  FROM pdb_cypher('MATCH (c:XCust) RETURN id(c) AS id') AS r;
SET plexaridb.current_graph = 'tkxa';
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN c.name AS name ORDER BY name');
SET ROLE tk_x;
SELECT * FROM pdb_cypher('MATCH (c:XCust) RETURN c.name AS name ORDER BY name');
RESET ROLE;
RESET plexaridb.current_graph;
SELECT pdb_mapped_graph_drop('tkxa');
SELECT pdb_mapped_graph_drop('tkxb');
\set VERBOSITY default

SET client_min_messages = warning;
SELECT pdb_mapped_graph_drop('default');
DROP OWNED BY tk_reader;
DROP OWNED BY tk_x;
DROP OWNED BY tk_par;
DROP SCHEMA tk CASCADE;
DROP ROLE tk_reader;
DROP ROLE tk_x;
DROP ROLE tk_par;
