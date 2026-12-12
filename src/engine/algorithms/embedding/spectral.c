/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Spectral Graph Analysis
 * ========================
 * Compute spectral properties of the graph Laplacian matrix.
 *
 * The graph Laplacian L = D - A, where D is the degree matrix and A is
 * the adjacency matrix. Its eigenvalues reveal important structural
 * properties:
 *
 * - lambda_1 = 0 always (trivial eigenvalue)
 * - lambda_2 = algebraic connectivity (Fiedler value)
 *   - 0 if graph is disconnected
 *   - larger = more connected/robust
 * - lambda_n = spectral radius of Laplacian
 * - spectral gap = lambda_2 (measures expansion properties)
 *
 * Algorithm:
 * - Power iteration on L finds lambda_max; power iteration on
 *   (lambda_max*I - L), with the trivial all-ones eigenvector deflated,
 *   finds lambda_2 (algebraic connectivity).
 *
 * Complexity: O((V + E) * iterations) per eigenvalue
 *
 * Use Cases:
 * - Network robustness measure (higher = more robust)
 * - Graph partitioning quality (Cheeger inequality)
 * - Synchronization in coupled oscillator networks
 * - Community structure detection (spectral clustering)
 *
 * References:
 * - Fiedler (1973): "Algebraic connectivity of graphs"
 * - Chung (1997): "Spectral Graph Theory"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_algebraic_connectivity);
PG_FUNCTION_INFO_V1(pdb_spectral_gap);
PG_FUNCTION_INFO_V1(pdb_laplacian_spectrum);

typedef struct SPEdge {
    int32 from_idx;
    int32 to_idx;
} SPEdge;

typedef struct LSState {
    float8 *eigenvalues;
    int32 count;
} LSState;

/*
 * Multiply Laplacian matrix by vector: y = L * x
 * L = D - A, so L*x[i] = degree[i]*x[i] - sum(x[j] for neighbors j)
 */
static void
laplacian_mult(float8 *x, float8 *y, int32 node_count,
               int32 *degrees, SPEdge *edges, int32 edge_count)
{
    int i, j;

    for (i = 0; i < node_count; i++)
        y[i] = degrees[i] * x[i];

    for (j = 0; j < edge_count; j++) {
        int32 u = edges[j].from_idx;
        int32 v = edges[j].to_idx;
        if (u >= 0 && v >= 0) {
            y[u] -= x[v];
            y[v] -= x[u];
        }
    }
}

/*
 * Compute algebraic connectivity by power iteration, in two steps:
 * 1. Find lambda_max via power iteration on L
 * 2. Find lambda_2 via power iteration on (lambda_max*I - L),
 *    which maps lambda_2 to lambda_max - lambda_2 (second largest
 *    of the shifted matrix), with deflation of the all-ones vector.
 */
