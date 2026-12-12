-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility: apoc.create.* and apoc.merge.* procedures (graph writes)
-- ============================================================================
-- Set-returning functions backing CALL apoc.create.* / apoc.merge.*; the
-- Cypher engine maps CALL apoc.x.y(args) to SELECT * FROM apoc_x_y(args),
-- so OUT column names match the YIELD names exactly (node / rel / row, uuid).
--
-- Semantics verified against Neo4j 5.15 + APOC 5.15 (see
-- test/differential/cases/apoc-create-merge.json). Notable behaviors:
--   * create.node: null labels list => no labels; null elements in the
--     labels list are skipped; '' labels error; duplicate labels collapse;
--     null-valued properties are not stored.
--   * create.nodes applies ALL labels to every node; a null props element
--     creates a property-less node; a null props LIST errors.
--   * create.relationship: null/'' type errors; null props => {}; repeated
--     calls create parallel relationships.
--   * setProperty(.., null) removes the key; a null key errors.
--   * setProperties requires keys/values lists of equal, non-null size;
--     null values in the list remove/skip those keys.
--   * setLabels REPLACES all labels (empty list => label-less node); null
--     elements skipped; '' errors.  addLabels dedupes; removeLabels ignores
--     labels that are not present.
--   * merge.node needs >= 1 identifying property, all with non-null values;
--     a null/empty labels list merges on properties alone (matching nodes
--     with ANY labels); a null/'' element in the labels list errors;
--     onCreateProps may override ident values; null values in onCreate /
--     onMatch maps skip/remove those keys; ident values compare by
--     EQUALITY (lists must match exactly, not by containment).
--   * merge.relationship needs a non-empty type; an empty/null identProps
--     map matches ANY relationship of that type between the two endpoints.
--
-- Writes use the exact conventions of the Cypher engine: pdb_nodes gets
-- node_id from pdb_node_id_seq, node_type = first label (or '' when
-- label-less), node_labels = labels (or ARRAY['']), and the graph the
-- running statement writes (pdb_statement_graph_id: its USE, or
-- plexaridb.current_graph); pdb_edges gets edge_id from pdb_edge_id_seq
-- and the default weight, between two nodes of that graph.  The junction
-- rows (pdb_node_graphs / pdb_edge_scope) are maintained by the statement
-- triggers on those tables, same as for engine-created entities.
--
-- Entity (node/rel) arguments accept the engine's jsonb entity map (with
-- _id), a bare id, or a list of either.  The Cypher bridge renders entity
-- maps and lists as quoted JSON text and ids as bare integers, so the
-- entry points overload on (TEXT, ...) + (BIGINT, ...): an unknown literal
-- resolves to the TEXT overload (string category preference) while a bare
-- integer resolves to BIGINT.  A jsonb+bigint overload pair would be
-- ambiguous for unknown literals — do not "simplify" this to jsonb.

-- ---------- internal helpers ----------

