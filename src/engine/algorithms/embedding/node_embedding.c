/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Node Embedding (DeepWalk-style)
 * ================================
 * Generate node embeddings using random walk-based methods.
 *
 * Implements a simplified version of DeepWalk/Node2Vec:
 * 1. Perform multiple random walks from each node
 * 2. Build co-occurrence matrix from walk windows
 * 3. Apply dimensionality reduction via power iteration
 *
 * The result is a low-dimensional vector for each node that captures
 * structural similarity - nodes in similar positions get similar vectors.
 *
 * Also provides a degree-based embedding as a fast baseline.
 *
 * Use Cases:
 * - Node classification features
 * - Link prediction features
 * - Graph visualization (2D/3D embedding)
 * - Community detection via embedding clustering
 *
 * References:
 * - Perozzi et al. (2014): "DeepWalk: Online Learning of Social Representations"
 * - Grover & Leskovec (2016): "node2vec: Scalable Feature Learning for Networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/hsearch.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_node_embedding);
PG_FUNCTION_INFO_V1(pdb_structural_embedding);
PG_FUNCTION_INFO_V1(pdb_property_embedding);

typedef struct {
    int64   node_id;
    float8  dim1;
    float8  dim2;
    float8  dim3;
    float8  dim4;
} EmbedEntry;

typedef struct {
    EmbedEntry *entries;
    int         count;
    int         call_idx;
} EmbedState;

/*
 * Simple LCG pseudo-random for deterministic walks
 */
static int
embed_rand_int(unsigned int *seed, int max_val)
{
    *seed = (*seed * 1103515245 + 12345) & 0x7fffffff;
    return (int)(*seed % max_val);
}

/*
 * pdb_node_embedding
 *
 * Compute 4-dimensional node embeddings using random walk co-occurrence.
 *
 * Parameters:
 *   walks_per_node: number of random walks per node (default 10)
 *   walk_length: length of each random walk (default 5)
 *
 * Returns (node_id, dim1, dim2, dim3, dim4).
 */
