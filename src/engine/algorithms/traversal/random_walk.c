/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Random Walk on Graphs
 * ======================
 * Perform random walks from a starting node for graph sampling and embedding.
 *
 * Random walks are a foundational technique in graph analysis:
 * - Node2Vec: Uses biased random walks for node embeddings
 * - DeepWalk: Uses uniform random walks for network representation
 * - PageRank: Is the stationary distribution of random walks
 * - Graph Sampling: Random walks can sample from large graphs
 *
 * Algorithm:
 * - Start at a given node
 * - At each step, pick one of the node's edges, in either direction,
 *   uniformly at random (edge weights are ignored) and move across it
 * - Stop early at a node with no edges
 * - Record the sequence of visited nodes
 *
 * Complexity: O(walk_length) per walk
 *
 * Use Cases:
 * - Graph neural network input preparation
 * - Community detection via walk similarity
 * - Link prediction feature generation
 * - Network exploration and sampling
 * - Approximate computation of graph metrics
 *
 * References:
 * - Perozzi et al. (2014): "DeepWalk: Online Learning of Social Representations"
 * - Grover & Leskovec (2016): "node2vec: Scalable Feature Learning for Networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#include "plexaridb.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_random_walk);
PG_FUNCTION_INFO_V1(pdb_random_walk_batch);

/* SRF state for random walk */
typedef struct RWState {
    int64 *walk;
    int32 walk_len;
} RWState;

/* SRF state for batch walks */
typedef struct RWBatchState {
    int32 *walk_ids;
    int32 *steps;
    int64 *node_ids;
    int32 total_rows;
} RWBatchState;

/* Initialize random seed once */
static bool rng_initialized = false;

static void
ensure_rng_initialized(void)
{
    if (!rng_initialized) {
        srand((unsigned int) time(NULL) ^ (unsigned int) getpid());
        rng_initialized = true;
    }
}

/*
 * One step: an edge at node_id in either direction, chosen uniformly, and
 * the node across it; -1 when the node has none.  The edge's id is read in
 * the weight's place, so the list holds one entry per edge and a pair
 * joined by two edges is twice as likely as a pair joined by one.  The
 * choice draws SQL random(), so setseed() repeats a walk.
 */
static int64
get_random_neighbor(PdbNbrSource *src, int64 node_id)
{
    int64      *ids;
    float8     *edge_ids;
    int32       count = pdb_nbr_get(src, node_id, &ids, &edge_ids);
    int64       neighbor;
    int32       k;

    if (count == 0)
        return -1;
    k = (int32) (DatumGetFloat8(DirectFunctionCall1(drandom, (Datum) 0)) * count);
    if (k >= count)
        k = count - 1;
    neighbor = ids[k];
    pfree(ids);
    pfree(edge_ids);
    return neighbor;
}

/* The walk reads one keyed read per step, on plans prepared once. */
static PdbNbrSource *
open_walk_source(void)
{
    return pdb_nbr_open_weight_expr(PDB_ADJ_BOTH, "e.edge_id");
}

/*
 * pdb_random_walk
 *
 * Perform a random walk starting from a given node.
 *
 * Parameters:
 *   start_id: Starting vertex (BIGINT)
 *   walk_length: Number of steps (INTEGER, default 10, clamped to
 *                1..10000)
 *
 * Returns:
 *   SET OF (step INTEGER, node_id BIGINT)
 */
