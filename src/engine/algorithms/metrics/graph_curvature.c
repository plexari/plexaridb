/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Curvature
 * ===============
 * Compute discrete Ricci curvature on graph edges.
 *
 * Provides:
 * - Ollivier-Ricci curvature per edge
 * - Forman-Ricci curvature per edge (combinatorial)
 *
 * Use Cases:
 * - Detecting community boundaries (negative curvature)
 * - Finding dense clusters (positive curvature)
 * - Network geometry and topology
 *
 * References:
 * - Ollivier (2009): "Ricci curvature of Markov chains on metric spaces"
 * - Forman (2003): "Bochner's method for cell complexes and combinatorial Ricci curvature"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_ollivier_ricci);
PG_FUNCTION_INFO_V1(pdb_forman_ricci);

/*
 * The simple graph both curvatures are defined on, read alike from the
 * store and through SQL: nodes in ascending id order, an n-by-n adjacency,
 * each node's count of distinct neighbours, and each pair of neighbours once
 * as (ef, et) with the lower id first, in ascending order.  A relationship
 * repeated or reciprocated is one pair and a self-loop none.  gv is the
 * view the caller took, NULL for the SQL path.
 */
static void
curv_load(GraphView *gv, const char *name, MemoryContext caller_ctx, int *n_out,
          int64 **node_ids_out, bool **adj_out, int **deg_out,
          int **ef_out, int **et_out, int *edges_out)
{
    MemoryContext old = MemoryContextSwitchTo(caller_ctx);
    int32       n = 0;
    int32       npairs = 0;
    int64      *node_ids;
    GraphPair  *pairs;
    bool       *adj;
    int        *deg;
    int        *ef;
    int        *et;
    int32       k;

    node_ids = graphview_sorted_nodes(gv, &n);
    pairs = graphview_undirected_pairs(gv, node_ids, n, false, &npairs);
    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, name);
    deg = palloc_extended((Size) Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    ef = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
    et = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
    for (k = 0; k < npairs; k++)
    {
        int a = pairs[k].a;
        int b = pairs[k].b;

        adj[(Size) a * n + b] = true;
        adj[(Size) b * n + a] = true;
        deg[a]++;
        deg[b]++;
        ef[k] = a;
        et[k] = b;
    }
    pfree(pairs);
    MemoryContextSwitchTo(old);

    *n_out = n;
    *node_ids_out = node_ids;
    *adj_out = adj;
    *deg_out = deg;
    *ef_out = ef;
    *et_out = et;
    *edges_out = npairs;
}

/*
 * pdb_ollivier_ricci
 *
 * Compute Ollivier-Ricci curvature for each edge.
 * For edge (u,v): kappa(u,v) = 1 - W1(mu_u, mu_v) / d(u,v)
 * where mu_u is uniform distribution over neighbors of u
 * and W1 is the Wasserstein-1 (earth mover's) distance.
 *
 * Approximated using neighbor overlap for efficiency.
 *
 * Returns (from_node, to_node, ollivier_curvature, edge_type).
 * edge_type: "bridge" (negative), "neutral" (near zero), "cluster" (positive).
 */