Datum
pdb_node_embedding(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;
    EmbedState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int walks_per_node = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        int walk_length = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 5;
        int i, j;

        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();

        if (walks_per_node < 1) walks_per_node = 1;
        if (walks_per_node > 100) walks_per_node = 100;
        if (walk_length < 2) walk_length = 2;
        if (walk_length > 20) walk_length = 20;

        int n = 0;
        int64 *node_ids = NULL;
        int32 *degrees = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        {
        /* Read the graph from the store through GraphView only while no
         * change waits outside the base (no delta, staged or segment
         * rows): this read lists the base's nodes and ignores the delta.
         * Otherwise the SQL path below answers.  A base built before this
         * transaction's nodes and edges would silently narrow the pass to
         * the nodes the base holds. */
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("node_embedding", reads, lengthof(reads));
        if (gv != NULL &&
            graph_store_delta_count() == 0 &&
            graph_store_staged_count() == 0 &&
            graph_store_segments_pending() == 0)
        {
            int64 *all_nodes;
            int32  all_n = 0;

            all_nodes = graphview_get_all_nodes(gv, &all_n);
            if (all_nodes && all_n > 0)
            {
                HASHCTL hash_ctl;
                HTAB *id_to_index;
                bool found;

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_node_embedding");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("ne_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                for (i = 0; i < n; i++)
                {
                    int32 nc = 0;
                    int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                    int kk;
                    CHECK_FOR_INTERRUPTS();
                    if (!nb) continue;
                    for (kk = 0; kk < nc; kk++)
                    {
                        int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent[1];
                            if (!adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                /* degrees[] is each neighbour list's
                                 * length: a self-loop is one entry */
                                degrees[i]++;
                                if (idx != i)
                                    degrees[idx]++;
                            }
                        }
                    }
                }

                hash_destroy(id_to_index);
                used_csr = true;
            }
            else if (all_nodes)
            {
                pfree(all_nodes);
            }
        }
        }  /* end GraphView gv scope */

        if (used_csr && n == 0) {
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(EmbedState));
            funcctx->user_fctx = state;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "embedding: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(EmbedState));
            funcctx->user_fctx = state;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency lists */
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_node_embedding");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "embedding: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                /* degrees[] is each neighbour list's length: a self-loop
                 * is one entry */
                degrees[fi]++;
                if (ti != fi)
                    degrees[ti]++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Build neighbor lists for efficient random walks */
        int **neighbors = palloc_extended(n * sizeof(int *), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            int k = 0;
            CHECK_FOR_INTERRUPTS();
            neighbors[i] = palloc_extended(degrees[i] * sizeof(int), MCXT_ALLOC_HUGE);
            for (j = 0; j < n; j++) {
                if (adj[i * n + j])
                    neighbors[i][k++] = j;
            }
        }

        /* Build co-occurrence matrix using random walks */
        float8 *cooccur = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(float8), true, "pdb_node_embedding");
        unsigned int seed = 42;
        int window = 2;  /* Context window size */

        for (i = 0; i < n; i++) {
            int w;
            if (degrees[i] == 0) continue;

            for (w = 0; w < walks_per_node; w++) {
                /* Perform random walk */
                int *walk = palloc_extended(walk_length * sizeof(int), MCXT_ALLOC_HUGE);
                int step;

                walk[0] = i;
                for (step = 1; step < walk_length; step++) {
                    int prev = walk[step - 1];
                    if (degrees[prev] == 0) {
                        walk[step] = prev;
                    } else {
                        walk[step] = neighbors[prev][embed_rand_int(&seed, degrees[prev])];
                    }
                }

                /* Update co-occurrence within window */
                for (step = 0; step < walk_length; step++) {
                    int ctx;
                    CHECK_FOR_INTERRUPTS();
                    for (ctx = step + 1; ctx < step + window + 1 && ctx < walk_length; ctx++) {
                        cooccur[walk[step] * n + walk[ctx]] += 1.0;
                        cooccur[walk[ctx] * n + walk[step]] += 1.0;
                    }
                }

                pfree(walk);
            }

            if (i % 20 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* Normalize co-occurrence to PMI-like values */
        float8 total = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                total += cooccur[i * n + j];
            }
        }

        if (total > 0) {
            float8 *row_sums = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    row_sums[i] += cooccur[i * n + j];
                }
            }

            /* Convert to PPMI (Positive Pointwise Mutual Information) */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (cooccur[i * n + j] > 0 && row_sums[i] > 0 && row_sums[j] > 0) {
                        float8 pmi = log((cooccur[i * n + j] * total) /
                                        (row_sums[i] * row_sums[j]));
                        cooccur[i * n + j] = pmi > 0 ? pmi : 0;
                    } else {
                        cooccur[i * n + j] = 0;
                    }
                }
            }
            pfree(row_sums);
        }

        /* Power iteration to extract top 4 eigenvectors */
        int dims = 4;
        float8 *embeddings = palloc0(n * dims * sizeof(float8));
        int d;

        for (d = 0; d < dims; d++) {
            float8 *vec = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
            float8 *new_vec = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
            int it;

            /* Random init */
            for (i = 0; i < n; i++)
                vec[i] = (float8)(embed_rand_int(&seed, 1000)) / 1000.0 - 0.5;

            /* Orthogonalize against previous eigenvectors */
            for (it = 0; it < 50; it++) {
                /* Matrix-vector multiply */
                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    new_vec[i] = 0;
                    for (j = 0; j < n; j++) {
                        new_vec[i] += cooccur[i * n + j] * vec[j];
                    }
                }

                /* Subtract projection onto previous eigenvectors */
                {
                    int prev_d;
                    for (prev_d = 0; prev_d < d; prev_d++) {
                        float8 dot = 0;
                        CHECK_FOR_INTERRUPTS();
                        for (i = 0; i < n; i++)
                            dot += new_vec[i] * embeddings[i * dims + prev_d];
                        for (i = 0; i < n; i++)
                            new_vec[i] -= dot * embeddings[i * dims + prev_d];
                    }
                }

                /* Normalize */
                {
                    float8 norm = 0;
                    for (i = 0; i < n; i++)
                        norm += new_vec[i] * new_vec[i];
                    norm = sqrt(norm);
                    if (norm > 1e-10) {
                        for (i = 0; i < n; i++)
                            vec[i] = new_vec[i] / norm;
                    }
                }

                CHECK_FOR_INTERRUPTS();
            }

            for (i = 0; i < n; i++)
                embeddings[i * dims + d] = vec[i];

            pfree(vec);
            pfree(new_vec);
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(EmbedState));
        state->entries = palloc_extended(n * sizeof(EmbedEntry), MCXT_ALLOC_HUGE);
        state->count = n;
        state->call_idx = 0;

        for (i = 0; i < n; i++) {
            state->entries[i].node_id = node_ids[i];
            state->entries[i].dim1 = embeddings[i * dims + 0];
            state->entries[i].dim2 = embeddings[i * dims + 1];
            state->entries[i].dim3 = embeddings[i * dims + 2];
            state->entries[i].dim4 = embeddings[i * dims + 3];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);

        /* Clean up neighbor lists */
        for (i = 0; i < n; i++)
            pfree(neighbors[i]);
        pfree(neighbors);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (EmbedState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->entries[idx].node_id);
        values[1] = Float8GetDatum(state->entries[idx].dim1);
        values[2] = Float8GetDatum(state->entries[idx].dim2);
        values[3] = Float8GetDatum(state->entries[idx].dim3);
        values[4] = Float8GetDatum(state->entries[idx].dim4);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_structural_embedding
 *
 * Fast structural embedding using degree, clustering coefficient,
 * and local neighborhood features.
 *
 * Returns (node_id, degree, clustering, avg_neighbor_degree, triangle_count)
 * as a feature vector per node.
 */
