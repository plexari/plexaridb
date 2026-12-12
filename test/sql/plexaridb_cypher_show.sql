-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Cypher's SHOW commands (FUNCTIONS, PROCEDURES, SETTINGS, INDEXES,
-- CONSTRAINTS), the introspection procedures, and how a procedure CALL
-- in a query treats its input rows and arguments.

-- Load extension
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ==============================================================================
-- SHOW FUNCTIONS
-- ==============================================================================

-- Returns a JSON object with 'functions' array
SELECT (pdb_cypher('SHOW FUNCTIONS'))::jsonb ? 'functions' AS has_functions_key;

-- There are at least 80 built-in functions.
SELECT jsonb_array_length((pdb_cypher('SHOW FUNCTIONS'))::jsonb->'functions') >= 80 AS has_many_functions;

-- Each function has name, category, signature
SELECT (pdb_cypher('SHOW FUNCTIONS'))::jsonb->'functions'->0 ? 'name' AS has_name,
       (pdb_cypher('SHOW FUNCTIONS'))::jsonb->'functions'->0 ? 'category' AS has_category,
       (pdb_cypher('SHOW FUNCTIONS'))::jsonb->'functions'->0 ? 'signature' AS has_signature;

-- Known functions are listed (checked by jsonb containment).
SELECT (pdb_cypher('SHOW FUNCTIONS'))::jsonb->'functions' @> '[{"name": "toLower"}]'::jsonb AS has_tolower;
SELECT (pdb_cypher('SHOW FUNCTIONS'))::jsonb->'functions' @> '[{"name": "count"}]'::jsonb AS has_count;

-- Singular form also works
SELECT (pdb_cypher('SHOW FUNCTION'))::jsonb ? 'functions' AS singular_works;

-- ==============================================================================
-- SHOW PROCEDURES
-- ==============================================================================

-- Returns a JSON object with 'procedures' array
SELECT (pdb_cypher('SHOW PROCEDURES'))::jsonb ? 'procedures' AS has_procedures_key;

-- More than 100 procedures are listed.
SELECT jsonb_array_length((pdb_cypher('SHOW PROCEDURES'))::jsonb->'procedures') > 100 AS has_many_procs;

-- Each procedure has name, arguments, return_type, volatile
SELECT (pdb_cypher('SHOW PROCEDURES'))::jsonb->'procedures'->0 ? 'name' AS has_name,
       (pdb_cypher('SHOW PROCEDURES'))::jsonb->'procedures'->0 ? 'arguments' AS has_arguments,
       (pdb_cypher('SHOW PROCEDURES'))::jsonb->'procedures'->0 ? 'return_type' AS has_return_type,
       (pdb_cypher('SHOW PROCEDURES'))::jsonb->'procedures'->0 ? 'volatile' AS has_volatile;

-- pdb_cypher itself is listed, qualified with its schema.
SELECT (pdb_cypher('SHOW PROCEDURES'))::jsonb->'procedures' @> '[{"name": "plexaridb.pdb_cypher"}]'::jsonb AS has_pdb_cypher;

-- Singular form also works
SELECT (pdb_cypher('SHOW PROCEDURE'))::jsonb ? 'procedures' AS singular_works;

-- ==============================================================================
-- SHOW ... YIELD runs for each kind of object
-- ==============================================================================

-- Each kind answers: a row the database is known to hold, or the
-- constraint and graph this file writes, is found among the rows.
SELECT * FROM pdb_cypher('CREATE CONSTRAINT w585_show_key FOR (n:W585Show) REQUIRE n.w585key IS UNIQUE');
SELECT * FROM pdb_cypher('CREATE (:W585Show {w585key: 1})-[:W585_SHOW_REL]->(:W585Show {w585key: 2})');
SELECT r FROM pdb_cypher('SHOW INDEXES YIELD name, type') r WHERE r->>'name' = 'pdb_nodes_labels';
SELECT r FROM pdb_cypher('SHOW FUNCTIONS YIELD name, category') r WHERE r->>'name' = 'toUpper';
SELECT r FROM pdb_cypher('SHOW PROCEDURES YIELD name') r WHERE r->>'name' = 'db.labels';
SELECT r FROM pdb_cypher('SHOW CONSTRAINTS YIELD name') r WHERE r->>'name' = 'w585_show_key';
SELECT r->>'name' AS setting FROM pdb_cypher('SHOW SETTINGS YIELD *') r WHERE r->>'name' = 'plexaridb.acl_node_predicate';

