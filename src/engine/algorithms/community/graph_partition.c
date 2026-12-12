/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Partitioning (Kernighan-Lin Heuristic)
 * =============================================
 * Partition graph nodes into two roughly equal groups minimizing
 * the number of edges between groups (the edge cut).
 *
 * The Kernighan-Lin algorithm iteratively swaps pairs of nodes
 * between partitions to reduce the edge cut. Starting from the first
 * half of the nodes against the second half, it finds a local optimum.
 *
 * Algorithm:
 * 1. Initialize partition (first half vs second half by node order)
 * 2. For each unlocked pair (a in A, b in B), compute gain of swapping
 * 3. Swap the pair with maximum gain and lock both nodes for this pass
 * 4. When no unlocked pair is left, keep the prefix of swaps with the
 *    largest total gain and undo the rest
 * 5. Repeat passes until no prefix gains, or max_iterations
 *
 * Complexity: O(V^3 * E) per pass as written: each of up to V/2 steps
 * tries every pair and scans the edge list for each one.
 *
 * Use Cases:
 * - Load balancing in distributed systems
 * - VLSI circuit placement
 * - Parallel computation task distribution
 * - Database sharding
 *
 * References:
 * - Kernighan & Lin (1970): "An Efficient Heuristic Procedure for
 *   Partitioning Graphs"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_graph_partition);
PG_FUNCTION_INFO_V1(pdb_graph_partition_cut);

typedef struct GPEdge {
    int32 from_idx;
    int32 to_idx;
} GPEdge;

typedef struct GPState {
    int64 *node_ids;
    int32 *partition;
    int32 count;
} GPState;

/*
 * Count edges between partitions (the cut value).
 */
static int32
count_cut(int32 *partition, GPEdge *edges, int32 edge_count)
{
    int32 cut = 0;
    int i;

    for (i = 0; i < edge_count; i++) {
        if (edges[i].from_idx >= 0 && edges[i].to_idx >= 0 &&
            partition[edges[i].from_idx] != partition[edges[i].to_idx])
            cut++;
    }
    return cut;
}

/*
 * Compute D value for node: external cost - internal cost.
 * D[v] = edges to other partition - edges to same partition.
 */
static int32
compute_d(int32 node_idx, int32 *partition, GPEdge *edges, int32 edge_count)
{
    int32 external = 0, internal = 0;
    int i;

    for (i = 0; i < edge_count; i++) {
        int32 neighbor = -1;

        if (edges[i].from_idx == node_idx)
            neighbor = edges[i].to_idx;
        else if (edges[i].to_idx == node_idx)
            neighbor = edges[i].from_idx;

        if (neighbor < 0) continue;

        if (partition[neighbor] == partition[node_idx])
            internal++;
        else
            external++;
    }

    return external - internal;
}

/*
 * Kernighan-Lin partitioning.
 */
static void
kl_partition(int32 node_count, GPEdge *edges, int32 edge_count,
             int32 *partition, int32 max_iterations)
{
    int32 *d_values;
    bool *locked;
    int iter;
    int32 half = node_count / 2;
    int i;

    /* Initial partition: first half = 0, second half = 1 */
    for (i = 0; i < node_count; i++)
        partition[i] = (i < half) ? 0 : 1;

    d_values = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    locked = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE);

    for (iter = 0; iter < max_iterations; iter++) {
        int32 best_cumulative_gain = 0;
        int32 best_step = -1;
        int32 cumulative_gain = 0;
        int32 *swap_a, *swap_b;
        int32 *gains;
        int32 swap_count = 0;
        int32 max_swaps;
        int step;

        CHECK_FOR_INTERRUPTS();

        /* Count nodes in each partition */
        {
            int32 count_a = 0, count_b = 0;
            for (i = 0; i < node_count; i++) {
                if (partition[i] == 0) count_a++;
                else count_b++;
            }
            max_swaps = (count_a < count_b) ? count_a : count_b;
        }

        if (max_swaps == 0) break;

        swap_a = (int32 *) palloc_extended(max_swaps * sizeof(int32), MCXT_ALLOC_HUGE);
        swap_b = (int32 *) palloc_extended(max_swaps * sizeof(int32), MCXT_ALLOC_HUGE);
        gains = (int32 *) palloc_extended(max_swaps * sizeof(int32), MCXT_ALLOC_HUGE);

        /* Compute initial D values */
        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();
            d_values[i] = compute_d(i, partition, edges, edge_count);
            locked[i] = false;
        }

        /* Find best sequence of swaps */
        for (step = 0; step < max_swaps; step++) {
            int32 best_gain = INT32_MIN;
            int32 best_a = -1, best_b = -1;
            int a, b;

            /* Find best unlocked pair to swap */
            for (a = 0; a < node_count; a++) {
                if (locked[a] || partition[a] != 0) continue;

                for (b = 0; b < node_count; b++) {
                    int32 gain;
                    int32 c_ab = 0;
                    int j;
                    CHECK_FOR_INTERRUPTS();

                    if (locked[b] || partition[b] != 1) continue;

                    /* Check if a and b are connected */
                    for (j = 0; j < edge_count; j++) {
                        if ((edges[j].from_idx == a && edges[j].to_idx == b) ||
                            (edges[j].from_idx == b && edges[j].to_idx == a)) {
                            c_ab = 1;
                            break;
                        }
                    }

                    gain = d_values[a] + d_values[b] - 2 * c_ab;

                    if (gain > best_gain) {
                        best_gain = gain;
                        best_a = a;
                        best_b = b;
                    }
                }
            }

            if (best_a < 0 || best_b < 0) break;

            /* Record this swap */
            swap_a[swap_count] = best_a;
            swap_b[swap_count] = best_b;
            gains[swap_count] = best_gain;
            swap_count++;

            cumulative_gain += best_gain;
            if (cumulative_gain > best_cumulative_gain) {
                best_cumulative_gain = cumulative_gain;
                best_step = swap_count - 1;
            }

            /* Lock and swap */
            locked[best_a] = true;
            locked[best_b] = true;
            partition[best_a] = 1;
            partition[best_b] = 0;

            /* Update D values for unlocked nodes */
            for (i = 0; i < node_count; i++) {
                CHECK_FOR_INTERRUPTS();
                if (!locked[i])
                    d_values[i] = compute_d(i, partition, edges, edge_count);
            }
        }

        /* Undo all swaps, then redo up to best_step */
        for (i = swap_count - 1; i >= 0; i--) {
            partition[swap_a[i]] = 0;
            partition[swap_b[i]] = 1;
        }

        if (best_cumulative_gain <= 0) {
            pfree(swap_a);
            pfree(swap_b);
            pfree(gains);
            break; /* No improvement possible */
        }

        /* Apply best prefix of swaps */
        for (i = 0; i <= best_step; i++) {
            partition[swap_a[i]] = 1;
            partition[swap_b[i]] = 0;
        }

        pfree(swap_a);
        pfree(swap_b);
        pfree(gains);
    }

    pfree(d_values);
    pfree(locked);
}