Datum
pdb_structural_embedding(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64   node_id;
        int32   degree;
        float8  clustering;
        float8  avg_neighbor_deg;
        int32   triangles;
    } StructEntry;

    typedef struct {
        StructEntry *entries;
        int          count;
        int          call_idx;
    } StructState;

    StructState *sstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj_mat = NULL;
        int32 *deg = NULL;
        bool used_csr = false;

        {
        /* Read the graph from the store through GraphView only while no
         * change waits outside the base (no delta, staged or segment
         * rows): this read lists the base's nodes and ignores the delta.
         * Otherwise the SQL path below answers.  A base built before this
         * transaction's nodes and edges would silently narrow the pass to
         * the nodes the base holds. */
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("structural_embedding", reads, lengthof(reads));
        if (gv != NULL &&
            graph_store_delta_count() == 0 &&
            graph_store_staged_count() == 0 &&
            graph_store_segments_pending() == 0)
        {
            int64 *all_nodes;
            int32  all_n = 0;

            all_nodes = graphview_get_all_nodes(gv, &all_n);
            if (all_nodes && all_n > 0)
            {
                HASHCTL hash_ctl;
                HTAB *id_to_index;
                bool found;

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                adj_mat = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_structural_embedding");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("se_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                for (i = 0; i < n; i++)
                {
                    int32 nc = 0;
                    int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                    int kk;
                    CHECK_FOR_INTERRUPTS();
                    if (!nb) continue;
                    for (kk = 0; kk < nc; kk++)
                    {
                        int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent[1];
                            if (!adj_mat[i * n + idx])
                            {
                                adj_mat[i * n + idx] = true;
                                adj_mat[idx * n + i] = true;
                                deg[i]++;
                                deg[idx]++;
                            }
                        }
                    }
                }

                hash_destroy(id_to_index);
                used_csr = true;
            }
            else if (all_nodes)
            {
                pfree(all_nodes);
            }
        }
        }  /* end GraphView gv scope */

        if (used_csr && n == 0) {
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            sstate = palloc0(sizeof(StructState));
            funcctx->user_fctx = sstate;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "struct_embed: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            sstate = palloc0(sizeof(StructState));
            funcctx->user_fctx = sstate;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj_mat = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_structural_embedding");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "struct_embed: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj_mat[fi * n + ti]) {
                adj_mat[fi * n + ti] = true;
                adj_mat[ti * n + fi] = true;
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Compute per-node features */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sstate = palloc(sizeof(StructState));
        sstate->entries = palloc_extended(n * sizeof(StructEntry), MCXT_ALLOC_HUGE);
        sstate->count = n;
        sstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            int tri = 0;
            float8 cc = 0.0;
            float8 avg_nd = 0.0;

            /* Count triangles through node i */
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj_mat[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    if (adj_mat[i * n + k] && adj_mat[j * n + k])
                        tri++;
                }
                avg_nd += deg[j];
            }

            /* Clustering coefficient */
            if (deg[i] >= 2)
                cc = (2.0 * tri) / ((float8)deg[i] * (deg[i] - 1));

            /* Average neighbor degree */
            if (deg[i] > 0)
                avg_nd /= deg[i];

            sstate->entries[i].node_id = node_ids[i];
            sstate->entries[i].degree = deg[i];
            sstate->entries[i].clustering = cc;
            sstate->entries[i].avg_neighbor_deg = avg_nd;
            sstate->entries[i].triangles = tri;

            if (i % 50 == 0) CHECK_FOR_INTERRUPTS();
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sstate = (StructState *) funcctx->user_fctx;

    if (sstate->call_idx < sstate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = sstate->call_idx++;

        values[0] = Int64GetDatum(sstate->entries[idx].node_id);
        values[1] = Int32GetDatum(sstate->entries[idx].degree);
        values[2] = Float8GetDatum(sstate->entries[idx].clustering);
        values[3] = Float8GetDatum(sstate->entries[idx].avg_neighbor_deg);
        values[4] = Int32GetDatum(sstate->entries[idx].triangles);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_property_embedding
 *
 * Compute property-based embeddings using only a whitelist of included
 * property keys. Each specified property becomes a dimension in the output
 * vector. Numeric properties are used directly; text properties are hashed
 * to a numeric value.
 *
 * Parameters:
 *   included_properties: TEXT[] — array of property key names to include
 *
 * Returns (node_id, dim1, dim2, dim3, dim4) using the first 4 properties as dims.
 */

typedef struct {
    int64   node_id;
    float8  dim1;
    float8  dim2;
    float8  dim3;
    float8  dim4;
} PropEmbedEntry;

typedef struct {
    PropEmbedEntry *entries;
    int             count;
    int             call_idx;
} PropEmbedState;

/*
 * Hash a text value to a float8 in [0, 1) for use as an embedding dimension.
 */
static float8
hash_text_to_float(const char *text, int len)
{
    unsigned int hash = 5381;
    int i;
    for (i = 0; i < len; i++)
        hash = ((hash << 5) + hash) + (unsigned char)text[i];
    return (float8)(hash & 0x7fffffff) / (float8)0x7fffffff;
}

/*
 * Extract a numeric value from a JsonbValue.
 * Returns the value for numeric types, hashed value for strings, 0 for others.
 */
static float8
jsonb_val_to_float(JsonbValue *v)
{
    if (!v)
        return 0.0;

    switch (v->type) {
        case jbvNumeric:
            return DatumGetFloat8(DirectFunctionCall1(
                numeric_float8, NumericGetDatum(v->val.numeric)));
        case jbvString:
            return hash_text_to_float(v->val.string.val, v->val.string.len);
        case jbvBool:
            return v->val.boolean ? 1.0 : 0.0;
        default:
            return 0.0;
    }
}

Datum
pdb_property_embedding(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    PropEmbedState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        ArrayType *prop_array;
        Datum *prop_datums;
        bool *prop_nulls;
        int num_props;
        char **prop_keys;
        int i, j;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Parse included_properties array */
        if (PG_ARGISNULL(0))
            elog(ERROR, "included_properties must not be NULL");

        prop_array = PG_GETARG_ARRAYTYPE_P(0);
        deconstruct_array(prop_array, TEXTOID, -1, false, TYPALIGN_INT,
                          &prop_datums, &prop_nulls, &num_props);

        if (num_props == 0)
            elog(ERROR, "included_properties must contain at least one property name");
        if (num_props > 4)
            num_props = 4;  /* Cap at 4 dimensions */

        prop_keys = palloc_extended(num_props * sizeof(char *), MCXT_ALLOC_HUGE);
        for (i = 0; i < num_props; i++) {
            if (prop_nulls[i])
                elog(ERROR, "property name at index %d must not be NULL", i);
            prop_keys[i] = TextDatumGetCString(prop_datums[i]);
        }

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        /* Load all nodes with their properties */
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id, n.properties FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "property_embedding: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(PropEmbedState));
            funcctx->user_fctx = state;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        /* Extract property values for each node */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(PropEmbedState));
        state->entries = palloc_extended(n * sizeof(PropEmbedEntry), MCXT_ALLOC_HUGE);
        state->count = n;
        state->call_idx = 0;

        for (i = 0; i < n; i++) {
            bool isnull;
            int64 nid;
            Datum props_datum;
            float8 dims[4] = {0.0, 0.0, 0.0, 0.0};

            nid = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                               SPI_tuptable->tupdesc, 1, &isnull));

            props_datum = SPI_getbinval(SPI_tuptable->vals[i],
                                         SPI_tuptable->tupdesc, 2, &isnull);

            if (!isnull) {
                Jsonb *jb = DatumGetJsonbP(props_datum);

                /* For each requested property, look it up in the JSONB */
                for (j = 0; j < num_props; j++) {
                    /* Use findJsonbValueFromContainer for O(log n) lookup */
                    JsonbValue key;
                    JsonbValue *found;
                    CHECK_FOR_INTERRUPTS();

                    key.type = jbvString;
                    key.val.string.val = prop_keys[j];
                    key.val.string.len = strlen(prop_keys[j]);

                    found = findJsonbValueFromContainer(&jb->root,
                                                         JB_FOBJECT, &key);
                    if (found)
                        dims[j] = jsonb_val_to_float(found);
                }
            }

            state->entries[i].node_id = nid;
            state->entries[i].dim1 = dims[0];
            state->entries[i].dim2 = dims[1];
            state->entries[i].dim3 = dims[2];
            state->entries[i].dim4 = dims[3];

            if (i % 50 == 0) CHECK_FOR_INTERRUPTS();
        }

        SPI_finish();

        /* SPI_finish() puts back the memory context that was current at
         * SPI_connect(), which lasts one call.  The row descriptor has to
         * outlive it, and the context saved above was SPI's own, now
         * deleted, so the switch back at the end must not return to it. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (PropEmbedState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->entries[idx].node_id);
        values[1] = Float8GetDatum(state->entries[idx].dim1);
        values[2] = Float8GetDatum(state->entries[idx].dim2);
        values[3] = Float8GetDatum(state->entries[idx].dim3);
        values[4] = Float8GetDatum(state->entries[idx].dim4);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