-- ==============================================================================
-- Introspection procedures answer one row per object, where a plain SHOW
-- answers one row holding them all
-- ==============================================================================

SELECT count(*) > 0  AS call_procedures_ok   FROM pdb_cypher('CALL pdb.procedures() YIELD name RETURN name');
SELECT count(*) > 0  AS call_functions_ok    FROM pdb_cypher('CALL pdb.functions() YIELD name RETURN name');
SELECT r FROM pdb_cypher('CALL db.indexes() YIELD name RETURN name') r WHERE r->>'name' = 'idx_cdc_log_ts';
-- db.constraints() is not read here: it lists PostgreSQL constraints in the
-- public schema, not the graph constraints SHOW CONSTRAINTS lists, so it
-- misses w585_show_key (a known fault, reported for its own fix).

-- Schema introspection: db.labels / db.relationshipTypes / db.propertyKeys
SELECT r FROM pdb_cypher('CALL db.labels() YIELD label RETURN label') r WHERE r->>'label' = 'W585Show';
SELECT r FROM pdb_cypher('CALL db.relationshipTypes() YIELD relationshipType RETURN relationshipType') r
 WHERE r->>'relationshipType' = 'W585_SHOW_REL';
SELECT r FROM pdb_cypher('CALL db.propertyKeys() YIELD propertyKey RETURN propertyKey') r WHERE r->>'propertyKey' = 'w585key';
SELECT count(*) AS show_graph_removed FROM pdb_cypher('MATCH (n:W585Show) DETACH DELETE n');
SELECT * FROM pdb_cypher('DROP CONSTRAINT w585_show_key');

-- Health/info procedures: db.info, db.ping, dbms.components, dbms.info
SELECT count(*) > 0 AS db_info_ok       FROM pdb_cypher('CALL db.info() YIELD name RETURN name');
SELECT count(*) > 0 AS db_ping_ok       FROM pdb_cypher('CALL db.ping() YIELD success RETURN success');
SELECT count(*) > 0 AS dbms_components_ok FROM pdb_cypher('CALL dbms.components() YIELD name RETURN name');
SELECT count(*) > 0 AS dbms_info_ok     FROM pdb_cypher('CALL dbms.info() YIELD name RETURN name');

-- The change-data-capture procedures return a placeholder id, since change
-- data capture is not implemented.
SELECT count(*) > 0 AS cdc_current_ok   FROM pdb_cypher('CALL db.cdc.current() YIELD id RETURN id');
SELECT count(*) > 0 AS cdc_earliest_ok  FROM pdb_cypher('CALL db.cdc.earliest() YIELD id RETURN id');

-- db.schema.visualization() answers one row with nodes and relationships.
SELECT pdb_cypher('CALL db.schema.visualization() YIELD nodes RETURN size(nodes) >= 0')::jsonb -> 'size(nodes) >= 0' = 'true'::jsonb AS schema_viz_nodes_ok;
SELECT pdb_cypher('CALL db.schema.visualization() YIELD relationships RETURN size(relationships) >= 0')::jsonb -> 'size(relationships) >= 0' = 'true'::jsonb AS schema_viz_rels_ok;

-- ==============================================================================
-- SHOW SETTINGS
-- ==============================================================================

-- Returns a JSON object with 'settings' array
SELECT (pdb_cypher('SHOW SETTINGS'))::jsonb ? 'settings' AS has_settings_key;

-- There are at least 50 settings.
SELECT jsonb_array_length((pdb_cypher('SHOW SETTINGS'))::jsonb->'settings') >= 50 AS has_many_settings;

-- Each setting has name, setting, description
SELECT (pdb_cypher('SHOW SETTINGS'))::jsonb->'settings'->0 ? 'name' AS has_name,
       (pdb_cypher('SHOW SETTINGS'))::jsonb->'settings'->0 ? 'setting' AS has_setting,
       (pdb_cypher('SHOW SETTINGS'))::jsonb->'settings'->0 ? 'description' AS has_description;

-- plexaridb.max_memory_mb is listed.
SELECT (pdb_cypher('SHOW SETTINGS'))::jsonb->'settings' @> '[{"name": "plexaridb.max_memory_mb"}]'::jsonb AS has_memory_setting;

-- Singular form also works
SELECT (pdb_cypher('SHOW SETTING'))::jsonb ? 'settings' AS singular_works;

-- ==============================================================================
-- SHOW INDEXES
-- ==============================================================================

