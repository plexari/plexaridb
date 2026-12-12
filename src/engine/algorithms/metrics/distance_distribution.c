/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Distance Distribution
 * =====================
 * Compute the distribution of shortest path distances in the graph.
 *
 * Provides:
 * - Distance distribution: histogram of pairwise shortest path distances
 * - Hop plot: cumulative reachability by number of hops
 *
 * These metrics reveal the graph's structural properties:
 * - Small-world networks show a peaked distance distribution
 * - Scale-free networks show right-skewed distributions
 * - The hop plot reveals how quickly nodes become reachable
 *
 * Use Cases:
 * - Network characterization (small-world, scale-free, etc.)
 * - Understanding information diffusion potential
 * - Comparing structural properties of different networks
 *
 * References:
 * - Palmer et al. (2002): "ANF: A Fast and Scalable Tool for Data Mining"
 * - Watts & Strogatz (1998): "Collective dynamics of 'small-world' networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_distance_distribution);
PG_FUNCTION_INFO_V1(pdb_hop_plot);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} IdIdxEntry;

typedef struct {
    int32   distance;
    int64   pair_count;
} DistEntry;

typedef struct {
    DistEntry  *entries;
    int         count;
    int         call_idx;
} DistState;

/*
 * Breadth-first search (BFS) from a single source node.  Returns the
 * distances to every reachable node.
 * dist must be pre-allocated with size n and initialized to -1.
 */
static void
bfs_single(int src_idx, bool *adj, int n, int *dist)
{
    int *queue;
    int head = 0, tail = 0;
    int i;

    queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    dist[src_idx] = 0;
    queue[tail++] = src_idx;

    while (head < tail) {
        int u = queue[head++];
        CHECK_FOR_INTERRUPTS();
        for (i = 0; i < n; i++) {
            if (adj[u * n + i] && dist[i] < 0) {
                dist[i] = dist[u] + 1;
                queue[tail++] = i;
            }
        }
    }

    pfree(queue);
}

/*
 * The factor that scales counts taken from the first `sources` of n nodes
 * up to all n nodes.  Each source i is counted against every later node,
 * so the sources cover (n - 1) + (n - 2) + ... + (n - sources) pairs,
 * sources * (2n - sources - 1) / 2 of the n * (n - 1) / 2 in the graph.
 * Fewer than two sources is refused: one source sees the graph from a
 * single node, and zero sees nothing to scale.
 */
static float8
sampled_pair_scale(int n, int sources, int max_nodes)
{
    float8 total_pairs, covered_pairs;

    if (sources >= n)
        return 1.0;
    if (max_nodes < 2)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("max_nodes must be at least 2 when the graph has more nodes than max_nodes"),
                 errdetail("The graph has %d nodes; max_nodes is %d.", n, max_nodes)));
    total_pairs = (float8) n * (n - 1) / 2.0;
    covered_pairs = (float8) sources * (2.0 * n - sources - 1) / 2.0;
    return total_pairs / covered_pairs;
}

/*
 * pdb_distance_distribution
 *
 * Compute the histogram of pairwise shortest path distances.
 * Returns (distance, pair_count) rows.
 * Only considers reachable pairs. Unreachable pairs are excluded.
 *
 * Optional parameter: max_nodes (default 500).  On a larger graph only
 * the first max_nodes nodes, in load order, are search sources, and the
 * counts are scaled up by the pair ratio sampled_pair_scale() computes;
 * this is not a random sample.
 */
