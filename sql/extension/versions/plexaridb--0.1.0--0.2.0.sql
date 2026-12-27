-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- What ALTER EXTENSION plexaridb UPDATE runs in a database that holds the
-- release named first in this file's name.  It must leave the database with
-- the same objects as a fresh install: a definition here is a copy of the
-- one in sql/extension/ or sql/modules/, and
-- test/tap/t/087_extension_update.pl compares the two catalogs.

-- ============================================================================
-- Vector and hybrid search raise hnsw.ef_search to the number of rows asked
-- for and turn on pgvector's iterative scans, so an index scan does not end at
-- the default hnsw.ef_search or after ivfflat.probes lists.  A search can still
-- return fewer rows than match, for example under a scope or row security that
-- few rows pass, or with pgvector before 0.8, which has no iterative scans.
-- ============================================================================

CREATE OR REPLACE FUNCTION _pdb_ann_reach(p_rows INTEGER)
RETURNS JSONB
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    -- LIMIT NULL is no limit.
    rows_wanted  BIGINT := COALESCE(p_rows, 2147483647);
    vschema      TEXT := pdb_pgvector_schema();
    names        TEXT[] := ARRAY['hnsw.ef_search', 'hnsw.max_scan_tuples', 'hnsw.scan_mem_multiplier'];
    wanted       NUMERIC[];
    had          TEXT;
    item         TEXT;
    previous     JSONB := '{}'::jsonb;
BEGIN
    IF rows_wanted < 1 OR vschema IS NULL OR NOT has_schema_privilege(vschema, 'USAGE') THEN
        RETURN previous;
    END IF;
    -- pgvector defines its settings when its library is loaded, which a
    -- read of the vector type does.
    EXECUTE format('SELECT ''[0]''::%I.vector', vschema);

    wanted := ARRAY[
        rows_wanted,
        rows_wanted * 2,
        ceil(GREATEST(rows_wanted * 2, current_setting('hnsw.max_scan_tuples', true)::BIGINT) * 1024.0
             / pg_size_bytes(current_setting('work_mem')))];
    FOR i IN 1 .. array_length(names, 1) LOOP
        had := current_setting(names[i], true);
        IF had::NUMERIC < wanted[i] THEN
            previous := previous || jsonb_build_object(names[i], had);
            BEGIN
                PERFORM set_config(names[i], wanted[i]::TEXT, true);
            EXCEPTION WHEN invalid_parameter_value THEN
                -- More than pgvector accepts: take the most it does.
                PERFORM set_config(names[i], s.max_val, true)
                   FROM pg_settings s WHERE s.name = names[i];
            END;
        END IF;
    END LOOP;

    FOREACH item IN ARRAY ARRAY['hnsw.iterative_scan', 'ivfflat.iterative_scan'] LOOP
        had := current_setting(item, true);
        IF had <> 'relaxed_order' THEN
            previous := previous || jsonb_build_object(item, had);
            PERFORM set_config(item, 'relaxed_order', true);
        END IF;
    END LOOP;
    RETURN previous;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION _pdb_ann_restore(p_previous JSONB)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    item RECORD;
