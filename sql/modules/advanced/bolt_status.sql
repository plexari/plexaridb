-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- bolt_status.sql
--
-- Apache 2.0, part of the core extension (not the enterprise add-on).
--
-- =============================================================================

-- ============================================================================
-- Bolt+s TLS Connection Helpers
--
-- Certificate setup, driver configuration, and connectivity diagnostics for
-- bolt+s:// (Bolt over TLS) on custom domains.
--
-- pdb_bolt_tls_status(), pdb_bolt_tls_setup_guide(), pdb_bolt_connection_string(),
-- pdb_bolt_tls_check() and pdb_bolt_custom_domain_config() are defined in
-- sql/extension/010_sql_functions.sql; this file adds the self-contained demo.
-- ============================================================================

-- ============================================================================
-- pdb_bolt_connection_demo — Self-contained demo
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_bolt_connection_demo(
    options JSONB DEFAULT '{}'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    demo_domain TEXT;
    show_drivers BOOLEAN;
    show_deployment BOOLEAN;
    show_troubleshooting BOOLEAN;
    result JSONB;
    steps JSONB := '[]'::jsonb;
    step_num INTEGER := 1;
    tls_status JSONB;
    setup_guide JSONB;
    conn_strings JSONB;
    tls_checks JSONB;
    domain_config JSONB;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['domain', 'drivers', 'deployment', 'troubleshooting']);
    demo_domain := COALESCE(options->>'domain', 'graph.example.com');
    show_drivers := COALESCE((options->>'drivers')::boolean, true);
    show_deployment := COALESCE((options->>'deployment')::boolean, true);
    show_troubleshooting := COALESCE((options->>'troubleshooting')::boolean, true);

    -- Step 1: TLS Status
    tls_status := pdb_bolt_tls_status();
    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', 'Current TLS Status',
        'description', 'Check what TLS capabilities are available',
        'result', tls_status
    ));
    step_num := step_num + 1;

    -- Step 2: Setup Guide
    setup_guide := pdb_bolt_tls_setup_guide(demo_domain, '{"cert_method": "letsencrypt"}'::jsonb);
    steps := steps || jsonb_build_array(jsonb_build_object(
        'step', step_num,
        'title', format('TLS Setup Guide for %s', demo_domain),
        'description', 'Step-by-step instructions to enable bolt+s:// on your domain',
        'connection_uri', setup_guide->>'connection_uri',
        'total_setup_steps', setup_guide->'total_steps',
        'steps_preview', (
            SELECT jsonb_agg(s->'title')
            FROM jsonb_array_elements(setup_guide->'steps') AS s
        )
    ));
    step_num := step_num + 1;

    -- Step 3: Driver Connection Strings
    IF show_drivers THEN
        conn_strings := pdb_bolt_connection_string(demo_domain);
        steps := steps || jsonb_build_array(jsonb_build_object(
            'step', step_num,
            'title', 'Driver Connection Examples',
            'description', 'Ready-to-use code snippets for every major Neo4j driver',
            'connection_uri', conn_strings->>'connection_uri',
            'available_drivers', (
                SELECT jsonb_agg(key)
                FROM jsonb_each(conn_strings->'drivers')
            ),
            'python_preview', (conn_strings->'drivers'->'python'->>'snippet')
        ));
        step_num := step_num + 1;
    END IF;

    -- Step 4: Deployment Config
    IF show_deployment THEN
        domain_config := pdb_bolt_custom_domain_config(demo_domain);
        steps := steps || jsonb_build_array(jsonb_build_object(
            'step', step_num,
            'title', 'Deployment Configuration',
            'description', 'Production deployment configs for CLI, Docker, and Kubernetes',
            'connection_uri', domain_config->>'connection_uri',
            'deployment_formats', ARRAY['cli', 'env_file', 'docker_run', 'docker_compose', 'kubernetes'],
            'health_check', domain_config->>'health_check'
        ));
        step_num := step_num + 1;
    END IF;

    -- Step 5: Troubleshooting
    IF show_troubleshooting THEN
        tls_checks := pdb_bolt_tls_check(demo_domain);
        steps := steps || jsonb_build_array(jsonb_build_object(
            'step', step_num,
            'title', 'TLS Troubleshooting',
            'description', 'Diagnostic checks and common issue resolution',
            'checks_count', jsonb_array_length(tls_checks->'checks'),
            'quick_test', tls_checks->>'quick_test',
            'diagnostic_script_available', true
        ));
        step_num := step_num + 1;
    END IF;

    result := jsonb_build_object(
        'demo', 'Bolt+s TLS Connection on Custom Domain',
        'domain', demo_domain,
        'connection_uri', format('bolt+s://%s:7687', demo_domain),
        'steps', steps,
        'total_steps', step_num - 1,
        'summary', jsonb_build_object(
            'what', 'bolt+s:// enables encrypted Bolt protocol connections using TLS',
            'why', 'Production deployments need encryption — especially on custom domains accessible over the internet',
            'how', 'PlexariDB''s Bolt server supports full TLS with just --tls-cert and --tls-key flags',
            'key_functions', ARRAY[
                'pdb_bolt_tls_status() — Check current TLS configuration',
                'pdb_bolt_tls_setup_guide(domain) — Get setup instructions',
                'pdb_bolt_connection_string(domain) — Get driver snippets',
                'pdb_bolt_tls_check(domain) — Diagnose connection issues',
                'pdb_bolt_custom_domain_config(domain) — Get deployment configs'
            ]
        ),
        'vs_neo4j', jsonb_build_object(
            'neo4j', ARRAY[
                'TLS config split across neo4j.conf properties',
                'Requires Java keystore (PKCS12) for certificates',
                'keytool commands for cert import/export',
                'Separate bolt/https/cluster SSL policies',
                'Certificate directory structure required'
            ],
            'plexaridb', ARRAY[
                'Standard PEM files — same as Nginx/Apache/Traefik',
                'Two CLI flags: --tls-cert and --tls-key',
                'Works with Let''s Encrypt certs directly',
                'Single TLS config for both Bolt and the HTTP port',
                'No Java keytool, no keystore management'
            ],
            'verdict', 'PlexariDB uses the same PEM certificates as your web server. No Java keystore ceremony.'
        )
    );

    RETURN result;
END;
$$;