static float8
compute_algebraic_connectivity(int32 node_count, int32 *degrees,
                                SPEdge *edges, int32 edge_count,
                                int32 max_iter, float8 tolerance)
{
    float8 *x, *y;
    float8 lambda_max = 0.0;
    float8 lambda_2_shifted;
    float8 norm, dot;
    int i, iter;
    float8 inv_sqrt_n;

    if (node_count <= 1)
        return 0.0;

    x = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    y = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

    /* Step 1: Find lambda_max via power iteration on L */
    for (i = 0; i < node_count; i++)
        x[i] = (i == 0) ? 1.0 : -1.0 / (node_count - 1);

    for (iter = 0; iter < max_iter; iter++) {
        float8 old_lambda = lambda_max;

        CHECK_FOR_INTERRUPTS();

        laplacian_mult(x, y, node_count, degrees, edges, edge_count);

        /* Rayleigh quotient: lambda = x^T L x / x^T x */
        dot = 0.0; norm = 0.0;
        for (i = 0; i < node_count; i++) {
            dot += x[i] * y[i];
            norm += x[i] * x[i];
        }
        lambda_max = (norm > 1e-15) ? dot / norm : 0.0;

        /* Normalize y */
        norm = 0.0;
        for (i = 0; i < node_count; i++)
            norm += y[i] * y[i];
        norm = sqrt(norm);
        if (norm < 1e-15) break;

        for (i = 0; i < node_count; i++)
            x[i] = y[i] / norm;

        if (fabs(lambda_max - old_lambda) < tolerance)
            break;
    }

    if (lambda_max < 1e-10) {
        pfree(x);
        pfree(y);
        return 0.0; /* Graph has no edges */
    }

    /* Step 2: Find second-largest eigenvalue of (lambda_max*I - L)
     * This corresponds to lambda_2 of L.
     * (lambda_max*I - L)*v = (lambda_max - lambda_i)*v
     * So largest eigenvalue of shifted matrix = lambda_max - 0 = lambda_max (eigvec: all-ones)
     * Second largest = lambda_max - lambda_2
     *
     * Power iteration with the all-ones vector deflated finds it.
     */
    inv_sqrt_n = 1.0 / sqrt((float8)node_count);

    /* Initialize with vector orthogonal to all-ones */
    for (i = 0; i < node_count; i++)
        x[i] = (float8)(i + 1) / node_count;

    /* Orthogonalize against all-ones */
    dot = 0.0;
    for (i = 0; i < node_count; i++)
        dot += x[i] * inv_sqrt_n;
    for (i = 0; i < node_count; i++)
        x[i] -= dot * inv_sqrt_n;

    /* Normalize */
    norm = 0.0;
    for (i = 0; i < node_count; i++)
        norm += x[i] * x[i];
    norm = sqrt(norm);
    if (norm > 1e-15) {
        for (i = 0; i < node_count; i++)
            x[i] /= norm;
    }

    lambda_2_shifted = 0.0;

    for (iter = 0; iter < max_iter; iter++) {
        float8 old_lambda = lambda_2_shifted;

        CHECK_FOR_INTERRUPTS();

        /* y = (lambda_max * I - L) * x */
        laplacian_mult(x, y, node_count, degrees, edges, edge_count);
        for (i = 0; i < node_count; i++)
            y[i] = lambda_max * x[i] - y[i];

        /* Deflate: remove component along all-ones */
        dot = 0.0;
        for (i = 0; i < node_count; i++)
            dot += y[i] * inv_sqrt_n;
        for (i = 0; i < node_count; i++)
            y[i] -= dot * inv_sqrt_n;

        /* Rayleigh quotient */
        dot = 0.0; norm = 0.0;
        for (i = 0; i < node_count; i++) {
            dot += x[i] * y[i];
            norm += x[i] * x[i];
        }
        lambda_2_shifted = (norm > 1e-15) ? dot / norm : 0.0;

        /* Normalize y */
        norm = 0.0;
        for (i = 0; i < node_count; i++)
            norm += y[i] * y[i];
        norm = sqrt(norm);
        if (norm < 1e-15) break;

        for (i = 0; i < node_count; i++)
            x[i] = y[i] / norm;

        if (fabs(lambda_2_shifted - old_lambda) < tolerance)
            break;
    }

    pfree(x);
    pfree(y);

    /* lambda_2 = lambda_max - lambda_2_shifted */
    {
        float8 lambda_2 = lambda_max - lambda_2_shifted;
        if (lambda_2 < 0) lambda_2 = 0.0;
        return lambda_2;
    }
}

/*
 * Helper: load graph data for spectral analysis.
 */
