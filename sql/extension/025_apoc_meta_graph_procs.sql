-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- APOC Compatibility Procedures: apoc.meta.* / apoc.nodes.* / apoc.node.* /
-- apoc.neighbors.* / apoc.search.* / apoc.case / apoc.coll proc remainder
-- ============================================================================
-- CALL apoc.ns.proc(args) executes as SELECT * FROM apoc_ns_proc(args); OUT
-- column names (quoted, exact case) are the YIELD names.  Semantics probed
-- live against Neo4j 5.15 + APOC 5.15, including exact meta.stats map keys,
-- meta.data row shapes, the relationship-filter mini-language ('TYPE>',
-- '<TYPE', 'TYPE', '|' separated) and apoc.meta.cypher.type strings.
--
-- Bridge notes (verified):
--   * CALL context renders nodes/rels/lists/maps as JSON text literals that
--     coerce to JSONB; bare numbers render typed (use BIGINT params), bare
--     strings need TEXT params.  Never overload JSONB with BIGINT for the
--     same argument position: unknown JSON literals become ambiguous.
--   * Function-expression context adapts node arguments to the declared
--     parameter type, so JSONB-only signatures work there too.
--   * Node yield shape: {<props>, "_id": id, "_labels": [..]}; relationship
--     yield shape: {<props>, "_id", "_start", "_end", "_type"}.

-- ----------------------------------------------------------------------------
-- internal helpers (apoc__mg prefix: not part of the public APOC surface)
-- ----------------------------------------------------------------------------