-- It lists the label lookup index.
SELECT r->>'name' AS name, r->>'type' AS type FROM pdb_cypher('SHOW INDEXES') r WHERE r->>'name' = 'pdb_nodes_labels';

-- ==============================================================================
-- A procedure CALL in a query answers for every input row
--
-- After UNWIND, WITH or MATCH, or as a subquery body over its imports, a
-- procedure's rows are crossed with the input rows, which keep their
-- variables; an input with no row has nothing to answer.  Each shape is
-- compared with the same procedure called on its own, crossed with the
-- input in SQL.  A standalone call answers its columns by name.  Neo4j 5
-- refuses YIELD * in a query, a query call without YIELD to a procedure
-- with outputs, a query that ends with CALL ... YIELD, and a WHERE on a
-- standalone call; so does this engine.
-- ==============================================================================
SELECT pdb_cypher('CREATE (a:V315A {k: 1})-[:V315R]->(:V315B {k: 2}), (:V315A {k: 3})') IS NOT NULL AS v315_fixture;

CREATE TEMP TABLE v315_labels AS
SELECT r->>'label' AS label FROM pdb_cypher('CALL db.labels() YIELD label RETURN label') r;
CREATE TEMP TABLE v315_types AS
SELECT r->>'relationshipType' AS t FROM pdb_cypher('CALL db.relationshipTypes() YIELD relationshipType RETURN relationshipType') r;
CREATE TEMP TABLE v315_keys AS
SELECT r->>'propertyKey' AS pk FROM pdb_cypher('CALL db.propertyKeys() YIELD propertyKey RETURN propertyKey') r;

