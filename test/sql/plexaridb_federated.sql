-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Regression test: Graph Federated Queries
-- Tests: pdb_federated_connect, pdb_federated_query, pdb_federated_list,
--        pdb_federated_disconnect, the plexaridb_federated wrapper's
--        validator and the credential a role presents
--
-- A source is a foreign server, pdb_fed_<name>, on the plexaridb_federated
-- wrapper; a credential is a user mapping.  Where PostgreSQL itself answers
-- who may read a credential (pg_user_mappings), the test asks it.
-- ============================================================================
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

SELECT 'setup: the wrapper exists, with the validator, and no table holds sources' AS test;
SELECT w.fdwname, w.fdwhandler = 0 AS no_handler, w.fdwvalidator::regproc AS validator
FROM pg_foreign_data_wrapper w WHERE w.fdwname = 'plexaridb_federated';
SELECT to_regclass('plexaridb.pdb_federated_sources') IS NULL AS no_sources_table;

SELECT 'helpers: the URL check, an option read, a server lookup, the validator' AS test;
SELECT u, plexaridb._pdb_federated_url_problem(u) AS problem
FROM (VALUES ('https://h:7473/db'), ('http://h'), ('HTTP://h'), ('https://u@h'),
             (E'https://h\tx'), ('https://'), (NULL)) v(u);
SELECT plexaridb._pdb_federated_option(ARRAY['url=https://h/?a=b', 'driver=http'], 'url') AS url,
       plexaridb._pdb_federated_option(ARRAY['url=https://h'], 'driver') IS NULL AS no_driver;
SELECT plexaridb._pdb_federated_server('test_fed_none') IS NULL AS no_server;
SELECT 'accepted' AS validator FROM (SELECT plexaridb._pdb_federated_validator(
    ARRAY['url=https://h', 'driver=http'], 'pg_catalog.pg_foreign_server'::regclass)) v;
SELECT plexaridb._pdb_federated_validator(ARRAY['url=https://h', 'sslmode=off'],
                                          'pg_catalog.pg_foreign_server'::regclass);

-- ============================================================================
-- Section 1: pdb_federated_connect
-- ============================================================================

SELECT 'connect: register http source' AS test;
SELECT pdb_federated_connect('test_fed_neo4j', 'http://neo4j-test:7474', 'http');

SELECT 'connect: register with credentials' AS test;
SELECT pdb_federated_connect('test_fed_auth', 'https://neo4j-test:7473', 'http', 'neo4j', 'password123');

SELECT 'connect: the server holds the URL and driver, the mapping the credential' AS test;
SELECT srvname, srvoptions FROM pg_foreign_server
WHERE srvname IN ('pdb_fed_test_fed_neo4j', 'pdb_fed_test_fed_auth') ORDER BY srvname;
SELECT srvname, usename = current_user AS own_mapping, umoptions
FROM pg_user_mappings WHERE srvname LIKE 'pdb_fed_test_fed_%' ORDER BY srvname;

SELECT 'connect: upsert updates URL' AS test;
SELECT pdb_federated_connect('test_fed_neo4j', 'http://neo4j-prod:7474', 'http');
SELECT srvoptions FROM pg_foreign_server WHERE srvname = 'pdb_fed_test_fed_neo4j';

SELECT 'connect: refusals' AS test;
SELECT pdb_federated_connect('bad name!', 'http://test:7474');
SELECT pdb_federated_connect('test_fed_bad', 'ftp://invalid:1234');
SELECT pdb_federated_connect('test_fed_bad', 'bolt://invalid:7687');
SELECT pdb_federated_connect('test_fed_bad', 'http://test:7474', 'sparql');
SELECT pdb_federated_connect('test_fed_bad', 'https://neo4j:secret@test:7473');
SELECT pdb_federated_connect('test_fed_bad', 'HTTP://test:7474');
SELECT pdb_federated_connect('test_fed_bad', E'https://test:7473/\nX-Injected: 1');
SELECT pdb_federated_connect('test_fed_bad', 'https://test:7473', 'http', NULL, 'lonely');
SELECT count(*) AS refused_left_nothing FROM pg_foreign_server WHERE srvname = 'pdb_fed_test_fed_bad';

SELECT 'connect: a server of the same name on another wrapper is refused, never changed' AS test;
CREATE FOREIGN DATA WRAPPER pdb_test_w675_other;
CREATE SERVER pdb_fed_test_fed_other FOREIGN DATA WRAPPER pdb_test_w675_other OPTIONS (url 'kept');
SELECT pdb_federated_connect('test_fed_other', 'https://test:7473');
SELECT pdb_federated_disconnect('test_fed_other');
SELECT plexaridb._pdb_federated_auth_header('test_fed_other');
SELECT srvoptions FROM pg_foreign_server WHERE srvname = 'pdb_fed_test_fed_other';
DROP SERVER pdb_fed_test_fed_other;
DROP FOREIGN DATA WRAPPER pdb_test_w675_other;

-- ============================================================================
-- Section 2: the validator holds plain DDL to the same rules
-- ============================================================================