Datum
pdb_ollivier_ricci(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        float8 curvature;
        int32  edge_type; /* -1=bridge, 0=neutral, 1=cluster */
    } OREntry;

    typedef struct {
        OREntry *entries;
        int count;
        int call_idx;
    } ORState;

    ORState *orstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        int *ef = NULL;
        int *et = NULL;
        int unique_edges = 0;

        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            GraphView  *gv = graphview_default();

            /* for a caller row security restricts, the masked view of what
             * its policies admit; NULL reads through SQL */
            if (gv == NULL)
                gv = algo_view_under_row_security("ollivier_ricci", reads, lengthof(reads));
            curv_load(gv, "pdb_ollivier_ricci", caller_ctx, &n, &node_ids, &adj, &deg, &ef, &et,
                      &unique_edges);
        }

        /*
         * Each edge's curvature is a transport estimate, not an exact
         * Wasserstein distance: the mass the common neighbors let u and v
         * share stays put, the edge itself carries 2 / max(deg(u), deg(v)),
         * and the rest moves at cost 2.  So kappa = 2 * (matched + self) - 1,
         * clamped to [-1, 1].
         */
        OREntry *results = palloc_extended(unique_edges * sizeof(OREntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < unique_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            int u = ef[i], v = et[i];
            results[i].from_node = node_ids[u];
            results[i].to_node = node_ids[v];

            /* Count triangles containing this edge */
            int triangles = 0;
            for (j = 0; j < n; j++) {
                if (adj[u * n + j] && adj[v * n + j])
                    triangles++;
            }

            double du = deg[u], dv = deg[v];

            if (du > 0 && dv > 0) {
                /* Number of common neighbors */
                double cn = triangles;
                /* Matched mass from common neighbors */
                double matched = cn * (1.0/du + 1.0/dv);
                /* The edge itself, not a self-loop */
                double self = 2.0 / fmax(du, dv);
                /* Unmatched mass = 1 - self - matched, cost 2 each */
                double kappa = matched + self - (1.0 - matched - self);
                /* Clamp to [-1, 1] */
                if (kappa > 1.0) kappa = 1.0;
                if (kappa < -1.0) kappa = -1.0;
                results[i].curvature = kappa;
            } else {
                results[i].curvature = 0;
            }

            if (results[i].curvature > 0.1)
                results[i].edge_type = 1; /* cluster */
            else if (results[i].curvature < -0.1)
                results[i].edge_type = -1; /* bridge */
            else
                results[i].edge_type = 0; /* neutral */
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        orstate = palloc(sizeof(ORState));
        orstate->entries = palloc_extended(Max(unique_edges, 1) * sizeof(OREntry), MCXT_ALLOC_HUGE);
        orstate->count = unique_edges;
        orstate->call_idx = 0;
        if (unique_edges > 0)
            memcpy(orstate->entries, results, unique_edges * sizeof(OREntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = orstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    orstate = (ORState *) funcctx->user_fctx;

    if (orstate->call_idx < orstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = orstate->call_idx++;

        values[0] = Int64GetDatum(orstate->entries[idx].from_node);
        values[1] = Int64GetDatum(orstate->entries[idx].to_node);
        values[2] = Float8GetDatum(orstate->entries[idx].curvature);
        values[3] = Int32GetDatum(orstate->entries[idx].edge_type);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_forman_ricci
 *
 * Compute Forman-Ricci curvature for each edge.
 * F(e) = 4 - deg(u) - deg(v) + 3 * triangles(e)
 * where triangles(e) = |N(u) ∩ N(v)|.
 *
 * Returns (from_node, to_node, forman_curvature, triangles).
 */
Datum
pdb_forman_ricci(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        float8 curvature;
        int32  triangles;
    } FREntry;

    typedef struct {
        FREntry *entries;
        int count;
        int call_idx;
    } FRState;

    FRState *frstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        int *ef = NULL;
        int *et = NULL;
        int unique_edges = 0;

        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            GraphView  *gv = graphview_default();

            /* for a caller row security restricts, the masked view of what
             * its policies admit; NULL reads through SQL */
            if (gv == NULL)
                gv = algo_view_under_row_security("forman_ricci", reads, lengthof(reads));
            curv_load(gv, "pdb_forman_ricci", caller_ctx, &n, &node_ids, &adj, &deg, &ef, &et,
                      &unique_edges);
        }

        /* Compute Forman-Ricci curvature for each edge */
        FREntry *results = palloc_extended(unique_edges * sizeof(FREntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < unique_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            int u = ef[i], v = et[i];
            results[i].from_node = node_ids[u];
            results[i].to_node = node_ids[v];

            /* Count triangles containing this edge */
            int tri = 0;
            for (j = 0; j < n; j++) {
                if (adj[u * n + j] && adj[v * n + j])
                    tri++;
            }
            results[i].triangles = tri;

            /* Forman-Ricci curvature: F(e) = 4 - deg(u) - deg(v) + 3*#triangles(e) */
            results[i].curvature = 4.0 - deg[u] - deg[v] + 3.0 * tri;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        frstate = palloc(sizeof(FRState));
        frstate->entries = palloc_extended(Max(unique_edges, 1) * sizeof(FREntry), MCXT_ALLOC_HUGE);
        frstate->count = unique_edges;
        frstate->call_idx = 0;
        if (unique_edges > 0)
            memcpy(frstate->entries, results, unique_edges * sizeof(FREntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = frstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    frstate = (FRState *) funcctx->user_fctx;

    if (frstate->call_idx < frstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = frstate->call_idx++;

        values[0] = Int64GetDatum(frstate->entries[idx].from_node);
        values[1] = Int64GetDatum(frstate->entries[idx].to_node);
        values[2] = Float8GetDatum(frstate->entries[idx].curvature);
        values[3] = Int32GetDatum(frstate->entries[idx].triangles);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