Datum
pdb_random_walk(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int64 start_id = PG_GETARG_INT64(0);
        int32 walk_length = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 10;
        int64 *walk;
        int32 actual_len;
        int64 current;
        int i;
        RWState *state;
        PdbNbrSource *src;

        if (walk_length < 1)
            walk_length = 1;
        if (walk_length > 10000)
            walk_length = 10000;

        funcctx = SRF_FIRSTCALL_INIT();

        ensure_rng_initialized();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");
        src = open_walk_source();

        /* Perform the walk */
        /* Read after SPI_finish: in the caller's context, not the
         * connection's, which SPI_finish frees. */
        walk = (int64 *) pdb_spi_palloc_huge((walk_length + 1) * sizeof(int64));
        walk[0] = start_id;
        current = start_id;
        actual_len = 1;

        for (i = 0; i < walk_length; i++) {
            int64 next = get_random_neighbor(src, current);
            if (next < 0)
                break;  /* Dead end - stop walk */
            walk[actual_len] = next;
            actual_len++;
            current = next;

            CHECK_FOR_INTERRUPTS();
        }

        pdb_nbr_close(src);
        SPI_finish();

        /* Store results in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (RWState *) palloc(sizeof(RWState));
        state->walk = (int64 *) palloc_extended(actual_len * sizeof(int64), MCXT_ALLOC_HUGE);
        memcpy(state->walk, walk, actual_len * sizeof(int64));
        state->walk_len = actual_len;

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = actual_len;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        RWState *state = (RWState *) funcctx->user_fctx;

        values[0] = Int32GetDatum((int32) funcctx->call_cntr);
        values[1] = Int64GetDatum(state->walk[funcctx->call_cntr]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_random_walk_batch
 *
 * Perform multiple random walks starting from a given node.
 * Useful for Node2Vec-style embeddings.
 *
 * Parameters:
 *   start_id: Starting vertex (BIGINT)
 *   num_walks: Number of walks to perform (INTEGER, default 5, clamped to
 *              1..100)
 *   walk_length: Length of each walk (INTEGER, default 10, clamped to
 *                1..10000)
 *
 * Returns:
 *   SET OF (walk_id INTEGER, step INTEGER, node_id BIGINT)
 */
Datum
pdb_random_walk_batch(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int64 start_id = PG_GETARG_INT64(0);
        int32 num_walks = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 5;
        int32 walk_length = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 10;
        int32 total_rows;
        int32 *temp_walk_ids;
        int32 *temp_steps;
        int64 *temp_nodes;
        int32 row_idx;
        int w, i;
        RWBatchState *state;
        PdbNbrSource *src;

        if (num_walks < 1) num_walks = 1;
        if (num_walks > 100) num_walks = 100;
        if (walk_length < 1) walk_length = 1;
        if (walk_length > 10000) walk_length = 10000;

        funcctx = SRF_FIRSTCALL_INIT();

        ensure_rng_initialized();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");
        src = open_walk_source();

        /* Allocate max possible rows */
        total_rows = num_walks * (walk_length + 1);
        /* Read after SPI_finish: in the caller's context. */
        temp_walk_ids = (int32 *) SPI_palloc(total_rows * sizeof(int32));
        temp_steps = (int32 *) SPI_palloc(total_rows * sizeof(int32));
        temp_nodes = (int64 *) SPI_palloc(total_rows * sizeof(int64));
        row_idx = 0;

        for (w = 0; w < num_walks; w++) {
            int64 current = start_id;

            temp_walk_ids[row_idx] = w;
            temp_steps[row_idx] = 0;
            temp_nodes[row_idx] = start_id;
            row_idx++;

            for (i = 0; i < walk_length; i++) {
                int64 next = get_random_neighbor(src, current);
                if (next < 0)
                    break;

                temp_walk_ids[row_idx] = w;
                temp_steps[row_idx] = i + 1;
                temp_nodes[row_idx] = next;
                row_idx++;
                current = next;
            }

            CHECK_FOR_INTERRUPTS();
        }

        pdb_nbr_close(src);
        SPI_finish();

        total_rows = row_idx;

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (RWBatchState *) palloc(sizeof(RWBatchState));
        state->walk_ids = (int32 *) palloc(total_rows * sizeof(int32));
        state->steps = (int32 *) palloc(total_rows * sizeof(int32));
        state->node_ids = (int64 *) palloc(total_rows * sizeof(int64));
        state->total_rows = total_rows;

        memcpy(state->walk_ids, temp_walk_ids, total_rows * sizeof(int32));
        memcpy(state->steps, temp_steps, total_rows * sizeof(int32));
        memcpy(state->node_ids, temp_nodes, total_rows * sizeof(int64));

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "walk_id", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "step", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "node_id", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = total_rows;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        RWBatchState *state = (RWBatchState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(state->walk_ids[idx]);
        values[1] = Int32GetDatum(state->steps[idx]);
        values[2] = Int64GetDatum(state->node_ids[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
