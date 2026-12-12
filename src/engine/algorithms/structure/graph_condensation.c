/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Condensation (DAG of SCCs)
 * =================================
 * Compute the condensation of a directed graph - the DAG formed by
 * contracting each strongly connected component (SCC) into a single node.
 *
 * The condensation is useful for:
 * - Dependency analysis (finding circular dependencies)
 * - Topological ordering of components
 * - Understanding the macro-structure of directed graphs
 * - Simplifying complex directed graphs
 *
 * Algorithm:
 * 1. Find all SCCs using Tarjan's algorithm
 * 2. Each SCC becomes a "super-node" in the condensation
 * 3. Add edges between super-nodes based on original edges between SCCs
 *
 * The graph is read once, in node-id order with each node's targets
 * ascending (directed_adjacency.c), and Tarjan's walk is iterative: the
 * component numbers are the same whatever plan the reads took, and a
 * path's length is bounded by memory, not by the C stack.
 *
 * Complexity: O((V + E) log V) for the read, O(V + E) for the walk
 *
 * References:
 * - Tarjan (1972): "Depth-first search and linear graph algorithms"
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 22.5
 */


#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"
#include "structure.h"

PG_FUNCTION_INFO_V1(pdb_scc_members);
PG_FUNCTION_INFO_V1(pdb_condensation_edges);

/* Set-returning function (SRF) state for SCC members */
typedef struct SCCMemberState {
    int64 *node_ids;
    int32 *scc_ids;
    int32 node_count;
} SCCMemberState;

/* SRF state for condensation edges */
typedef struct CondEdgeState {
    int32 *from_sccs;
    int32 *to_sccs;
    int32 edge_count;
} CondEdgeState;

/*
 * Tarjan's algorithm over the adjacency, iteratively: each frame of the
 * explicit call stack holds a node and the position of the next target to
 * try.  scc_id is allocated by the caller (it outlives SPI_finish).
 * Components are numbered in the order they close, which on an ordered
 * adjacency is a function of the graph alone.  Returns the component count.
 */
