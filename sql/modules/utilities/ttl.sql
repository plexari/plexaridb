-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0
--
-- ttl.sql -- Time to live: per-node and per-edge expiry, and the TTL policy table
-- search_security.sql enforces.

-- ============================================================================
-- TTL (Time-To-Live) Management
-- ============================================================================

CREATE OR REPLACE FUNCTION pdb_set_node_ttl(p_node_id bigint, p_ttl_seconds integer)
RETURNS void
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_expires timestamptz;
BEGIN
    v_expires := now() + (p_ttl_seconds || ' seconds')::interval;
    UPDATE pdb_nodes
    SET properties = COALESCE(properties, '{}'::jsonb) || jsonb_build_object('_ttl_expires', v_expires::text)
    WHERE node_id = p_node_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Node % not found', p_node_id;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_get_node_ttl(p_node_id bigint)
RETURNS timestamp
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (properties->>'_ttl_expires')::timestamp
    FROM pdb_nodes
    WHERE node_id = p_node_id;
$$;

CREATE OR REPLACE FUNCTION pdb_clear_node_ttl(p_node_id bigint)
RETURNS void
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    UPDATE pdb_nodes
    SET properties = properties - '_ttl_expires'
    WHERE node_id = p_node_id;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_set_edge_ttl(p_edge_id bigint, p_ttl_seconds integer)
RETURNS void
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_expires timestamptz;
BEGIN
    v_expires := now() + (p_ttl_seconds || ' seconds')::interval;
    UPDATE pdb_edges
    SET properties = COALESCE(properties, '{}'::jsonb) || jsonb_build_object('_ttl_expires', v_expires::text)
    WHERE edge_id = p_edge_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Edge % not found', p_edge_id;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_get_edge_ttl(p_edge_id bigint)
RETURNS timestamp
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT (properties->>'_ttl_expires')::timestamp
    FROM pdb_edges
    WHERE edge_id = p_edge_id;
$$;

CREATE OR REPLACE FUNCTION pdb_expire_ttl()
RETURNS integer
LANGUAGE plpgsql VOLATILE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_node_count integer;
    v_edge_count integer;
BEGIN
    DELETE FROM pdb_edges
    WHERE properties ? '_ttl_expires'
      AND (properties->>'_ttl_expires')::timestamptz < now();
    GET DIAGNOSTICS v_edge_count = ROW_COUNT;

    -- Incident edges of expiring nodes go first: a node an edge names
    -- refuses deletion.
    DELETE FROM pdb_edges e
    WHERE EXISTS (SELECT 1 FROM pdb_nodes n
                  WHERE n.properties ? '_ttl_expires'
                    AND (n.properties->>'_ttl_expires')::timestamptz < now()
                    AND (e.from_node = n.node_id OR e.to_node = n.node_id));
    DELETE FROM pdb_nodes
    WHERE properties ? '_ttl_expires'
      AND (properties->>'_ttl_expires')::timestamptz < now();
    GET DIAGNOSTICS v_node_count = ROW_COUNT;

    RETURN v_node_count + v_edge_count;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_list_ttl()
RETURNS TABLE(entity_type text, entity_id bigint, ttl_expires timestamptz)
LANGUAGE SQL STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT 'node'::text AS entity_type,
           node_id AS entity_id,
           (properties->>'_ttl_expires')::timestamptz AS ttl_expires
    FROM pdb_nodes
    WHERE properties ? '_ttl_expires'
    UNION ALL
    SELECT 'edge'::text AS entity_type,
           edge_id AS entity_id,
           (properties->>'_ttl_expires')::timestamptz AS ttl_expires
    FROM pdb_edges
    WHERE properties ? '_ttl_expires'
      -- Expiry is database-wide, so this lists every graph's relationships;
      -- a restricted caller is refused, since a relationship whose end is
      -- hidden would be listed.
      AND (SELECT plexaridb._pdb_scope_refuse_restricted('pdb_list_ttl'))
    ORDER BY ttl_expires;
$$;

-- ============================================================================

-- TTL (Time-To-Live) expiry for nodes and edges

-- ============================================================================

CREATE TABLE IF NOT EXISTS pdb_ttl_policies (
    policy_id SERIAL PRIMARY KEY,
    entity_type TEXT NOT NULL CHECK (entity_type IN ('node', 'edge')),
    label_filter TEXT,
    ttl_seconds INTEGER NOT NULL CHECK (ttl_seconds > 0),
    timestamp_property TEXT NOT NULL DEFAULT 'created_at',
    cascade_edges BOOLEAN NOT NULL DEFAULT TRUE,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT now()
);