-- Base Cypher type of a single jsonb value (no list element recursion).
CREATE OR REPLACE FUNCTION apoc__mg_cybase(v JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN v IS NULL THEN 'NULL'
        ELSE CASE jsonb_typeof(v)
            WHEN 'null'    THEN 'NULL'
            WHEN 'string'  THEN 'STRING'
            WHEN 'boolean' THEN 'BOOLEAN'
            WHEN 'number'  THEN
                CASE WHEN v::TEXT ~ '^-?[0-9]+$' THEN 'INTEGER' ELSE 'FLOAT' END
            WHEN 'array'   THEN 'LIST'
            WHEN 'object'  THEN
                CASE WHEN v ? '_id' AND v ? '_labels' THEN 'NODE'
                     WHEN v ? '_id' AND v ? '_type' AND v ? '_start' AND v ? '_end'
                          THEN 'RELATIONSHIP'
                     ELSE 'MAP' END
            ELSE 'ANY'
        END
    END;
$$ LANGUAGE sql IMMUTABLE;

-- Java-ish storage type names used by meta.nodeTypeProperties /
-- meta.relTypeProperties (String/Long/Double/Boolean + *Array).
CREATE OR REPLACE FUNCTION apoc__mg_javatype(v JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE apoc__mg_cybase(v)
        WHEN 'STRING'  THEN 'String'
        WHEN 'INTEGER' THEN 'Long'
        WHEN 'FLOAT'   THEN 'Double'
        WHEN 'BOOLEAN' THEN 'Boolean'
        WHEN 'MAP'     THEN 'Map'
        WHEN 'LIST'    THEN (
            SELECT CASE
                WHEN count(*) = 0 THEN 'AnyArray'
                WHEN count(*) = count(*) FILTER (WHERE t = 'INTEGER') THEN 'LongArray'
                WHEN count(*) = count(*) FILTER (WHERE t IN ('INTEGER','FLOAT')) THEN 'DoubleArray'
                WHEN count(*) = count(*) FILTER (WHERE t = 'STRING') THEN 'StringArray'
                WHEN count(*) = count(*) FILTER (WHERE t = 'BOOLEAN') THEN 'BooleanArray'
                ELSE 'AnyArray' END
            FROM (SELECT apoc__mg_cybase(e) AS t FROM jsonb_array_elements(v) e) s)
        ELSE NULL
    END;
$$ LANGUAGE sql IMMUTABLE;

-- Node ids from a node argument: a bare id number, a node map with _id, or a
-- (possibly nested) list of either.  Preserves input order.
CREATE OR REPLACE FUNCTION apoc__mg_node_ids(spec JSONB)
RETURNS SETOF BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    e JSONB;
BEGIN
    IF spec IS NULL THEN
        RETURN;
    END IF;
    CASE jsonb_typeof(spec)
        WHEN 'number' THEN
            RETURN NEXT (spec #>> '{}')::BIGINT;
        WHEN 'object' THEN
            IF spec ? '_id' THEN
                RETURN NEXT (spec ->> '_id')::BIGINT;
            END IF;
        WHEN 'array' THEN
            FOR e IN SELECT * FROM jsonb_array_elements(spec) LOOP
                RETURN QUERY SELECT * FROM apoc__mg_node_ids(e);
            END LOOP;
        WHEN 'string' THEN
            RETURN NEXT (spec #>> '{}')::BIGINT;
        ELSE
            NULL;
    END CASE;
    RETURN;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Bolt-packable node jsonb for a node id (NULL if the node does not exist).
CREATE OR REPLACE FUNCTION apoc__mg_node_json(nid BIGINT)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(n.properties, '{}'::jsonb)
           || jsonb_build_object(
                  '_id', n.node_id,
                  '_labels', to_jsonb(CASE WHEN n.node_labels = '{}'::text[]
                                           THEN ARRAY[n.node_type]
                                           ELSE n.node_labels END))
    FROM pdb_nodes n
    WHERE n.node_id = nid;
$$ LANGUAGE sql STABLE;

-- Parse the APOC relationship-filter mini-language: 'TYPE>' outgoing,
-- '<TYPE' incoming, 'TYPE' both, '>' / '<' any type, '|' separated.
-- Empty filter yields no rows (callers decide what empty means).
CREATE OR REPLACE FUNCTION apoc__mg_relfilter(filter TEXT)
RETURNS TABLE(rel_type TEXT, out_ok BOOLEAN, in_ok BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT NULLIF(btrim(tok, '<>'), '') AS rel_type,
           (tok LIKE '%>' OR tok NOT LIKE '<%') AS out_ok,
           (tok LIKE '<%' OR tok NOT LIKE '%>') AS in_ok
    FROM (SELECT btrim(t) AS tok
          FROM unnest(string_to_array(coalesce(filter, ''), '|')) t) s
    WHERE tok <> '';
$$ LANGUAGE sql IMMUTABLE;

-- Like apoc__mg_relfilter but an empty filter means "any type, both
-- directions" (semantics of apoc.nodes.connected / apoc.node.* functions).
CREATE OR REPLACE FUNCTION apoc__mg_relfilter_all(filter TEXT)
RETURNS TABLE(rel_type TEXT, out_ok BOOLEAN, in_ok BOOLEAN)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc__mg_relfilter(filter)
    UNION ALL
    SELECT NULL::TEXT, true, true
    WHERE coalesce(btrim(filter), '') = '';
$$ LANGUAGE sql IMMUTABLE;

-- Breadth-first search (BFS) over the statement graph's relationships,
-- honoring the relationship filter.  Emits each node once at its minimal
-- hop distance (start node excluded), up to max_dist hops.
-- Empty filter expands nothing (verified APOC behavior for apoc.neighbors).
CREATE OR REPLACE FUNCTION apoc__mg_bfs(start_id BIGINT, filter TEXT, max_dist BIGINT)
RETURNS TABLE(hop BIGINT, nid BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    visited  BIGINT[] := ARRAY[start_id];
    frontier BIGINT[] := ARRAY[start_id];
    nxt      BIGINT[];
    h        BIGINT := 0;
BEGIN
    IF start_id IS NULL OR coalesce(btrim(filter), '') = '' THEN
        RETURN;
    END IF;
    WHILE h < coalesce(max_dist, 1) LOOP
        h := h + 1;
        SELECT array_agg(DISTINCT t) INTO nxt FROM (
            SELECT e.to_node AS t
            FROM apoc__graph_edges e
            JOIN apoc__mg_relfilter(filter) f
              ON f.out_ok AND (f.rel_type IS NULL OR e.edge_type = f.rel_type)
            WHERE e.from_node = ANY(frontier)
            UNION
            SELECT e.from_node
            FROM apoc__graph_edges e
            JOIN apoc__mg_relfilter(filter) f
              ON f.in_ok AND (f.rel_type IS NULL OR e.edge_type = f.rel_type)
            WHERE e.to_node = ANY(frontier)
        ) s
        WHERE NOT (t = ANY(visited));
        EXIT WHEN nxt IS NULL OR cardinality(nxt) = 0;
        RETURN QUERY SELECT h, unnest(nxt);
        visited  := visited || nxt;
        frontier := nxt;
    END LOOP;
    RETURN;
END;
$$ LANGUAGE plpgsql STABLE;

-- Search comparator shared by the apoc.search.* procedures.
CREATE OR REPLACE FUNCTION apoc__mg_search_match(pv JSONB, op TEXT, val JSONB)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    o  TEXT := lower(btrim(coalesce(op, 'exact')));
    ps TEXT := pv #>> '{}';
    vs TEXT := val #>> '{}';
    numeric_cmp BOOLEAN := jsonb_typeof(pv) = 'number'
                           AND (jsonb_typeof(val) = 'number'
                                OR vs ~ '^-?[0-9]+(\.[0-9]+)?$');
BEGIN
    IF pv IS NULL OR jsonb_typeof(pv) = 'null' OR val IS NULL THEN
        RETURN false;
    END IF;
    RETURN CASE o
        WHEN 'exact'       THEN CASE WHEN numeric_cmp THEN ps::numeric = vs::numeric ELSE ps = vs END
        WHEN '='           THEN CASE WHEN numeric_cmp THEN ps::numeric = vs::numeric ELSE ps = vs END
        WHEN 'contains'    THEN position(vs IN ps) > 0
        WHEN 'starts with' THEN left(ps, length(vs)) = vs
        WHEN 'ends with'   THEN right(ps, length(vs)) = vs
        WHEN '<'           THEN CASE WHEN numeric_cmp THEN ps::numeric <  vs::numeric ELSE ps <  vs END
        WHEN '>'           THEN CASE WHEN numeric_cmp THEN ps::numeric >  vs::numeric ELSE ps >  vs END
        WHEN '<='          THEN CASE WHEN numeric_cmp THEN ps::numeric <= vs::numeric ELSE ps <= vs END
        WHEN '>='          THEN CASE WHEN numeric_cmp THEN ps::numeric >= vs::numeric ELSE ps >= vs END
        WHEN '<>'          THEN CASE WHEN numeric_cmp THEN ps::numeric <> vs::numeric ELSE ps <> vs END
        WHEN '!='          THEN CASE WHEN numeric_cmp THEN ps::numeric <> vs::numeric ELSE ps <> vs END
        ELSE false
    END;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Matching (node, property, value) triples for a labelPropertyMap, which maps
-- label -> property name or list of property names (JSON string also allowed).
CREATE OR REPLACE FUNCTION apoc__mg_search(lpm JSONB, op TEXT, val JSONB)
RETURNS TABLE(nid BIGINT, prop TEXT, pval JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH lp AS (
        SELECT CASE WHEN jsonb_typeof(lpm) = 'string'
                    THEN (lpm #>> '{}')::jsonb ELSE lpm END AS m
    ),
    pairs AS (
        SELECT je.key AS label, p #>> '{}' AS prop
        FROM lp,
             LATERAL jsonb_each(lp.m) je,
             LATERAL jsonb_array_elements(
                 CASE WHEN jsonb_typeof(je.value) = 'array'
                      THEN je.value ELSE jsonb_build_array(je.value) END) p
    )
    SELECT n.node_id, pairs.prop, n.properties -> pairs.prop
    FROM pairs
    JOIN apoc__graph_nodes n ON pairs.label = ANY(n.node_labels)
    WHERE n.properties ? pairs.prop
      AND apoc__mg_search_match(n.properties -> pairs.prop, op, val);
$$ LANGUAGE sql STABLE;

-- Typed projections for apoc.coll.elements.
CREATE OR REPLACE FUNCTION apoc__mg_es(v JSONB) RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN jsonb_typeof(v) = 'string' THEN v #>> '{}' END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_ei(v JSONB) RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN apoc__mg_cybase(v) = 'INTEGER' THEN (v #>> '{}')::BIGINT END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_ef(v JSONB) RETURNS DOUBLE PRECISION
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN apoc__mg_cybase(v) = 'FLOAT' THEN (v #>> '{}')::DOUBLE PRECISION END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_eb(v JSONB) RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN jsonb_typeof(v) = 'boolean' THEN (v #>> '{}')::BOOLEAN END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_el(v JSONB) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN jsonb_typeof(v) = 'array' THEN v END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_em(v JSONB) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN apoc__mg_cybase(v) = 'MAP' THEN v END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_en(v JSONB) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN apoc__mg_cybase(v) = 'NODE' THEN v END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc__mg_er(v JSONB) RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN apoc__mg_cybase(v) = 'RELATIONSHIP' THEN v END $$
LANGUAGE sql IMMUTABLE;

-- ----------------------------------------------------------------------------
-- apoc.meta.cypher.* functions + apoc.meta.nodes.count
-- ----------------------------------------------------------------------------

-- apoc.meta.cypher.type(value) — exact Neo4j type strings, including
-- 'LIST OF INTEGER', 'LIST OF LIST', 'LIST OF ANY' (mixed/empty/null
-- elements), 'NODE', 'RELATIONSHIP', 'NULL'.
CREATE OR REPLACE FUNCTION apoc_meta_cypher_type(val JSONB)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN val IS NULL OR jsonb_typeof(val) = 'null' THEN 'NULL'
        WHEN jsonb_typeof(val) <> 'array' THEN apoc__mg_cybase(val)
        ELSE (
            SELECT CASE
                WHEN count(*) = 0 THEN 'LIST OF ANY'
                WHEN count(DISTINCT t) = 1 AND min(t) = 'LIST' THEN 'LIST OF LIST'
                WHEN count(DISTINCT t) = 1 AND min(t) <> 'NULL' THEN 'LIST OF ' || min(t)
                ELSE 'LIST OF ANY' END
            FROM (SELECT apoc__mg_cybase(e) AS t
                  FROM jsonb_array_elements(val) e) s)
    END;
$$ LANGUAGE sql IMMUTABLE;

-- TEXT overload: bare string arguments render as text literals in some
-- bridge paths; a plain string is always type STRING.
CREATE OR REPLACE FUNCTION apoc_meta_cypher_type(val TEXT)
RETURNS TEXT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT CASE WHEN val IS NULL THEN 'NULL' ELSE 'STRING' END $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_meta_cypher_istype(val JSONB, typ TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT apoc_meta_cypher_type(val) = typ $$
LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION apoc_meta_cypher_istype(val TEXT, typ TEXT)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$ SELECT apoc_meta_cypher_type(val) = typ $$
LANGUAGE sql IMMUTABLE;

-- apoc.meta.cypher.types(props) — map of key -> Cypher type name.  Accepts a
-- plain map, a node or a relationship (internal _id/_labels/_type/_start/_end
-- keys are stripped for graph entities).
CREATE OR REPLACE FUNCTION apoc_meta_cypher_types(props JSONB)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(jsonb_object_agg(p.key, apoc_meta_cypher_type(p.value)), '{}'::jsonb)
    FROM jsonb_each(
        CASE WHEN jsonb_typeof(props) = 'object' AND props ? '_id'
             THEN props - '_id' - '_labels' - '_type' - '_start' - '_end'
             WHEN jsonb_typeof(props) = 'object' THEN props
             ELSE '{}'::jsonb END) p;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.meta.nodes.count(labels, config) — count of distinct nodes carrying
-- any of the given labels; empty list counts every node.
CREATE OR REPLACE FUNCTION apoc_meta_nodes_count(
    node_labels_in JSONB DEFAULT '[]',
    config         JSONB DEFAULT '{}')
RETURNS BIGINT
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT CASE
        WHEN node_labels_in IS NULL
             OR jsonb_typeof(node_labels_in) <> 'array'
             OR jsonb_array_length(node_labels_in) = 0
        THEN (SELECT count(*) FROM apoc__graph_nodes)
        ELSE (SELECT count(*) FROM apoc__graph_nodes n
              WHERE n.node_labels && (SELECT array_agg(e #>> '{}')
                                      FROM jsonb_array_elements(node_labels_in) e))
    END;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.meta.stats
-- ----------------------------------------------------------------------------
-- The stats map carries the same keys Neo4j emits (labelCount, relTypeCount,
-- propertyKeyCount, nodeCount, relCount, labels, relTypes); relTypes uses the
-- '()-[:T]->()' / '(:L)-[:T]->()' / '()-[:T]->(:L)' pattern keys.
CREATE OR REPLACE FUNCTION apoc_meta_stats()
RETURNS TABLE(
    "labelCount"       BIGINT,
    "relTypeCount"     BIGINT,
    "propertyKeyCount" BIGINT,
    "nodeCount"        BIGINT,
    "relCount"         BIGINT,
    labels             JSONB,
    "relTypes"         JSONB,
    "relTypesCount"    JSONB,
    stats              JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH lbl AS (
        SELECT l AS label, count(*) AS c
        FROM apoc__graph_nodes n, LATERAL unnest(n.node_labels) l
        GROUP BY l),
    rt AS (
        SELECT e.edge_type, count(*) AS c FROM apoc__graph_edges e GROUP BY 1),
    src AS (
        SELECT l, e.edge_type, count(*) AS c
        FROM apoc__graph_edges e
        JOIN apoc__graph_nodes n ON n.node_id = e.from_node,
        LATERAL unnest(n.node_labels) l
        GROUP BY 1, 2),
    tgt AS (
        SELECT l, e.edge_type, count(*) AS c
        FROM apoc__graph_edges e
        JOIN apoc__graph_nodes n ON n.node_id = e.to_node,
        LATERAL unnest(n.node_labels) l
        GROUP BY 1, 2),
    pk AS (
        SELECT count(DISTINCT k) AS c FROM (
            SELECT jsonb_object_keys(coalesce(properties, '{}')) AS k FROM apoc__graph_nodes
            UNION
            SELECT jsonb_object_keys(coalesce(properties, '{}')) FROM apoc__graph_edges) s),
    counts AS (
        SELECT (SELECT count(*) FROM apoc__graph_nodes) AS nodes,
               (SELECT count(*) FROM apoc__graph_edges) AS rels),
    lblmap AS (SELECT coalesce(jsonb_object_agg(label, c), '{}'::jsonb) AS m FROM lbl),
    rtcmap AS (SELECT coalesce(jsonb_object_agg(edge_type, c), '{}'::jsonb) AS m FROM rt),
    rtmap AS (
        SELECT coalesce(jsonb_object_agg(k, c), '{}'::jsonb) AS m FROM (
            SELECT '()-[:' || edge_type || ']->()' AS k, c FROM rt
            UNION ALL
            SELECT '(:' || l || ')-[:' || edge_type || ']->()', c FROM src
            UNION ALL
            SELECT '()-[:' || edge_type || ']->(:' || l || ')', c FROM tgt) s)
    SELECT (SELECT count(*) FROM lbl),
           (SELECT count(*) FROM rt),
           pk.c, counts.nodes, counts.rels,
           lblmap.m, rtmap.m, rtcmap.m,
           jsonb_build_object(
               'labelCount',       (SELECT count(*) FROM lbl),
               'relTypeCount',     (SELECT count(*) FROM rt),
               'propertyKeyCount', pk.c,
               'nodeCount',        counts.nodes,
               'relCount',         counts.rels,
               'labels',           lblmap.m,
               'relTypes',         rtmap.m)
    FROM pk, counts, lblmap, rtcmap, rtmap;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.meta.data
-- ----------------------------------------------------------------------------
-- Row shapes verified against APOC:
--   * node property rows:  count/left/right 0, array false, other [];
--   * node->rel rows:      property = rel type, type RELATIONSHIP,
--                          count = #source nodes with >=1 such rel,
--                          left = total rels, array = left > count,
--                          other = sorted target labels;
--   * relationship rows:   label = rel type; one row per source label
--                          (property = source label) plus one row per
--                          relationship property (zeroed counters).
CREATE OR REPLACE FUNCTION apoc_meta_data(config JSONB DEFAULT '{}')
RETURNS TABLE(
    label         TEXT,
    property      TEXT,
    count         BIGINT,
    "unique"      BOOLEAN,
    index         BOOLEAN,
    existence     BOOLEAN,
    type          TEXT,
    "array"       BOOLEAN,
    sample        JSONB,
    "left"        BIGINT,
    "right"       BIGINT,
    other         JSONB,
    "otherLabels" JSONB,
    "elementType" TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH nodeprop AS (
        SELECT l AS label, p.key, apoc__mg_cybase(p.value) AS t, count(*) AS c
        FROM apoc__graph_nodes n,
             LATERAL unnest(n.node_labels) l,
             LATERAL jsonb_each(coalesce(n.properties, '{}')) p
        WHERE jsonb_typeof(p.value) <> 'null'
        GROUP BY 1, 2, 3),
    nodeprop_pick AS (
        SELECT DISTINCT ON (label, key) label, key, t
        FROM nodeprop
        ORDER BY label, key, c DESC, t),
    relsrc AS (
        SELECT l AS label, e.edge_type,
               count(*) AS total,
               count(DISTINCT e.from_node) AS nsrc
        FROM apoc__graph_edges e
        JOIN apoc__graph_nodes n ON n.node_id = e.from_node,
        LATERAL unnest(n.node_labels) l
        GROUP BY 1, 2),
    reltarget_agg AS (
        SELECT s.label, s.edge_type,
               to_jsonb(array_agg(DISTINCT s.tl ORDER BY s.tl)) AS targets
        FROM (
            SELECT l AS label, e.edge_type, tl
            FROM apoc__graph_edges e
            JOIN apoc__graph_nodes n  ON n.node_id  = e.from_node
            JOIN apoc__graph_nodes tn ON tn.node_id = e.to_node,
            LATERAL unnest(n.node_labels) l,
            LATERAL unnest(tn.node_labels) tl) s
        GROUP BY 1, 2),
    relprop AS (
        SELECT e.edge_type, p.key, apoc__mg_cybase(p.value) AS t, count(*) AS c
        FROM apoc__graph_edges e,
             LATERAL jsonb_each(coalesce(e.properties, '{}')) p
        WHERE jsonb_typeof(p.value) <> 'null'
        GROUP BY 1, 2, 3),
    relprop_pick AS (
        SELECT DISTINCT ON (edge_type, key) edge_type, key, t
        FROM relprop
        ORDER BY edge_type, key, c DESC, t)
    -- node property rows
    SELECT p.label, p.key, 0::BIGINT, false, false, false, p.t,
           (p.t = 'LIST'), NULL::jsonb, 0::BIGINT, 0::BIGINT,
           '[]'::jsonb, '[]'::jsonb, 'node'
    FROM nodeprop_pick p
    UNION ALL
    -- node -> relationship rows
    SELECT r.label, r.edge_type, r.nsrc, false, false, false, 'RELATIONSHIP',
           (r.total > r.nsrc), NULL::jsonb, r.total, 0::BIGINT,
           coalesce(t.targets, '[]'::jsonb), '[]'::jsonb, 'node'
    FROM relsrc r
    LEFT JOIN reltarget_agg t USING (label, edge_type)
    UNION ALL
    -- relationship rows keyed by source label
    SELECT r.edge_type, r.label, r.nsrc, false, false, false, 'RELATIONSHIP',
           (r.total > r.nsrc), NULL::jsonb, r.total, 0::BIGINT,
           coalesce(t.targets, '[]'::jsonb), '[]'::jsonb, 'relationship'
    FROM relsrc r
    LEFT JOIN reltarget_agg t USING (label, edge_type)
    UNION ALL
    -- relationship property rows
    SELECT p.edge_type, p.key, 0::BIGINT, false, false, false, p.t,
           (p.t = 'LIST'), NULL::jsonb, 0::BIGINT, 0::BIGINT,
           '[]'::jsonb, '[]'::jsonb, 'relationship'
    FROM relprop_pick p;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.meta.nodeTypeProperties / apoc.meta.relTypeProperties
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION apoc_meta_nodetypeproperties(config JSONB DEFAULT '{}')
RETURNS TABLE(
    "nodeType"             TEXT,
    "nodeLabels"           JSONB,
    "propertyName"         TEXT,
    "propertyTypes"        JSONB,
    mandatory              BOOLEAN,
    "propertyObservations" BIGINT,
    "totalObservations"    BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH g AS (
        SELECT n.node_id, coalesce(n.properties, '{}'::jsonb) AS properties,
               (SELECT coalesce(array_agg(x ORDER BY x), '{}'::text[])
                FROM unnest(n.node_labels) x) AS ls
        FROM apoc__graph_nodes n),
    grp AS (
        SELECT ls, count(*) AS total FROM g GROUP BY ls),
    props AS (
        SELECT g.ls, p.key,
               count(*) AS obs,
               to_jsonb((SELECT array_agg(DISTINCT jt ORDER BY jt) FROM (
                   SELECT apoc__mg_javatype(p2.value) AS jt
                   FROM g g2, LATERAL jsonb_each(g2.properties) p2
                   WHERE g2.ls = g.ls AND p2.key = p.key
                     AND jsonb_typeof(p2.value) <> 'null') tt)) AS types
        FROM g, LATERAL jsonb_each(g.properties) p
        WHERE jsonb_typeof(p.value) <> 'null'
        GROUP BY g.ls, p.key)
    SELECT (SELECT coalesce(string_agg(':`' || x || '`', '' ORDER BY x), '')
            FROM unnest(grp.ls) x),
           to_jsonb(grp.ls),
           props.key,
           props.types,
           false,
           coalesce(props.obs, 0),
           grp.total
    FROM grp
    LEFT JOIN props ON props.ls = grp.ls;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_meta_reltypeproperties(config JSONB DEFAULT '{}')
RETURNS TABLE(
    "relType"              TEXT,
    "sourceNodeLabels"     JSONB,
    "targetNodeLabels"     JSONB,
    "propertyName"         TEXT,
    "propertyTypes"        JSONB,
    mandatory              BOOLEAN,
    "propertyObservations" BIGINT,
    "totalObservations"    BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH e AS (
        SELECT ed.edge_id, ed.edge_type, coalesce(ed.properties, '{}'::jsonb) AS properties,
               (SELECT coalesce(array_agg(x ORDER BY x), '{}'::text[])
                FROM unnest(sn.node_labels) x) AS sls,
               (SELECT coalesce(array_agg(x ORDER BY x), '{}'::text[])
                FROM unnest(tn.node_labels) x) AS tls
        FROM apoc__graph_edges ed
        JOIN apoc__graph_nodes sn ON sn.node_id = ed.from_node
        JOIN apoc__graph_nodes tn ON tn.node_id = ed.to_node),
    grp AS (
        SELECT edge_type, sls, tls, count(*) AS total
        FROM e GROUP BY 1, 2, 3),
    props AS (
        SELECT e.edge_type, e.sls, e.tls, p.key,
               count(*) AS obs,
               to_jsonb((SELECT array_agg(DISTINCT jt ORDER BY jt) FROM (
                   SELECT apoc__mg_javatype(p2.value) AS jt
                   FROM e e2, LATERAL jsonb_each(e2.properties) p2
                   WHERE e2.edge_type = e.edge_type AND e2.sls = e.sls
                     AND e2.tls = e.tls AND p2.key = p.key
                     AND jsonb_typeof(p2.value) <> 'null') tt)) AS types
        FROM e, LATERAL jsonb_each(e.properties) p
        WHERE jsonb_typeof(p.value) <> 'null'
        GROUP BY 1, 2, 3, 4)
    SELECT ':`' || grp.edge_type || '`',
           to_jsonb(grp.sls),
           to_jsonb(grp.tls),
           props.key,
           props.types,
           false,
           coalesce(props.obs, 0),
           grp.total
    FROM grp
    LEFT JOIN props ON props.edge_type = grp.edge_type
                   AND props.sls = grp.sls AND props.tls = grp.tls;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.meta.schema
-- ----------------------------------------------------------------------------
-- Single map: one entry per label ({type:'node', count, labels, properties,
-- relationships}) and one per relationship type ({type:'relationship', count,
-- properties}).  NOTE: APOC 5.15 on Neo4j 5.15 raises a NullPointerException
-- on this procedure, so the shape follows the APOC documentation and has no
-- Neo4j result to be compared with.
CREATE OR REPLACE FUNCTION apoc_meta_schema(config JSONB DEFAULT '{}')
RETURNS TABLE(value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH nodeprop AS (
        SELECT l AS label, p.key, apoc__mg_cybase(p.value) AS t, count(*) AS c
        FROM apoc__graph_nodes n,
             LATERAL unnest(n.node_labels) l,
             LATERAL jsonb_each(coalesce(n.properties, '{}')) p
        WHERE jsonb_typeof(p.value) <> 'null'
        GROUP BY 1, 2, 3),
    nodeprop_pick AS (
        SELECT DISTINCT ON (label, key) label, key, t
        FROM nodeprop ORDER BY label, key, c DESC, t),
    nodeprops_map AS (
        SELECT label,
               jsonb_object_agg(key, jsonb_build_object(
                   'type', t, 'indexed', false, 'unique', false,
                   'existence', false)) AS m
        FROM nodeprop_pick GROUP BY label),
    lblcount AS (
        SELECT l AS label, count(*) AS c
        FROM apoc__graph_nodes n, LATERAL unnest(n.node_labels) l
        GROUP BY 1),
    relout AS (
        SELECT l AS label, e.edge_type, count(*) AS c,
               to_jsonb((SELECT array_agg(DISTINCT tl ORDER BY tl) FROM (
                   SELECT unnest(tn.node_labels) AS tl
                   FROM apoc__graph_edges e2
                   JOIN apoc__graph_nodes n2 ON n2.node_id = e2.from_node
                   JOIN apoc__graph_nodes tn ON tn.node_id = e2.to_node
                   WHERE e2.edge_type = e.edge_type
                     AND l = ANY(n2.node_labels)) s(tl))) AS peer_labels
        FROM apoc__graph_edges e
        JOIN apoc__graph_nodes n ON n.node_id = e.from_node,
        LATERAL unnest(n.node_labels) l
        GROUP BY 1, 2),
    relout_map AS (
        SELECT label,
               jsonb_object_agg(edge_type, jsonb_build_object(
                   'direction', 'out', 'count', c,
                   'labels', coalesce(peer_labels, '[]'::jsonb),
                   'properties', '{}'::jsonb)) AS m
        FROM relout GROUP BY label),
    relprop AS (
        SELECT e.edge_type, p.key, apoc__mg_cybase(p.value) AS t, count(*) AS c
        FROM apoc__graph_edges e,
             LATERAL jsonb_each(coalesce(e.properties, '{}')) p
        WHERE jsonb_typeof(p.value) <> 'null'
        GROUP BY 1, 2, 3),
    relprop_pick AS (
        SELECT DISTINCT ON (edge_type, key) edge_type, key, t
        FROM relprop ORDER BY edge_type, key, c DESC, t),
    relprops_map AS (
        SELECT edge_type,
               jsonb_object_agg(key, jsonb_build_object(
                   'type', t, 'array', false, 'existence', false)) AS m
        FROM relprop_pick GROUP BY edge_type),
    reltotal AS (
        SELECT edge_type, count(*) AS c FROM apoc__graph_edges GROUP BY 1),
    entries AS (
        SELECT lc.label AS k,
               jsonb_build_object(
                   'type', 'node',
                   'count', lc.c,
                   'labels', '[]'::jsonb,
                   'properties', coalesce(np.m, '{}'::jsonb),
                   'relationships', coalesce(ro.m, '{}'::jsonb)) AS v
        FROM lblcount lc
        LEFT JOIN nodeprops_map np ON np.label = lc.label
        LEFT JOIN relout_map ro ON ro.label = lc.label
        UNION ALL
        SELECT rt.edge_type,
               jsonb_build_object(
                   'type', 'relationship',
                   'count', rt.c,
                   'properties', coalesce(rp.m, '{}'::jsonb))
        FROM reltotal rt
        LEFT JOIN relprops_map rp ON rp.edge_type = rt.edge_type)
    SELECT coalesce(jsonb_object_agg(k, v), '{}'::jsonb) FROM entries;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.nodes.* procedures
-- ----------------------------------------------------------------------------

-- apoc.nodes.get(nodes) — accepts node maps, ids or lists of either.
CREATE OR REPLACE FUNCTION apoc_nodes_get(nodes_spec JSONB)
RETURNS TABLE(node JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT j FROM apoc__mg_node_ids(nodes_spec) id,
                  LATERAL apoc__mg_node_json(id) j
    WHERE j IS NOT NULL;
$$ LANGUAGE sql STABLE;

-- apoc.nodes.delete(nodes, batchSize) — detach-deletes, yields deleted count.
CREATE OR REPLACE FUNCTION apoc_nodes_delete(
    nodes_spec  JSONB,
    "batchSize" BIGINT DEFAULT 1000)
RETURNS TABLE(value BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ids BIGINT[];
    n   BIGINT;
BEGIN
    SELECT coalesce(array_agg(DISTINCT i), '{}') INTO ids FROM apoc__mg_node_ids(nodes_spec) i;
    -- Each leaves the statement's graph with its relationships there, as
    -- DETACH DELETE does; a node also in another graph stays in it.
    SELECT count(*) INTO n FROM unnest(ids) AS d(id) WHERE apoc__graph_delete_node(d.id);
    RETURN QUERY SELECT n;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- apoc.nodes.link(nodes, type, config) — chain consecutive nodes with the
-- given relationship type; config.avoidDuplicates skips existing pairs.
CREATE OR REPLACE FUNCTION apoc_nodes_link(
    nodes_spec JSONB,
    rel_type   TEXT,
    config     JSONB DEFAULT '{}')
RETURNS void
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    ids   BIGINT[];
    avoid BOOLEAN := coalesce((config ->> 'avoidDuplicates')::BOOLEAN, false);
    i     INT;
BEGIN
    SELECT coalesce(array_agg(x), '{}') INTO ids FROM apoc__mg_node_ids(nodes_spec) x;
    FOR i IN 1 .. coalesce(cardinality(ids), 0) - 1 LOOP
        IF avoid AND EXISTS (
            SELECT 1 FROM apoc__graph_edges
            WHERE from_node = ids[i] AND to_node = ids[i + 1]
              AND edge_type = rel_type) THEN
            CONTINUE;
        END IF;
        PERFORM apoc__crm_insert_edge(ids[i], ids[i + 1], rel_type, '{}'::jsonb);
    END LOOP;
END;
$$ LANGUAGE plpgsql VOLATILE;

-- ----------------------------------------------------------------------------
-- apoc.nodes.* / apoc.node.* functions
-- ----------------------------------------------------------------------------

-- apoc.nodes.connected(start, end, types) — any matching rel between the two
-- nodes; 'TYPE>' means start->end, '<TYPE' means end->start, default both.
CREATE OR REPLACE FUNCTION apoc_nodes_connected(
    start_spec JSONB,
    end_spec   JSONB,
    types      TEXT DEFAULT '')
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(start_spec) i LIMIT 1),
         b AS (SELECT i FROM apoc__mg_node_ids(end_spec) i LIMIT 1)
    SELECT EXISTS (
        SELECT 1
        FROM a, b, apoc__mg_relfilter_all(types) f
        JOIN apoc__graph_edges e ON (f.rel_type IS NULL OR e.edge_type = f.rel_type)
        WHERE (f.out_ok AND e.from_node = a.i AND e.to_node = b.i)
           OR (f.in_ok  AND e.from_node = b.i AND e.to_node = a.i));
$$ LANGUAGE sql STABLE;

-- apoc.nodes.isDense(node) — Neo4j's dense-node threshold is degree > 50.
CREATE OR REPLACE FUNCTION apoc_nodes_isdense(node_spec JSONB)
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT (SELECT count(*) FROM apoc__graph_edges e, a
            WHERE e.from_node = a.i OR e.to_node = a.i) > 50;
$$ LANGUAGE sql STABLE;

-- apoc.node.relationship.exists(node, relTypes)
CREATE OR REPLACE FUNCTION apoc_node_relationship_exists(
    node_spec  JSONB,
    "relTypes" TEXT DEFAULT '')
RETURNS BOOLEAN
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT EXISTS (
        SELECT 1
        FROM a, apoc__mg_relfilter_all("relTypes") f
        JOIN apoc__graph_edges e ON (f.rel_type IS NULL OR e.edge_type = f.rel_type)
        WHERE (f.out_ok AND e.from_node = a.i)
           OR (f.in_ok  AND e.to_node = a.i));
$$ LANGUAGE sql STABLE;

-- apoc.node.relationship.types(node, relTypes) — distinct attached types
-- (restricted by filter when given), sorted for determinism.
CREATE OR REPLACE FUNCTION apoc_node_relationship_types(
    node_spec  JSONB,
    "relTypes" TEXT DEFAULT '')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT coalesce(to_jsonb(array_agg(DISTINCT e.edge_type ORDER BY e.edge_type)),
                    '[]'::jsonb)
    FROM a, apoc__mg_relfilter_all("relTypes") f
    JOIN apoc__graph_edges e ON (f.rel_type IS NULL OR e.edge_type = f.rel_type)
    WHERE (f.out_ok AND e.from_node = a.i)
       OR (f.in_ok  AND e.to_node = a.i);
$$ LANGUAGE sql STABLE;

-- apoc.node.relationships.exist(node, relTypes) — map of named type -> bool.
CREATE OR REPLACE FUNCTION apoc_node_relationships_exist(
    node_spec  JSONB,
    "relTypes" TEXT DEFAULT '')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT coalesce(jsonb_object_agg(f.rel_type, EXISTS (
               SELECT 1 FROM apoc__graph_edges e, a
               WHERE e.edge_type = f.rel_type
                 AND ((f.out_ok AND e.from_node = a.i)
                      OR (f.in_ok AND e.to_node = a.i)))), '{}'::jsonb)
    FROM apoc__mg_relfilter("relTypes") f
    WHERE f.rel_type IS NOT NULL;
$$ LANGUAGE sql STABLE;

-- apoc.nodes.relationship.types(nodes, types) — [{node, types: [...]}].
CREATE OR REPLACE FUNCTION apoc_nodes_relationship_types(
    nodes_spec JSONB,
    types      TEXT DEFAULT '')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'node', apoc__mg_node_json(i),
               'types', apoc_node_relationship_types(to_jsonb(i), types))),
           '[]'::jsonb)
    FROM apoc__mg_node_ids(nodes_spec) i;
$$ LANGUAGE sql STABLE;

-- apoc.nodes.relationships.exist(nodes, types) — [{node, exists: {..}}].
CREATE OR REPLACE FUNCTION apoc_nodes_relationships_exist(
    nodes_spec JSONB,
    types      TEXT DEFAULT '')
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'node', apoc__mg_node_json(i),
               'exists', apoc_node_relationships_exist(to_jsonb(i), types))),
           '[]'::jsonb)
    FROM apoc__mg_node_ids(nodes_spec) i;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.neighbors.* procedures
-- ----------------------------------------------------------------------------

-- apoc.neighbors.athop(node, relTypes, distance) — nodes at exactly that
-- minimal BFS distance (start excluded; empty filter expands nothing).
CREATE OR REPLACE FUNCTION apoc_neighbors_athop(
    node_spec  JSONB,
    "relTypes" TEXT   DEFAULT '',
    distance   BIGINT DEFAULT 1)
RETURNS TABLE(node JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT apoc__mg_node_json(b.nid)
    FROM a, apoc__mg_bfs(a.i, "relTypes", distance) b
    WHERE b.hop = distance;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_neighbors_athop_count(
    node_spec  JSONB,
    "relTypes" TEXT   DEFAULT '',
    distance   BIGINT DEFAULT 1)
RETURNS TABLE(value BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT count(*)
    FROM a, apoc__mg_bfs(a.i, "relTypes", distance) b
    WHERE b.hop = distance;
$$ LANGUAGE sql STABLE;

-- apoc.neighbors.byhop — one row per hop level with the new nodes there.
CREATE OR REPLACE FUNCTION apoc_neighbors_byhop(
    node_spec  JSONB,
    "relTypes" TEXT   DEFAULT '',
    distance   BIGINT DEFAULT 1)
RETURNS TABLE(nodes JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT jsonb_agg(apoc__mg_node_json(b.nid))
    FROM a, apoc__mg_bfs(a.i, "relTypes", distance) b
    GROUP BY b.hop
    ORDER BY b.hop;
$$ LANGUAGE sql STABLE;

-- apoc.neighbors.byhop.count — single row, list of per-hop counts.
CREATE OR REPLACE FUNCTION apoc_neighbors_byhop_count(
    node_spec  JSONB,
    "relTypes" TEXT   DEFAULT '',
    distance   BIGINT DEFAULT 1)
RETURNS TABLE(value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT coalesce(jsonb_agg(c ORDER BY hop), '[]'::jsonb)
    FROM (SELECT b.hop, count(*) AS c
          FROM a, apoc__mg_bfs(a.i, "relTypes", distance) b
          GROUP BY b.hop) s;
$$ LANGUAGE sql STABLE;

-- apoc.neighbors.tohop — all distinct nodes within the distance.
CREATE OR REPLACE FUNCTION apoc_neighbors_tohop(
    node_spec  JSONB,
    "relTypes" TEXT   DEFAULT '',
    distance   BIGINT DEFAULT 1)
RETURNS TABLE(node JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT apoc__mg_node_json(b.nid)
    FROM a, apoc__mg_bfs(a.i, "relTypes", distance) b;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_neighbors_tohop_count(
    node_spec  JSONB,
    "relTypes" TEXT   DEFAULT '',
    distance   BIGINT DEFAULT 1)
RETURNS TABLE(value BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    WITH a AS (SELECT i FROM apoc__mg_node_ids(node_spec) i LIMIT 1)
    SELECT count(*)
    FROM a, apoc__mg_bfs(a.i, "relTypes", distance) b;
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- apoc.search.* procedures
-- ----------------------------------------------------------------------------
-- labelPropertyMap: {Label: 'prop'} or {Label: ['p1','p2']} (JSON string also
-- accepted).  Operators: 'exact', 'CONTAINS', 'STARTS WITH', 'ENDS WITH',
-- '=', '<>', '<', '>', '<=', '>=' (case-insensitive).
-- node = distinct nodes; nodeAll = one row per match (duplicates kept).

CREATE OR REPLACE FUNCTION apoc_search_node(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       TEXT)
RETURNS TABLE(node JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc__mg_node_json(nid)
    FROM (SELECT DISTINCT s.nid
          FROM apoc__mg_search("labelPropertyMap", operator,
                               to_jsonb(search_value)) s) d;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_search_nodeall(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       TEXT)
RETURNS TABLE(node JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT apoc__mg_node_json(s.nid)
    FROM apoc__mg_search("labelPropertyMap", operator, to_jsonb(search_value)) s;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_search_nodereduced(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       TEXT)
RETURNS TABLE(id BIGINT, labels JSONB, "values" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT s.nid,
           (SELECT to_jsonb(n.node_labels) FROM apoc__graph_nodes n WHERE n.node_id = s.nid),
           jsonb_object_agg(s.prop, s.pval)
    FROM apoc__mg_search("labelPropertyMap", operator, to_jsonb(search_value)) s
    GROUP BY s.nid;
$$ LANGUAGE sql STABLE;

-- nodeAllReduced takes value :: ANY; TEXT catches string literals (preferred
-- for unknown literals), NUMERIC and BOOLEAN catch bare typed renderings.
CREATE OR REPLACE FUNCTION apoc_search_nodeallreduced(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       JSONB)
RETURNS TABLE(id BIGINT, labels JSONB, "values" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT s.nid,
           (SELECT to_jsonb(n.node_labels) FROM apoc__graph_nodes n WHERE n.node_id = s.nid),
           jsonb_build_object(s.prop, s.pval)
    FROM apoc__mg_search("labelPropertyMap", operator, search_value) s;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_search_nodeallreduced(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       TEXT)
RETURNS TABLE(id BIGINT, labels JSONB, "values" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc_search_nodeallreduced("labelPropertyMap", operator,
                                             to_jsonb(search_value));
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_search_nodeallreduced(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       NUMERIC)
RETURNS TABLE(id BIGINT, labels JSONB, "values" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc_search_nodeallreduced("labelPropertyMap", operator,
                                             to_jsonb(search_value));
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION apoc_search_nodeallreduced(
    "labelPropertyMap" JSONB,
    operator           TEXT,
    search_value       BOOLEAN)
RETURNS TABLE(id BIGINT, labels JSONB, "values" JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT * FROM apoc_search_nodeallreduced("labelPropertyMap", operator,
                                             to_jsonb(search_value));
$$ LANGUAGE sql STABLE;

-- NOTE: apoc.case is implemented in 026_apoc_cypher_atomic_procs.sql.

-- ----------------------------------------------------------------------------
-- apoc.coll procedure remainder: zipToRows + elements
-- ----------------------------------------------------------------------------

-- apoc.coll.zipToRows(list1, list2) — one [a, b] row per element of list1,
-- padding b with null (verified APOC pads to the length of the first list).
CREATE OR REPLACE FUNCTION apoc_coll_ziptorows(list1 JSONB, list2 JSONB)
RETURNS TABLE(value JSONB)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_array(list1 -> (i - 1),
                             coalesce(list2 -> (i - 1), 'null'::jsonb))
    FROM generate_series(1, coalesce(jsonb_array_length(list1), 0)) i;
$$ LANGUAGE sql IMMUTABLE;

-- apoc.coll.elements(coll, limit, offset) — single row exposing the first ten
-- elements (after offset/limit) as _N plus typed _Ns/_Ni/_Nf/_Nb/_Nl/_Nm/
-- _Nn/_Nr/_Np columns; 'elements' is the number of selected elements.
-- _Np (path) is always null: paths are not representable as plain jsonb here.
CREATE OR REPLACE FUNCTION apoc_coll_elements(
    coll     JSONB,
    "limit"  BIGINT DEFAULT -1,
    "offset" BIGINT DEFAULT 0)
RETURNS TABLE(
    _1 JSONB, _1s TEXT, _1i BIGINT, _1f DOUBLE PRECISION, _1b BOOLEAN,
    _1l JSONB, _1m JSONB, _1n JSONB, _1r JSONB, _1p JSONB,
    _2 JSONB, _2s TEXT, _2i BIGINT, _2f DOUBLE PRECISION, _2b BOOLEAN,
    _2l JSONB, _2m JSONB, _2n JSONB, _2r JSONB, _2p JSONB,
    _3 JSONB, _3s TEXT, _3i BIGINT, _3f DOUBLE PRECISION, _3b BOOLEAN,
    _3l JSONB, _3m JSONB, _3n JSONB, _3r JSONB, _3p JSONB,
    _4 JSONB, _4s TEXT, _4i BIGINT, _4f DOUBLE PRECISION, _4b BOOLEAN,
    _4l JSONB, _4m JSONB, _4n JSONB, _4r JSONB, _4p JSONB,
    _5 JSONB, _5s TEXT, _5i BIGINT, _5f DOUBLE PRECISION, _5b BOOLEAN,
    _5l JSONB, _5m JSONB, _5n JSONB, _5r JSONB, _5p JSONB,
    _6 JSONB, _6s TEXT, _6i BIGINT, _6f DOUBLE PRECISION, _6b BOOLEAN,
    _6l JSONB, _6m JSONB, _6n JSONB, _6r JSONB, _6p JSONB,
    _7 JSONB, _7s TEXT, _7i BIGINT, _7f DOUBLE PRECISION, _7b BOOLEAN,
    _7l JSONB, _7m JSONB, _7n JSONB, _7r JSONB, _7p JSONB,
    _8 JSONB, _8s TEXT, _8i BIGINT, _8f DOUBLE PRECISION, _8b BOOLEAN,
    _8l JSONB, _8m JSONB, _8n JSONB, _8r JSONB, _8p JSONB,
    _9 JSONB, _9s TEXT, _9i BIGINT, _9f DOUBLE PRECISION, _9b BOOLEAN,
    _9l JSONB, _9m JSONB, _9n JSONB, _9r JSONB, _9p JSONB,
    _10 JSONB, _10s TEXT, _10i BIGINT, _10f DOUBLE PRECISION, _10b BOOLEAN,
    _10l JSONB, _10m JSONB, _10n JSONB, _10r JSONB, _10p JSONB,
    elements BIGINT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    items JSONB[] := '{}';
    total BIGINT;
    lim   BIGINT := coalesce("limit", -1);
    off   BIGINT := greatest(coalesce("offset", 0), 0);
BEGIN
    IF coll IS NULL OR jsonb_typeof(coll) <> 'array' THEN
        elements := 0;
        RETURN NEXT;
        RETURN;
    END IF;
    total := jsonb_array_length(coll) - off;
    IF total < 0 THEN
        total := 0;
    END IF;
    IF lim >= 0 AND lim < total THEN
        total := lim;
    END IF;
    SELECT coalesce(array_agg(coll -> (off::int + g - 1) ORDER BY g), '{}')
    INTO items
    FROM generate_series(1, least(total, 10)::int) g;

    _1  := items[1];
    _1s := apoc__mg_es(items[1]); _1i := apoc__mg_ei(items[1]); _1f := apoc__mg_ef(items[1]);
    _1b := apoc__mg_eb(items[1]); _1l := apoc__mg_el(items[1]); _1m := apoc__mg_em(items[1]);
    _1n := apoc__mg_en(items[1]); _1r := apoc__mg_er(items[1]); _1p := NULL;
    _2  := items[2];
    _2s := apoc__mg_es(items[2]); _2i := apoc__mg_ei(items[2]); _2f := apoc__mg_ef(items[2]);
    _2b := apoc__mg_eb(items[2]); _2l := apoc__mg_el(items[2]); _2m := apoc__mg_em(items[2]);
    _2n := apoc__mg_en(items[2]); _2r := apoc__mg_er(items[2]); _2p := NULL;
    _3  := items[3];
    _3s := apoc__mg_es(items[3]); _3i := apoc__mg_ei(items[3]); _3f := apoc__mg_ef(items[3]);
    _3b := apoc__mg_eb(items[3]); _3l := apoc__mg_el(items[3]); _3m := apoc__mg_em(items[3]);
    _3n := apoc__mg_en(items[3]); _3r := apoc__mg_er(items[3]); _3p := NULL;
    _4  := items[4];
    _4s := apoc__mg_es(items[4]); _4i := apoc__mg_ei(items[4]); _4f := apoc__mg_ef(items[4]);
    _4b := apoc__mg_eb(items[4]); _4l := apoc__mg_el(items[4]); _4m := apoc__mg_em(items[4]);
    _4n := apoc__mg_en(items[4]); _4r := apoc__mg_er(items[4]); _4p := NULL;
    _5  := items[5];
    _5s := apoc__mg_es(items[5]); _5i := apoc__mg_ei(items[5]); _5f := apoc__mg_ef(items[5]);
    _5b := apoc__mg_eb(items[5]); _5l := apoc__mg_el(items[5]); _5m := apoc__mg_em(items[5]);
    _5n := apoc__mg_en(items[5]); _5r := apoc__mg_er(items[5]); _5p := NULL;
    _6  := items[6];
    _6s := apoc__mg_es(items[6]); _6i := apoc__mg_ei(items[6]); _6f := apoc__mg_ef(items[6]);
    _6b := apoc__mg_eb(items[6]); _6l := apoc__mg_el(items[6]); _6m := apoc__mg_em(items[6]);
    _6n := apoc__mg_en(items[6]); _6r := apoc__mg_er(items[6]); _6p := NULL;
    _7  := items[7];
    _7s := apoc__mg_es(items[7]); _7i := apoc__mg_ei(items[7]); _7f := apoc__mg_ef(items[7]);
    _7b := apoc__mg_eb(items[7]); _7l := apoc__mg_el(items[7]); _7m := apoc__mg_em(items[7]);
    _7n := apoc__mg_en(items[7]); _7r := apoc__mg_er(items[7]); _7p := NULL;
    _8  := items[8];
    _8s := apoc__mg_es(items[8]); _8i := apoc__mg_ei(items[8]); _8f := apoc__mg_ef(items[8]);
    _8b := apoc__mg_eb(items[8]); _8l := apoc__mg_el(items[8]); _8m := apoc__mg_em(items[8]);
    _8n := apoc__mg_en(items[8]); _8r := apoc__mg_er(items[8]); _8p := NULL;
    _9  := items[9];
    _9s := apoc__mg_es(items[9]); _9i := apoc__mg_ei(items[9]); _9f := apoc__mg_ef(items[9]);
    _9b := apoc__mg_eb(items[9]); _9l := apoc__mg_el(items[9]); _9m := apoc__mg_em(items[9]);
    _9n := apoc__mg_en(items[9]); _9r := apoc__mg_er(items[9]); _9p := NULL;
    _10  := items[10];
    _10s := apoc__mg_es(items[10]); _10i := apoc__mg_ei(items[10]); _10f := apoc__mg_ef(items[10]);
    _10b := apoc__mg_eb(items[10]); _10l := apoc__mg_el(items[10]); _10m := apoc__mg_em(items[10]);
    _10n := apoc__mg_en(items[10]); _10r := apoc__mg_er(items[10]); _10p := NULL;
    elements := total;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql IMMUTABLE;
