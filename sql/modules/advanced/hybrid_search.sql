-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Hybrid Search: multi-signal retrieval primitives
--
-- The three signal-fusion primitives hybrid retrieval is built on:
--
--   pdb_hybrid_search   — text (ts_rank) + vector (cosine) + graph-degree
--                         scores fused with Reciprocal Rank Fusion (RRF).
--   pdb_rerank          — RRF / graph-boost / diversity rerank over a
--                         JSONB result array.  Compose with anything
--                         that emits ranked node lists.
--   pdb_semantic_expand — embedding-similarity neighbour expansion.
--                         A graph algorithm, not a workflow; it is
--                         defined in sql/extension/008_extended_functions.sql.
--
-- The opinionated GraphRAG / RAG / PDF-RAG workflow wrappers
-- (pdb_graphrag_*, pdb_rag_*, pdb_pdf_rag_*) are not part of this
-- repository: they are opinionated about chunking and scoring, and belong
-- to the application, not the engine.
-- ============================================================================

-- C-language declarations are forwarded to symbols in
-- src/engine/algorithms/embedding/hybrid_search.c via MODULE_PATHNAME.

-- ============================================================================
-- pdb_hybrid_search — text + vector + graph-degree, RRF-fused
--
-- Fuses three signals: text and vector, as most hybrid search does, and
-- graph degree centrality as a third.
-- ============================================================================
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
            -- An index scan stops at 40 rows by default, short of v_cap.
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

-- ============================================================================
-- pdb_rerank — rerank a JSONB result array using various strategies
-- ============================================================================
CREATE OR REPLACE FUNCTION pdb_rerank(
    p_results JSONB,
    p_query   TEXT,
    p_method  TEXT DEFAULT 'rrf'
) RETURNS JSONB
LANGUAGE plpgsql STABLE 
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_out     JSONB := '[]'::jsonb;
    v_item    JSONB;
    v_idx     INT;
    v_score   FLOAT;
    v_arr     JSONB := '[]'::jsonb;
    v_len     INT;
    v_picked  BOOLEAN[];
    v_best_i  INT;
    v_best_s  FLOAT;
    v_label   TEXT;
    v_counts  JSONB := '{}'::jsonb;
    v_min_cnt INT;
    v_min_lbl TEXT;
    v_degree  FLOAT;
BEGIN
    PERFORM pdb_json_require(p_results, 'array', 'p_results');
    v_len := jsonb_array_length(p_results);

    IF v_len = 0 THEN
        RETURN '[]'::jsonb;
    END IF;

    IF p_method = 'rrf' THEN
        -- Reciprocal Rank Fusion: score = 1/(60 + original_rank)
        FOR v_idx IN 0 .. v_len - 1 LOOP
            v_item := p_results->v_idx;
            v_score := 1.0 / (60 + v_idx + 1);
            v_arr := v_arr || jsonb_build_array(
                v_item || jsonb_build_object('rerank_score', round(v_score::numeric, 6))
            );
        END LOOP;

        -- Sort by rerank_score descending (already sorted by original rank, but re-sort for consistency)
        SELECT COALESCE(jsonb_agg(elem ORDER BY (elem->>'rerank_score')::float DESC), '[]'::jsonb)
        INTO v_out
        FROM jsonb_array_elements(v_arr) elem;

        RETURN v_out;

    ELSIF p_method = 'graph_boost' THEN
        -- Multiply score by log(degree + 2) for each node
        FOR v_idx IN 0 .. v_len - 1 LOOP
            v_item := p_results->v_idx;
            v_score := COALESCE((v_item->>'combined_score')::float, (v_item->>'score')::float, 0);

            -- Look up degree if node_id present
            IF v_item ? 'node_id' THEN
                SELECT count(e.edge_id)::float INTO v_degree
                FROM plexaridb._pdb_scope_topology() e
                WHERE e.from_node = (v_item->>'node_id')::bigint
                   OR e.to_node = (v_item->>'node_id')::bigint;
            ELSE
                v_degree := 0;
            END IF;

            v_score := v_score * ln(v_degree + 2);
            v_arr := v_arr || jsonb_build_array(
                v_item || jsonb_build_object('rerank_score', round(v_score::numeric, 6))
            );
        END LOOP;

        SELECT COALESCE(jsonb_agg(elem ORDER BY (elem->>'rerank_score')::float DESC), '[]'::jsonb)
        INTO v_out
        FROM jsonb_array_elements(v_arr) elem;

        RETURN v_out;

    ELSIF p_method = 'diversity' THEN
        -- Greedy selection maximizing label diversity
        v_picked := array_fill(FALSE, ARRAY[v_len]);

        FOR v_idx IN 1 .. v_len LOOP
            -- Find least-represented label among already picked
            v_min_cnt := 2147483647;
            v_min_lbl := NULL;
            v_best_i := -1;
            v_best_s := -1;

            -- Try each unpicked item; pick from the label with fewest selections
            FOR v_best_i IN 0 .. v_len - 1 LOOP
                IF NOT v_picked[v_best_i + 1] THEN
                    v_label := COALESCE(
                        p_results->v_best_i->>'node_label',
                        p_results->v_best_i->>'label',
                        'unknown'
                    );
                    EXIT;  -- just get any label to initialize
                END IF;
            END LOOP;

            -- Greedy pick: among unpicked, find the one whose label count is lowest,
            -- breaking ties by original score
            v_best_i := -1;
            v_best_s := -1;
            v_min_cnt := 2147483647;

            FOR v_idx IN 0 .. v_len - 1 LOOP
                CONTINUE WHEN v_picked[v_idx + 1];

                v_item := p_results->v_idx;
                v_label := COALESCE(
                    v_item->>'node_label',
                    v_item->>'label',
                    'unknown'
                );
                v_score := COALESCE(
                    (v_item->>'combined_score')::float,
                    (v_item->>'score')::float,
                    0
                );

                -- Current count for this label
                DECLARE
                    v_cur_cnt INT := COALESCE((v_counts->>v_label)::int, 0);
                BEGIN
                    IF v_cur_cnt < v_min_cnt
                       OR (v_cur_cnt = v_min_cnt AND v_score > v_best_s) THEN
                        v_min_cnt := v_cur_cnt;
                        v_best_i := v_idx;
                        v_best_s := v_score;
                        v_min_lbl := v_label;
                    END IF;
                END;
            END LOOP;

            IF v_best_i >= 0 THEN
                v_picked[v_best_i + 1] := TRUE;
                v_out := v_out || jsonb_build_array(
                    (p_results->v_best_i) || jsonb_build_object(
                        'rerank_score', round((1.0 / v_idx)::numeric, 6)
                    )
                );
                v_counts := v_counts || jsonb_build_object(
                    v_min_lbl,
                    COALESCE((v_counts->>v_min_lbl)::int, 0) + 1
                );
            END IF;
        END LOOP;

        RETURN v_out;

    ELSE
        RAISE EXCEPTION 'Unknown rerank method "%". Supported: rrf, graph_boost, diversity', p_method;
    END IF;
END;
$$;

COMMENT ON FUNCTION pdb_hybrid_search(TEXT, REAL[], INTEGER, INTEGER) IS
'Multi-signal search combining text (ts_rank), vector (cosine similarity), and graph (degree) scores with Reciprocal Rank Fusion.';

COMMENT ON FUNCTION pdb_rerank(JSONB, TEXT, TEXT) IS
'Rerank a JSONB result array using rrf, graph_boost, or diversity strategies.';
