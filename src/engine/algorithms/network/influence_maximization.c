/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Influence Maximization (Greedy with Independent Cascade)
 * =========================================================
 * Find the k most influential nodes in a network.
 *
 * Given a propagation probability, find the set of k seed nodes that
 * maximizes the expected number of nodes activated through cascading
 * influence. Uses the greedy algorithm with Monte Carlo simulation
 * for influence estimation.
 *
 * Algorithm:
 * 1. For each candidate node, estimate its marginal influence gain
 *    using Monte Carlo simulation of the Independent Cascade model
 * 2. Greedily select the node with highest marginal gain
 * 3. Repeat until k nodes are selected
 *
 * The greedy algorithm provides a (1 - 1/e) approximation guarantee
 * due to the submodularity of the influence function.
 *
 * Complexity: O(k * n * R * (V+E)) where R = number of simulations
 *
 * Use Cases:
 * - Viral marketing: finding seed users for product launches
 * - Epidemiology: identifying key vaccination targets
 * - Information dissemination in social networks
 * - Rumor control and containment
 *
 * References:
 * - Kempe, Kleinberg & Tardos (2003): "Maximizing the Spread of
 *   Influence through a Social Network"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <stdlib.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_influence_maximization);

typedef struct IMEdge {
    int32 from_idx;
    int32 to_idx;
} IMEdge;

typedef struct IMState {
    int64 *node_ids;
    float8 *influence;
    int32 count;
} IMState;

/*
 * Simple LCG pseudo-random number generator (deterministic, no global state).
 */
static uint32
im_rand(uint32 *seed)
{
    *seed = (*seed) * 1103515245 + 12345;
    return ((*seed) >> 16) & 0x7FFF;
}

/*
 * Run one Independent Cascade simulation from seed_set.
 * Returns number of activated nodes.
 */
static int32
simulate_ic(bool *seed_set, int32 node_count,
            IMEdge *edges, int32 edge_count,
            float8 prob, uint32 *rng_seed)
{
    bool *activated;
    int32 *queue;
    int32 queue_start = 0, queue_end = 0;
    int32 total = 0;
    int i;

    activated = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Initialize with seeds */
    for (i = 0; i < node_count; i++) {
        if (seed_set[i]) {
            activated[i] = true;
            queue[queue_end++] = i;
            total++;
        }
    }

    /* Cascade */
    while (queue_start < queue_end) {
        int32 u = queue[queue_start++];
        int j;
        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < edge_count; j++) {
            int32 v = -1;

            /* Directed: only from_idx -> to_idx for influence spread */
            if (edges[j].from_idx == u)
                v = edges[j].to_idx;

            if (v < 0 || activated[v]) continue;

            /* Activate with probability prob */
            if ((float8)(im_rand(rng_seed) % 10000) / 10000.0 < prob) {
                activated[v] = true;
                queue[queue_end++] = v;
                total++;
            }
        }
    }

    pfree(activated);
    pfree(queue);

    return total;
}

/*
 * Estimate influence of a seed set using Monte Carlo simulation.
 */
static float8
estimate_influence(bool *seed_set, int32 node_count,
                   IMEdge *edges, int32 edge_count,
                   float8 prob, int32 num_simulations)
{
    float8 total = 0.0;
    int i;
    uint32 rng_seed = 42;

    for (i = 0; i < num_simulations; i++) {
        CHECK_FOR_INTERRUPTS();
        total += simulate_ic(seed_set, node_count, edges, edge_count,
                             prob, &rng_seed);
    }

    return total / num_simulations;
}

/*
 * pdb_influence_maximization
 *
 * Find the k most influential nodes using greedy algorithm
 * with Independent Cascade model.
 *
 * Parameters:
 *   k: INTEGER - number of seed nodes to select
 *   probability: DOUBLE PRECISION - propagation probability (default 0.1)
 *   simulations: INTEGER - Monte Carlo runs per estimate (default 100)
 *
 * Returns:
 *   SET OF (node_id BIGINT, influence DOUBLE PRECISION)
 */
Datum
pdb_influence_maximization(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int32 k = PG_GETARG_INT32(0);
        float8 prob = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 0.1;
        int32 num_sims = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 100;
        int64 *node_ids;
        int32 node_count;
        IMEdge *edges;
        int32 edge_count;
        bool *seed_set;
        int32 *selected;
        float8 *inf_scores;
        int32 selected_count = 0;
        int i, j, ret;
        IMState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (k <= 0) {
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (IMEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(IMEdge), MCXT_ALLOC_HUGE);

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
                    if (node_ids[j] == from_id) edges[i].from_idx = j;
                    if (node_ids[j] == to_id) edges[i].to_idx = j;
                }
            }
        }

        SPI_finish();

        /* Greedy selection */
        if (k > node_count) k = node_count;

        seed_set = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        selected = (int32 *) palloc_extended(k * sizeof(int32), MCXT_ALLOC_HUGE);
        inf_scores = (float8 *) palloc_extended(k * sizeof(float8), MCXT_ALLOC_HUGE);

        for (selected_count = 0; selected_count < k; selected_count++) {
            int32 best = -1;
            float8 best_gain = -1.0;
            float8 current_inf;

            CHECK_FOR_INTERRUPTS();

            current_inf = estimate_influence(seed_set, node_count, edges, edge_count,
                                              prob, num_sims);

            for (i = 0; i < node_count; i++) {
                float8 gain;
                CHECK_FOR_INTERRUPTS();

                if (seed_set[i]) continue;

                seed_set[i] = true;
                gain = estimate_influence(seed_set, node_count, edges, edge_count,
                                           prob, num_sims) - current_inf;
                seed_set[i] = false;

                if (gain > best_gain) {
                    best_gain = gain;
                    best = i;
                }
            }

            if (best < 0) break;

            seed_set[best] = true;
            selected[selected_count] = best;
            inf_scores[selected_count] = estimate_influence(seed_set, node_count, edges, edge_count,
                                                             prob, num_sims);
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (IMState *) palloc(sizeof(IMState));
        state->count = selected_count;
        state->node_ids = (int64 *) palloc_extended(Max(selected_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        state->influence = (float8 *) palloc_extended(Max(selected_count, 1) * sizeof(float8), MCXT_ALLOC_HUGE);

        for (i = 0; i < selected_count; i++) {
            state->node_ids[i] = node_ids[selected[i]];
            state->influence[i] = inf_scores[i];
        }

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "influence", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = selected_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(seed_set);
        pfree(selected);
        pfree(inf_scores);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        IMState *state = (IMState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Float8GetDatum(state->influence[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