-- Resolve one entity reference (jsonb map with _id, or a bare number) to
-- its id.  p_kind is 'node' or 'relationship' and is used both for error
-- messages and to reject cross-kind maps (a node map passed where a
-- relationship is required errors, mirroring APOC's "Can't convert ...").
CREATE OR REPLACE FUNCTION apoc__crm_one_id(p_ent jsonb, p_kind text)
RETURNS bigint
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    t text;
BEGIN
    IF p_ent IS NULL THEN
        RAISE EXCEPTION 'apoc: % argument may not be null', p_kind;
    END IF;
    t := jsonb_typeof(p_ent);
    IF t = 'number' THEN
        RETURN (p_ent #>> '{}')::bigint;
    ELSIF t = 'object' THEN
        IF p_kind = 'relationship' AND p_ent ? '_labels' THEN
            RAISE EXCEPTION 'apoc: cannot convert a node to a relationship';
        END IF;
        IF p_kind = 'node' AND p_ent ? '_type' THEN
            RAISE EXCEPTION 'apoc: cannot convert a relationship to a node';
        END IF;
        IF NOT p_ent ? '_id' THEN
            RAISE EXCEPTION 'apoc: map is not a % reference (missing _id)', p_kind;
        END IF;
        RETURN (p_ent ->> '_id')::bigint;
    END IF;
    RAISE EXCEPTION 'apoc: cannot interpret % value as a % reference', t, p_kind;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Resolve an entity spec (map | id | list of either) to an id array,
-- preserving list order.
CREATE OR REPLACE FUNCTION apoc__crm_ids(p_ent jsonb, p_kind text)
RETURNS bigint[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ids bigint[] := '{}';
    e jsonb;
    t text;
BEGIN
    IF p_ent IS NULL OR jsonb_typeof(p_ent) = 'null' THEN
        RAISE EXCEPTION 'apoc: % argument may not be null', p_kind;
    END IF;
    t := jsonb_typeof(p_ent);
    IF t = 'array' THEN
        FOR e IN SELECT value FROM jsonb_array_elements(p_ent) LOOP
            ids := ids || apoc__crm_one_id(e, p_kind);
        END LOOP;
        RETURN ids;
    END IF;
    RETURN ARRAY[apoc__crm_one_id(p_ent, p_kind)];
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- The Cypher bridge renders entity maps / lists as quoted JSON text.
CREATE OR REPLACE FUNCTION apoc__crm_parse_entity(p_t text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_t IS NULL THEN
        RETURN NULL;  -- apoc__crm_ids raises the null-entity error
    END IF;
    BEGIN
        RETURN p_t::jsonb;
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN others THEN
        RAISE EXCEPTION 'apoc: cannot interpret ''%'' as a graph entity reference', p_t;
    END;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- An ANY-typed property value rendered as text: Cypher lists/maps arrive
-- as their JSON serialization (leading '[' / '{'), plain strings as-is.
CREATE OR REPLACE FUNCTION apoc__crm_text_value(p_v text)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_v IS NULL THEN
        RETURN NULL;
    END IF;
    IF left(p_v, 1) IN ('[', '{') THEN
        BEGIN
            RETURN p_v::jsonb;
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN others THEN
            RETURN to_jsonb(p_v);
        END;
    END IF;
    RETURN to_jsonb(p_v);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Validate + normalize a labels list.  p_strict: merge semantics (null
-- elements error); otherwise create semantics (null elements skipped).
-- '' always errors (IllegalTokenName in Neo4j).  Dedupes, keeps order.
CREATE OR REPLACE FUNCTION apoc__crm_labels(p_labels jsonb, p_strict boolean)
RETURNS text[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res text[] := '{}';
    e jsonb;
    lbl text;
BEGIN
    IF p_labels IS NULL OR jsonb_typeof(p_labels) = 'null' THEN
        RETURN res;
    END IF;
    IF jsonb_typeof(p_labels) <> 'array' THEN
        RAISE EXCEPTION 'apoc: labels must be a list of strings';
    END IF;
    FOR e IN SELECT value FROM jsonb_array_elements(p_labels) LOOP
        IF jsonb_typeof(e) = 'null' THEN
            IF p_strict THEN
                RAISE EXCEPTION 'apoc: the list of label names may not contain any null or empty string values';
            END IF;
            CONTINUE;
        END IF;
        IF jsonb_typeof(e) <> 'string' THEN
            RAISE EXCEPTION 'apoc: labels must be strings';
        END IF;
        lbl := e #>> '{}';
        IF lbl = '' THEN
            RAISE EXCEPTION 'apoc: '''' is not a valid token name; token names cannot be empty';
        END IF;
        IF NOT (lbl = ANY (res)) THEN
            res := res || lbl;
        END IF;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- A user map naming one of the engine's own keys (pdb_engine_key) is
-- refused, as the Cypher writes refuse it: the listers hide those keys, so
-- a property stored under one would be invisible.
CREATE OR REPLACE FUNCTION apoc__crm_refuse_engine_keys(p_m jsonb)
RETURNS void
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    k text;
BEGIN
    IF p_m IS NULL OR jsonb_typeof(p_m) <> 'object' THEN
        RETURN;
    END IF;
    SELECT key INTO k FROM jsonb_object_keys(p_m) AS key
     WHERE pdb_engine_key(key) LIMIT 1;
    IF k IS NOT NULL THEN
        RAISE EXCEPTION 'apoc: property key "%" is one the engine manages', k
            USING ERRCODE = 'reserved_name',
                  HINT = 'The engine''s own keys are not listed by keys() or properties(); rename the property.';
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- A user's create map: an engine key refused, null-valued (top-level)
-- entries dropped; null/missing map => {}.
CREATE OR REPLACE FUNCTION apoc__crm_strip_nulls_top(p_m jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_m IS NULL OR jsonb_typeof(p_m) = 'null' THEN
        RETURN '{}'::jsonb;
    END IF;
    PERFORM apoc__crm_refuse_engine_keys(p_m);
    RETURN coalesce((SELECT jsonb_object_agg(key, value)
                       FROM jsonb_each(p_m)
                      WHERE jsonb_typeof(value) <> 'null'), '{}'::jsonb);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- The property values a write stores, checked as the Cypher writes check
-- them (write_prop_value_check): a node, a relationship or a path, at any
-- depth, by the builders' shape (_id with _labels; _id with _type, _start
-- and _end; a _path list), is no property value.  A map is, and so is a
-- nested map that merely names one of those keys.
CREATE OR REPLACE FUNCTION apoc__crm_check_props(p_props jsonb)
RETURNS void
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    k text;
    v jsonb;
BEGIN
    IF p_props IS NULL OR jsonb_typeof(p_props) <> 'object' THEN
        RETURN;
    END IF;
    FOR k, v IN SELECT key, value FROM jsonb_each(p_props) LOOP
        IF jsonb_path_exists(v, 'strict $.** ? ((exists(@."_id") && exists(@."_labels")) || '
                                '(exists(@."_id") && exists(@."_type") && exists(@."_start") && exists(@."_end")) || '
                                '@."_path".type() == "array")') THEN
            RAISE EXCEPTION 'apoc: property % cannot hold a node, a relationship or a path', k
                USING ERRCODE = 'datatype_mismatch';
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Apply an update map to a property map: null values remove the key,
-- everything else sets it (Cypher SET n += {..} semantics).
CREATE OR REPLACE FUNCTION apoc__crm_apply_props(p_base jsonb, p_updates jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    res jsonb := coalesce(p_base, '{}'::jsonb);
    k text;
    v jsonb;
BEGIN
    IF p_updates IS NULL OR jsonb_typeof(p_updates) = 'null' THEN
        RETURN res;
    END IF;
    PERFORM apoc__crm_check_props(p_updates);
    PERFORM apoc__crm_refuse_engine_keys(p_updates);
    FOR k, v IN SELECT key, value FROM jsonb_each(p_updates) LOOP
        IF jsonb_typeof(v) = 'null' THEN
            res := res - k;
        ELSE
            res := jsonb_set(res, ARRAY[k], v, true);
        END IF;
    END LOOP;
    RETURN res;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Engine-shaped YIELD values: a node is its property map plus _id/_labels,
-- a relationship is its property map plus _id/_start/_end/_type.  The ''
-- placeholder label of label-less nodes maps to an empty _labels list.
CREATE OR REPLACE FUNCTION apoc__crm_node_yield(p_id bigint)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(n.properties, '{}'::jsonb)
           || jsonb_build_object(
                '_id', n.node_id,
                '_labels', coalesce(
                    (SELECT jsonb_agg(u.l ORDER BY u.ord)
                       FROM unnest(n.node_labels) WITH ORDINALITY AS u(l, ord)
                      WHERE u.l <> ''),
                    '[]'::jsonb))
      FROM pdb_nodes n
     WHERE n.node_id = p_id;
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc__crm_rel_yield(p_id bigint)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(e.properties, '{}'::jsonb)
           || jsonb_build_object('_id', e.edge_id,
                                 '_start', e.from_node,
                                 '_end', e.to_node,
                                 '_type', e.edge_type)
      FROM pdb_edges e
     WHERE e.edge_id = p_id;
$$ LANGUAGE sql VOLATILE;

-- A copy of a relationship of the statement's graph between new ends, in
-- that graph: how a refactor moves a relationship, as APOC re-creates one
-- (a relationship's ends never change in place, so another graph that
-- holds the original keeps it).  NULL properties keep the original's.
CREATE OR REPLACE FUNCTION apoc__graph_copy_edge(p_id bigint, p_from bigint,
                                                 p_to bigint, p_props jsonb)
RETURNS bigint
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    e record;
    eid bigint;
BEGIN
    SELECT * INTO e FROM apoc__graph_edges ed WHERE ed.edge_id = p_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'apoc: relationship % is not in the current graph', p_id;
    END IF;
    eid := apoc__crm_insert_edge(p_from, p_to, e.edge_type,
                                 COALESCE(p_props, e.properties, '{}'::jsonb));
    UPDATE pdb_edges SET weight = e.weight
     WHERE edge_id = eid AND weight IS DISTINCT FROM e.weight;
    RETURN eid;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc__crm_insert_node(p_labels text[], p_props jsonb)
RETURNS bigint
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nid bigint := pdb_next_node_id();
    has_labels boolean := coalesce(array_length(p_labels, 1), 0) > 0;
BEGIN
    PERFORM pdb_assert_no_reserved_keys(p_props);
    PERFORM apoc__crm_check_props(p_props);
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties, graph_id)
    VALUES (nid,
            CASE WHEN has_labels THEN p_labels[1] ELSE '' END,
            CASE WHEN has_labels THEN p_labels ELSE ARRAY[''] END,
            coalesce(p_props, '{}'::jsonb),
            pdb_statement_graph_id());
    RETURN nid;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc__crm_insert_edge(p_from bigint, p_to bigint,
                                                 p_type text, p_props jsonb)
RETURNS bigint
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    g integer := pdb_statement_graph_id();
    eid bigint;
BEGIN
    PERFORM pdb_assert_no_reserved_keys(p_props);
    PERFORM apoc__crm_check_props(p_props);
    -- A relationship is a member of the graphs both its ends are in: one
    -- between nodes outside the statement's graph would be in none of it.
    IF NOT pdb_node_in_graph_id(p_from, g) OR NOT pdb_node_in_graph_id(p_to, g) THEN
        RAISE EXCEPTION 'apoc: cannot create a relationship between nodes % and %: both must be in the current graph',
            p_from, p_to;
    END IF;
    eid := pdb_next_edge_id();
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, graph_id)
    VALUES (eid, p_from, p_to, p_type, coalesce(p_props, '{}'::jsonb), g);
    RETURN eid;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- Apply a property-update map to each node / relationship id, yielding the
-- updated entities in input order.
CREATE OR REPLACE FUNCTION apoc__crm_update_nodes(p_ids bigint[], p_updates jsonb)
RETURNS SETOF jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nid bigint;
BEGIN
    FOREACH nid IN ARRAY p_ids LOOP
        UPDATE pdb_nodes
           SET properties = apoc__crm_apply_props(properties, p_updates),
               updated_at = now()
         WHERE node_id = nid;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'apoc: node with id % not found', nid;
        END IF;
        RETURN NEXT apoc__crm_node_yield(nid);
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc__crm_update_rels(p_ids bigint[], p_updates jsonb)
RETURNS SETOF jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    eid bigint;
BEGIN
    FOREACH eid IN ARRAY p_ids LOOP
        UPDATE pdb_edges
           SET properties = apoc__crm_apply_props(properties, p_updates)
         WHERE edge_id = eid;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'apoc: relationship with id % not found', eid;
        END IF;
        RETURN NEXT apoc__crm_rel_yield(eid);
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- Add / remove / replace labels on each node id.  The engine's label-less
-- placeholder ('') is stripped before the operation and restored when the
-- result is empty; node_type tracks the first label.
CREATE OR REPLACE FUNCTION apoc__crm_relabel_nodes(p_ids bigint[], p_labels text[],
                                                   p_mode text)
RETURNS SETOF jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nid bigint;
    cur text[];
    newl text[];
    lbl text;
BEGIN
    FOREACH nid IN ARRAY p_ids LOOP
        SELECT ARRAY(SELECT u.l
                       FROM unnest(n.node_labels) WITH ORDINALITY AS u(l, ord)
                      WHERE u.l <> ''
                      ORDER BY u.ord)
          INTO cur
          FROM pdb_nodes n WHERE n.node_id = nid;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'apoc: node with id % not found', nid;
        END IF;

        IF p_mode = 'add' THEN
            newl := cur;
            FOREACH lbl IN ARRAY p_labels LOOP
                IF NOT (lbl = ANY (newl)) THEN
                    newl := newl || lbl;
                END IF;
            END LOOP;
        ELSIF p_mode = 'remove' THEN
            newl := ARRAY(SELECT u.l
                            FROM unnest(cur) WITH ORDINALITY AS u(l, ord)
                           WHERE NOT (u.l = ANY (p_labels))
                           ORDER BY u.ord);
        ELSE  -- 'set'
            newl := p_labels;
        END IF;

        UPDATE pdb_nodes
           SET node_labels = CASE WHEN coalesce(array_length(newl, 1), 0) = 0
                                  THEN ARRAY[''] ELSE newl END,
               node_type   = CASE WHEN coalesce(array_length(newl, 1), 0) = 0
                                  THEN '' ELSE newl[1] END,
               updated_at  = now()
         WHERE node_id = nid;
        RETURN NEXT apoc__crm_node_yield(nid);
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- Shared cores for the property procedures (entity spec already as jsonb).
CREATE OR REPLACE FUNCTION apoc__crm_setprop_nodes(p_ent jsonb, p_key text, p_value jsonb)
RETURNS SETOF jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_key IS NULL THEN
        RAISE EXCEPTION 'apoc: null is not a valid token name; property keys cannot be null';
    END IF;
    RETURN QUERY SELECT * FROM apoc__crm_update_nodes(
        apoc__crm_ids(p_ent, 'node'),
        jsonb_build_object(p_key, coalesce(p_value, 'null'::jsonb)));
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc__crm_setprop_rels(p_ent jsonb, p_key text, p_value jsonb)
RETURNS SETOF jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_key IS NULL THEN
        RAISE EXCEPTION 'apoc: null is not a valid token name; property keys cannot be null';
    END IF;
    RETURN QUERY SELECT * FROM apoc__crm_update_rels(
        apoc__crm_ids(p_ent, 'relationship'),
        jsonb_build_object(p_key, coalesce(p_value, 'null'::jsonb)));
END;
$$ LANGUAGE plpgsql VOLATILE;

-- Zip keys/values lists into an update map (APOC errors on null lists or
-- different lengths; null values remove/skip the key).
CREATE OR REPLACE FUNCTION apoc__crm_zip_props(p_keys jsonb, p_vals jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    updates jsonb := '{}'::jsonb;
    i int;
    k text;
BEGIN
    IF p_keys IS NULL OR jsonb_typeof(p_keys) <> 'array'
       OR p_vals IS NULL OR jsonb_typeof(p_vals) <> 'array'
       OR jsonb_array_length(p_keys) <> jsonb_array_length(p_vals) THEN
        RAISE EXCEPTION 'apoc: keys and values lists have to be not null and of same size';
    END IF;
    FOR i IN 0 .. jsonb_array_length(p_keys) - 1 LOOP
        k := p_keys ->> i;
        IF k IS NULL THEN
            RAISE EXCEPTION 'apoc: null is not a valid token name; property keys cannot be null';
        END IF;
        updates := updates || jsonb_build_object(k, p_vals -> i);
    END LOOP;
    RETURN updates;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Keys list -> update map of removals.
CREATE OR REPLACE FUNCTION apoc__crm_removal_map(p_keys jsonb)
RETURNS jsonb
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    IF p_keys IS NULL OR jsonb_typeof(p_keys) <> 'array' THEN
        RAISE EXCEPTION 'apoc: keys list may not be null';
    END IF;
    RETURN coalesce((SELECT jsonb_object_agg(e #>> '{}', 'null'::jsonb)
                       FROM jsonb_array_elements(p_keys) e), '{}'::jsonb);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ---------- apoc.create.node / apoc.create.nodes ----------

CREATE OR REPLACE FUNCTION apoc_create_node(labels jsonb, props jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    larr text[] := apoc__crm_labels(labels, false);
    nid bigint;
BEGIN
    nid := apoc__crm_insert_node(larr, apoc__crm_strip_nulls_top(props));
    RETURN QUERY SELECT apoc__crm_node_yield(nid);
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_nodes(labels jsonb, props jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    larr text[] := apoc__crm_labels(labels, false);
    e jsonb;
    nid bigint;
BEGIN
    IF props IS NULL OR jsonb_typeof(props) <> 'array' THEN
        RAISE EXCEPTION 'apoc: props must be a non-null list of maps';
    END IF;
    FOR e IN SELECT value FROM jsonb_array_elements(props) LOOP
        IF jsonb_typeof(e) NOT IN ('object', 'null') THEN
            RAISE EXCEPTION 'apoc: props elements must be maps';
        END IF;
        nid := apoc__crm_insert_node(larr, apoc__crm_strip_nulls_top(
                   CASE WHEN jsonb_typeof(e) = 'object' THEN e ELSE NULL END));
        node := apoc__crm_node_yield(nid);
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.create.relationship ----------

CREATE OR REPLACE FUNCTION apoc_create_relationship(fromnode jsonb, reltype text,
                                                    props jsonb, tonode jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    fid bigint;
    tid bigint;
    eid bigint;
BEGIN
    IF reltype IS NULL THEN
        RAISE EXCEPTION 'apoc: a relationship type cannot have a null name';
    END IF;
    IF reltype = '' THEN
        RAISE EXCEPTION 'apoc: '''' is not a valid token name; token names cannot be empty';
    END IF;
    fid := apoc__crm_one_id(fromnode, 'node');
    tid := apoc__crm_one_id(tonode, 'node');
    eid := apoc__crm_insert_edge(fid, tid, reltype, apoc__crm_strip_nulls_top(props));
    RETURN QUERY SELECT apoc__crm_rel_yield(eid);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.create.setProperty ----------
-- The ANY value arrives as text (strings + JSON-rendered lists/maps + null),
-- numeric, or boolean depending on the literal; entities arrive as JSON
-- text (map/list) or a bare integer id.

CREATE OR REPLACE FUNCTION apoc_create_setproperty(nodes text, key text, value text)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_nodes(apoc__crm_parse_entity(nodes), key,
                                          apoc__crm_text_value(value));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setproperty(nodes text, key text, value numeric)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_nodes(apoc__crm_parse_entity(nodes), key,
                                          CASE WHEN value IS NULL THEN NULL
                                               ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setproperty(nodes text, key text, value boolean)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_nodes(apoc__crm_parse_entity(nodes), key,
                                          CASE WHEN value IS NULL THEN NULL
                                               ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setproperty(nodes bigint, key text, value text)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_nodes(to_jsonb(nodes), key,
                                          apoc__crm_text_value(value));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setproperty(nodes bigint, key text, value numeric)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_nodes(to_jsonb(nodes), key,
                                          CASE WHEN value IS NULL THEN NULL
                                               ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setproperty(nodes bigint, key text, value boolean)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_nodes(to_jsonb(nodes), key,
                                          CASE WHEN value IS NULL THEN NULL
                                               ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.create.setProperties ----------

CREATE OR REPLACE FUNCTION apoc_create_setproperties(nodes text, keys jsonb, "values" jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_nodes(
        apoc__crm_ids(apoc__crm_parse_entity(nodes), 'node'),
        apoc__crm_zip_props(keys, "values"));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setproperties(nodes bigint, keys jsonb, "values" jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_nodes(ARRAY[nodes],
                                         apoc__crm_zip_props(keys, "values"));
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.create.removeProperties ----------

CREATE OR REPLACE FUNCTION apoc_create_removeproperties(nodes text, keys jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_nodes(
        apoc__crm_ids(apoc__crm_parse_entity(nodes), 'node'),
        apoc__crm_removal_map(keys));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_removeproperties(nodes bigint, keys jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_nodes(ARRAY[nodes], apoc__crm_removal_map(keys));
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.create.setRelProperty / setRelProperties / removeRelProperties ----------

CREATE OR REPLACE FUNCTION apoc_create_setrelproperty(rels text, key text, value text)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_rels(apoc__crm_parse_entity(rels), key,
                                         apoc__crm_text_value(value));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperty(rels text, key text, value numeric)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_rels(apoc__crm_parse_entity(rels), key,
                                         CASE WHEN value IS NULL THEN NULL
                                              ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperty(rels text, key text, value boolean)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_rels(apoc__crm_parse_entity(rels), key,
                                         CASE WHEN value IS NULL THEN NULL
                                              ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperty(rels bigint, key text, value text)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_rels(to_jsonb(rels), key,
                                         apoc__crm_text_value(value));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperty(rels bigint, key text, value numeric)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_rels(to_jsonb(rels), key,
                                         CASE WHEN value IS NULL THEN NULL
                                              ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperty(rels bigint, key text, value boolean)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_setprop_rels(to_jsonb(rels), key,
                                         CASE WHEN value IS NULL THEN NULL
                                              ELSE to_jsonb(value) END);
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperties(rels text, keys jsonb, "values" jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_rels(
        apoc__crm_ids(apoc__crm_parse_entity(rels), 'relationship'),
        apoc__crm_zip_props(keys, "values"));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setrelproperties(rels bigint, keys jsonb, "values" jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_rels(ARRAY[rels], apoc__crm_zip_props(keys, "values"));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_removerelproperties(rels text, keys jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_rels(
        apoc__crm_ids(apoc__crm_parse_entity(rels), 'relationship'),
        apoc__crm_removal_map(keys));
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_removerelproperties(rels bigint, keys jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_update_rels(ARRAY[rels], apoc__crm_removal_map(keys));
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.create.addLabels / removeLabels / setLabels ----------

CREATE OR REPLACE FUNCTION apoc_create_addlabels(nodes text, labels jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_relabel_nodes(
        apoc__crm_ids(apoc__crm_parse_entity(nodes), 'node'),
        apoc__crm_labels(labels, false), 'add');
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_addlabels(nodes bigint, labels jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_relabel_nodes(ARRAY[nodes],
                                          apoc__crm_labels(labels, false), 'add');
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_removelabels(nodes text, labels jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_relabel_nodes(
        apoc__crm_ids(apoc__crm_parse_entity(nodes), 'node'),
        apoc__crm_labels(labels, false), 'remove');
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_removelabels(nodes bigint, labels jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_relabel_nodes(ARRAY[nodes],
                                          apoc__crm_labels(labels, false), 'remove');
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setlabels(nodes text, labels jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_relabel_nodes(
        apoc__crm_ids(apoc__crm_parse_entity(nodes), 'node'),
        apoc__crm_labels(labels, false), 'set');
$$ LANGUAGE sql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_create_setlabels(nodes bigint, labels jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__crm_relabel_nodes(ARRAY[nodes],
                                          apoc__crm_labels(labels, false), 'set');
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.create.uuids ----------

CREATE OR REPLACE FUNCTION apoc_create_uuids(cnt bigint)
RETURNS TABLE("row" bigint, uuid text)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT g, gen_random_uuid()::text
      FROM generate_series(0, coalesce(cnt, 0) - 1) g;
$$ LANGUAGE sql VOLATILE;

-- ---------- MERGE's lock, for the MERGE paths written in SQL ----------
--
-- The lock a Cypher MERGE of the same pattern takes (cypher_merge_lock.c):
-- the labels in any order, the properties by value, a relationship's
-- endpoints either way round, in the statement's graph (pdb_statement_graph_id:
-- its USE, or plexaridb.current_graph).  With creating, also
-- what a MERGE that creates does: under REPEATABLE READ or SERIALIZABLE a
-- serialization failure if another transaction created the pattern where
-- the snapshot cannot see it, and the record of the creation at commit.
-- Returns that graph's id: the graph to match and create in.
-- EXECUTE stays with PUBLIC: a tenant's apoc.merge needs it, and taking a
-- merge lock grants nothing a MERGE could not already do.

CREATE OR REPLACE FUNCTION pdb_merge_lock_node(labels text[], props jsonb,
                                               creating boolean DEFAULT false)
RETURNS integer
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_merge_lock_node'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_merge_lock_node(text[], jsonb, boolean) IS
'Take the lock a MERGE of the node pattern takes, in the statement''s graph; with creating, refuse a creation the transaction''s snapshot cannot see and record it. Returns the graph id.';

CREATE OR REPLACE FUNCTION pdb_merge_lock_relationship(start_id bigint, end_id bigint,
                                                       rel_type text, props jsonb,
                                                       creating boolean DEFAULT false)
RETURNS integer
SET search_path = plexaridb, pg_catalog, pg_temp
AS 'MODULE_PATHNAME', 'pdb_merge_lock_relationship'
LANGUAGE C VOLATILE;

COMMENT ON FUNCTION pdb_merge_lock_relationship(bigint, bigint, text, jsonb, boolean) IS
'Take the lock a MERGE of the relationship pattern takes (its endpoints either way round), in the statement''s graph; with creating, refuse a creation the transaction''s snapshot cannot see and record it. Returns the graph id.';

-- ---------- apoc.merge.node / apoc.merge.node.eager ----------

CREATE OR REPLACE FUNCTION apoc_merge_node(labels jsonb, identprops jsonb,
                                           oncreateprops jsonb DEFAULT '{}'::jsonb,
                                           onmatchprops jsonb DEFAULT '{}'::jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    larr text[];
    mids bigint[];
    nid bigint;
    k text;
    v jsonb;
BEGIN
    larr := apoc__crm_labels(labels, true);
    IF identprops IS NULL OR jsonb_typeof(identprops) <> 'object'
       OR identprops = '{}'::jsonb THEN
        RAISE EXCEPTION 'apoc: you need to supply at least one identifying property for a merge';
    END IF;
    PERFORM apoc__crm_refuse_engine_keys(identprops);
    FOR k, v IN SELECT key, value FROM jsonb_each(identprops) LOOP
        IF jsonb_typeof(v) = 'null' THEN
            RAISE EXCEPTION 'apoc: cannot merge a node because of null property value for ''%''', k;
        END IF;
    END LOOP;

    -- The lock a Cypher MERGE of the pattern takes, in the statement's graph.
    PERFORM pdb_merge_lock_node(larr, identprops);

    -- Ident values compare by equality (NOT jsonb containment: containment
    -- would wrongly match list values by subset).  An empty labels list
    -- merges on properties alone, matching nodes with any labels.
    SELECT array_agg(n.node_id ORDER BY n.node_id) INTO mids
      FROM apoc__graph_nodes n
     WHERE true
       AND (coalesce(array_length(larr, 1), 0) = 0 OR n.node_labels @> larr)
       AND NOT EXISTS (SELECT 1 FROM jsonb_each(identprops) ie
                        WHERE (n.properties -> ie.key) IS DISTINCT FROM ie.value);

    IF mids IS NOT NULL THEN
        RETURN QUERY SELECT * FROM apoc__crm_update_nodes(mids, onmatchprops);
    ELSE
        PERFORM pdb_merge_lock_node(larr, identprops, true);
        nid := apoc__crm_insert_node(larr,
                   apoc__crm_apply_props(identprops, oncreateprops));
        RETURN QUERY SELECT apoc__crm_node_yield(nid);
    END IF;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_merge_node_eager(labels jsonb, identprops jsonb,
                                                 oncreateprops jsonb DEFAULT '{}'::jsonb,
                                                 onmatchprops jsonb DEFAULT '{}'::jsonb)
RETURNS TABLE(node jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc_merge_node(labels, identprops, oncreateprops, onmatchprops);
$$ LANGUAGE sql VOLATILE;

-- ---------- apoc.merge.relationship / apoc.merge.relationship.eager ----------

CREATE OR REPLACE FUNCTION apoc_merge_relationship(startnode jsonb, reltype text,
                                                   identprops jsonb,
                                                   oncreateprops jsonb,
                                                   endnode jsonb,
                                                   onmatchprops jsonb DEFAULT '{}'::jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    sid bigint;
    tid bigint;
    ident jsonb;
    mids bigint[];
    eid bigint;
    k text;
    v jsonb;
BEGIN
    IF reltype IS NULL OR reltype = '' THEN
        RAISE EXCEPTION 'apoc: it is not possible to merge a relationship without a relationship type';
    END IF;
    sid := apoc__crm_one_id(startnode, 'node');
    tid := apoc__crm_one_id(endnode, 'node');

    -- Unlike merge.node, an empty/null identProps map is allowed and
    -- matches any relationship of the type between the two endpoints.
    IF identprops IS NULL OR jsonb_typeof(identprops) = 'null' THEN
        ident := '{}'::jsonb;
    ELSIF jsonb_typeof(identprops) <> 'object' THEN
        RAISE EXCEPTION 'apoc: identProps must be a map';
    ELSE
        ident := identprops;
    END IF;
    PERFORM apoc__crm_refuse_engine_keys(ident);
    FOR k, v IN SELECT key, value FROM jsonb_each(ident) LOOP
        IF jsonb_typeof(v) = 'null' THEN
            RAISE EXCEPTION 'apoc: cannot merge a relationship because of null property value for ''%''', k;
        END IF;
    END LOOP;

    -- The lock a Cypher MERGE of the pattern takes, in the statement's graph.
    PERFORM pdb_merge_lock_relationship(sid, tid, reltype, ident);

    SELECT array_agg(e.edge_id ORDER BY e.edge_id) INTO mids
      FROM apoc__graph_edges e
     WHERE true
       AND e.from_node = sid
       AND e.to_node = tid
       AND e.edge_type = reltype
       AND NOT EXISTS (SELECT 1 FROM jsonb_each(ident) ie
                        WHERE (e.properties -> ie.key) IS DISTINCT FROM ie.value);

    IF mids IS NOT NULL THEN
        RETURN QUERY SELECT * FROM apoc__crm_update_rels(mids, onmatchprops);
    ELSE
        PERFORM pdb_merge_lock_relationship(sid, tid, reltype, ident, true);
        eid := apoc__crm_insert_edge(sid, tid, reltype,
                   apoc__crm_apply_props(ident, oncreateprops));
        RETURN QUERY SELECT apoc__crm_rel_yield(eid);
    END IF;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_merge_relationship_eager(startnode jsonb, reltype text,
                                                         identprops jsonb,
                                                         oncreateprops jsonb,
                                                         endnode jsonb,
                                                         onmatchprops jsonb DEFAULT '{}'::jsonb)
RETURNS TABLE(rel jsonb)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc_merge_relationship(startnode, reltype, identprops,
                                          oncreateprops, endnode, onmatchprops);
$$ LANGUAGE sql VOLATILE;