SELECT 'validator: server options' AS test;
CREATE SERVER pdb_fed_test_fed_raw FOREIGN DATA WRAPPER plexaridb_federated OPTIONS (url 'ftp://x');
CREATE SERVER pdb_fed_test_fed_raw FOREIGN DATA WRAPPER plexaridb_federated;
CREATE SERVER pdb_fed_test_fed_raw FOREIGN DATA WRAPPER plexaridb_federated OPTIONS (url 'https://h', host 'h');
CREATE SERVER pdb_fed_test_fed_raw FOREIGN DATA WRAPPER plexaridb_federated OPTIONS (url 'https://h', driver 'odbc');
ALTER SERVER pdb_fed_test_fed_neo4j OPTIONS (SET url 'https://u:p@h');
SELECT srvoptions FROM pg_foreign_server WHERE srvname = 'pdb_fed_test_fed_neo4j';

SELECT 'validator: user mapping and wrapper options' AS test;
CREATE USER MAPPING FOR PUBLIC SERVER pdb_fed_test_fed_neo4j OPTIONS (dbname 'x');
CREATE USER MAPPING FOR PUBLIC SERVER pdb_fed_test_fed_neo4j OPTIONS (password 'x');
ALTER FOREIGN DATA WRAPPER plexaridb_federated OPTIONS (ADD x 'y');

-- ============================================================================
-- Section 3: the credential a role presents
-- ============================================================================
-- pdb_test_w675a registers its own source with its own credential;
-- pdb_test_w675b is granted USAGE on that server and has no mapping.

SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w675a;
DROP ROLE IF EXISTS pdb_test_w675b;
RESET client_min_messages;
CREATE ROLE pdb_test_w675a;
CREATE ROLE pdb_test_w675b;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w675a, pdb_test_w675b;

SELECT 'credential: a role without USAGE on the wrapper cannot register a source' AS test;
SET ROLE pdb_test_w675a;
SELECT pdb_federated_connect('test_fed_a', 'https://remote.example:7473', 'http', 'alice', 'alicepw');
RESET ROLE;
GRANT USAGE ON FOREIGN DATA WRAPPER plexaridb_federated TO pdb_test_w675a;

SELECT 'credential: a role registers its own mapping and presents it' AS test;
SET ROLE pdb_test_w675a;
SELECT pdb_federated_connect('test_fed_a', 'https://remote.example:7473', 'http', 'alice', 'alicepw');
SELECT convert_from(decode(substr(plexaridb._pdb_federated_auth_header('test_fed_a'), 7), 'base64'), 'UTF8')
    AS presented;
GRANT USAGE ON FOREIGN SERVER pdb_fed_test_fed_a TO pdb_test_w675b;
RESET ROLE;

SELECT 'credential: the superuser registers its own, and presents only its own' AS test;
SELECT o_url, o_header IS NOT NULL AS has_header FROM plexaridb._pdb_federated_auth('test_fed_auth');
SELECT convert_from(decode(substr(plexaridb._pdb_federated_auth_header('test_fed_auth'), 7), 'base64'), 'UTF8')
    AS presented;
-- the superuser sees alice's mapping, as PostgreSQL shows it every one,
-- but has no mapping of its own on that server and presents none
SELECT umoptions IS NOT NULL AS superuser_sees_options
FROM pg_user_mappings WHERE srvname = 'pdb_fed_test_fed_a';
SELECT plexaridb._pdb_federated_auth_header('test_fed_a') IS NULL AS superuser_presents_none;

SELECT 'credential: another role sees no options and presents none' AS test;
SET ROLE pdb_test_w675b;
SELECT usename, umoptions FROM pg_user_mappings WHERE srvname = 'pdb_fed_test_fed_a';
SELECT plexaridb._pdb_federated_auth_header('test_fed_a') IS NULL AS presents_none;
SELECT plexaridb._pdb_federated_auth_header('test_fed_neo4j');
RESET ROLE;

SELECT 'credential: a PUBLIC mapping serves a role with none, where PostgreSQL shows it' AS test;
CREATE USER MAPPING FOR PUBLIC SERVER pdb_fed_test_fed_a OPTIONS (user 'shared', password 'sharedpw');
SELECT convert_from(decode(substr(plexaridb._pdb_federated_auth_header('test_fed_a'), 7), 'base64'), 'UTF8')
    AS superuser_presents;
SET ROLE pdb_test_w675a;
SELECT convert_from(decode(substr(plexaridb._pdb_federated_auth_header('test_fed_a'), 7), 'base64'), 'UTF8')
    AS owner_presents_own;
RESET ROLE;
-- pg_user_mappings shows a PUBLIC mapping's options only to the server
-- owner's role and a superuser, so another role presents nothing
SET ROLE pdb_test_w675b;
SELECT plexaridb._pdb_federated_auth_header('test_fed_a') IS NULL AS presents_none;
RESET ROLE;

