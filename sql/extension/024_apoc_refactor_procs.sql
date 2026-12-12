-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Refactor Procedures
-- ============================================================================
-- Implements apoc.refactor.* so Cypher CALL/YIELD works seamlessly:
-- CALL apoc.refactor.x.y(...) maps to SELECT * FROM apoc_refactor_x_y(...).
--
-- Node arguments arrive as JSONB maps {<props>, "_id": id, "_labels": [..]};
-- relationship arguments as {<props>, "_id", "_start", "_end", "_type"}.
-- Lists of entities arrive as JSONB arrays of those maps.  Output node /
-- relationship columns reproduce the same shapes so the Bolt layer
-- materializes real Node / Relationship values.

-- ---------- helpers (internal, pdb_ prefix) ----------

-- Extract entity ids from a single entity map, a bare id number, or a
-- (possibly nested) list of either.  Order-preserving, keeps duplicates out.
CREATE OR REPLACE FUNCTION pdb_apoc_rf_ids(ent JSONB)
RETURNS BIGINT[]
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ids BIGINT[] := '{}';
    elem JSONB;
    one BIGINT;
BEGIN
    IF ent IS NULL OR jsonb_typeof(ent) = 'null' THEN
        RETURN ids;
    END IF;
    IF jsonb_typeof(ent) = 'array' THEN
        FOR elem IN SELECT e FROM jsonb_array_elements(ent) AS t(e) LOOP
            ids := ids || pdb_apoc_rf_ids(elem);
        END LOOP;
        RETURN ids;
    END IF;
    IF jsonb_typeof(ent) = 'object' THEN
        one := (ent->>'_id')::BIGINT;
    ELSIF jsonb_typeof(ent) = 'number' THEN
        one := (ent#>>'{}')::BIGINT;
    ELSE
        RETURN ids;
    END IF;
    IF one IS NOT NULL AND NOT (one = ANY(ids)) THEN
        ids := ids || one;
    END IF;
    RETURN ids;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Render a node row in the standard yield shape.
CREATE OR REPLACE FUNCTION pdb_apoc_rf_node(nid BIGINT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(n.properties, '{}'::jsonb)
           || jsonb_build_object('_id', n.node_id,
                                 '_labels', to_jsonb(n.node_labels))
    FROM pdb_nodes n WHERE n.node_id = nid;
$$ LANGUAGE sql STABLE;

-- Render an edge row in the standard yield shape.
CREATE OR REPLACE FUNCTION pdb_apoc_rf_rel(eid BIGINT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT COALESCE(e.properties, '{}'::jsonb)
           || jsonb_build_object('_id', e.edge_id,
                                 '_start', e.from_node,
                                 '_end', e.to_node,
                                 '_type', e.edge_type)
    FROM pdb_edges e WHERE e.edge_id = eid;
$$ LANGUAGE sql STABLE;

-- Resolve the merge strategy for one property key against a 'properties'
-- config that may be a single strategy string or a {key-or-regex: strategy}
-- map (exact key match first, then full-string regex match, APOC-style).
CREATE OR REPLACE FUNCTION pdb_apoc_rf_strategy(
    key TEXT, props_cfg JSONB, default_strategy TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    pat TEXT;
BEGIN
    IF props_cfg IS NULL OR jsonb_typeof(props_cfg) = 'null' THEN
        RETURN default_strategy;
    END IF;
    IF jsonb_typeof(props_cfg) = 'string' THEN
        RETURN props_cfg #>> '{}';
    END IF;
    IF jsonb_typeof(props_cfg) <> 'object' THEN
        RAISE EXCEPTION 'properties config must be a strategy name, a map of strategies or null, not %',
                        jsonb_typeof(props_cfg)
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF jsonb_typeof(props_cfg) = 'object' THEN
        IF props_cfg ? key THEN
            RETURN props_cfg ->> key;
        END IF;
        FOR pat IN SELECT k FROM jsonb_object_keys(props_cfg) AS t(k) LOOP
            BEGIN
                IF key ~ ('^(' || pat || ')$') THEN
                    RETURN props_cfg ->> pat;
                END IF;
            EXCEPTION WHEN invalid_regular_expression THEN
                CONTINUE;
            END;
        END LOOP;
    END IF;
    RETURN default_strategy;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Merge incoming properties into target per strategy:
--   discard            keep the target value, only add missing keys
--   overwrite|override incoming wins
--   combine            distinct values accumulate into a list
CREATE OR REPLACE FUNCTION pdb_apoc_rf_merge_props(
    target JSONB, incoming JSONB, props_cfg JSONB, default_strategy TEXT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    out_props JSONB := COALESCE(target, '{}'::jsonb);
    k TEXT;
    v JSONB;
    cur JSONB;
    arr JSONB;
    strat TEXT;
BEGIN
    PERFORM pdb_json_require(props_cfg, 'object', 'props_cfg');
    FOR k, v IN SELECT key, value
                FROM jsonb_each(COALESCE(incoming, '{}'::jsonb)) LOOP
        IF NOT out_props ? k THEN
            out_props := jsonb_set(out_props, ARRAY[k], v);
            CONTINUE;
        END IF;
        strat := lower(pdb_apoc_rf_strategy(k, props_cfg, default_strategy));
        IF strat = 'discard' THEN
            CONTINUE;
        ELSIF strat = 'combine' THEN
            cur := out_props -> k;
            IF cur = v THEN
                CONTINUE;
            END IF;
            IF jsonb_typeof(cur) = 'array' THEN
                arr := cur;
            ELSE
                arr := jsonb_build_array(cur);
            END IF;
            IF NOT arr @> jsonb_build_array(v) THEN
                arr := arr || jsonb_build_array(v);
            END IF;
            out_props := jsonb_set(out_props, ARRAY[k], arr);
        ELSE  -- overwrite / override
            out_props := jsonb_set(out_props, ARRAY[k], v);
        END IF;
    END LOOP;
    RETURN out_props;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Shared batch-statistics row for the apoc.refactor.rename.* procedures.
CREATE OR REPLACE FUNCTION pdb_apoc_rf_stats(total_ops BIGINT)
RETURNS TABLE (batches BIGINT, total BIGINT, "timeTaken" BIGINT,
               "committedOperations" BIGINT, "failedOperations" BIGINT,
               "failedBatches" BIGINT, retries BIGINT,
               "errorMessages" JSONB, batch JSONB, operations JSONB,
               constraints JSONB, indexes JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN total_ops > 0 THEN 1 ELSE 0 END::BIGINT,
           total_ops,
           0::BIGINT,
           total_ops,
           0::BIGINT,
           0::BIGINT,
           0::BIGINT,
           '{}'::jsonb,
           jsonb_build_object('total', CASE WHEN total_ops > 0 THEN 1 ELSE 0 END,
                              'errors', '{}'::jsonb,
                              'committed', CASE WHEN total_ops > 0 THEN 1 ELSE 0 END,
                              'failed', 0),
           jsonb_build_object('total', total_ops,
                              'errors', '{}'::jsonb,
                              'committed', total_ops,
                              'failed', 0),
           '[]'::jsonb,
           '[]'::jsonb;
$$ LANGUAGE sql IMMUTABLE;

-- ---------- apoc.refactor.cloneNodes ----------

CREATE OR REPLACE FUNCTION apoc_refactor_clonenodes(
    p_nodes JSONB,
    p_with_rels BOOLEAN DEFAULT false,
    p_skip_props JSONB DEFAULT '[]'
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nid BIGINT;
    new_id BIGINT;
    src RECORD;
    props JSONB;
    skip TEXT;
BEGIN
    FOREACH nid IN ARRAY pdb_apoc_rf_ids(p_nodes) LOOP
        SELECT * INTO src FROM apoc__graph_nodes n WHERE n.node_id = nid;
        IF NOT FOUND THEN
            input := nid; output := NULL;
            error := 'node not found: ' || nid;
            RETURN NEXT;
            CONTINUE;
        END IF;

        props := COALESCE(src.properties, '{}'::jsonb);
        IF p_skip_props IS NOT NULL
           AND jsonb_typeof(p_skip_props) = 'array' THEN
            FOR skip IN SELECT jsonb_array_elements_text(p_skip_props) LOOP
                props := props - skip;
            END LOOP;
        END IF;

        -- the clone is made in the statement's graph, with the
        -- relationships the source has there
        new_id := pdb_next_node_id();
        INSERT INTO pdb_nodes (node_id, node_type, node_labels,
                               properties, graph_id)
        VALUES (new_id, src.node_type, src.node_labels, props,
                pdb_statement_graph_id());

        IF p_with_rels THEN
            -- outgoing (self-loops become clone self-loops)
            PERFORM apoc__graph_copy_edge(e.edge_id, new_id,
                       CASE WHEN e.to_node = nid THEN new_id ELSE e.to_node END,
                       NULL)
            FROM apoc__graph_edges e WHERE e.from_node = nid
            ORDER BY e.edge_id;
            -- incoming (self-loops already handled above)
            PERFORM apoc__graph_copy_edge(e.edge_id, e.from_node, new_id, NULL)
            FROM apoc__graph_edges e WHERE e.to_node = nid AND e.from_node <> nid
            ORDER BY e.edge_id;
        END IF;

        input := nid;
        output := pdb_apoc_rf_node(new_id);
        error := NULL;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.mergeNodes ----------
-- Merges all nodes onto the FIRST node in the list: labels union, edges of
-- the other nodes are repointed to the target, properties merged per the
-- config 'properties' strategy (default: later nodes overwrite).  With
-- {mergeRels: true} parallel relationships of the same type between the
-- same endpoints are merged ('combine' property semantics).

CREATE OR REPLACE FUNCTION apoc_refactor_mergenodes(
    p_nodes JSONB,
    p_config JSONB DEFAULT '{}'
) RETURNS TABLE (node JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ids BIGINT[];
    target_id BIGINT;
    src_id BIGINT;
    src RECORD;
    t_props JSONB;
    t_labels TEXT[];
    props_cfg JSONB := COALESCE(p_config, '{}'::jsonb) -> 'properties';
    lbl TEXT;
    grp RECORD;
    keep RECORD;
    other RECORD;
    merged JSONB;
    i INT;
BEGIN
    ids := pdb_apoc_rf_ids(p_nodes);
    IF array_length(ids, 1) IS NULL THEN
        RETURN;
    END IF;
    target_id := ids[1];

    SELECT n.properties, n.node_labels INTO t_props, t_labels
    FROM apoc__graph_nodes n WHERE n.node_id = target_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mergeNodes: target node % not found', target_id;
    END IF;
    t_props := COALESCE(t_props, '{}'::jsonb);

    FOR i IN 2 .. COALESCE(array_length(ids, 1), 1) LOOP
        src_id := ids[i];
        IF src_id = target_id THEN
            CONTINUE;
        END IF;
        SELECT * INTO src FROM apoc__graph_nodes n WHERE n.node_id = src_id;
        IF NOT FOUND THEN
            CONTINUE;
        END IF;

        -- merge properties (default strategy: later nodes overwrite)
        t_props := pdb_apoc_rf_merge_props(
            t_props, COALESCE(src.properties, '{}'::jsonb),
            props_cfg, 'overwrite');

        -- union labels, preserving target order then encounter order
        FOREACH lbl IN ARRAY COALESCE(src.node_labels, '{}'::text[]) LOOP
            IF NOT (lbl = ANY(t_labels)) THEN
                t_labels := t_labels || lbl;
            END IF;
        END LOOP;

        -- move the source's relationships of the statement's graph onto
        -- the target (re-created there, as APOC does), then take the source
        -- out of the graph; another graph keeps what it holds
        PERFORM apoc__graph_copy_edge(e.edge_id,
                   CASE WHEN e.from_node = src_id THEN target_id ELSE e.from_node END,
                   CASE WHEN e.to_node = src_id THEN target_id ELSE e.to_node END,
                   NULL),
                apoc__graph_delete_edge(e.edge_id)
        FROM apoc__graph_edges e
        WHERE e.from_node = src_id OR e.to_node = src_id
        ORDER BY e.edge_id;

        PERFORM apoc__graph_delete_node(src_id);
    END LOOP;

    UPDATE pdb_nodes
    SET properties = t_props, node_labels = t_labels,
        node_type = COALESCE(t_labels[1], node_type)
    WHERE node_id = target_id;

    -- optional parallel-relationship merge on the surviving node
    IF lower(COALESCE(p_config ->> 'mergeRels', 'false')) = 'true' THEN
        FOR grp IN
            SELECT e.from_node, e.to_node, e.edge_type
            FROM apoc__graph_edges e
            WHERE e.from_node = target_id OR e.to_node = target_id
            GROUP BY e.from_node, e.to_node, e.edge_type
            HAVING count(*) > 1
        LOOP
            SELECT * INTO keep FROM apoc__graph_edges e
            WHERE e.from_node = grp.from_node AND e.to_node = grp.to_node
              AND e.edge_type = grp.edge_type
            ORDER BY e.edge_id LIMIT 1;
            merged := COALESCE(keep.properties, '{}'::jsonb);
            FOR other IN
                SELECT * FROM apoc__graph_edges e
                WHERE e.from_node = grp.from_node AND e.to_node = grp.to_node
                  AND e.edge_type = grp.edge_type
                  AND e.edge_id <> keep.edge_id
                ORDER BY e.edge_id
            LOOP
                merged := pdb_apoc_rf_merge_props(
                    merged, COALESCE(other.properties, '{}'::jsonb),
                    NULL, 'combine');
                PERFORM apoc__graph_delete_edge(other.edge_id);
            END LOOP;
            UPDATE pdb_edges SET properties = merged
            WHERE edge_id = keep.edge_id;
        END LOOP;
    END IF;

    node := pdb_apoc_rf_node(target_id);
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.mergeRelationships ----------
-- Keeps the FIRST relationship; properties of the rest merge into it
-- (default strategy 'combine'), then the rest are deleted.

CREATE OR REPLACE FUNCTION apoc_refactor_mergerelationships(
    p_rels JSONB,
    p_config JSONB DEFAULT '{}'
) RETURNS TABLE (rel JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ids BIGINT[];
    keep_id BIGINT;
    props JSONB;
    other RECORD;
    props_cfg JSONB := COALESCE(p_config, '{}'::jsonb) -> 'properties';
    i INT;
BEGIN
    ids := pdb_apoc_rf_ids(p_rels);
    IF array_length(ids, 1) IS NULL THEN
        RETURN;
    END IF;
    keep_id := ids[1];

    SELECT COALESCE(e.properties, '{}'::jsonb) INTO props
    FROM apoc__graph_edges e WHERE e.edge_id = keep_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'mergeRelationships: relationship % not found', keep_id;
    END IF;

    FOR i IN 2 .. COALESCE(array_length(ids, 1), 1) LOOP
        SELECT * INTO other FROM apoc__graph_edges e WHERE e.edge_id = ids[i];
        IF NOT FOUND THEN
            CONTINUE;
        END IF;
        props := pdb_apoc_rf_merge_props(
            props, COALESCE(other.properties, '{}'::jsonb),
            props_cfg, 'combine');
        PERFORM apoc__graph_delete_edge(ids[i]);
    END LOOP;

    UPDATE pdb_edges SET properties = props WHERE edge_id = keep_id;
    rel := pdb_apoc_rf_rel(keep_id);
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.setType ----------

CREATE OR REPLACE FUNCTION apoc_refactor_settype(
    p_rel JSONB,
    p_newtype TEXT
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    eid BIGINT;
BEGIN
    FOREACH eid IN ARRAY pdb_apoc_rf_ids(p_rel) LOOP
        UPDATE pdb_edges SET edge_type = p_newtype WHERE edge_id = eid;
        IF NOT FOUND THEN
            input := eid; output := NULL;
            error := 'relationship not found: ' || eid;
        ELSE
            input := eid; output := pdb_apoc_rf_rel(eid); error := NULL;
        END IF;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.invert ----------

CREATE OR REPLACE FUNCTION apoc_refactor_invert(
    p_rel JSONB
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    eid BIGINT;
BEGIN
    FOREACH eid IN ARRAY pdb_apoc_rf_ids(p_rel) LOOP
        UPDATE pdb_edges
        SET from_node = to_node, to_node = from_node
        WHERE edge_id = eid;
        IF NOT FOUND THEN
            input := eid; output := NULL;
            error := 'relationship not found: ' || eid;
        ELSE
            input := eid; output := pdb_apoc_rf_rel(eid); error := NULL;
        END IF;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.to / apoc.refactor.from ----------

CREATE OR REPLACE FUNCTION apoc_refactor_to(
    p_rel JSONB,
    p_endnode JSONB
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    eid BIGINT;
    nid BIGINT := (pdb_apoc_rf_ids(p_endnode))[1];
BEGIN
    FOREACH eid IN ARRAY pdb_apoc_rf_ids(p_rel) LOOP
        UPDATE pdb_edges SET to_node = nid WHERE edge_id = eid;
        IF NOT FOUND THEN
            input := eid; output := NULL;
            error := 'relationship not found: ' || eid;
        ELSE
            input := eid; output := pdb_apoc_rf_rel(eid); error := NULL;
        END IF;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION apoc_refactor_from(
    p_rel JSONB,
    p_newnode JSONB
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    eid BIGINT;
    nid BIGINT := (pdb_apoc_rf_ids(p_newnode))[1];
BEGIN
    FOREACH eid IN ARRAY pdb_apoc_rf_ids(p_rel) LOOP
        UPDATE pdb_edges SET from_node = nid WHERE edge_id = eid;
        IF NOT FOUND THEN
            input := eid; output := NULL;
            error := 'relationship not found: ' || eid;
        ELSE
            input := eid; output := pdb_apoc_rf_rel(eid); error := NULL;
        END IF;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.rename.label ----------
-- Optional nodes list scopes the rename; empty list means all nodes.  The
-- renames act on the statement graph's members only (apoc__graph_nodes /
-- apoc__graph_edges), as a MATCH in that graph would find them.

CREATE OR REPLACE FUNCTION apoc_refactor_rename_label(
    p_oldlabel TEXT,
    p_newlabel TEXT,
    p_nodes JSONB DEFAULT '[]'
) RETURNS TABLE (batches BIGINT, total BIGINT, "timeTaken" BIGINT,
                 "committedOperations" BIGINT, "failedOperations" BIGINT,
                 "failedBatches" BIGINT, retries BIGINT,
                 "errorMessages" JSONB, batch JSONB, operations JSONB,
                 constraints JSONB, indexes JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    scope BIGINT[] := pdb_apoc_rf_ids(p_nodes);
    n BIGINT;
BEGIN
    UPDATE pdb_nodes
    SET node_labels = array_replace(node_labels, p_oldlabel, p_newlabel),
        node_type = CASE WHEN node_type = p_oldlabel
                         THEN p_newlabel ELSE node_type END
    WHERE p_oldlabel = ANY(node_labels)
      AND (array_length(scope, 1) IS NULL OR node_id = ANY(scope))
      AND node_id IN (SELECT node_id FROM apoc__graph_nodes);
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN QUERY SELECT * FROM pdb_apoc_rf_stats(n);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.rename.type ----------

CREATE OR REPLACE FUNCTION apoc_refactor_rename_type(
    p_oldtype TEXT,
    p_newtype TEXT,
    p_rels JSONB DEFAULT '[]',
    p_config JSONB DEFAULT '{}'
) RETURNS TABLE (batches BIGINT, total BIGINT, "timeTaken" BIGINT,
                 "committedOperations" BIGINT, "failedOperations" BIGINT,
                 "failedBatches" BIGINT, retries BIGINT,
                 "errorMessages" JSONB, batch JSONB, operations JSONB,
                 constraints JSONB, indexes JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    scope BIGINT[] := pdb_apoc_rf_ids(p_rels);
    n BIGINT;
BEGIN
    UPDATE pdb_edges
    SET edge_type = p_newtype
    WHERE edge_type = p_oldtype
      AND (array_length(scope, 1) IS NULL OR edge_id = ANY(scope))
      AND edge_id IN (SELECT edge_id FROM apoc__graph_edges);
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN QUERY SELECT * FROM pdb_apoc_rf_stats(n);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.rename.nodeProperty ----------

CREATE OR REPLACE FUNCTION apoc_refactor_rename_nodeproperty(
    p_oldname TEXT,
    p_newname TEXT,
    p_nodes JSONB DEFAULT '[]',
    p_config JSONB DEFAULT '{}'
) RETURNS TABLE (batches BIGINT, total BIGINT, "timeTaken" BIGINT,
                 "committedOperations" BIGINT, "failedOperations" BIGINT,
                 "failedBatches" BIGINT, retries BIGINT,
                 "errorMessages" JSONB, batch JSONB, operations JSONB,
                 constraints JSONB, indexes JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    scope BIGINT[] := pdb_apoc_rf_ids(p_nodes);
    n BIGINT;
BEGIN
    UPDATE pdb_nodes
    SET properties = (properties - p_oldname)
                     || jsonb_build_object(p_newname, properties -> p_oldname)
    WHERE properties ? p_oldname
      AND (array_length(scope, 1) IS NULL OR node_id = ANY(scope))
      AND node_id IN (SELECT node_id FROM apoc__graph_nodes);
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN QUERY SELECT * FROM pdb_apoc_rf_stats(n);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.rename.typeProperty ----------

CREATE OR REPLACE FUNCTION apoc_refactor_rename_typeproperty(
    p_oldname TEXT,
    p_newname TEXT,
    p_rels JSONB DEFAULT '[]',
    p_config JSONB DEFAULT '{}'
) RETURNS TABLE (batches BIGINT, total BIGINT, "timeTaken" BIGINT,
                 "committedOperations" BIGINT, "failedOperations" BIGINT,
                 "failedBatches" BIGINT, retries BIGINT,
                 "errorMessages" JSONB, batch JSONB, operations JSONB,
                 constraints JSONB, indexes JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    scope BIGINT[] := pdb_apoc_rf_ids(p_rels);
    n BIGINT;
BEGIN
    UPDATE pdb_edges
    SET properties = (properties - p_oldname)
                     || jsonb_build_object(p_newname, properties -> p_oldname)
    WHERE properties ? p_oldname
      AND (array_length(scope, 1) IS NULL OR edge_id = ANY(scope))
      AND edge_id IN (SELECT edge_id FROM apoc__graph_edges);
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN QUERY SELECT * FROM pdb_apoc_rf_stats(n);
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.normalizeAsBoolean ----------
-- Property values found in trueValues become true, those in falseValues
-- become false, anything else is removed.  Accepts nodes, relationships,
-- or lists of either; yields nothing (void procedure).

CREATE OR REPLACE FUNCTION apoc_refactor_normalizeasboolean(
    p_entity JSONB,
    p_propertykey TEXT,
    p_truevalues JSONB DEFAULT '[]',
    p_falsevalues JSONB DEFAULT '[]'
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    elem JSONB;
    eid BIGINT;
    is_rel BOOLEAN;
    cur JSONB;
    new_props JSONB;
BEGIN
    IF p_entity IS NULL OR jsonb_typeof(p_entity) = 'null' THEN
        RETURN;
    END IF;
    FOR elem IN
        SELECT e FROM jsonb_array_elements(
            CASE WHEN jsonb_typeof(p_entity) = 'array'
                 THEN p_entity
                 ELSE jsonb_build_array(p_entity) END) AS t(e)
    LOOP
        IF jsonb_typeof(elem) <> 'object' OR NOT elem ? '_id' THEN
            CONTINUE;
        END IF;
        eid := (elem ->> '_id')::BIGINT;
        is_rel := elem ? '_start';

        IF is_rel THEN
            SELECT e.properties INTO cur FROM pdb_edges e
            WHERE e.edge_id = eid;
        ELSE
            SELECT n.properties INTO cur FROM pdb_nodes n
            WHERE n.node_id = eid;
        END IF;
        IF NOT FOUND OR cur IS NULL OR NOT cur ? p_propertykey THEN
            CONTINUE;
        END IF;

        IF COALESCE(p_truevalues, '[]'::jsonb)
               @> jsonb_build_array(cur -> p_propertykey) THEN
            new_props := jsonb_set(cur, ARRAY[p_propertykey], 'true'::jsonb);
        ELSIF COALESCE(p_falsevalues, '[]'::jsonb)
               @> jsonb_build_array(cur -> p_propertykey) THEN
            new_props := jsonb_set(cur, ARRAY[p_propertykey], 'false'::jsonb);
        ELSE
            new_props := cur - p_propertykey;
        END IF;

        IF is_rel THEN
            UPDATE pdb_edges SET properties = new_props WHERE edge_id = eid;
        ELSE
            UPDATE pdb_nodes SET properties = new_props WHERE node_id = eid;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.categorize ----------
-- Turns a property into a category node per distinct value: each source
-- node is linked to (or from) a node {label, targetKey: value}; copiedKeys
-- move from the source to the category node; sourceKey and copiedKeys are
-- removed from the source.  Yields nothing.

CREATE OR REPLACE FUNCTION apoc_refactor_categorize(
    p_sourcekey TEXT,
    p_reltype TEXT,
    p_outgoing BOOLEAN,
    p_label TEXT,
    p_targetkey TEXT,
    p_copiedkeys JSONB DEFAULT '[]',
    p_batchsize BIGINT DEFAULT 100000
) RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    src RECORD;
    cat_id BIGINT;
    cat_props JSONB;
    src_props JSONB;
    k TEXT;
BEGIN
    -- the statement graph's nodes, and its category nodes; a new category
    -- node and every link are made there
    FOR src IN
        SELECT n.node_id, n.properties
        FROM apoc__graph_nodes n
        WHERE n.properties ? p_sourcekey
          AND NOT (p_label = ANY(n.node_labels))
        ORDER BY n.node_id
    LOOP
        -- find-or-create the category node for this value
        SELECT n.node_id, n.properties INTO cat_id, cat_props
        FROM apoc__graph_nodes n
        WHERE p_label = ANY(n.node_labels)
          AND n.properties -> p_targetkey = src.properties -> p_sourcekey
        ORDER BY n.node_id LIMIT 1;
        IF NOT FOUND THEN
            cat_props := jsonb_build_object(
                p_targetkey, src.properties -> p_sourcekey);
            cat_id := apoc__crm_insert_node(ARRAY[p_label], cat_props);
        END IF;

        -- link source and category
        IF p_outgoing THEN
            PERFORM apoc__crm_insert_edge(src.node_id, cat_id, p_reltype, '{}'::jsonb);
        ELSE
            PERFORM apoc__crm_insert_edge(cat_id, src.node_id, p_reltype, '{}'::jsonb);
        END IF;

        -- move copiedKeys onto the category node, drop them + sourceKey
        src_props := src.properties - p_sourcekey;
        IF p_copiedkeys IS NOT NULL
           AND jsonb_typeof(p_copiedkeys) = 'array' THEN
            FOR k IN SELECT jsonb_array_elements_text(p_copiedkeys) LOOP
                IF src_props ? k THEN
                    cat_props := jsonb_set(cat_props, ARRAY[k],
                                           src_props -> k);
                    src_props := src_props - k;
                END IF;
            END LOOP;
            UPDATE pdb_nodes SET properties = cat_props
            WHERE node_id = cat_id;
        END IF;
        UPDATE pdb_nodes SET properties = src_props
        WHERE node_id = src.node_id;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.collapseNode ----------
-- Replaces each node with relationships between every incoming and every
-- outgoing neighbour; the new relationship carries incoming-rel, then
-- outgoing-rel, then node properties.

CREATE OR REPLACE FUNCTION apoc_refactor_collapsenode(
    p_nodes JSONB,
    p_reltype TEXT
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    nid BIGINT;
    node_rec RECORD;
    e_in RECORD;
    e_out RECORD;
    new_id BIGINT;
    emitted BOOLEAN;
BEGIN
    FOREACH nid IN ARRAY pdb_apoc_rf_ids(p_nodes) LOOP
        SELECT * INTO node_rec FROM apoc__graph_nodes n WHERE n.node_id = nid;
        IF NOT FOUND THEN
            input := nid; output := NULL;
            error := 'node not found: ' || nid;
            RETURN NEXT;
            CONTINUE;
        END IF;

        emitted := false;
        FOR e_in IN SELECT * FROM apoc__graph_edges e
                    WHERE e.to_node = nid AND e.from_node <> nid
                    ORDER BY e.edge_id LOOP
            FOR e_out IN SELECT * FROM apoc__graph_edges e
                         WHERE e.from_node = nid AND e.to_node <> nid
                         ORDER BY e.edge_id LOOP
                new_id := apoc__crm_insert_edge(e_in.from_node, e_out.to_node, p_reltype,
                        COALESCE(e_in.properties, '{}'::jsonb)
                        || COALESCE(e_out.properties, '{}'::jsonb)
                        || COALESCE(node_rec.properties, '{}'::jsonb));
                input := nid;
                output := pdb_apoc_rf_rel(new_id);
                error := NULL;
                RETURN NEXT;
                emitted := true;
            END LOOP;
        END LOOP;

        -- detach delete the collapsed node from the statement's graph
        PERFORM apoc__graph_delete_node(nid);

        IF NOT emitted THEN
            input := nid; output := NULL; error := NULL;
            RETURN NEXT;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.extractNode ----------
-- Replaces each relationship (a)-[r]->(b) with
-- (a)-[:inType]->(new {r props} :labels)-[:outType]->(b).

CREATE OR REPLACE FUNCTION apoc_refactor_extractnode(
    p_rels JSONB,
    p_labels JSONB,
    p_outtype TEXT,
    p_intype TEXT
) RETURNS TABLE (input BIGINT, output JSONB, error TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    eid BIGINT;
    e RECORD;
    lbls TEXT[];
    new_id BIGINT;
BEGIN
    SELECT COALESCE(array_agg(x), '{}'::text[]) INTO lbls
    FROM jsonb_array_elements_text(
        CASE WHEN p_labels IS NOT NULL AND jsonb_typeof(p_labels) = 'array'
             THEN p_labels ELSE '[]'::jsonb END) AS t(x);

    FOREACH eid IN ARRAY pdb_apoc_rf_ids(p_rels) LOOP
        SELECT * INTO e FROM apoc__graph_edges ed WHERE ed.edge_id = eid;
        IF NOT FOUND THEN
            input := eid; output := NULL;
            error := 'relationship not found: ' || eid;
            RETURN NEXT;
            CONTINUE;
        END IF;

        -- the new node and its two relationships in the statement's graph
        new_id := pdb_next_node_id();
        INSERT INTO pdb_nodes (node_id, node_type, node_labels,
                               properties, graph_id)
        VALUES (new_id, COALESCE(lbls[1], 'Node'), lbls,
                COALESCE(e.properties, '{}'::jsonb), pdb_statement_graph_id());

        PERFORM apoc__crm_insert_edge(e.from_node, new_id, p_intype, '{}'::jsonb);
        PERFORM apoc__crm_insert_edge(new_id, e.to_node, p_outtype, '{}'::jsonb);

        PERFORM apoc__graph_delete_edge(eid);

        input := eid;
        output := pdb_apoc_rf_node(new_id);
        error := NULL;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ---------- apoc.refactor.deleteAndReconnect ----------
-- Deletes the given nodes from a path and reconnects the severed ends.
-- relationshipSelectionStrategy: 'incoming' (default) keeps the rel on the
-- predecessor side, 'outgoing' keeps the successor side, 'merge' keeps the
-- predecessor rel with the successor rel's properties combined in.

CREATE OR REPLACE FUNCTION apoc_refactor_deleteandreconnect(
    p_path JSONB,
    p_nodes JSONB,
    p_config JSONB DEFAULT '{}'
) RETURNS TABLE (nodes JSONB, relationships JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    elems JSONB;
    path_nodes BIGINT[] := '{}';
    del_ids BIGINT[];
    strategy TEXT := lower(COALESCE(
        COALESCE(p_config, '{}'::jsonb) ->> 'relationshipSelectionStrategy',
        'incoming'));
    elem JSONB;
    d BIGINT;
    pos INT;
    prev_id BIGINT;
    next_id BIGINT;
    i INT;
    e_in RECORD;
    e_out RECORD;
    kept_rels BIGINT[] := '{}';
    out_nodes JSONB := '[]'::jsonb;
    out_rels JSONB := '[]'::jsonb;
    nid BIGINT;
    eid BIGINT;
BEGIN
    elems := CASE WHEN jsonb_typeof(p_path) = 'object'
                  THEN p_path -> '_path' ELSE p_path END;
    IF elems IS NULL OR jsonb_typeof(elems) <> 'array' THEN
        RAISE EXCEPTION 'deleteAndReconnect: argument is not a path';
    END IF;

    -- nodes sit at the even positions of the path element list
    FOR elem IN SELECT e FROM jsonb_array_elements(elems) AS t(e) LOOP
        IF jsonb_typeof(elem) = 'object' AND elem ? '_labels' THEN
            path_nodes := path_nodes || (elem ->> '_id')::BIGINT;
        END IF;
    END LOOP;
    del_ids := pdb_apoc_rf_ids(p_nodes);

    FOREACH d IN ARRAY del_ids LOOP
        pos := array_position(path_nodes, d);
        IF pos IS NULL THEN
            CONTINUE;
        END IF;

        -- nearest surviving neighbours along the path
        prev_id := NULL; next_id := NULL;
        FOR i IN REVERSE pos - 1 .. 1 LOOP
            IF NOT (path_nodes[i] = ANY(del_ids)) THEN
                prev_id := path_nodes[i]; EXIT;
            END IF;
        END LOOP;
        FOR i IN pos + 1 .. COALESCE(array_length(path_nodes, 1), 0) LOOP
            IF NOT (path_nodes[i] = ANY(del_ids)) THEN
                next_id := path_nodes[i]; EXIT;
            END IF;
        END LOOP;

        -- the kept relationship is re-created onto the surviving
        -- neighbour in the statement's graph (as APOC re-creates it), and
        -- the node then leaves that graph with its other relationships there
        IF prev_id IS NOT NULL AND next_id IS NOT NULL THEN
            SELECT * INTO e_in FROM apoc__graph_edges e
            WHERE (e.from_node = prev_id AND e.to_node = d)
               OR (e.from_node = d AND e.to_node = prev_id)
            ORDER BY e.edge_id LIMIT 1;
            SELECT * INTO e_out FROM apoc__graph_edges e
            WHERE (e.from_node = d AND e.to_node = next_id)
               OR (e.from_node = next_id AND e.to_node = d)
            ORDER BY e.edge_id LIMIT 1;

            IF strategy = 'outgoing' AND e_out.edge_id IS NOT NULL THEN
                kept_rels := kept_rels || apoc__graph_copy_edge(e_out.edge_id,
                    CASE WHEN e_out.from_node = d THEN prev_id ELSE e_out.from_node END,
                    CASE WHEN e_out.to_node = d THEN prev_id ELSE e_out.to_node END,
                    NULL);
            ELSIF e_in.edge_id IS NOT NULL THEN
                kept_rels := kept_rels || apoc__graph_copy_edge(e_in.edge_id,
                    CASE WHEN e_in.from_node = d THEN next_id ELSE e_in.from_node END,
                    CASE WHEN e_in.to_node = d THEN next_id ELSE e_in.to_node END,
                    CASE WHEN strategy = 'merge' AND e_out.edge_id IS NOT NULL
                         THEN pdb_apoc_rf_merge_props(
                                  COALESCE(e_in.properties, '{}'::jsonb),
                                  COALESCE(e_out.properties, '{}'::jsonb),
                                  NULL, 'combine')
                    END);
            END IF;
        END IF;

        PERFORM apoc__graph_delete_node(d);
    END LOOP;

    FOREACH nid IN ARRAY path_nodes LOOP
        IF NOT (nid = ANY(del_ids)) THEN
            out_nodes := out_nodes
                || jsonb_build_array(pdb_apoc_rf_node(nid));
        END IF;
    END LOOP;
    FOREACH eid IN ARRAY kept_rels LOOP
        IF EXISTS (SELECT 1 FROM apoc__graph_edges e WHERE e.edge_id = eid) THEN
            out_rels := out_rels
                || jsonb_build_array(pdb_apoc_rf_rel(eid));
        END IF;
    END LOOP;

    nodes := out_nodes;
    relationships := out_rels;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql VOLATILE;
