-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Regression test for Bolt+s TLS Connection Helpers
-- Tests pdb_bolt_tls_status, pdb_bolt_tls_setup_guide,
-- pdb_bolt_connection_string, pdb_bolt_tls_check,
-- pdb_bolt_custom_domain_config, pdb_bolt_connection_demo

-- Ensure extension is loaded
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- ============================================================================
-- 1. pdb_bolt_tls_status
-- ============================================================================

-- Basic call should return JSONB with bolt_server info
SELECT jsonb_typeof(pdb_bolt_tls_status()) = 'object' AS status_is_object;

-- Should contain bolt_server key with scheme info
SELECT pdb_bolt_tls_status()->'bolt_server'->>'default_port' = '7687' AS has_default_port;

-- Should contain scheme descriptions
SELECT pdb_bolt_tls_status()->'bolt_server'->'schemes' ? 'bolt+s' AS has_bolt_s_scheme;
SELECT pdb_bolt_tls_status()->'bolt_server'->'schemes' ? 'bolt' AS has_bolt_scheme;

-- Should contain TLS options reference
SELECT pdb_bolt_tls_status()->'bolt_server'->'tls_options' ? '--tls-cert' AS has_tls_cert_option;
SELECT pdb_bolt_tls_status()->'bolt_server'->'tls_options' ? '--tls-key' AS has_tls_key_option;

-- Should have postgresql_ssl section
SELECT pdb_bolt_tls_status() ? 'postgresql_ssl' AS has_pg_ssl;

-- Should have vs_neo4j comparison
SELECT pdb_bolt_tls_status() ? 'vs_neo4j' AS has_neo4j_comparison;

-- ============================================================================
-- 2. pdb_bolt_tls_setup_guide
-- ============================================================================

-- Let's Encrypt setup (default)
SELECT jsonb_typeof(pdb_bolt_tls_setup_guide('graph.example.com')) = 'object' AS letsencrypt_is_object;

-- Should return connection URI with bolt+s
SELECT pdb_bolt_tls_setup_guide('graph.example.com')->>'connection_uri'
    LIKE 'bolt+s://graph.example.com%' AS correct_uri;

-- Self-signed cert method
SELECT pdb_bolt_tls_setup_guide('graph.example.com', '{"cert_method": "self_signed"}'::jsonb)->>'scheme'
    = 'bolt+ssc' AS self_signed_scheme;

-- Custom cert method
SELECT pdb_bolt_tls_setup_guide('graph.example.com', '{"cert_method": "custom"}'::jsonb)->>'cert_method'
    = 'custom' AS custom_cert;

-- Custom port
SELECT pdb_bolt_tls_setup_guide('graph.example.com', '{"port": 7688}'::jsonb)->>'bolt_port'
    = '7688' AS custom_port;

-- Should have steps array
SELECT jsonb_array_length(pdb_bolt_tls_setup_guide('graph.example.com')->'steps') > 5
    AS has_multiple_steps;

-- mTLS option
SELECT (pdb_bolt_tls_setup_guide('graph.example.com', '{"mtls": true}'::jsonb)->>'mtls_enabled')::boolean
    AS mtls_enabled;

-- Should have vs_neo4j comparison
SELECT pdb_bolt_tls_setup_guide('graph.example.com') ? 'vs_neo4j' AS setup_has_comparison;

-- Error on empty domain
DO $$
BEGIN
    PERFORM pdb_bolt_tls_setup_guide('');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    -- Expected
    RAISE NOTICE 'OK: Empty domain rejected';
END;
$$;

-- Error on NULL domain
DO $$
BEGIN
    PERFORM pdb_bolt_tls_setup_guide(NULL);
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: NULL domain rejected';
END;
$$;

-- Error on invalid cert_method
DO $$
BEGIN
    PERFORM pdb_bolt_tls_setup_guide('example.com', '{"cert_method": "invalid"}'::jsonb);
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Invalid cert_method rejected';
END;
$$;

-- ============================================================================
-- 3. pdb_bolt_connection_string
-- ============================================================================

-- Basic call
SELECT jsonb_typeof(pdb_bolt_connection_string('graph.example.com')) = 'object' AS conn_is_object;

-- Should return correct URI
SELECT pdb_bolt_connection_string('graph.example.com')->>'connection_uri'
    = 'bolt+s://graph.example.com:7687' AS correct_default_uri;

-- Custom scheme
SELECT pdb_bolt_connection_string('graph.example.com', '{"scheme": "bolt+ssc"}'::jsonb)->>'scheme'
    = 'bolt+ssc' AS custom_scheme;

-- Should have driver snippets
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers' ? 'python' AS has_python;
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers' ? 'javascript' AS has_js;
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers' ? 'java' AS has_java;
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers' ? 'go' AS has_go;
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers' ? 'dotnet' AS has_dotnet;
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers' ? 'cypher_shell' AS has_cypher_shell;

-- Python snippet should contain the domain
SELECT pdb_bolt_connection_string('graph.example.com')->'drivers'->'python'->>'snippet'
    LIKE '%graph.example.com%' AS python_has_domain;

-- Should have scheme explanation
SELECT pdb_bolt_connection_string('graph.example.com') ? 'scheme_explanation' AS has_scheme_doc;

-- Should have troubleshooting
SELECT pdb_bolt_connection_string('graph.example.com') ? 'troubleshooting' AS has_troubleshooting;

-- Error on empty domain
DO $$
BEGIN
    PERFORM pdb_bolt_connection_string('');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Empty domain rejected for connection_string';