BEGIN
    FOR item IN SELECT key, value FROM jsonb_each_text(p_previous) LOOP
        PERFORM set_config(item.key, item.value, true);
    END LOOP;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_vector_search(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    has_pgvector_col BOOLEAN;
    previous JSONB;
    m TEXT;
BEGIN
    m := COALESCE(metric, 'cosine');

    -- Check if pgvector_embedding column exists on pdb_node_embeddings
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO has_pgvector_col;

    IF has_pgvector_col THEN
        -- pgvector path: use native distance operators (index-accelerated).
        -- The index scan may return the rows out of order (_pdb_ann_reach),
        -- so they are sorted again; adding 0 keeps the planner from taking
        -- the scan's order for that sort.
        previous := _pdb_ann_reach(k);
        IF m = 'cosine' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 - q.distance)::DOUBLE PRECISION
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k;
        ELSIF m = 'euclidean' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 / (1.0 + q.distance))::DOUBLE PRECISION
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k;
        ELSIF m = 'inner_product' OR m = 'ip' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (-q.distance)::DOUBLE PRECISION
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean, or inner_product.', m;
        END IF;
        PERFORM _pdb_ann_restore(previous);
    ELSE
        -- Brute-force fallback: SIMD-accelerated C functions
        IF m = 'cosine' THEN
            RETURN QUERY
            SELECT n.node_id, pdb_cosine_similarity(ne.embedding, query_vector)::DOUBLE PRECISION AS similarity
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSIF m = 'euclidean' THEN
            RETURN QUERY
            SELECT n.node_id, (1.0 / (1.0 + sqrt((SELECT sum((a - b)^2) FROM unnest(ne.embedding, query_vector) AS t(a, b)))))::DOUBLE PRECISION AS similarity
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', m;
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_vector_search_scoped(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    p_labels TEXT[] DEFAULT NULL,
    p_property_filters JSONB DEFAULT NULL,
    p_metric TEXT DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    has_pgvector_col BOOLEAN;
    m TEXT;
    where_parts TEXT[] := '{}';
    where_clause TEXT := '';
    op TEXT;
    order_expr TEXT;
    sim_expr TEXT;
    kk TEXT;
    vv TEXT;
    full_sql TEXT;
    previous JSONB;
BEGIN
    PERFORM pdb_json_require(p_property_filters, 'object', 'p_property_filters');
    m := COALESCE(p_metric, 'cosine');

    -- Check if pgvector column exists
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO has_pgvector_col;

    -- Build scope WHERE conditions
    IF p_labels IS NOT NULL AND array_length(p_labels, 1) > 0 THEN
        IF array_length(p_labels, 1) = 1 THEN
            where_parts := array_append(where_parts,
                format('n.node_type = %L', p_labels[1]));
        ELSE
            where_parts := array_append(where_parts,
                format('n.node_type = ANY(%L::text[])', p_labels));
        END IF;
    END IF;

    IF p_property_filters IS NOT NULL AND p_property_filters != '{}'::jsonb THEN
        FOR kk, vv IN SELECT * FROM jsonb_each_text(p_property_filters) LOOP
            where_parts := array_append(where_parts,
                format('n.properties->>%L = %L', kk, vv));
        END LOOP;
    END IF;

    IF has_pgvector_col THEN
        -- pgvector path with scope filtering
        where_parts := array_append(where_parts, 'ne.pgvector_embedding IS NOT NULL');

        CASE m
            WHEN 'cosine' THEN
                sim_expr := '(1.0 - q.distance)::DOUBLE PRECISION';
                order_expr := format('ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector', pdb_pgvector_schema());
            WHEN 'euclidean', 'l2' THEN
                sim_expr := '(1.0 / (1.0 + q.distance))::DOUBLE PRECISION';
                order_expr := format('ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector', pdb_pgvector_schema());
            WHEN 'inner_product', 'ip' THEN
                sim_expr := '(-q.distance)::DOUBLE PRECISION';
                order_expr := format('ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector', pdb_pgvector_schema());
            ELSE
                RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean/l2, or inner_product/ip.', m;
        END CASE;

        IF array_length(where_parts, 1) > 0 THEN
            where_clause := ' WHERE ' || array_to_string(where_parts, ' AND ');
        END IF;

        full_sql := format(
            'SELECT q.node_id, %1$s
             FROM (SELECT n.node_id, %3$s AS distance
                   FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id%2$s
                   ORDER BY %3$s LIMIT $2) q
             ORDER BY q.distance + 0',
            sim_expr, where_clause, order_expr
        );

        -- As in pdb_vector_search, sort again what the index scan returns.
        previous := _pdb_ann_reach(k);
        RETURN QUERY EXECUTE full_sql USING query_vector, k;
        PERFORM _pdb_ann_restore(previous);
    ELSE
        -- Brute-force fallback with scope filtering
        IF array_length(where_parts, 1) > 0 THEN
            where_clause := ' WHERE ' || array_to_string(where_parts, ' AND ');
        END IF;

        IF m = 'cosine' THEN
            full_sql := format(
                'SELECT n.node_id, pdb_cosine_similarity(ne.embedding, $1)::DOUBLE PRECISION AS similarity FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id%s ORDER BY similarity DESC LIMIT $2',
                where_clause
            );
        ELSIF m = 'euclidean' OR m = 'l2' THEN
            full_sql := format(
                'SELECT n.node_id, (1.0 / (1.0 + sqrt((SELECT sum((a - b)^2) FROM unnest(ne.embedding, $1) AS t(a, b)))))::DOUBLE PRECISION AS similarity FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id%s ORDER BY similarity DESC LIMIT $2',
                where_clause
            );
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', m;
        END IF;

        RETURN QUERY EXECUTE full_sql USING query_vector, k;
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_ann_search(
    query_vector REAL[],
    k INTEGER DEFAULT 10,
    metric TEXT DEFAULT 'cosine',
    options JSONB DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION, search_method TEXT)
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    has_pgvector_col BOOLEAN;
    has_hnsw BOOLEAN := FALSE;
    has_ivfflat BOOLEAN := FALSE;
    m TEXT;
    _method TEXT;
    max_ef INTEGER;
    max_probes INTEGER;
    opt_ef INTEGER;
    opt_probes INTEGER;
    opt_force_exact BOOLEAN := FALSE;
    previous JSONB;
BEGIN
    PERFORM pdb_json_require_keys(options, 'options', ARRAY['ef_search', 'probes', 'force_exact']);
    m := COALESCE(metric, 'cosine');

    -- Parse options
    IF options IS NOT NULL THEN
        opt_ef := (options->>'ef_search')::INTEGER;
        opt_probes := (options->>'probes')::INTEGER;
        opt_force_exact := COALESCE((options->>'force_exact')::BOOLEAN, FALSE);
    END IF;

    -- Check pgvector column
    SELECT EXISTS(
        SELECT 1 FROM pg_attribute
        WHERE attrelid = 'pdb_node_embeddings'::regclass
          AND attname = 'pgvector_embedding'
          AND NOT attisdropped
    ) INTO has_pgvector_col;

    -- Check index types
    IF has_pgvector_col AND NOT opt_force_exact THEN
        SELECT EXISTS(
            SELECT 1 FROM pg_index idx
            JOIN pg_class ic ON ic.oid = idx.indexrelid
            JOIN pg_am am ON am.oid = ic.relam
            WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
              AND am.amname = 'hnsw'
        ) INTO has_hnsw;

        SELECT EXISTS(
            SELECT 1 FROM pg_index idx
            JOIN pg_class ic ON ic.oid = idx.indexrelid
            JOIN pg_am am ON am.oid = ic.relam
            WHERE idx.indrelid = 'pdb_node_embeddings'::regclass
              AND am.amname = 'ivfflat'
        ) INTO has_ivfflat;
    END IF;

    -- Set per-query GUCs if requested
    IF opt_ef IS NOT NULL AND has_hnsw THEN
        SELECT s.max_val::INTEGER INTO max_ef
        FROM pdb_pgvector_setting('hnsw.ef_search') s;
        IF max_ef IS NULL THEN
            RAISE EXCEPTION 'there is no hnsw.ef_search to set: this session cannot load pgvector';
        END IF;
        IF opt_ef < 1 OR opt_ef > max_ef THEN
            RAISE EXCEPTION 'ef_search must be between 1 and %, got %', max_ef, opt_ef;
        END IF;
        EXECUTE format('SET LOCAL hnsw.ef_search = %s', opt_ef);
    END IF;

    IF opt_probes IS NOT NULL AND has_ivfflat THEN
        SELECT s.max_val::INTEGER INTO max_probes
        FROM pdb_pgvector_setting('ivfflat.probes') s;
        IF max_probes IS NULL THEN
            RAISE EXCEPTION 'there is no ivfflat.probes to set: this session cannot load pgvector';
        END IF;
        IF opt_probes < 1 OR opt_probes > max_probes THEN
            RAISE EXCEPTION 'probes must be between 1 and %, got %', max_probes, opt_probes;
        END IF;
        EXECUTE format('SET LOCAL ivfflat.probes = %s', opt_probes);
    END IF;

    -- Determine search method
    IF opt_force_exact THEN
        _method := 'brute_force_simd';
    ELSIF has_hnsw THEN
        _method := 'hnsw';
    ELSIF has_ivfflat THEN
        _method := 'ivfflat';
    ELSIF has_pgvector_col THEN
        _method := 'exact_pgvector';
    ELSE
        _method := 'brute_force_simd';
    END IF;

    -- Execute search with method reporting
    IF has_pgvector_col AND NOT opt_force_exact THEN
        -- As in pdb_vector_search, sort again what the index scan returns.
        previous := _pdb_ann_reach(k);
        IF m = 'cosine' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 - q.distance)::DOUBLE PRECISION, $3::TEXT
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k, _method;
        ELSIF m = 'euclidean' OR m = 'l2' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (1.0 / (1.0 + q.distance))::DOUBLE PRECISION, $3::TEXT
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<->) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k, _method;
        ELSIF m = 'inner_product' OR m = 'ip' THEN
            RETURN QUERY EXECUTE format(
                'SELECT q.node_id, (-q.distance)::DOUBLE PRECISION, $3::TEXT
                 FROM (SELECT n.node_id, ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector AS distance
                       FROM pdb_nodes n
                       JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
                       WHERE ne.pgvector_embedding IS NOT NULL
                       ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<#>) $1::%1$I.vector
                       LIMIT $2) q
                 ORDER BY q.distance + 0',
                pdb_pgvector_schema())
                USING query_vector, k, _method;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine, euclidean/l2, or inner_product/ip.', m;
        END IF;
        PERFORM _pdb_ann_restore(previous);
    ELSE
        -- Brute-force SIMD fallback
        IF m = 'cosine' THEN
            RETURN QUERY
            SELECT n.node_id,
                   pdb_cosine_similarity(ne.embedding, query_vector)::DOUBLE PRECISION AS similarity,
                   _method AS search_method
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSIF m = 'euclidean' OR m = 'l2' THEN
            RETURN QUERY
            SELECT n.node_id,
                   (1.0 / (1.0 + sqrt((SELECT sum((a - b)^2) FROM unnest(ne.embedding, query_vector) AS t(a, b)))))::DOUBLE PRECISION AS similarity,
                   _method AS search_method
            FROM pdb_nodes n
            JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
            ORDER BY similarity DESC
            LIMIT k;
        ELSE
            RAISE EXCEPTION 'Unknown metric: %. Use cosine or euclidean.', m;
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION pdb_hybrid_search(
    p_query     TEXT,
    p_vector    REAL[] DEFAULT NULL,
    p_k         INTEGER DEFAULT 10,
    p_graph_id  INTEGER DEFAULT 1
) RETURNS TABLE(
    node_id        BIGINT,
    node_label     TEXT,
    node_name      TEXT,
    graph_score    FLOAT,
    vector_score   FLOAT,
    text_score     FLOAT,
    combined_score FLOAT
)
LANGUAGE plpgsql STABLE
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
-- Candidates first, then the fusion.  Scoring EVERY node of the graph --
-- a degree count with an OR-join into the edges, a cosine over the
-- embedding arrays and a tsvector of the whole container, per node, after
-- a max-degree pass over the whole graph -- costs in proportion to the
-- graph, not to the answer.  Each signal names its own top candidates
-- through the structure that serves it -- the registered full-text
-- index's GIN when one exists (pdb_node_fulltext), pgvector's ANN index
-- when one was built on the vector column pdb_vector_setup adds -- and only
-- the candidates' degrees are read.  Reciprocal Rank Fusion over the three
-- lists; a node absent from a list ranks after every node in it; the
-- graph score is the candidate's degree over the candidates' largest.  A
-- query that matches nothing by text or vector returns nothing.
DECLARE
    v_tsquery    TSQUERY;
    v_cap        INT := LEAST(GREATEST(COALESCE(p_k, 10) * 20, 200), 50000);
    v_ft_index   TEXT;
    v_vec_schema TEXT;
    v_vec_col    BOOLEAN := false;
    v_vec_sql    TEXT;
    v_previous   JSONB;
    v_t_ids      BIGINT[];
    v_t_scores   FLOAT[];
    v_v_ids      BIGINT[];
    v_v_scores   FLOAT[];
    v_rrf_k      CONSTANT INT := 60;