-- name, the query (columns a and b), the expected rows (a, b) in SQL
CREATE TEMP TABLE v315_case (name text, q text, expected text);
INSERT INTO v315_case VALUES
 ('after_unwind', 'UNWIND [1, 2, 3] AS x CALL db.labels() YIELD label RETURN x AS a, label AS b',
  'SELECT x::text, label FROM generate_series(1, 3) x, v315_labels'),
 ('yield_where', 'UNWIND [1, 2] AS x CALL db.labels() YIELD label WHERE label STARTS WITH ''V315'' RETURN x AS a, label AS b',
  'SELECT x::text, label FROM generate_series(1, 2) x, v315_labels WHERE label LIKE ''V315%'''),
 ('after_with', 'WITH 7 AS one CALL db.relationshipTypes() YIELD relationshipType RETURN one AS a, relationshipType AS b',
  'SELECT ''7'', t FROM v315_types'),
 ('after_match', 'MATCH (n:V315A) CALL db.labels() YIELD label RETURN n.k AS a, label AS b',
  'SELECT k::text, label FROM (VALUES (1), (3)) n(k), v315_labels'),
 ('yield_alias', 'UNWIND [1, 2] AS x CALL db.propertyKeys() YIELD propertyKey AS pk RETURN x AS a, pk AS b',
  'SELECT x::text, pk FROM generate_series(1, 2) x, v315_keys'),
 ('empty_input', 'UNWIND [] AS x CALL db.labels() YIELD label RETURN x AS a, label AS b',
  'SELECT NULL::text, NULL::text WHERE false'),
 ('one_row_procedure', 'UNWIND [1, 2, 3] AS x CALL db.ping() YIELD success RETURN x AS a, success AS b',
  'SELECT x::text, ''true'' FROM generate_series(1, 3) x'),
 ('collect_body', 'UNWIND [1, 2] AS x RETURN x AS a, COLLECT { CALL db.labels() YIELD label RETURN label + toString(x) } AS b',
  'SELECT x::text, (SELECT jsonb_agg(label || x ORDER BY label)::text FROM v315_labels) FROM generate_series(1, 2) x'),
 ('count_body', 'UNWIND [1, 2] AS x RETURN x AS a, COUNT { CALL db.labels() YIELD label WITH label WHERE label <> ''V315A'' RETURN label } AS b',
  'SELECT x::text, (SELECT count(*) FROM v315_labels WHERE label <> ''V315A'')::text FROM generate_series(1, 2) x'),
 ('exists_body', 'UNWIND [''V315A'', ''None''] AS x RETURN x AS a, EXISTS { CALL db.labels() YIELD label WITH label WHERE label = x } AS b',
  'SELECT x, (x IN (SELECT label FROM v315_labels))::text FROM (VALUES (''V315A''), (''None'')) v(x)'),
 ('per_row_arguments', 'UNWIND [''out'', ''in''] AS d CALL pdb.degree_centrality(d, 50) YIELD node_id RETURN d AS a, toString(node_id) AS b',
  'SELECT ''out'', r->>''node_id'' FROM pdb_cypher(''CALL pdb.degree_centrality("out", 50) YIELD node_id RETURN node_id'') r
   UNION ALL SELECT ''in'', r->>''node_id'' FROM pdb_cypher(''CALL pdb.degree_centrality("in", 50) YIELD node_id RETURN node_id'') r');

-- the rows in a and b as text, compared as multisets
CREATE FUNCTION pg_temp.v315_got(q text) RETURNS TABLE (a text, b text) LANGUAGE sql AS
$$ SELECT CASE jsonb_typeof(r->'a') WHEN 'string' THEN r->>'a' ELSE (r->'a')::text END,
          CASE jsonb_typeof(r->'b') WHEN 'string' THEN r->>'b'
               WHEN 'array' THEN (SELECT jsonb_agg(e ORDER BY e)::text FROM jsonb_array_elements_text(r->'b') e)
               ELSE (r->'b')::text END
   FROM pdb_cypher(q) r $$;
CREATE FUNCTION pg_temp.v315_diff(q text, expected text) RETURNS text LANGUAGE plpgsql AS
$$ DECLARE n_got int; n_exp int; extra int; missing int;
BEGIN
  EXECUTE format('CREATE TEMP TABLE v315_g AS SELECT * FROM pg_temp.v315_got(%L)', q);
  EXECUTE format('CREATE TEMP TABLE v315_e AS SELECT * FROM (%s) e(a, b)', expected);
  SELECT count(*) INTO n_got FROM v315_g;
  SELECT count(*) INTO n_exp FROM v315_e;
  SELECT count(*) INTO extra FROM (SELECT * FROM v315_g EXCEPT ALL SELECT * FROM v315_e) d;
  SELECT count(*) INTO missing FROM (SELECT * FROM v315_e EXCEPT ALL SELECT * FROM v315_g) d;
  DROP TABLE v315_g, v315_e;
  RETURN format('%s rows, expected %s, %s extra, %s missing', n_got, n_exp, extra, missing);
END $$;
SELECT name, pg_temp.v315_diff(q, expected) AS v315_rows FROM v315_case ORDER BY name;

-- a user procedure's arguments are read from each input row: the lookup
-- answers x = 1 with one row, x = 2 with two and x = 3 with none, so x = 3
-- drops out, as Neo4j drops the row of a call that answers nothing
-- (UNWIND [...] AS s CALL dbms.listConfig(s) YIELD name).  A procedure
-- with outputs and no body row drops every row; a procedure that declares
-- no output (VOID) passes its input rows through.
SELECT count(*) AS v315_lookup FROM pdb_cypher('CREATE PROCEDURE v315.lookup(x :: INTEGER) :: (y :: INTEGER)');
UPDATE pdb_user_procedures SET body_rows = '[{"x": 1, "y": 10}, {"x": 2, "y": 20}, {"x": 2, "y": 21}]'::jsonb
 WHERE proc_name = 'v315_lookup';
SELECT r::text AS v315_lookup_rows FROM pdb_cypher('UNWIND [1, 2, 3] AS x CALL v315.lookup(x) YIELD y RETURN x, y ORDER BY x, y') r;
SELECT r::text AS v315_lookup_with FROM pdb_cypher('UNWIND [3, 2] AS x WITH x - 1 AS k CALL v315.lookup(k) YIELD y RETURN k, y ORDER BY k, y') r;
SELECT r::text AS v315_lookup_standalone FROM pdb_cypher('CALL v315.lookup(2) YIELD y RETURN y ORDER BY y') r;
SELECT count(*) AS v315_empty FROM pdb_cypher('CREATE PROCEDURE v315.empty() :: (y :: INTEGER)');
SELECT count(*) AS v315_empty_rows FROM pdb_cypher('UNWIND [1, 2] AS x CALL v315.empty() YIELD y RETURN x, y') r;
SELECT count(*) AS v315_void FROM pdb_cypher('CREATE PROCEDURE v315.nothing() :: ()');
SELECT r::text AS v315_void_rows FROM pdb_cypher('UNWIND [1, 2] AS x CALL v315.nothing() RETURN x ORDER BY x') r;

-- standalone: the procedure's columns by name, with or without YIELD
SELECT (SELECT count(*) FROM pdb_cypher('CALL db.labels()') r WHERE r ? 'label') AS v315_standalone,
       (SELECT count(*) FROM pdb_cypher('CALL db.labels() YIELD *') r WHERE r ? 'label') AS v315_standalone_star,
       (SELECT count(*) FROM pdb_cypher('CALL db.labels() YIELD label') r WHERE r ? 'label') AS v315_standalone_yield,
       (SELECT count(*) FROM v315_labels) AS v315_labels;
SELECT r::text AS v315_standalone_alias FROM pdb_cypher('CALL db.relationshipTypes() YIELD relationshipType AS t') r
WHERE r->>'t' = 'V315R';

-- refused, as Neo4j 5 refuses them
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x CALL db.labels() YIELD * RETURN x');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x CALL db.labels() RETURN x');
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x CALL db.labels() YIELD label');
SELECT * FROM pdb_cypher('CALL db.labels() YIELD label WHERE label = ''V315A''');

