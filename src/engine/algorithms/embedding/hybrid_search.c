/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB: hybrid_search.c — semantic neighbour expansion.
 *
 * Holds one primitive: pdb_semantic_expand(query_vec, seed_id, hops,
 * threshold, max_results) — BFS traversal that scores each neighbour
 * by vector similarity to a query embedding.  A graph algorithm, not
 * a workflow.
 *
 * pdb_hybrid_search and pdb_rerank live alongside this on the SQL
 * side (sql/modules/advanced/hybrid_search.sql) since they're pure
 * plpgsql.
 *
 * GraphRAG-shaped workflow functions (pdb_graphrag_chunk_text,
 * pdb_graphrag_search, pdb_graphrag_extract_keywords) are opinionated
 * about chunk sizes, scoring weights, and tokenization, and are not part
 * of this repository.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/jsonb.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>
#include <ctype.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */


PG_FUNCTION_INFO_V1(pdb_semantic_expand);

/* ============================================================================
 * Semantic Path Expansion
 *
 * BFS traversal from a start node (or k-nearest-neighbor (KNN) seeds) that
 * scores each neighbor by vector similarity to a query embedding.  Each hop
 * computes the cosine similarity of the neighbor's embedding to the query,
 * rather than scoring by a decay over distance from the seed.
 *
 * Algorithm:
 *   1. If start_node given: use it as single seed. Otherwise, KNN seeds.
 *   2. BFS expansion: for each depth 1..max_depth:
 *      a. Get neighbors of frontier nodes
 *      b. Fetch their embeddings from pdb_node_embeddings
 *      c. Compute cosine_similarity(neighbor.embedding, query_vector)
 *      d. Keep neighbors where similarity >= threshold
 *   3. Sort by similarity DESC, return top results
 *
 * This avoids per-node LLM calls by using pre-computed embeddings.
 * ============================================================================ */

extern float4 pdb_simd_cosine_similarity(const float4 *vec1, const float4 *vec2, int len);

/* Per-row result + SRF iteration state for pdb_semantic_expand. */
typedef struct {
    int64   node_id;
    float8  score;
    int32   depth;
    char   *path;       /* JSON array of node IDs in traversal path */
} SearchResult;

typedef struct {
    SearchResult *results;
    int           count;
    int           call_idx;
} SearchState;

#define SEM_HASH_SIZE 8192
/* Admit at most half the table, so a slot probe always finds a free slot. */
#define SEM_MAX_VISITED (SEM_HASH_SIZE / 2)

/* The slot holding nid, or the free slot where it would go. */
static unsigned int
sem_slot(const int64 *ids, int64 nid)
{
    unsigned int h = (unsigned int) ((uint64) nid % SEM_HASH_SIZE);

    while (ids[h] != -1 && ids[h] != nid)
        h = (h + 1) % SEM_HASH_SIZE;
    return h;
}

/* The JSON array of node ids from the seed to the node in slot h, following
 * each node's parent (-1 at a seed); depth is at most 5, so a fixed array. */
static char *
sem_path(const int64 *ids, const int64 *parents, unsigned int h)
{
    int64          chain[8];
    int            len = 0;
    StringInfoData buf;

    for (;;)
    {
        CHECK_FOR_INTERRUPTS();
        chain[len++] = ids[h];
        if (parents[h] == -1 || len == lengthof(chain))
            break;
        h = sem_slot(ids, parents[h]);
        if (ids[h] == -1)
            break;
    }
    initStringInfo(&buf);
    appendStringInfoChar(&buf, '[');
    while (len-- > 0)
    {
        appendStringInfo(&buf, INT64_FORMAT, chain[len]);
        if (len > 0)
            appendStringInfoChar(&buf, ',');
    }
    appendStringInfoChar(&buf, ']');
    return buf.data;
}