SELECT 'credential: never over plain http to another host' AS test;
SET ROLE pdb_test_w675a;
SELECT pdb_federated_connect('test_fed_plain', 'http://remote.example:7474', 'http', 'alice', 'alicepw');
SELECT plexaridb._pdb_federated_auth_header('test_fed_plain');
-- a host that only begins like this machine is another host
SELECT pdb_federated_connect('test_fed_near', 'http://127.0.0.1.remote.example:7474', 'http', 'alice', 'alicepw');
SELECT plexaridb._pdb_federated_auth_header('test_fed_near');
SELECT pdb_federated_connect('test_fed_near6', 'http://[::1].remote.example:7474', 'http', 'alice', 'alicepw');
SELECT plexaridb._pdb_federated_auth_header('test_fed_near6');
SELECT pdb_federated_connect('test_fed_loop', 'http://127.0.0.1:7474', 'http', 'alice', 'alicepw');
SELECT convert_from(decode(substr(plexaridb._pdb_federated_auth_header('test_fed_loop'), 7), 'base64'), 'UTF8')
    AS loopback_presented;
SELECT pdb_federated_connect('test_fed_nocred', 'http://remote.example:7474');
SELECT plexaridb._pdb_federated_auth_header('test_fed_nocred') IS NULL AS no_credential_no_header;
RESET ROLE;

-- ============================================================================
-- Section 4: pdb_federated_list
-- ============================================================================

SELECT 'list: only servers the caller may use, never their options' AS test;
SET ROLE pdb_test_w675a;
SELECT * FROM pdb_federated_list() WHERE source_name LIKE 'test_fed_%';
RESET ROLE;
SET ROLE pdb_test_w675b;
SELECT * FROM pdb_federated_list() WHERE source_name LIKE 'test_fed_%';
RESET ROLE;

-- ============================================================================
-- Section 5: pdb_federated_query without the http extension
-- ============================================================================
-- The request goes out only through the http extension.  Without it the
-- function refuses before it builds or sends anything, whatever other
-- extension is present: dblink is installed here, and no program runs and
-- no file is written in /tmp, for a superuser or for a role granted the
-- function.

SELECT 'query: refuses without the http extension, dblink present' AS test;
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS dblink;
RESET client_min_messages;
SELECT count(*) AS http_installed FROM pg_extension WHERE extname = 'http';
SELECT now() AS w676_t0 \gset
SELECT pdb_federated_query('test_fed_neo4j', 'MATCH (n) RETURN n LIMIT 5');

SELECT 'query: a granted role is refused the same way' AS test;
SET client_min_messages = warning;
DROP ROLE IF EXISTS pdb_test_w676;
RESET client_min_messages;
CREATE ROLE pdb_test_w676;
GRANT USAGE ON SCHEMA plexaridb TO pdb_test_w676;
GRANT EXECUTE ON FUNCTION pdb_federated_query(text, text) TO pdb_test_w676;
SET ROLE pdb_test_w676;
SELECT pdb_federated_query('test_fed_auth', 'RETURN 1');
RESET ROLE;

SELECT 'query: no result file was written' AS test;
SELECT (pg_stat_file('/tmp/pdb_federated_result.json', true)).modification IS NULL
    OR (pg_stat_file('/tmp/pdb_federated_result.json', true)).modification < :'w676_t0'::timestamptz
    AS no_new_file;
REVOKE ALL ON FUNCTION pdb_federated_query(text, text) FROM pdb_test_w676;
REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w676;
DROP ROLE pdb_test_w676;

SELECT 'query: nonexistent source raises error' AS test;
SELECT pdb_federated_query('nonexistent_source_xyz', 'MATCH (n) RETURN n');

-- ============================================================================
-- Section 6: pdb_federated_disconnect
-- ============================================================================

SELECT 'disconnect: removes the source, its mappings first' AS test;
SELECT pdb_federated_disconnect('test_fed_auth');
SELECT count(*) AS left_behind FROM pg_foreign_server WHERE srvname = 'pdb_fed_test_fed_auth';

SELECT 'disconnect: only the server owner may' AS test;
SET ROLE pdb_test_w675b;
SELECT pdb_federated_disconnect('test_fed_a');
RESET ROLE;
SET ROLE pdb_test_w675a;
SELECT pdb_federated_disconnect('test_fed_a');
RESET ROLE;
SELECT count(*) AS mappings_left FROM pg_user_mappings WHERE srvname = 'pdb_fed_test_fed_a';

SELECT 'disconnect: nonexistent source raises error' AS test;
SELECT pdb_federated_disconnect('nonexistent_source_xyz');

SELECT 'disconnect: remaining sources still present' AS test;
SELECT source_name FROM pdb_federated_list() WHERE source_name LIKE 'test_fed_%' ORDER BY 1;

-- ============================================================================
-- Cleanup
-- ============================================================================
SELECT pdb_federated_disconnect(source_name)
FROM pdb_federated_list() WHERE source_name LIKE 'test_fed_%' ORDER BY source_name;
REVOKE USAGE ON FOREIGN DATA WRAPPER plexaridb_federated FROM pdb_test_w675a;
REVOKE ALL ON SCHEMA plexaridb FROM pdb_test_w675a, pdb_test_w675b;
DROP ROLE pdb_test_w675a;
DROP ROLE pdb_test_w675b;