DROP TABLE v315_labels, v315_types, v315_keys, v315_case;
SELECT count(*) AS v315_drop_lookup FROM pdb_cypher('DROP PROCEDURE v315.lookup');
SELECT count(*) AS v315_drop_empty FROM pdb_cypher('DROP PROCEDURE v315.empty');
SELECT count(*) AS v315_drop_void FROM pdb_cypher('DROP PROCEDURE v315.nothing');
SELECT pdb_cypher('MATCH (n) WHERE n:V315A OR n:V315B DETACH DELETE n') IS NOT NULL AS v315_cleanup;

-- ==============================================================================
-- A user procedure's arguments are coerced to their declared types on every
-- call, and in a query a procedure with outputs needs YIELD
--
-- Neo4j 5 coerces each argument value as the procedure is called, whatever
-- the expression: INTEGER takes an integer or a float truncated toward
-- zero, FLOAT and NUMBER any number, STRING, BOOLEAN and LIST their own
-- kind, MAP a map or node; null passes.  Anything else is a TypeError, on
-- whichever row it arrives.  A call in a query of a procedure with outputs
-- must name them with YIELD, whatever the input; a VOID procedure needs no
-- YIELD, and its arguments are still checked on every row.
-- ==============================================================================
SELECT count(*) AS v335_typed FROM pdb_cypher('CREATE PROCEDURE v335.typed(i :: INTEGER, f :: FLOAT, n :: NUMBER, s :: STRING, b :: BOOLEAN, m :: MAP, l :: LIST) :: (y :: INTEGER)');
UPDATE pdb_user_procedures SET body_rows = '[{"y": 1}]'::jsonb WHERE proc_name = 'v335_typed';
SELECT count(*) AS v335_node FROM pdb_cypher('CREATE (:V335N {k: 1})');

