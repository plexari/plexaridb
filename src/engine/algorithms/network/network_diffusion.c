/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Diffusion
 * =================
 * Simulate diffusion processes on graphs.
 *
 * Models how information, influence, or disease spreads through a network.
 * Uses discrete-time diffusion with configurable parameters.
 *
 * Provides:
 * - Heat kernel diffusion: continuous diffusion simulation
 * - SIR epidemic model: susceptible-infected-recovered simulation
 *
 * Use Cases:
 * - Epidemic spreading prediction
 * - Information diffusion modeling
 * - Influence estimation
 *
 * References:
 * - Chung (2007): "The heat kernel as the pagerank of a graph"
 * - Pastor-Satorras & Vespignani (2001): "Epidemic spreading in scale-free networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_heat_diffusion);
PG_FUNCTION_INFO_V1(pdb_sir_simulation);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} NdIdEntry;

/*
 * pdb_heat_diffusion
 *
 * Simulate heat diffusion on the graph starting from a source node.
 * After t time steps, reports the "temperature" (signal intensity) at each node.
 *
 * Uses the heat equation: H(t) = e^(-tL) * h(0)
 * Approximated iteratively: h(t+1) = h(t) - dt * L * h(t)
 *
 * Returns (node_id, temperature, time_step).
 */