Datum
pdb_semantic_expand(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    SearchState    *state;

    if (SRF_IS_FIRSTCALL())
    {
        MemoryContext   oldcontext;
        ArrayType      *query_arr;
        int64           start_node;
        bool            have_start;
        int             max_depth;
        float8          threshold;
        int             top_k;
        Datum          *vec_datums;
        int             vec_len;
        float4         *query_vec;
        bool            need_spi_finish = false;
        int             spi_result;
        int             i;
        int             gid = get_current_graph_id();

        /* Visited hash table; a node's parent is the node it was reached
         * from (-1 for a seed), for the path column. */
        int64          *visited_ids;
        int64          *visited_parents;
        float8         *visited_scores;
        int32          *visited_depths;
        int             visited_count = 0;

        funcctx = SRF_FIRSTCALL_INIT();

        if (PG_ARGISNULL(0))
            SRF_RETURN_DONE(funcctx);

        /* Args: query_vector REAL[], start_node BIGINT, max_depth INT,
         *       threshold DOUBLE PRECISION, top_k INT */
        query_arr = PG_GETARG_ARRAYTYPE_P(0);

        have_start = !PG_ARGISNULL(1);
        start_node = have_start ? PG_GETARG_INT64(1) : 0;

        max_depth = PG_ARGISNULL(2) ? 2 : PG_GETARG_INT32(2);
        threshold = PG_ARGISNULL(3) ? 0.3 : PG_GETARG_FLOAT8(3);
        top_k     = PG_ARGISNULL(4) ? 50 : PG_GETARG_INT32(4);

        if (max_depth < 1 || max_depth > 5)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("max_depth must be between 1 and 5")));
        if (threshold < 0.0 || threshold > 1.0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("threshold must be between 0.0 and 1.0")));
        if (top_k < 1 || top_k > 1000)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("top_k must be between 1 and 1000")));

        /* Decode query vector */
        deconstruct_array(query_arr, FLOAT4OID, 4, true, TYPALIGN_INT,
                          &vec_datums, NULL, &vec_len);

        if (vec_len == 0)
            SRF_RETURN_DONE(funcctx);

        query_vec = palloc_extended(sizeof(float4) * vec_len, MCXT_ALLOC_HUGE);
        for (i = 0; i < vec_len; i++)
            query_vec[i] = DatumGetFloat4(vec_datums[i]);

        /* Allocate visit tracking in caller context */
        visited_ids    = palloc0(sizeof(int64) * SEM_HASH_SIZE);
        visited_scores = palloc0(sizeof(float8) * SEM_HASH_SIZE);
        visited_depths = palloc0(sizeof(int32) * SEM_HASH_SIZE);
        visited_parents = palloc(sizeof(int64) * SEM_HASH_SIZE);

        for (i = 0; i < SEM_HASH_SIZE; i++)
            visited_ids[i] = visited_parents[i] = -1;

        /* Connect to SPI */
        spi_result = SPI_connect();
        if (spi_result == SPI_OK_CONNECT)
            need_spi_finish = true;
        else if (spi_result != SPI_ERROR_CONNECT)
            elog(ERROR, "pdb_semantic_expand: SPI_connect failed: %d", spi_result);

        /* Step 1: Seed nodes */
        if (have_start)
        {
            /* Single start node: compute its similarity to query */
            StringInfoData seed_sql;
            initStringInfo(&seed_sql);
            appendStringInfoString(&seed_sql,
                "SELECT n.node_id, ne.embedding "
                "FROM pdb_nodes n");
            pdb_scope_join(&seed_sql, "n", PDB_SCOPE_NODE, gid);
            appendStringInfo(&seed_sql,
                " JOIN pdb_node_embeddings ne ON ne.nid = n.node_id"
                " WHERE n.node_id = " INT64_FORMAT,
                start_node);

            spi_result = SPI_execute(seed_sql.data, true, 1);
            if (spi_result == SPI_OK_SELECT && SPI_processed > 0)
            {
                bool isnull;
                int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1, &isnull));
                Datum emb_datum = SPI_getbinval(SPI_tuptable->vals[0],
                                                SPI_tuptable->tupdesc, 2, &isnull);

                float8 sim = 0.0;
                if (!isnull)
                {
                    ArrayType *emb_arr = DatumGetArrayTypeP(emb_datum);
                    Datum *emb_d; bool *emb_n; int emb_len;
                    deconstruct_array(emb_arr, FLOAT4OID, 4, true, TYPALIGN_INT,
                                      &emb_d, &emb_n, &emb_len);
                    if (emb_len == vec_len)
                    {
                        float4 *emb_vec = palloc_extended(sizeof(float4) * emb_len, MCXT_ALLOC_HUGE);
                        int ei;
                        for (ei = 0; ei < emb_len; ei++)
                            emb_vec[ei] = DatumGetFloat4(emb_d[ei]);
                        sim = (float8)pdb_simd_cosine_similarity(query_vec, emb_vec, vec_len);
                        pfree(emb_vec);
                    }
                }

                {
                    unsigned int h = (unsigned int) ((uint64) nid % SEM_HASH_SIZE);
                    visited_ids[h] = nid;
                    visited_scores[h] = sim;
                    visited_depths[h] = 0;
                    visited_count++;
                }
            }
            else
            {
                /* Start node has no embedding - add with score 0 */
                unsigned int h = (unsigned int) ((uint64) start_node % SEM_HASH_SIZE);
                visited_ids[h] = start_node;
                visited_scores[h] = 0.0;
                visited_depths[h] = 0;
                visited_count++;
            }
            pfree(seed_sql.data);
        }
        else
        {
            /* No start node: use KNN vector search for seeds */
            StringInfoData knn_sql;
            initStringInfo(&knn_sql);
            appendStringInfo(&knn_sql,
                "SELECT vs.node_id, vs.similarity "
                "FROM pdb_vector_search(ARRAY[");

            for (i = 0; i < vec_len; i++)
            {
                if (i > 0) appendStringInfoChar(&knn_sql, ',');
                appendStringInfo(&knn_sql, "%g", query_vec[i]);
            }
            appendStringInfo(&knn_sql, "]::real[], %d, 'cosine') vs",
                             top_k < 20 ? 10 : 5);

            spi_result = SPI_execute(knn_sql.data, true, 0);
            if (spi_result == SPI_OK_SELECT)
            {
                for (i = 0; i < (int)SPI_processed; i++)
                {
                    bool isnull;
                    int64 nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                              SPI_tuptable->tupdesc, 1, &isnull));
                    float8 sim = DatumGetFloat8(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));

                    unsigned int h = sem_slot(visited_ids, nid);

                    CHECK_FOR_INTERRUPTS();
                    if (visited_ids[h] == -1 && visited_count < SEM_MAX_VISITED)
                    {
                        visited_ids[h] = nid;
                        visited_scores[h] = sim;
                        visited_depths[h] = 0;
                        visited_count++;
                    }
                }
            }
            pfree(knn_sql.data);
        }

        /* Step 2: Semantic BFS expansion - score neighbors by vector similarity */
        {
            int depth;
            for (depth = 1; depth <= max_depth; depth++)
            {
                int64          *frontier_ids;
                int             frontier_count = 0;
                StringInfoData  expand_sql;

                frontier_ids = palloc(sizeof(int64) * SEM_HASH_SIZE);
                for (i = 0; i < SEM_HASH_SIZE; i++)
                {
                    if (visited_ids[i] != -1 && visited_depths[i] == depth - 1)
                        frontier_ids[frontier_count++] = visited_ids[i];
                }

                if (frontier_count == 0)
                {
                    pfree(frontier_ids);
                    break;
                }

                /* Get neighbors WITH their embeddings in one query.  LEFT
                 * JOIN: a neighbour without an embedding still comes back,
                 * and scores 0 below. */
                initStringInfo(&expand_sql);
                appendStringInfoString(&expand_sql,
                    "SELECT n.node_id, ne.embedding, e.from_node AS parent "
                    "FROM pdb_edges e");
                pdb_scope_join(&expand_sql, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfoString(&expand_sql,
                    " JOIN pdb_nodes n ON n.node_id = e.to_node");
                pdb_scope_join(&expand_sql, "n", PDB_SCOPE_NODE, gid);
                appendStringInfoString(&expand_sql,
                    " LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id"
                    " WHERE e.from_node IN (");

                for (i = 0; i < frontier_count; i++)
                {
                    if (i > 0) appendStringInfoChar(&expand_sql, ',');
                    appendStringInfo(&expand_sql, INT64_FORMAT, frontier_ids[i]);
                }

                appendStringInfoString(&expand_sql,
                    ") UNION ALL "
                    "SELECT n.node_id, ne.embedding, e.to_node AS parent "
                    "FROM pdb_edges e");
                pdb_scope_join(&expand_sql, "e", PDB_SCOPE_EDGE, gid);
                appendStringInfoString(&expand_sql,
                    " JOIN pdb_nodes n ON n.node_id = e.from_node");
                pdb_scope_join(&expand_sql, "n", PDB_SCOPE_NODE, gid);
                appendStringInfoString(&expand_sql,
                    " LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id"
                    " WHERE e.to_node IN (");

                for (i = 0; i < frontier_count; i++)
                {
                    if (i > 0) appendStringInfoChar(&expand_sql, ',');
                    appendStringInfo(&expand_sql, INT64_FORMAT, frontier_ids[i]);
                }
                /* By neighbour, then parent: a node reached from several
                 * frontier nodes takes the smallest id as its parent. */
                appendStringInfoString(&expand_sql, ") ORDER BY 1, 3");

                spi_result = SPI_execute(expand_sql.data, true, 0);
                if (spi_result == SPI_OK_SELECT)
                {
                    int j;
                    for (j = 0; j < (int)SPI_processed; j++)
                    {
                        bool isnull;
                        int64 neighbor = DatumGetInt64(SPI_getbinval(
                            SPI_tuptable->vals[j], SPI_tuptable->tupdesc, 1, &isnull));

                        unsigned int h = sem_slot(visited_ids, neighbor);

                        CHECK_FOR_INTERRUPTS();
                        if (visited_ids[h] != -1)
                            continue;  /* Already visited */
                        if (visited_count >= SEM_MAX_VISITED)
                            break;     /* Table full: stop admitting */

                        /* Compute vector similarity for this neighbor */
                        {
                            Datum emb_datum = SPI_getbinval(
                                SPI_tuptable->vals[j], SPI_tuptable->tupdesc, 2, &isnull);

                            float8 sim = 0.0;
                            if (!isnull)
                            {
                                ArrayType *emb_arr = DatumGetArrayTypeP(emb_datum);
                                Datum *emb_d; bool *emb_n; int emb_len;
                                deconstruct_array(emb_arr, FLOAT4OID, 4, true, TYPALIGN_INT,
                                                  &emb_d, &emb_n, &emb_len);
                                if (emb_len == vec_len)
                                {
                                    float4 *emb_vec = palloc_extended(sizeof(float4) * emb_len, MCXT_ALLOC_HUGE);
                                    int ei;
                                    for (ei = 0; ei < emb_len; ei++)
                                        emb_vec[ei] = DatumGetFloat4(emb_d[ei]);
                                    sim = (float8)pdb_simd_cosine_similarity(
                                        query_vec, emb_vec, vec_len);
                                    pfree(emb_vec);
                                }
                            }

                            /* Only include if above similarity threshold */
                            if (sim >= threshold)
                            {
                                visited_ids[h] = neighbor;
                                visited_parents[h] = DatumGetInt64(SPI_getbinval(
                                    SPI_tuptable->vals[j], SPI_tuptable->tupdesc, 3, &isnull));
                                visited_scores[h] = sim;
                                visited_depths[h] = depth;
                                visited_count++;
                            }
                        }
                    }
                }

                pfree(frontier_ids);
                pfree(expand_sql.data);

                CHECK_FOR_INTERRUPTS();
            }
        }

        if (need_spi_finish)
            SPI_finish();

        /* Step 3: Sort by similarity DESC, copy to multi_call_memory_ctx */
        {
            SearchResult *all_results;
            int           n = 0;
            int           limit;

            all_results = palloc_extended(sizeof(SearchResult) * (visited_count > 0 ? visited_count : 1), MCXT_ALLOC_HUGE);

            for (i = 0; i < SEM_HASH_SIZE; i++)
            {
                CHECK_FOR_INTERRUPTS();
                if (visited_ids[i] != -1)
                {
                    all_results[n].node_id = visited_ids[i];
                    all_results[n].score = visited_scores[i];
                    all_results[n].depth = visited_depths[i];
                    all_results[n].path = sem_path(visited_ids, visited_parents, i);
                    n++;
                }
            }

            limit = (n < top_k) ? n : top_k;
            {
                int ii, jj;
                for (ii = 0; ii < limit && ii < n - 1; ii++)
                {
                    int max_idx = ii;
                    CHECK_FOR_INTERRUPTS();
                    for (jj = ii + 1; jj < n; jj++)
                    {
                        if (all_results[jj].score > all_results[max_idx].score)
                            max_idx = jj;
                    }
                    if (max_idx != ii)
                    {
                        SearchResult tmp = all_results[ii];
                        all_results[ii] = all_results[max_idx];
                        all_results[max_idx] = tmp;
                    }
                }
                n = limit;
            }

            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

            state = palloc0(sizeof(SearchState));
            state->count = n;
            state->results = palloc_extended(sizeof(SearchResult) * (n > 0 ? n : 1), MCXT_ALLOC_HUGE);
            state->call_idx = 0;

            for (i = 0; i < n; i++)
            {
                state->results[i].node_id = all_results[i].node_id;
                state->results[i].score = all_results[i].score;
                state->results[i].depth = all_results[i].depth;
                state->results[i].path = pstrdup(all_results[i].path);
            }

            funcctx->user_fctx = state;

            {
                TupleDesc tupdesc = CreateTemplateTupleDesc(4);
                TupleDescInitEntry(tupdesc, 1, "node_id", INT8OID, -1, 0);
                TupleDescInitEntry(tupdesc, 2, "similarity", FLOAT8OID, -1, 0);
                TupleDescInitEntry(tupdesc, 3, "depth", INT4OID, -1, 0);
                TupleDescInitEntry(tupdesc, 4, "path", TEXTOID, -1, 0);
                funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            }

            MemoryContextSwitchTo(oldcontext);
        }
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (SearchState *) funcctx->user_fctx;

    if (state->call_idx < state->count)
    {
        Datum       values[4];
        bool        nulls[4] = {false, false, false, false};
        HeapTuple   tuple;
        int         idx = state->call_idx;

        values[0] = Int64GetDatum(state->results[idx].node_id);
        values[1] = Float8GetDatum(state->results[idx].score);
        values[2] = Int32GetDatum(state->results[idx].depth);

        if (state->results[idx].path != NULL)
            values[3] = CStringGetTextDatum(state->results[idx].path);
        else
            nulls[3] = true;

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        state->call_idx++;

        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