-- each declared type takes its own kind from the row (an integer for FLOAT
-- and NUMBER, a node for MAP), and null for every one
SELECT r::text AS v335_accepted FROM pdb_cypher('UNWIND [{i: 1, f: 1.5, n: 2, s: ''s'', b: true, m: {a: 1}, l: [1]}, {i: 2, f: 3, n: 2.5, s: '''', b: false, m: {}, l: []}, {}] AS r CALL v335.typed(r.i, r.f, r.n, r.s, r.b, r.m, r.l) YIELD y RETURN r.i AS i, y ORDER BY i') r;
SELECT r::text AS v335_node_for_map FROM pdb_cypher('MATCH (n:V335N) CALL v335.typed(1, 1.5, 2, ''s'', true, n, [1]) YIELD y RETURN n.k AS k, y') r;

-- each declared type refuses another kind from the row
SELECT * FROM pdb_cypher('UNWIND [''a''] AS x CALL v335.typed(x, 1.5, 2, ''s'', true, {}, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('UNWIND [''a''] AS x CALL v335.typed(1, x, 2, ''s'', true, {}, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('UNWIND [true] AS x CALL v335.typed(1, 1.5, x, ''s'', true, {}, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('UNWIND [1] AS x CALL v335.typed(1, 1.5, 2, x, true, {}, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('UNWIND [''yes''] AS x CALL v335.typed(1, 1.5, 2, ''s'', x, {}, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('UNWIND [[1]] AS x CALL v335.typed(1, 1.5, 2, ''s'', true, x, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('UNWIND [{a: 1}] AS x CALL v335.typed(1, 1.5, 2, ''s'', true, {}, x) YIELD y RETURN y');
-- on the second row only; from a parameter; from an expression, standalone
SELECT * FROM pdb_cypher('UNWIND [1, ''x''] AS x CALL v335.typed(x, 1.5, 2, ''s'', true, {}, []) YIELD y RETURN y');
SELECT * FROM pdb_cypher('CALL v335.typed($p, 1.5, 2, ''s'', true, {}, []) YIELD y RETURN y', '{"p": "str"}');
SELECT * FROM pdb_cypher('CALL v335.typed(toString(1), 1.5, 2, ''s'', true, {}, []) YIELD y RETURN y');

-- an INTEGER argument takes a float truncated toward zero: 1.9 is 1, 2.5
-- is 2, -2.7 is -2, and 3.0 is 3, which no body row answers
SELECT count(*) AS v335_lookup FROM pdb_cypher('CREATE PROCEDURE v335.lookup(x :: INTEGER) :: (y :: INTEGER)');
UPDATE pdb_user_procedures SET body_rows = '[{"x": 1, "y": 10}, {"x": 2, "y": 20}, {"x": -2, "y": -20}]'::jsonb
 WHERE proc_name = 'v335_lookup';
SELECT r::text AS v335_truncated FROM pdb_cypher('UNWIND [1.9, 2.5, -2.7, 3.0] AS x CALL v335.lookup(x) YIELD y RETURN x, y ORDER BY y') r;
SELECT r::text AS v335_truncated_standalone FROM pdb_cypher('CALL v335.lookup(1 + 0.9) YIELD y RETURN y') r;

-- a VOID procedure: no YIELD, its rows passed through, its arguments checked
SELECT count(*) AS v335_void FROM pdb_cypher('CREATE PROCEDURE v335.void(x :: INTEGER) :: ()');
SELECT r::text AS v335_void_rows FROM pdb_cypher('UNWIND [1, 2] AS x CALL v335.void(x) RETURN x ORDER BY x') r;
SELECT * FROM pdb_cypher('UNWIND [1, ''z''] AS x CALL v335.void(x) RETURN x');

-- a procedure with outputs needs YIELD in a query, whatever the input, in a
-- subquery body too; standalone it does not
SELECT * FROM pdb_cypher('UNWIND [1, 2] AS x CALL v335.lookup(x) RETURN x');
SELECT * FROM pdb_cypher('UNWIND [] AS x CALL v335.lookup(x) RETURN x');
SELECT * FROM pdb_cypher('UNWIND [1] AS x RETURN COUNT { CALL v335.lookup(x) RETURN 1 AS one } AS n');
SELECT (SELECT count(*) FROM pdb_cypher('CALL v335.lookup(2)') r WHERE r->>'y' = '20') AS v335_standalone_no_yield;

SELECT count(*) AS v335_drop_typed FROM pdb_cypher('DROP PROCEDURE v335.typed');
SELECT count(*) AS v335_drop_lookup FROM pdb_cypher('DROP PROCEDURE v335.lookup');
SELECT count(*) AS v335_drop_void FROM pdb_cypher('DROP PROCEDURE v335.void');
SELECT count(*) AS v335_cleanup FROM pdb_cypher('MATCH (n:V335N) DELETE n');

-- ==============================================================================
-- A user procedure answers exactly its declared outputs
--
-- Its body rows carry the argument keys they are matched on (x) and may
-- carry keys it does not declare (note) or lack one it does (z).  Every
-- form answers the declared outputs only: without YIELD or with YIELD *,
-- y and z (null where the row has none); with YIELD, the names it yields.
-- ==============================================================================
SELECT count(*) AS v345_lookup FROM pdb_cypher('CREATE PROCEDURE v345.lookup(x :: INTEGER) :: (y :: INTEGER, z :: STRING)');
UPDATE pdb_user_procedures
   SET body_rows = '[{"x": 2, "y": 20, "z": "a", "note": "n"}, {"x": 2, "y": 21}, {"x": 3, "y": 30, "z": "c"}]'::jsonb
 WHERE proc_name = 'v345_lookup';
SELECT r::text AS v345_standalone FROM pdb_cypher('CALL v345.lookup(2)') r ORDER BY 1;
SELECT r::text AS v345_standalone_star FROM pdb_cypher('CALL v345.lookup(2) YIELD *') r ORDER BY 1;
SELECT r::text AS v345_yield_y FROM pdb_cypher('CALL v345.lookup(2) YIELD y') r ORDER BY 1;
SELECT r::text AS v345_yield_alias FROM pdb_cypher('CALL v345.lookup(2) YIELD z AS w') r ORDER BY 1;
SELECT r::text AS v345_yield_both FROM pdb_cypher('CALL v345.lookup(2) YIELD y, z') r ORDER BY 1;
SELECT r::text AS v345_in_query FROM pdb_cypher('UNWIND [2, 3] AS x CALL v345.lookup(x) YIELD y RETURN y ORDER BY y') r;
SELECT count(*) AS v345_drop FROM pdb_cypher('DROP PROCEDURE v345.lookup');

-- ==============================================================================
-- SHOW ... YIELD / WHERE / RETURN, as Neo4j 5 accepts them
--
-- SHOW INDEXES, CONSTRAINTS, PROCEDURES and FUNCTIONS followed by YIELD or
-- WHERE answer one row per object with Neo4j's columns, filtered, sorted and
-- projected as a WITH would.  An index is the label lookup or a declared
-- one (a typed column alone is not listed: a lookup on it passes over every
-- value of the label), and its state is POPULATING until a store build
-- holds it; a constraint is a declared one.  A plain SHOW keeps its own
-- one-row answer, except SHOW INDEXES, which answers rows because Neo4j
-- tools read it that way.  Like every SHOW, the statement stands alone.
-- ==============================================================================
SELECT pdb_store_register_node_index('V60Show', 'score', 'int64');
SELECT count(*) AS v60_constraint FROM pdb_cypher('CREATE CONSTRAINT v60_show_nn FOR (s:V60Show) REQUIRE s.name IS NOT NULL');
SELECT count(*) AS v60_constraint_t FROM pdb_cypher('CREATE CONSTRAINT v60_show_ty FOR ()-[r:V60_REL]-() REQUIRE r.w IS :: INTEGER');

-- the default columns, filtered: no RETURN answers the default columns
SELECT r::text AS v60_idx_where FROM pdb_cypher('SHOW INDEXES WHERE type = ''RANGE'' AND ''V60Show'' IN labelsOrTypes') r;
-- YIELD names some, WHERE filters on them, RETURN projects
SELECT r::text AS v60_idx_yield FROM pdb_cypher('SHOW INDEXES YIELD name, type, labelsOrTypes, properties WHERE type <> ''LOOKUP'' AND ''V60Show'' IN labelsOrTypes RETURN name, properties') r;
-- YIELD * reaches the extra columns
SELECT r::text AS v60_idx_star FROM pdb_cypher('SHOW INDEXES YIELD * WHERE type = ''LOOKUP'' RETURN name, entityType, indexProvider, failureMessage') r;
-- YIELD with an alias, ORDER BY and LIMIT, and no RETURN: the yielded names
SELECT r::text AS v60_idx_alias FROM pdb_cypher('SHOW INDEXES YIELD name AS index, type ORDER BY index LIMIT 1') r;
-- constraints: Neo4j's types and a create statement that runs
SELECT r::text AS v60_con FROM pdb_cypher('SHOW CONSTRAINTS YIELD name, type, entityType, labelsOrTypes, properties, propertyType WHERE name STARTS WITH ''v60_'' RETURN name, type, entityType, labelsOrTypes, properties, propertyType ORDER BY name') r;
SELECT r::text AS v60_con_stmt FROM pdb_cypher('SHOW CONSTRAINTS YIELD * WHERE name STARTS WITH ''v60_'' RETURN name, createStatement ORDER BY name') r;
-- each create statement re-creates its constraint once dropped
CREATE TEMP TABLE v60_stmts AS
SELECT r->>'createStatement' AS stmt, r->>'name' AS name
  FROM pdb_cypher('SHOW CONSTRAINTS YIELD * WHERE name STARTS WITH ''v60_'' RETURN name, createStatement') r;
SELECT count(*) AS v60_dropped FROM v60_stmts s, pdb_cypher('DROP CONSTRAINT ' || s.name) d;
SELECT count(*) AS v60_recreated FROM v60_stmts s, pdb_cypher(s.stmt) c;
SELECT r::text AS v60_con_again FROM pdb_cypher('SHOW CONSTRAINTS YIELD name, type WHERE name STARTS WITH ''v60_'' RETURN name, type ORDER BY name') r;
-- a quoted name is the name: stored without its backticks, found by SHOW,
-- dropped by its quoted form
SELECT count(*) AS v60_quoted FROM pdb_cypher('CREATE CONSTRAINT `v60 quoted` FOR (s:V60Show) REQUIRE s.code IS NOT NULL');
SELECT r::text AS v60_quoted_name FROM pdb_cypher('SHOW CONSTRAINTS YIELD name WHERE name = ''v60 quoted''') r;
SELECT count(*) AS v60_quoted_dropped FROM pdb_cypher('DROP CONSTRAINT `v60 quoted`');
-- functions and procedures
SELECT r::text AS v60_fn FROM pdb_cypher('SHOW FUNCTIONS YIELD name, category, aggregating WHERE aggregating RETURN name ORDER BY name LIMIT 3') r;
SELECT r::text AS v60_fn_where FROM pdb_cypher('SHOW FUNCTIONS WHERE name = ''toUpper''') r;
SELECT r::text AS v60_proc FROM pdb_cypher('SHOW PROCEDURES YIELD name, mode WHERE name IN [''db.labels'', ''pdb.show_indexes''] RETURN name, mode ORDER BY name') r;
SELECT count(*) > 0 AS v60_proc_pdb FROM pdb_cypher('SHOW PROCEDURES YIELD name, signature WHERE name = ''pdb.pagerank'' RETURN signature') r;
-- a plain SHOW INDEXES answers one row per index, the lookup among them
SELECT count(*) >= 2 AS v60_plain_rows FROM pdb_cypher('SHOW INDEXES') r;
-- refused: a clause before or after it (other than RETURN), an expression
-- in YIELD, and an unknown column
\set VERBOSITY terse
SELECT * FROM pdb_cypher('MATCH (n) SHOW INDEXES YIELD name');
SELECT * FROM pdb_cypher('SHOW INDEXES YIELD name MATCH (n) RETURN n');
SELECT * FROM pdb_cypher('SHOW INDEXES YIELD toUpper(name) RETURN 1');
SELECT * FROM pdb_cypher('SHOW INDEXES YIELD nosuchcolumn');
\set VERBOSITY default
-- the same SHOW twice in one session with different filters: each is
-- planned on its own and answers its own filter
SELECT r::text AS v60_twice_a FROM pdb_cypher('SHOW FUNCTIONS WHERE name = ''toLower''') r;
SELECT r::text AS v60_twice_b FROM pdb_cypher('SHOW FUNCTIONS WHERE name = ''toUpper''') r;