BEGIN
    -- k bounds the candidate lists (v_cap, twenty candidates a result
    -- with a floor and a ceiling): a k in the millions would size two
    -- sorted scans with an aggregate over tens of millions of rows for
    -- one call, so it is refused, the way an unknown metric is.
    IF p_k IS NOT NULL AND (p_k < 1 OR p_k > 10000) THEN
        RAISE EXCEPTION 'pdb_hybrid_search: k must be between 1 and 10000, got %', p_k;
    END IF;
    BEGIN
        v_tsquery := plainto_tsquery('english', p_query);
    EXCEPTION
        WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
        WHEN OTHERS THEN
        BEGIN
            v_tsquery := websearch_to_tsquery('english', p_query);
        EXCEPTION
            WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;
            WHEN OTHERS THEN
            v_tsquery := NULL;
        END;
    END;
    IF v_tsquery IS NOT NULL AND numnode(v_tsquery) = 0 THEN
        v_tsquery := NULL;
    END IF;

    -- The text signal's structure: a registered node full-text index
    -- (its documents and GIN), else the container itself.
    SELECT r.index_name INTO v_ft_index
      FROM pdb_node_fulltext_indexes r
     ORDER BY r.index_name LIMIT 1;

    -- The vector signal's structure: the pgvector column pdb_vector_setup
    -- adds (and an ANN index on it, if there is one), named through pgvector's own schema so
    -- the type resolves wherever the extension was installed.
    IF p_vector IS NOT NULL THEN
        SELECT n.nspname INTO v_vec_schema
          FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
         WHERE e.extname = 'vector';
        SELECT EXISTS (
            SELECT 1 FROM pg_attribute a
             WHERE a.attrelid = 'pdb_node_embeddings'::regclass
               AND a.attname = 'pgvector_embedding' AND NOT a.attisdropped)
          INTO v_vec_col;
    END IF;

    -- Text candidates: the top v_cap by rank.
    IF v_tsquery IS NOT NULL THEN
        IF v_ft_index IS NOT NULL THEN
            EXECUTE format(
                'SELECT array_agg(q.nid ORDER BY q.rank DESC, q.nid), array_agg(q.rank ORDER BY q.rank DESC, q.nid)
                   FROM (SELECT ft.nid, ts_rank(ft.document, $1)::float AS rank
                           FROM pdb_node_fulltext ft
                          WHERE ft.index_name = %L AND ft.document @@ $1
                          ORDER BY ts_rank(ft.document, $1) DESC, ft.nid
                          LIMIT %s) q', v_ft_index, v_cap)
              INTO v_t_ids, v_t_scores USING v_tsquery;
        ELSE
            SELECT array_agg(q.nid ORDER BY q.rank DESC, q.nid), array_agg(q.rank ORDER BY q.rank DESC, q.nid)
              INTO v_t_ids, v_t_scores
              FROM (SELECT n.node_id AS nid,
                           ts_rank(to_tsvector('english', COALESCE(n.properties::text, '')), v_tsquery)::float AS rank
                      FROM pdb_nodes n
                     WHERE to_tsvector('english', COALESCE(n.properties::text, '')) @@ v_tsquery
                     ORDER BY 2 DESC, n.node_id
                     LIMIT v_cap) q;
        END IF;
    END IF;

    -- Vector candidates: the top v_cap by cosine similarity.
    IF p_vector IS NOT NULL THEN
        IF v_vec_col AND v_vec_schema IS NOT NULL THEN
            v_vec_sql := format(
                'SELECT array_agg(q.nid ORDER BY q.sim DESC, q.nid), array_agg(q.sim ORDER BY q.sim DESC, q.nid)
                   FROM (SELECT ne.nid, (1.0 - (ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector))::float AS sim
                           FROM pdb_node_embeddings ne
                          WHERE ne.pgvector_embedding IS NOT NULL
                          ORDER BY ne.pgvector_embedding OPERATOR(%1$I.<=>) $1::%1$I.vector
                          LIMIT %2$s) q', v_vec_schema, v_cap);
            -- An index scan may stop by itself short of v_cap rows.
            v_previous := _pdb_ann_reach(v_cap);
            EXECUTE v_vec_sql INTO v_v_ids, v_v_scores USING p_vector;
            PERFORM _pdb_ann_restore(v_previous);
        ELSE
            SELECT array_agg(q.nid ORDER BY q.sim DESC, q.nid), array_agg(q.sim ORDER BY q.sim DESC, q.nid)
              INTO v_v_ids, v_v_scores
              FROM (SELECT ne.nid,
                           (SELECT CASE WHEN norm_a * norm_b = 0 THEN 0
                                        ELSE dot_prod / (norm_a * norm_b) END
                              FROM (SELECT sum(a * b) AS dot_prod,
                                           sqrt(sum(a * a)) AS norm_a,
                                           sqrt(sum(b * b)) AS norm_b
                                      FROM unnest(ne.embedding, p_vector) AS u(a, b)) cosine)::float AS sim
                      FROM pdb_node_embeddings ne
                     WHERE ne.embedding IS NOT NULL
                       AND array_length(ne.embedding, 1) = array_length(p_vector, 1)
                     ORDER BY 2 DESC, ne.nid
                     LIMIT v_cap) q;
        END IF;
    END IF;

    RETURN QUERY
    WITH lists AS (
        SELECT t.nid AS node_id, NULL::float AS v_score, t.score AS t_score
          FROM unnest(COALESCE(v_t_ids, '{}'::bigint[]), COALESCE(v_t_scores, '{}'::float[])) AS t(nid, score)
        UNION ALL
        SELECT v.nid, v.score, NULL::float
          FROM unnest(COALESCE(v_v_ids, '{}'::bigint[]), COALESCE(v_v_scores, '{}'::float[])) AS v(nid, score)
    ),
    cand AS (
        SELECT c.node_id,
               COALESCE(max(c.v_score), 0)::float AS v_score,
               COALESCE(max(c.t_score), 0)::float AS t_score,
               bool_or(c.v_score IS NOT NULL) AS in_v,
               bool_or(c.t_score IS NOT NULL) AS in_t
          FROM lists c
         WHERE pdb_node_in_graph_id(c.node_id, p_graph_id)
         GROUP BY c.node_id
    ),
    deg AS (
        -- Two probes into the adjacency, one per side, on the graph's
        -- topology rows (the scope helper): an OR across the endpoint
        -- columns would read the whole topology per candidate, and the
        -- pdb_edges view pays a payload probe per edge for properties the
        -- count never reads.
        SELECT c.node_id, c.v_score, c.t_score, c.in_v, c.in_t,
               ((SELECT count(*) FROM plexaridb._pdb_scope_topology(p_graph_id) t
                  WHERE t.from_node = c.node_id)
              + (SELECT count(*) FROM plexaridb._pdb_scope_topology(p_graph_id) t
                  WHERE t.to_node = c.node_id))::float AS d
          FROM cand c
    ),
    ranked AS (
        SELECT d.node_id, d.v_score, d.t_score,
               d.d / GREATEST(max(d.d) OVER (), 1) AS g_score,
               row_number() OVER (ORDER BY d.d DESC, d.node_id) AS g_rank,
               CASE WHEN d.in_v THEN row_number() OVER (ORDER BY d.in_v DESC, d.v_score DESC, d.node_id)
                    ELSE count(*) FILTER (WHERE d.in_v) OVER () + 1 END AS v_rank,
               CASE WHEN d.in_t THEN row_number() OVER (ORDER BY d.in_t DESC, d.t_score DESC, d.node_id)
                    ELSE count(*) FILTER (WHERE d.in_t) OVER () + 1 END AS t_rank
          FROM deg d
    )
    SELECT r.node_id,
           n.node_type,
           n.properties->>'name',
           r.g_score,
           r.v_score,
           r.t_score,
           (1.0 / (v_rrf_k + r.g_rank)
          + 1.0 / (v_rrf_k + r.v_rank)
          + 1.0 / (v_rrf_k + r.t_rank))::float AS c_score
      FROM ranked r
      JOIN pdb_nodes n ON n.node_id = r.node_id
     ORDER BY c_score DESC, r.node_id
     LIMIT p_k;
END;
$$;