int32
pdb_tarjan_scc(const DirectedAdjacency *adj, int32 *scc_id)
{
    int32       n = adj->node_count;
    int32      *index = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int32      *lowlink = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    bool       *on_stack = palloc_extended(Max(n, 1) * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32      *stack = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int32      *call_v = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int64      *call_pos = palloc_extended(Max(n, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    int32       stack_top = 0;
    int32       next_index = 0;
    int32       num_sccs = 0;
    int32       root;

    for (root = 0; root < n; root++)
    {
        index[root] = -1;
        scc_id[root] = -1;
    }

    for (root = 0; root < n; root++)
    {
        int32       sp;

        if (index[root] != -1)
            continue;

        sp = 0;
        call_v[0] = root;
        call_pos[0] = adj->out_start[root];
        index[root] = lowlink[root] = next_index++;
        stack[stack_top++] = root;
        on_stack[root] = true;

        while (sp >= 0)
        {
            int32       v = call_v[sp];

            if (call_pos[sp] < adj->out_start[v + 1])
            {
                int32       w = adj->out_adj[call_pos[sp]++];

                if (index[w] == -1)
                {
                    if ((next_index & 0x3FFF) == 0)
                        CHECK_FOR_INTERRUPTS();
                    index[w] = lowlink[w] = next_index++;
                    stack[stack_top++] = w;
                    on_stack[w] = true;
                    sp++;
                    call_v[sp] = w;
                    call_pos[sp] = adj->out_start[w];
                }
                else if (on_stack[w] && index[w] < lowlink[v])
                    lowlink[v] = index[w];
                continue;
            }

            /* every target of v tried: close its component if it is a root */
            if (lowlink[v] == index[v])
            {
                int32       w;

                do
                {
                    w = stack[--stack_top];
                    on_stack[w] = false;
                    scc_id[w] = num_sccs;
                } while (w != v);
                num_sccs++;
            }
            sp--;
            if (sp >= 0 && lowlink[v] < lowlink[call_v[sp]])
                lowlink[call_v[sp]] = lowlink[v];
        }
    }

    pfree(index);
    pfree(lowlink);
    pfree(on_stack);
    pfree(stack);
    pfree(call_v);
    pfree(call_pos);
    return num_sccs;
}

/*
 * pdb_scc_members
 *
 * Return the SCC membership of each node.
 *
 * Returns:
 *   SET OF (node_id BIGINT, scc_id INTEGER)
 */
Datum
pdb_scc_members(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        DirectedAdjacency adj;
        int32 *scc_id;
        SCCMemberState *state;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");
        pdb_directed_adjacency_load(&adj);
        if (adj.node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }
        /* read after SPI_finish: in the caller's context */
        scc_id = (int32 *) pdb_spi_palloc_huge(adj.node_count * sizeof(int32));
        (void) pdb_tarjan_scc(&adj, scc_id);
        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (SCCMemberState *) palloc(sizeof(SCCMemberState));
        state->node_count = adj.node_count;
        state->node_ids = (int64 *) palloc_extended(adj.node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->scc_ids = (int32 *) palloc_extended(adj.node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        memcpy(state->node_ids, adj.node_ids, adj.node_count * sizeof(int64));
        memcpy(state->scc_ids, scc_id, adj.node_count * sizeof(int32));

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "scc_id", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = adj.node_count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        SCCMemberState *state = (SCCMemberState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int32GetDatum(state->scc_ids[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

static int
cmp_scc_pair(const void *a, const void *b)
{
    const int64 x = *(const int64 *) a;
    const int64 y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/*
 * pdb_condensation_edges
 *
 * Return the edges of the condensation DAG (edges between SCCs), once
 * each, ordered by (from_scc, to_scc).
 *
 * Returns:
 *   SET OF (from_scc INTEGER, to_scc INTEGER)
 */
Datum
pdb_condensation_edges(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        DirectedAdjacency adj;
        int32 *scc_id;
        int64 *pairs;
        int64 npairs = 0, ndistinct = 0, i;
        int32 v;
        CondEdgeState *state;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");
        pdb_directed_adjacency_load(&adj);
        if (adj.node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }
        scc_id = (int32 *) palloc_extended(adj.node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        (void) pdb_tarjan_scc(&adj, scc_id);

        /* each edge between components as one (from << 32 | to) key, sorted
         * and made distinct: read after SPI_finish, in the caller's context */
        pairs = (int64 *) pdb_spi_palloc_huge(Max(adj.edge_count, 1) * sizeof(int64));
        for (v = 0; v < adj.node_count; v++) {
            int64 k;

            if ((v & 0x3FFF) == 0)
                CHECK_FOR_INTERRUPTS();
            for (k = adj.out_start[v]; k < adj.out_start[v + 1]; k++) {
                int32 f = scc_id[v], t = scc_id[adj.out_adj[k]];

                if (f != t)
                    pairs[npairs++] = ((int64) f << 32) | (uint32) t;
            }
        }
        SPI_finish();

        if (npairs > 1)
            qsort(pairs, npairs, sizeof(int64), cmp_scc_pair);
        for (i = 0; i < npairs; i++)
            if (ndistinct == 0 || pairs[i] != pairs[ndistinct - 1])
                pairs[ndistinct++] = pairs[i];
        if (ndistinct > PG_INT32_MAX)
            ereport(ERROR,
                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                     errmsg("pdb_condensation_edges: more condensation edges than it can return")));

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (CondEdgeState *) palloc(sizeof(CondEdgeState));
        state->edge_count = (int32) ndistinct;
        state->from_sccs = (int32 *) palloc_extended(Max(ndistinct, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
        state->to_sccs = (int32 *) palloc_extended(Max(ndistinct, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
        for (i = 0; i < ndistinct; i++) {
            state->from_sccs[i] = (int32) (pairs[i] >> 32);
            state->to_sccs[i] = (int32) (uint32) (pairs[i] & 0xFFFFFFFF);
        }

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_scc", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_scc", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = state->edge_count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        CondEdgeState *state = (CondEdgeState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(state->from_sccs[idx]);
        values[1] = Int32GetDatum(state->to_sccs[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