Datum
pdb_distance_distribution(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;
    DistState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int max_nodes = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 500;
        int i, j;
        int n = 0;
        int actual_n;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("distance_distribution", reads, lengthof(reads));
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

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_distance_distribution");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(IdIdxEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("dist_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &node_ids[i],
                                                                 HASH_ENTER, &found);
                    if (!found) ent->idx = i;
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
                        IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &nb[kk],
                                                                     HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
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
            state = palloc0(sizeof(DistState));
            state->count = 0;
            state->call_idx = 0;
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

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "distance_dist: failed to load nodes");

        n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(DistState));
            state->count = 0;
            state->call_idx = 0;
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

        /* Build adjacency matrix (full graph) */
        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_distance_distribution");

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "distance_dist: failed to load edges");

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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* At most max_nodes nodes are search sources. */
        actual_n = n;
        if (n > max_nodes) actual_n = Max(max_nodes, 0);

        /* Count distances by breadth-first search from each source. */
        int *dist_counts;
        int max_dist = 0;
        int *dist_buf = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /* No shortest path is longer than n - 1 hops. */
        dist_counts = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < actual_n; i++) {
            /* BFS from node i */
            memset(dist_buf, -1, n * sizeof(int));
            bfs_single(i, adj, n, dist_buf);

            /* Count distances (only for j > i to avoid double counting) */
            for (j = i + 1; j < n; j++) {
                if (dist_buf[j] > 0) {
                    if (dist_buf[j] > max_dist) max_dist = dist_buf[j];
                    dist_counts[dist_buf[j]]++;
                }
            }

            if (i % 20 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* With fewer sources than nodes, scale the counts up. */
        float8 scale_factor = sampled_pair_scale(n, actual_n, max_nodes);

        /* Build result entries (only non-zero distances) */
        int num_entries = 0;
        for (i = 1; i <= max_dist; i++) {
            if (dist_counts[i] > 0) num_entries++;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(DistState));
        state->entries = palloc_extended(num_entries * sizeof(DistEntry), MCXT_ALLOC_HUGE);
        state->count = num_entries;
        state->call_idx = 0;

        j = 0;
        for (i = 1; i <= max_dist; i++) {
            if (dist_counts[i] > 0) {
                state->entries[j].distance = i;
                state->entries[j].pair_count = (int64)(dist_counts[i] * scale_factor + 0.5);
                j++;
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (DistState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int32GetDatum(state->entries[idx].distance);
        values[1] = Int64GetDatum(state->entries[idx].pair_count);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_hop_plot
 *
 * Compute the hop plot: for each distance d, how many node pairs
 * are reachable within d hops (cumulative).
 *
 * Returns (hops, reachable_pairs, fraction) rows.
 *
 * Optional parameter: max_nodes (default 500): on a larger graph only
 * the first max_nodes nodes, in load order, are search sources.
 */
Datum
pdb_hop_plot(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int32   hops;
        int64   reachable;
        float8  fraction;
    } HopEntry;

    typedef struct {
        HopEntry *entries;
        int       count;
        int       call_idx;
    } HopState;

    HopState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int max_nodes = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 500;
        int i, j;
        int n = 0;
        int actual_n;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("hop_plot", reads, lengthof(reads));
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

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_hop_plot");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(IdIdxEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("hop_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &node_ids[i],
                                                                 HASH_ENTER, &found);
                    if (!found) ent->idx = i;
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
                        IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &nb[kk],
                                                                     HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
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
            state = palloc0(sizeof(HopState));
            state->count = 0;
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

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "hop_plot: failed to load nodes");

        n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(HopState));
            state->count = 0;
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

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_hop_plot");

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "hop_plot: failed to load edges");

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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        actual_n = n;
        if (n > max_nodes) actual_n = Max(max_nodes, 0);

        /* BFS from each node, accumulate distance counts */
        int *dist_counts;
        int max_dist = 0;
        int *dist_buf = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        dist_counts = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < actual_n; i++) {
            memset(dist_buf, -1, n * sizeof(int));
            bfs_single(i, adj, n, dist_buf);

            for (j = i + 1; j < n; j++) {
                if (dist_buf[j] > 0) {
                    if (dist_buf[j] > max_dist) max_dist = dist_buf[j];
                    dist_counts[dist_buf[j]]++;
                }
            }

            if (i % 20 == 0) CHECK_FOR_INTERRUPTS();
        }

        float8 scale_factor = sampled_pair_scale(n, actual_n, max_nodes);
        float8 total_pairs = (float8)n * (n - 1) / 2.0;

        /* Build cumulative hop plot */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(HopState));
        state->entries = palloc_extended(max_dist * sizeof(HopEntry), MCXT_ALLOC_HUGE);
        state->count = max_dist;
        state->call_idx = 0;

        int64 cumulative = 0;
        for (i = 0; i < max_dist; i++) {
            int d = i + 1;
            cumulative += (int64)(dist_counts[d] * scale_factor + 0.5);
            /* Rounding the scaled counts can pass the number of pairs. */
            if ((float8) cumulative > total_pairs)
                cumulative = (int64) total_pairs;
            state->entries[i].hops = d;
            state->entries[i].reachable = cumulative;
            state->entries[i].fraction = (float8)cumulative / total_pairs;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (HopState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int32GetDatum(state->entries[idx].hops);
        values[1] = Int64GetDatum(state->entries[idx].reachable);
        values[2] = Float8GetDatum(state->entries[idx].fraction);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