-- SHOW TRANSACTIONS, SETTINGS and DATABASES take YIELD and WHERE too, and
-- confine a restricted session as their plain forms do: its own
-- transaction alone, the graphs it can see alone.
SELECT r::text AS v61_tx_mine FROM pdb_cypher('SHOW TRANSACTIONS YIELD username, status, currentQuery WHERE currentQuery CONTAINS ''v61_tx_marker'' RETURN username, status') r;
SELECT r::text AS v61_setting FROM pdb_cypher('SHOW SETTINGS YIELD name, value, isDynamic, defaultValue WHERE name = ''plexaridb.edge_type_quota''') r;
SELECT r::text AS v61_setting_where FROM pdb_cypher('SHOW SETTINGS WHERE name = ''plexaridb.edge_type_quota'' ') r;
SET client_min_messages = warning;
SELECT pdb_create_graph('v61_hidden') IS NOT NULL AS v61_graph;
RESET client_min_messages;
SELECT r::text AS v61_db FROM pdb_cypher('SHOW DATABASES YIELD name, default, home, currentStatus WHERE name IN [''default'', ''v61_hidden''] RETURN name, default, home, currentStatus ORDER BY name') r;
SELECT r::text AS v61_db_where FROM pdb_cypher('SHOW DATABASES WHERE name = ''default''') r;
SET client_min_messages = warning;
DROP ROLE IF EXISTS v61_tenant;
RESET client_min_messages;
CREATE ROLE v61_tenant;
SET client_min_messages = warning;
SELECT pdb_grant_tenant_access('v61_tenant') IS NOT NULL AS v61_granted;
RESET client_min_messages;
SET ROLE v61_tenant;
SELECT count(*) AS v61_tx_restricted_rows,
       bool_and(r->>'currentQuery' LIKE '%v61_tx_restricted%') AS v61_tx_only_own
  FROM pdb_cypher('SHOW TRANSACTIONS YIELD currentQuery /* v61_tx_restricted */') r;
SELECT r::text AS v61_db_restricted FROM pdb_cypher('SHOW DATABASES YIELD name WHERE name IN [''default'', ''v61_hidden'']') r;
RESET ROLE;
SET client_min_messages = warning;
SELECT pdb_drop_graph('v61_hidden') IS NOT NULL AS v61_dropped;
RESET client_min_messages;
DROP OWNED BY v61_tenant;
DROP ROLE v61_tenant;
