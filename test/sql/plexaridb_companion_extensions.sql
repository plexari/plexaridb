-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Companion extensions: pg_trgm and pgcrypto.
--
-- Some functions call pg_trgm (trigram similarity) or pgcrypto (SHA-1,
-- random bytes).  PlexariDB installs without either.  A function that
-- needs one finds it in whichever schema it was created in, and raises an
-- error that names the extension when it is absent.  The answers below
-- are compared with the companion's own functions, called directly.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
DROP EXTENSION IF EXISTS pg_trgm;
DROP EXTENSION IF EXISTS pgcrypto;
RESET client_min_messages;
-- Keep the hint in the output and leave out the call stack.
\set SHOW_CONTEXT never

SELECT pdb_cypher('CREATE (a:CompDoc {name: "alice"})-[:COMP_KNOWS {name: "alice"}]->(b:CompDoc {name: "alicia"}), (:CompDoc {name: "bob"})') ->> 'nodes_created' AS nodes_created;

-- ============================================================================
-- Section 1: neither companion is installed
-- ============================================================================

-- 1a. The helper names the extension and the function that asked.
SELECT _pdb_companion_schema('pg_trgm', 'a_caller');

-- 1b. Each trigram function says pg_trgm is missing.
SELECT * FROM pdb_fuzzy_search('pdb_nodes', 'node_type', 'CompDoc', 0.1, 5, 'node_id');
SELECT * FROM pdb_fuzzy_search_nodes('alice', 'name', 0.2);
SELECT * FROM pdb_fuzzy_search_edges('alice', 'name', 0.2);
SELECT * FROM pdb_search_scored('alic', ARRAY['name'], 'CompDoc');
SELECT * FROM pdb_find_duplicates('CompDoc', 'name', 0.2);

-- 1c. Each pgcrypto function says pgcrypto is missing.
SELECT pdb_sha1('abc');
SELECT pdb_uuidv7();
SELECT pdb_set_id_strategy('comp_ulid', 'ulid');
SELECT pdb_set_id_strategy('comp_nanoid', 'nanoid');
SELECT pdb_generate_id('comp_ulid');
SELECT pdb_generate_id('comp_nanoid');

-- 1d. SHA-256 needs no companion: the published digest of "abc".
SELECT pdb_sha256('abc') = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' AS sha256_abc;

-- ============================================================================
-- Section 2: both companions in a schema that is on no search path
-- ============================================================================

CREATE SCHEMA companion_home;
CREATE EXTENSION pg_trgm SCHEMA companion_home;
CREATE EXTENSION pgcrypto SCHEMA companion_home;

SELECT _pdb_companion_schema('pg_trgm', 'a_caller') AS trgm_schema,
       _pdb_companion_schema('pgcrypto', 'a_caller') AS crypto_schema;

-- 2a. Node search: every score is pg_trgm's own.
SELECT property_value,
       similarity = companion_home.similarity(property_value, 'alice') AS same_as_pg_trgm
  FROM pdb_fuzzy_search_nodes('alice', 'name', 0.2)
 ORDER BY property_value;

-- 2b. Relationship search.
SELECT edge_type, property_value,
       similarity = companion_home.similarity(property_value, 'alice') AS same_as_pg_trgm
  FROM pdb_fuzzy_search_edges('alice', 'name', 0.2);

-- 2c. Duplicates: one pair, scored as pg_trgm scores it.
SELECT count(*) AS pairs,
       bool_and(similarity = companion_home.similarity('alice', 'alicia')::float) AS same_as_pg_trgm
  FROM pdb_find_duplicates('CompDoc', 'name', 0.2);

-- 2d. Search over a named table and column.
SELECT DISTINCT value,
       similarity = companion_home.similarity('CompDoc', 'CompDoc') AS same_as_pg_trgm
  FROM pdb_fuzzy_search('pdb_nodes', 'node_type', 'CompDoc', 0.1, 5, 'node_id');

-- 2e. Scored search: a substring match scores 1, the rest by similarity.
SELECT properties ->> 'name' AS name,
       score = CASE WHEN properties ->> 'name' ILIKE '%alici%' THEN 1.0
                    ELSE companion_home.similarity(properties ->> 'name', 'alici')::float8 END AS expected_score
  FROM pdb_search_scored('alici', ARRAY['name'], 'CompDoc')
 ORDER BY name;

-- 2f. SHA-1 and SHA-256 agree with pgcrypto's digest(), also for text
-- that is not ASCII.
SELECT pdb_sha1('abc') = 'a9993e364706816aba3e25717850c26c9cd0d89d' AS sha1_abc,
       pdb_sha1('héllo') = encode(companion_home.digest('héllo', 'sha1'), 'hex') AS sha1_same_as_pgcrypto,
       pdb_sha256('héllo') = encode(companion_home.digest('héllo', 'sha256'), 'hex') AS sha256_same_as_pgcrypto;

-- 2g. Generated ids: a version 7 UUID, a 32-digit ULID and a 32-digit nanoid.
SELECT substr(pdb_uuidv7()::text, 15, 1) AS uuid_version,
       pdb_generate_id('comp_ulid') ~ '^[0-9a-f]{32}$' AS ulid_shape,
       pdb_generate_id('comp_nanoid') ~ '^[0-9a-f]{32}$' AS nanoid_shape,
       pdb_generate_id('comp_nanoid') <> pdb_generate_id('comp_nanoid') AS nanoid_differs;

-- ============================================================================
-- Section 3: the loaded library and the catalog name one version
-- ============================================================================

SELECT binary_version = pdb_version() AS binary_is_pdb_version,
       installed_version = (SELECT extversion FROM pg_extension WHERE extname = 'plexaridb') AS installed_is_catalog,
       match, upgrade_sql
  FROM pdb_check_version();

-- ============================================================================
-- Section 4: the searches run as their caller
-- ============================================================================

-- A role that may not read the graph tables is refused by the search, as
-- it is by a plain read of the same table.
-- Roles outlive a test's database: an earlier run that stopped part-way
-- may have left this one.
SET client_min_messages = warning;
DROP ROLE IF EXISTS comp_ext_no_privilege;
RESET client_min_messages;
CREATE ROLE comp_ext_no_privilege;
GRANT USAGE ON SCHEMA plexaridb, companion_home TO comp_ext_no_privilege;
SET ROLE comp_ext_no_privilege;
SELECT count(*) FROM pdb_nodes;
SELECT * FROM pdb_fuzzy_search_nodes('alice', 'name', 0.2);
SELECT * FROM pdb_find_duplicates('CompDoc', 'name', 0.2);
SELECT * FROM pdb_fuzzy_search_edges('alice', 'name', 0.2);
RESET ROLE;
DROP OWNED BY comp_ext_no_privilege;
DROP ROLE comp_ext_no_privilege;