static void
load_graph_data(int64 **node_ids_out, int32 *node_count_out,
                SPEdge **edges_out, int32 *edge_count_out,
                int32 **degrees_out, MemoryContext result_ctx)
{
    int64 *node_ids;
    int32 node_count;
    SPEdge *edges;
    int32 edge_count;
    int32 *degrees;
    int i, j, ret;
    int gid = get_current_graph_id();
    StringInfoData q;

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q,
        "ORDER BY n.node_id");
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    *node_count_out = node_count;

    if (node_count == 0) {
        *node_ids_out = NULL;
        *edges_out = NULL;
        *degrees_out = NULL;
        *edge_count_out = 0;
        return;
    }

    node_ids = (int64 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = (int32 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (SPEdge *) MemoryContextAllocExtended(result_ctx, Max(edge_count, 1) * sizeof(SPEdge), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            CHECK_FOR_INTERRUPTS();

            edges[i].from_idx = -1;
            edges[i].to_idx = -1;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) { edges[i].from_idx = j; degrees[j]++; }
                if (node_ids[j] == to_id) { edges[i].to_idx = j; degrees[j]++; }
            }
        }
    }

    *node_ids_out = node_ids;
    *edges_out = edges;
    *edge_count_out = edge_count;
    *degrees_out = degrees;
}

/*
 * pdb_algebraic_connectivity
 *
 * Compute the algebraic connectivity (Fiedler value) of the graph.
 * This is the second-smallest eigenvalue of the Laplacian matrix.
 *
 * Returns:
 *   DOUBLE PRECISION - algebraic connectivity (0 if disconnected).
 */
Datum
pdb_algebraic_connectivity(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    SPEdge *edges;
    int32 edge_count;
    int32 *degrees;
    float8 result;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_graph_data(&node_ids, &node_count, &edges, &edge_count,
                    &degrees, caller_ctx);

    SPI_finish();

    if (node_count <= 1) {
        PG_RETURN_FLOAT8(0.0);
    }

    result = compute_algebraic_connectivity(node_count, degrees, edges, edge_count,
                                             200, 1e-8);

    pfree(degrees);
    pfree(edges);
    pfree(node_ids);

    PG_RETURN_FLOAT8(result);
}

/*
 * pdb_spectral_gap
 *
 * Compute the spectral gap: ratio of lambda_2 to lambda_max.
 * A larger spectral gap indicates better expansion/mixing properties.
 *
 * Returns:
 *   DOUBLE PRECISION - spectral gap ratio (0 to 1).
 */
Datum
pdb_spectral_gap(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    SPEdge *edges;
    int32 edge_count;
    int32 *degrees;
    float8 *x, *y;
    float8 lambda_max = 0.0;
    float8 lambda_2;
    float8 norm, dot;
    int i, iter;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_graph_data(&node_ids, &node_count, &edges, &edge_count,
                    &degrees, caller_ctx);

    SPI_finish();

    if (node_count <= 1) {
        PG_RETURN_FLOAT8(0.0);
    }

    /* Find lambda_max via power iteration */
    x = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    y = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++)
        x[i] = (i == 0) ? 1.0 : -1.0 / (node_count - 1);

    for (iter = 0; iter < 200; iter++) {
        float8 old_lambda = lambda_max;

        CHECK_FOR_INTERRUPTS();

        laplacian_mult(x, y, node_count, degrees, edges, edge_count);

        dot = 0.0; norm = 0.0;
        for (i = 0; i < node_count; i++) {
            dot += x[i] * y[i];
            norm += x[i] * x[i];
        }
        lambda_max = (norm > 1e-15) ? dot / norm : 0.0;

        norm = 0.0;
        for (i = 0; i < node_count; i++)
            norm += y[i] * y[i];
        norm = sqrt(norm);
        if (norm < 1e-15) break;

        for (i = 0; i < node_count; i++)
            x[i] = y[i] / norm;

        if (fabs(lambda_max - old_lambda) < 1e-8)
            break;
    }

    pfree(x);
    pfree(y);

    lambda_2 = compute_algebraic_connectivity(node_count, degrees, edges, edge_count,
                                               200, 1e-8);

    pfree(degrees);
    pfree(edges);
    pfree(node_ids);

    if (lambda_max < 1e-10)
        PG_RETURN_FLOAT8(0.0);

    PG_RETURN_FLOAT8(lambda_2 / lambda_max);
}