END;
$$;

-- ============================================================================
-- 4. pdb_bolt_tls_check
-- ============================================================================

-- Basic call
SELECT jsonb_typeof(pdb_bolt_tls_check('graph.example.com')) = 'object' AS check_is_object;

-- Should have checks array
SELECT jsonb_array_length(pdb_bolt_tls_check('graph.example.com')->'checks') >= 5 AS has_checks;

-- Should have diagnostic script
SELECT pdb_bolt_tls_check('graph.example.com') ? 'diagnostic_script' AS has_script;

-- Should have quick test command
SELECT pdb_bolt_tls_check('graph.example.com') ? 'quick_test' AS has_quick_test;

-- Custom port
SELECT pdb_bolt_tls_check('graph.example.com', 7688)->>'port' = '7688' AS check_custom_port;

-- Error on empty domain
DO $$
BEGIN
    PERFORM pdb_bolt_tls_check('');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Empty domain rejected for tls_check';
END;
$$;

-- ============================================================================
-- 5. pdb_bolt_custom_domain_config
-- ============================================================================

-- Basic call
SELECT jsonb_typeof(pdb_bolt_custom_domain_config('graph.example.com')) = 'object' AS config_is_object;

-- Should return correct connection URI
SELECT pdb_bolt_custom_domain_config('graph.example.com')->>'connection_uri'
    = 'bolt+s://graph.example.com:7687' AS config_correct_uri;

-- Should have deployment formats
SELECT pdb_bolt_custom_domain_config('graph.example.com')->'deployment' ? 'cli' AS has_cli;
SELECT pdb_bolt_custom_domain_config('graph.example.com')->'deployment' ? 'docker_run' AS has_docker;
SELECT pdb_bolt_custom_domain_config('graph.example.com')->'deployment' ? 'docker_compose' AS has_compose;
SELECT pdb_bolt_custom_domain_config('graph.example.com')->'deployment' ? 'kubernetes' AS has_k8s;
SELECT pdb_bolt_custom_domain_config('graph.example.com')->'deployment' ? 'env_file' AS has_env_file;

-- Should have health check
SELECT pdb_bolt_custom_domain_config('graph.example.com') ? 'health_check' AS has_health_check;

-- Should have cert renewal hook
SELECT pdb_bolt_custom_domain_config('graph.example.com') ? 'cert_renewal_hook' AS has_renewal_hook;

-- Should have vs_neo4j comparison
SELECT pdb_bolt_custom_domain_config('graph.example.com') ? 'vs_neo4j' AS config_has_comparison;

-- Custom config options
SELECT pdb_bolt_custom_domain_config('graph.example.com', '{"bolt_port": 7688}'::jsonb)->'ports'->>'bolt'
    = '7688' AS config_custom_port;

-- Metrics port: the ports map and the command line carry --metrics-port,
-- and no --http-port flag is emitted.
SELECT pdb_bolt_custom_domain_config('graph.example.com', '{"metrics_port": 8080}'::jsonb)->'ports'->>'metrics'
    = '8080' AS has_metrics_port;
SELECT position('--metrics-port 8080' IN
    pdb_bolt_custom_domain_config('graph.example.com', '{"metrics_port": 8080}'::jsonb)->'deployment'->>'cli') > 0
    AS cli_has_metrics_port;
SELECT position('--http-port' IN
    pdb_bolt_custom_domain_config('graph.example.com', '{"metrics_port": 8080}'::jsonb)->'deployment'->>'cli') = 0
    AS cli_has_no_http_port;
-- http_port is no option of the server: it is refused, naming the key,
-- rather than dropped.
SELECT pdb_bolt_custom_domain_config('graph.example.com', '{"metrics_port": 8080, "http_port": 8080}'::jsonb);

-- mTLS config
SELECT (pdb_bolt_custom_domain_config('graph.example.com',
    '{"mtls": true, "ca_path": "/etc/certs/ca.pem"}'::jsonb)->'tls'->>'mtls')::boolean
    AS mtls_configured;

-- Error on empty domain
DO $$
BEGIN
    PERFORM pdb_bolt_custom_domain_config('');
    RAISE EXCEPTION 'Should have raised error';
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'OK: Empty domain rejected for config';
END;
$$;

-- ============================================================================
-- 6. pdb_bolt_connection_demo
-- ============================================================================

-- Basic call with defaults
SELECT jsonb_typeof(pdb_bolt_connection_demo()) = 'object' AS demo_is_object;

-- Should have steps
SELECT jsonb_array_length(pdb_bolt_connection_demo()->'steps') >= 3 AS demo_has_steps;

-- Should have summary
SELECT pdb_bolt_connection_demo() ? 'summary' AS demo_has_summary;

-- Should have vs_neo4j
SELECT pdb_bolt_connection_demo() ? 'vs_neo4j' AS demo_has_comparison;

-- Custom domain
SELECT pdb_bolt_connection_demo('{"domain": "db.myapp.io"}'::jsonb)->>'domain'
    = 'db.myapp.io' AS demo_custom_domain;

-- Minimal demo (no drivers/deployment/troubleshooting)
SELECT jsonb_array_length(
    pdb_bolt_connection_demo('{"drivers": false, "deployment": false, "troubleshooting": false}'::jsonb)->'steps'
) = 2 AS minimal_demo_steps;

-- Full demo default has connection_uri
SELECT pdb_bolt_connection_demo()->>'connection_uri'
    LIKE 'bolt+s://%' AS demo_has_uri;