CREATE OR REPLACE FUNCTION pdb_list_ttl_policies()
RETURNS TABLE(
    policy_id INTEGER,
    entity_type TEXT,
    label_filter TEXT,
    ttl_seconds INTEGER,
    timestamp_property TEXT,
    cascade_edges BOOLEAN,
    enabled BOOLEAN
)
LANGUAGE sql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT p.policy_id, p.entity_type, p.label_filter, p.ttl_seconds, p.timestamp_property, p.cascade_edges, p.enabled
    FROM pdb_ttl_policies p
    ORDER BY p.policy_id;
$$;

CREATE OR REPLACE FUNCTION pdb_run_ttl_cleanup(p_dry_run BOOLEAN DEFAULT FALSE)
RETURNS TABLE(policy_id INTEGER, entity_type TEXT, label_filter TEXT, expired_count BIGINT)
LANGUAGE plpgsql 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_policy RECORD;
    v_count BIGINT;
    v_cutoff TIMESTAMPTZ;
BEGIN
    FOR v_policy IN
        SELECT p.policy_id, p.entity_type, p.label_filter, p.ttl_seconds, p.timestamp_property, p.cascade_edges
        FROM pdb_ttl_policies p WHERE p.enabled
    LOOP
        v_cutoff := now() - (v_policy.ttl_seconds || ' seconds')::INTERVAL;
        v_count := 0;

        IF v_policy.entity_type = 'node' THEN
            IF p_dry_run THEN
                SELECT COUNT(*) INTO v_count
                FROM pdb_nodes
                WHERE (v_policy.label_filter IS NULL OR node_type = v_policy.label_filter)
                  AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff;
            ELSE
                IF v_policy.cascade_edges THEN
                    -- Delete edges connected to expired nodes first
                    WITH expired AS (
                        SELECT node_id FROM pdb_nodes
                        WHERE (v_policy.label_filter IS NULL OR node_type = v_policy.label_filter)
                          AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff
                    )
                    DELETE FROM pdb_edges
                    WHERE from_node IN (SELECT node_id FROM expired)
                       OR to_node IN (SELECT node_id FROM expired);
                END IF;
                WITH deleted AS (
                    DELETE FROM pdb_nodes
                    WHERE (v_policy.label_filter IS NULL OR node_type = v_policy.label_filter)
                      AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff
                    RETURNING node_id
                )
                SELECT COUNT(*) INTO v_count FROM deleted;
            END IF;
        ELSIF v_policy.entity_type = 'edge' THEN
            IF p_dry_run THEN
                SELECT COUNT(*) INTO v_count
                FROM pdb_edges
                WHERE (v_policy.label_filter IS NULL OR edge_type = v_policy.label_filter)
                  AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff;
            ELSE
                WITH deleted AS (
                    DELETE FROM pdb_edges
                    WHERE (v_policy.label_filter IS NULL OR edge_type = v_policy.label_filter)
                      AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff
                    RETURNING edge_id
                )
                SELECT COUNT(*) INTO v_count FROM deleted;
            END IF;
        END IF;

        policy_id := v_policy.policy_id;
        entity_type := v_policy.entity_type;
        label_filter := v_policy.label_filter;
        expired_count := v_count;
        RETURN NEXT;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION pdb_ttl_preview(p_policy_id INTEGER DEFAULT NULL)
RETURNS TABLE(policy_id INTEGER, entity_type TEXT, label_filter TEXT, would_expire BIGINT)
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_policy RECORD;
    v_count BIGINT;
    v_cutoff TIMESTAMPTZ;
BEGIN
    FOR v_policy IN
        SELECT p.policy_id, p.entity_type, p.label_filter, p.ttl_seconds, p.timestamp_property
        FROM pdb_ttl_policies p
        WHERE p.enabled AND (p_policy_id IS NULL OR p.policy_id = p_policy_id)
    LOOP
        v_cutoff := now() - (v_policy.ttl_seconds || ' seconds')::INTERVAL;

        IF v_policy.entity_type = 'node' THEN
            SELECT COUNT(*) INTO v_count FROM pdb_nodes
            WHERE (v_policy.label_filter IS NULL OR node_type = v_policy.label_filter)
              AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff;
        ELSE
            SELECT COUNT(*) INTO v_count FROM pdb_edges
            WHERE (v_policy.label_filter IS NULL OR edge_type = v_policy.label_filter)
              AND (properties->>v_policy.timestamp_property)::TIMESTAMPTZ < v_cutoff;
        END IF;

        policy_id := v_policy.policy_id;
        entity_type := v_policy.entity_type;
        label_filter := v_policy.label_filter;
        would_expire := v_count;
        RETURN NEXT;
    END LOOP;
END;
$$;
COMMENT ON FUNCTION pdb_list_ttl_policies() IS
'List all TTL policies.';
COMMENT ON FUNCTION pdb_run_ttl_cleanup(BOOLEAN) IS
'Run TTL cleanup. Set dry_run=true to preview. Cascade deletes connected edges.';
COMMENT ON FUNCTION pdb_ttl_preview(INTEGER) IS
'Preview how many entities would expire under current policies.';