Datum
pdb_heat_diffusion(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 temperature;
        int32  time_step;
    } HDEntry;

    typedef struct {
        HDEntry *entries;
        int count;
        int call_idx;
    } HDState;

    HDState *hdstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int64 source_node = PG_GETARG_INT64(0);
        int time_steps = PG_GETARG_INT32(1);

        if (time_steps < 1) time_steps = 10;
        if (time_steps > 100) time_steps = 100;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        int source_idx = -1;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph through GraphView when the graph store can
         * serve it; otherwise the SQL below reads pdb_nodes and
         * pdb_edges. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("heat_diffusion", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_heat_diffusion");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(NdIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("heatdiff_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    NdIdEntry *ent = (NdIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                               HASH_ENTER, &found);
                    if (!found) ent->idx = i;
                    if (node_ids[i] == source_node) source_idx = i;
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
                        NdIdEntry *ent = (NdIdEntry *) hash_search(id_to_index, &nb[kk],
                                                                   HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            if (!adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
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

        if (!used_csr) {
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
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "heat_diff: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_node) source_idx = i;
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_heat_diffusion");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "heat_diff: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Initialize heat: all at source */
        double *heat = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        double *new_heat = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);

        if (source_idx >= 0)
            heat[source_idx] = 1.0;

        /* The step size 0.5 / (largest degree) keeps the explicit update
         * stable: no node gives away more heat in a step than it holds. */
        int max_deg = 1;
        for (i = 0; i < n; i++) {
            if (deg[i] > max_deg) max_deg = deg[i];
        }
        double dt = 0.5 / max_deg;

        /* Simulate and record final state */
        for (int t = 0; t < time_steps; t++) {
            CHECK_FOR_INTERRUPTS();
            memcpy(new_heat, heat, n * sizeof(double));
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                if (deg[i] == 0) continue;
                double laplacian = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j])
                        laplacian += heat[j] - heat[i];
                }
                new_heat[i] = heat[i] + dt * laplacian;
            }
            memcpy(heat, new_heat, n * sizeof(double));
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hdstate = palloc(sizeof(HDState));
        hdstate->entries = palloc_extended(n * sizeof(HDEntry), MCXT_ALLOC_HUGE);
        hdstate->count = n;
        hdstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            hdstate->entries[i].node_id = node_ids[i];
            hdstate->entries[i].temperature = heat[i];
            hdstate->entries[i].time_step = time_steps;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = hdstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    hdstate = (HDState *) funcctx->user_fctx;

    if (hdstate->call_idx < hdstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = hdstate->call_idx++;

        values[0] = Int64GetDatum(hdstate->entries[idx].node_id);
        values[1] = Float8GetDatum(hdstate->entries[idx].temperature);
        values[2] = Int32GetDatum(hdstate->entries[idx].time_step);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_sir_simulation
 *
 * Simulate SIR epidemic model on the graph.
 * infection_rate: probability of infecting a neighbor per time step.
 * recovery_rate: probability of recovering per time step.
 * seed: random seed for reproducibility.
 *
 * Returns (node_id, final_state, infection_time, recovery_time).
 * States: 0=susceptible, 1=infected, 2=recovered
 */
Datum
pdb_sir_simulation(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  final_state;
        int32  infection_time;
        int32  recovery_time;
    } SIREntry;

    typedef struct {
        SIREntry *entries;
        int count;
        int call_idx;
    } SIRState;

    SIRState *sirstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int64 source_node = PG_GETARG_INT64(0);
        float8 infection_rate = PG_GETARG_FLOAT8(1);
        float8 recovery_rate = PG_GETARG_FLOAT8(2);
        int32 seed = PG_GETARG_INT32(3);

        if (infection_rate <= 0) infection_rate = 0.3;
        if (infection_rate > 1) infection_rate = 1.0;
        if (recovery_rate <= 0) recovery_rate = 0.1;
        if (recovery_rate > 1) recovery_rate = 1.0;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        int source_idx = -1;
        bool *adj = NULL;
        bool used_csr = false;

        /* Read the graph through GraphView when the graph store can
         * serve it; otherwise the SQL below reads pdb_nodes and
         * pdb_edges. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("sir_simulation", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_sir_simulation");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(NdIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("sir_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    NdIdEntry *ent = (NdIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                               HASH_ENTER, &found);
                    if (!found) ent->idx = i;
                    if (node_ids[i] == source_node) source_idx = i;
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
                        NdIdEntry *ent = (NdIdEntry *) hash_search(id_to_index, &nb[kk],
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

        if (!used_csr) {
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
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sir: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_node) source_idx = i;
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_sir_simulation");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sir: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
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

        /* SIR simulation */
        int *state = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);  /* 0=S, 1=I, 2=R */
        int *inf_time = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *rec_time = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            inf_time[i] = -1;
            rec_time[i] = -1;
        }

        /* Seed patient zero */
        if (source_idx >= 0) {
            state[source_idx] = 1;
            inf_time[source_idx] = 0;
        }

        /* Simple xorshift RNG */
        uint32 rng = (uint32)seed;
        if (rng == 0) rng = 12345;

        int max_steps = n * 10;
        if (max_steps > 200) max_steps = 200;

        for (int t = 1; t <= max_steps; t++) {
            CHECK_FOR_INTERRUPTS();
            bool any_infected = false;

            /* Recovery phase */
            for (i = 0; i < n; i++) {
                if (state[i] != 1) continue;
                any_infected = true;

                rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
                double r = (double)(rng % 10000) / 10000.0;
                if (r < recovery_rate) {
                    state[i] = 2;
                    rec_time[i] = t;
                }
            }

            if (!any_infected) break;

            /*
             * Infection phase.  Only a node infected before this step
             * spreads: one infected during the step waits for the next,
             * so an infection moves one hop per step whatever the order
             * of the nodes.
             */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                if (state[i] != 1 || inf_time[i] == t) continue;
                for (j = 0; j < n; j++) {
                    if (state[j] != 0 || !adj[i * n + j]) continue;

                    rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
                    double r = (double)(rng % 10000) / 10000.0;
                    if (r < infection_rate) {
                        state[j] = 1;
                        inf_time[j] = t;
                    }
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sirstate = palloc(sizeof(SIRState));
        sirstate->entries = palloc_extended(n * sizeof(SIREntry), MCXT_ALLOC_HUGE);
        sirstate->count = n;
        sirstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            sirstate->entries[i].node_id = node_ids[i];
            sirstate->entries[i].final_state = state[i];
            sirstate->entries[i].infection_time = inf_time[i];
            sirstate->entries[i].recovery_time = rec_time[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sirstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sirstate = (SIRState *) funcctx->user_fctx;

    if (sirstate->call_idx < sirstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = sirstate->call_idx++;

        values[0] = Int64GetDatum(sirstate->entries[idx].node_id);
        values[1] = Int32GetDatum(sirstate->entries[idx].final_state);
        values[2] = Int32GetDatum(sirstate->entries[idx].infection_time);
        values[3] = Int32GetDatum(sirstate->entries[idx].recovery_time);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