/*
 * pdb_graph_partition
 *
 * Partition graph into two roughly equal groups minimizing edge cut.
 *
 * Returns:
 *   SET OF (node_id BIGINT, partition INTEGER)
 */
Datum
pdb_graph_partition(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids = NULL;
        int32 node_count = 0;
        GPEdge *edges = NULL;
        int32 edge_count = 0;
        int32 *partition;
        int i, j, ret;
        GPState *state;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        /* Read the graph from the store when graphview_default() offers a
         * view; otherwise the SQL path below reads it through SPI. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("graph_partition", reads, lengthof(reads));
        if (gv != NULL)
        {
            int64 *all_nodes;
            int32  all_n = 0;

            all_nodes = graphview_get_all_nodes(gv, &all_n);
            if (all_nodes && all_n > 0)
            {
                HASHCTL hash_ctl;
                HTAB *id_to_index;
                bool found;
                int total_dir = 0;
                int e_idx = 0;

                node_count = all_n;
                node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, node_count * sizeof(int64));
                pfree(all_nodes);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("gp_id_to_index", node_count, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < node_count; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                for (i = 0; i < node_count; i++)
                {
                    int32 nc = 0;
                    (void) graphview_get_neighbors(gv, node_ids[i], &nc);
                    total_dir += nc;
                }
                edges = (GPEdge *) MemoryContextAllocExtended(caller_ctx, Max(total_dir, 1) * sizeof(GPEdge), MCXT_ALLOC_HUGE);

                for (i = 0; i < node_count; i++)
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
                            edges[e_idx].from_idx = i;
                            edges[e_idx].to_idx   = ent[1];
                            e_idx++;
                        }
                    }
                }
                edge_count = e_idx;
                hash_destroy(id_to_index);
                used_csr = true;
            }
            else if (all_nodes)
            {
                pfree(all_nodes);
            }
        }
        }  /* end GraphView gv scope */

        if (used_csr && node_count == 0) {
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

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

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (GPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(GPEdge), MCXT_ALLOC_HUGE);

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
        } /* end !used_csr */

        partition = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        kl_partition(node_count, edges, edge_count, partition, 10);

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (GPState *) palloc(sizeof(GPState));
        state->count = node_count;
        state->node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->partition = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        memcpy(state->node_ids, node_ids, node_count * sizeof(int64));
        memcpy(state->partition, partition, node_count * sizeof(int32));

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "partition", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(partition);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        GPState *state = (GPState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int32GetDatum(state->partition[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_graph_partition_cut
 *
 * Return the edge cut value of the Kernighan-Lin partition.
 *
 * Returns:
 *   INTEGER - Number of edges between the two partitions.
 */
Datum
pdb_graph_partition_cut(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    GPEdge *edges;
    int32 edge_count;
    int32 *partition;
    int32 cut;
    int i, j, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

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
    if (node_count <= 1) {
        SPI_finish();
        PG_RETURN_INT32(0);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (GPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(GPEdge), MCXT_ALLOC_HUGE);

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

    partition = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    kl_partition(node_count, edges, edge_count, partition, 10);

    cut = count_cut(partition, edges, edge_count);

    pfree(partition);
    pfree(edges);
    pfree(node_ids);

    PG_RETURN_INT32(cut);
}