/*
 * pdb_laplacian_spectrum
 *
 * Compute approximate eigenvalues of the graph Laplacian.
 * Returns a few key eigenvalues: lambda_1 (0), lambda_2, lambda_max.
 *
 * Returns:
 *   SET OF (index INTEGER, eigenvalue DOUBLE PRECISION)
 */
Datum
pdb_laplacian_spectrum(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        SPEdge *edges;
        int32 edge_count;
        int32 *degrees;
        float8 lambda_max = 0.0;
        float8 lambda_2;
        float8 *x, *y;
        float8 norm, dot;
        int i, iter;
        LSState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        load_graph_data(&node_ids, &node_count, &edges, &edge_count,
                        &degrees, caller_ctx);

        SPI_finish();

        if (node_count <= 1) {
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = (LSState *) palloc(sizeof(LSState));
            state->count = 1;
            state->eigenvalues = (float8 *) palloc(sizeof(float8));
            state->eigenvalues[0] = 0.0;

            tupdesc = CreateTemplateTupleDesc(2);
            TupleDescInitEntry(tupdesc, (AttrNumber) 1, "index", INT4OID, -1, 0);
            TupleDescInitEntry(tupdesc, (AttrNumber) 2, "eigenvalue", FLOAT8OID, -1, 0);
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            funcctx->max_calls = 1;
            MemoryContextSwitchTo(oldcontext);
        } else {
            /* Find lambda_max */
            x = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
            y = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

            for (i = 0; i < node_count; i++)
                x[i] = (i == 0) ? 1.0 : -1.0 / (node_count - 1);

            for (iter = 0; iter < 200; iter++) {
                float8 old_lambda = lambda_max;

                CHECK_FOR_INTERRUPTS();

                laplacian_mult(x, y, node_count, degrees, edges, edge_count);

                dot = 0.0; norm = 0.0;
                for (i = 0; i < node_count; i++) {
                    dot += x[i] * y[i];
                    norm += x[i] * x[i];
                }
                lambda_max = (norm > 1e-15) ? dot / norm : 0.0;

                norm = 0.0;
                for (i = 0; i < node_count; i++)
                    norm += y[i] * y[i];
                norm = sqrt(norm);
                if (norm < 1e-15) break;

                for (i = 0; i < node_count; i++)
                    x[i] = y[i] / norm;

                if (fabs(lambda_max - old_lambda) < 1e-8) break;
            }

            pfree(x);
            pfree(y);

            lambda_2 = compute_algebraic_connectivity(node_count, degrees, edges, edge_count,
                                                       200, 1e-8);

            /* Store 3 eigenvalues */
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

            state = (LSState *) palloc(sizeof(LSState));
            state->count = 3;
            state->eigenvalues = (float8 *) palloc(3 * sizeof(float8));
            state->eigenvalues[0] = 0.0;        /* lambda_1 */
            state->eigenvalues[1] = lambda_2;    /* lambda_2 (Fiedler) */
            state->eigenvalues[2] = lambda_max;  /* lambda_n */

            tupdesc = CreateTemplateTupleDesc(2);
            TupleDescInitEntry(tupdesc, (AttrNumber) 1, "index", INT4OID, -1, 0);
            TupleDescInitEntry(tupdesc, (AttrNumber) 2, "eigenvalue", FLOAT8OID, -1, 0);
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            funcctx->max_calls = 3;

            MemoryContextSwitchTo(oldcontext);
        }

        if (node_ids) pfree(node_ids);
        if (edges) pfree(edges);
        if (degrees) pfree(degrees);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        LSState *state = (LSState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(idx + 1);
        values[1] = Float8GetDatum(state->eigenvalues[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
