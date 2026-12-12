-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- The native chain executor (plexaridb.exec_native_chain, the fast path
-- that walks a chain of hops in the store) checks a predicate the store
-- cannot evaluate on the rows it fetches, instead of declining the query.
--
-- Fixture (label V51, ids 951xxx): S knows A, B, C; each person is
-- located in a city; cities are part of countries {type, name}; A works
-- at Co1 {since: 2010, role: 'dev'}, B at Co2 {since: 2015, role: 'ops'},
-- C at Co3 {since: 2012} (no role).  D (known by C) is in a city whose
-- country has no name; E's city has no country edge.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;

DELETE FROM pdb_edges WHERE edge_type IN ('V51Knows', 'V51Located', 'V51Part', 'V51Works');
DELETE FROM pdb_nodes WHERE node_type IN ('V51Person', 'V51City', 'V51Country', 'V51Company');
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'V51Works';

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
    (951001, 'V51Person', ARRAY['V51Person'], '{"id": 951001, "name": "S"}'),
    (951002, 'V51Person', ARRAY['V51Person'], '{"id": 951002, "name": "A"}'),
    (951003, 'V51Person', ARRAY['V51Person'], '{"id": 951003, "name": "B"}'),
    (951004, 'V51Person', ARRAY['V51Person'], '{"id": 951004, "name": "C"}'),
    (951005, 'V51Person', ARRAY['V51Person'], '{"id": 951005, "name": "D"}'),
    (951006, 'V51Person', ARRAY['V51Person'], '{"id": 951006, "name": "E"}'),
    (951101, 'V51City', ARRAY['V51City'], '{"name": "Berlin"}'),
    (951102, 'V51City', ARRAY['V51City'], '{"name": "Paris"}'),
    (951103, 'V51City', ARRAY['V51City'], '{"name": "Madrid"}'),
    (951104, 'V51City', ARRAY['V51City'], '{"name": "Nowhere"}'),
    (951105, 'V51City', ARRAY['V51City'], '{"name": "Orphan"}'),
    (951201, 'V51Country', ARRAY['V51Country'], '{"type": "country", "name": "Germany"}'),
    (951202, 'V51Country', ARRAY['V51Country'], '{"type": "country", "name": "France"}'),
    (951203, 'V51Country', ARRAY['V51Country'], '{"type": "country", "name": "Spain"}'),
    (951204, 'V51Country', ARRAY['V51Country'], '{"type": "country"}'),
    (951301, 'V51Company', ARRAY['V51Company'], '{"name": "Co1"}'),
    (951302, 'V51Company', ARRAY['V51Company'], '{"name": "Co2"}'),
    (951303, 'V51Company', ARRAY['V51Company'], '{"name": "Co3"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
    (951001, 951001, 951002, 'V51Knows', '{}'),
    (951002, 951001, 951003, 'V51Knows', '{}'),
    (951003, 951001, 951004, 'V51Knows', '{}'),
    (951004, 951004, 951005, 'V51Knows', '{}'),
    (951005, 951004, 951006, 'V51Knows', '{}'),
    (951011, 951002, 951101, 'V51Located', '{}'),
    (951012, 951003, 951102, 'V51Located', '{}'),
    (951013, 951004, 951103, 'V51Located', '{}'),
    (951014, 951005, 951104, 'V51Located', '{}'),
    (951015, 951006, 951105, 'V51Located', '{}'),
    (951021, 951101, 951201, 'V51Part', '{}'),
    (951022, 951102, 951202, 'V51Part', '{}'),
    (951023, 951103, 951203, 'V51Part', '{}'),
    (951024, 951104, 951204, 'V51Part', '{}'),
    (951031, 951002, 951301, 'V51Works', '{"since": 2010, "role": "dev"}'),
    (951032, 951003, 951302, 'V51Works', '{"since": 2015, "role": "ops"}'),
    (951033, 951004, 951303, 'V51Works', '{"since": 2012}');

-- `since` becomes a hot edge property, so one half of a mixed predicate
-- can be answered from the store.
SELECT pdb_store_register_hot_edge_property('since', 'V51Works');
SELECT public.test_store_build() IS NOT NULL AS built;
-- After a server restart the first build in a backend can leave entries
-- replayed from the journal in the delta (they land after the build's
-- snapshot); the fast paths below require an empty delta, and a second
-- build moves them into the base.
DO $$
BEGIN
    IF (SELECT delta_pending FROM pdb_graph_store_health()) > 0 THEN
        PERFORM public.test_store_build();
    END IF;
END $$;
SELECT loaded, stale, delta_pending FROM pdb_graph_store_health();
-- The fast paths' preconditions, printed so a decline that depends on
-- what ran before names its cause.
SELECT (SELECT string_agg(graph_name, ',' ORDER BY graph_id) FROM pdb_graphs) AS graphs,
       current_setting('plexaridb.exec_native_chain') AS native_chain,
       current_setting('plexaridb.expand_csr_topology') AS csr_topology,
       current_setting('plexaridb.count_store_paths') AS count_store,
       current_setting('plexaridb.csr_typed_runs') AS typed_runs,
       pdb_graph_store_typed_runs() AS store_typed_runs;
RESET client_min_messages;

-- Each shape runs with the native chain executor on (its counter
-- advances) and off (the general executor answers); the rows must match.
CREATE TEMP TABLE v51_tmp (x int);  -- instantiates pg_temp for the helper
CREATE OR REPLACE FUNCTION pg_temp.v51(q text) RETURNS TABLE(mode text, res jsonb)
LANGUAGE plpgsql AS $$
DECLARE before bigint; after bigint;
BEGIN
    PERFORM set_config('plexaridb.exec_native_chain', 'on', true);
    before := pdb_native_chain_hits();
    RETURN QUERY SELECT 'on'::text, r FROM pdb_cypher(q) r;
    after := pdb_native_chain_hits();
    RETURN QUERY SELECT 'native_chain_hits', to_jsonb(after - before);
    PERFORM set_config('plexaridb.exec_native_chain', 'off', true);
    RETURN QUERY SELECT 'off'::text, r FROM pdb_cypher(q) r;
    PERFORM set_config('plexaridb.exec_native_chain', 'on', true);
END $$;

-- A string IN and equality on the terminal.
SELECT * FROM pg_temp.v51($$
  MATCH (s:V51Person {id: 951001})-[:V51Knows]-(f:V51Person)-[:V51Located]->(city:V51City)-[:V51Part]->(country:V51Country)
  WHERE country.type = 'country' AND country.name IN ['Germany', 'France']
  RETURN f.id AS fid, country.name AS country ORDER BY fid
$$);

-- Behind a variable-length hop: D's country has no name
-- (NULL comparison: dropped), E's city has no country (no row).
SELECT * FROM pg_temp.v51($$
  MATCH (s:V51Person {id: 951001})-[:V51Knows*1..2]-(f:V51Person)-[:V51Located]->(city:V51City)-[:V51Part]->(country:V51Country)
  WHERE country.name <> 'Germany'
  RETURN DISTINCT f.id AS fid, country.name AS country ORDER BY fid
$$);

-- A relationship predicate the store cannot compare (a string), and a
-- mixed one whose numeric half compiles to the hot property (a directed
-- chain, because the reverse-collapse rewrite accepts an undirected hop
-- only under extra conditions).
SELECT * FROM pg_temp.v51($$
  MATCH (s:V51Person {id: 951001})-[:V51Knows]->(f:V51Person)-[w:V51Works]->(c:V51Company)
  WHERE w.role = 'dev'
  RETURN f.id AS fid, c.name AS company ORDER BY fid
$$);
SELECT * FROM pg_temp.v51($$
  MATCH (s:V51Person {id: 951001})-[:V51Knows]->(f:V51Person)-[w:V51Works]->(c:V51Company)
  WHERE w.since >= 2011 AND w.role = 'ops'
  RETURN f.id AS fid, c.name AS company, w.since AS since ORDER BY fid
$$);
-- A predicate on a missing relationship property drops the row (C has no role).
SELECT * FROM pg_temp.v51($$
  MATCH (s:V51Person {id: 951001})-[:V51Knows]->(f:V51Person)-[w:V51Works]->(c:V51Company)
  WHERE w.role <> 'dev'
  RETURN f.id AS fid, c.name AS company ORDER BY fid
$$);

-- Cleanup
SET client_min_messages = warning;
DELETE FROM pdb_store_hot_edge_properties WHERE edge_type = 'V51Works';
DELETE FROM pdb_edges WHERE edge_type IN ('V51Knows', 'V51Located', 'V51Part', 'V51Works');
DELETE FROM pdb_nodes WHERE node_type IN ('V51Person', 'V51City', 'V51Country', 'V51Company');
RESET client_min_messages;
