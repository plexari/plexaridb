/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Influence Propagation Models
 * ============================
 * Simulate information/influence spreading through the network.
 *
 * Provides:
 * - Independent Cascade (IC): each active node gets one chance to
 *   activate each neighbor with probability p
 * - Linear Threshold (LT): nodes activate when enough neighbors are active
 * - Susceptible-Infected-Recovered (SIR): epidemic spreading with recovery
 *
 * Use Cases:
 * - Viral marketing simulation
 * - Epidemic modeling
 * - Information cascade analysis
 * - Evaluating seed set quality for influence maximization
 *
 * References:
 * - Kempe, Kleinberg & Tardos (2003): "Maximizing the Spread of Influence"
 * - Goldenberg et al. (2001): "Talk of the Network: A Complex Systems Look at the Underlying Process of Word-of-Mouth"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_independent_cascade);
PG_FUNCTION_INFO_V1(pdb_linear_threshold);
PG_FUNCTION_INFO_V1(pdb_sir_model);

static unsigned int
prop_rand(unsigned int *seed)
{
    *seed = (*seed * 1103515245 + 12345) & 0x7fffffff;
    return *seed;
}

static float8
prop_rand_float(unsigned int *seed)
{
    return (float8)prop_rand(seed) / 0x7fffffff;
}

/*
 * pdb_independent_cascade
 *
 * Simulate Independent Cascade model from seed nodes.
 *
 * Parameters:
 *   seeds: BIGINT[] array of seed node IDs
 *   probability: activation probability per edge (default 0.1)
 *   num_simulations: number of Monte Carlo runs (default 100)
 *
 * Returns (node_id, activation_probability) showing how likely
 * each node is to be activated.
 */
Datum
pdb_independent_cascade(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64   node_id;
        float8  activation_prob;
    } ICEntry;

    typedef struct {
        ICEntry *entries;
        int count;
        int call_idx;
    } ICState;

    ICState *icstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        ArrayType *arr_seeds = PG_GETARG_ARRAYTYPE_P(0);
        float8 prob = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 0.1;
        int num_sims = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 100;
        Datum *seed_elems;
        bool *seed_nulls;
        int num_seeds;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        deconstruct_array(arr_seeds, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE,
                          &seed_elems, &seed_nulls, &num_seeds);

        if (prob < 0.0) prob = 0.0;
        if (prob > 1.0) prob = 1.0;
        if (num_sims < 1) num_sims = 1;
        if (num_sims > 10000) num_sims = 10000;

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
                elog(ERROR, "ic: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency */
        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_independent_cascade");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "ic: failed to load edges");
            pfree(q.data);
        }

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

        /* Map seed node IDs to indices */
        bool *is_seed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < num_seeds; i++) {
            int64 sid;
            if (seed_nulls[i]) continue;
            sid = DatumGetInt64(seed_elems[i]);
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == sid) {
                    is_seed[j] = true;
                    break;
                }
            }
        }

        /* Monte Carlo simulations */
        int *activation_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        unsigned int rng_seed = 42;
        int sim;

        bool *active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        bool *newly_active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);

        for (sim = 0; sim < num_sims; sim++) {
            /* Initialize with seeds */
            memcpy(active, is_seed, n * sizeof(bool));

            bool *frontier = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
            memcpy(frontier, is_seed, n * sizeof(bool));

            int any_new = 1;
            while (any_new) {
                memset(newly_active, 0, n * sizeof(bool));
                any_new = 0;

                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!frontier[i]) continue;
                    for (j = 0; j < n; j++) {
                        if (!adj[i * n + j] || active[j]) continue;
                        if (prop_rand_float(&rng_seed) < prob) {
                            newly_active[j] = true;
                            any_new = 1;
                        }
                    }
                }

                memset(frontier, 0, n * sizeof(bool));
                for (i = 0; i < n; i++) {
                    if (newly_active[i]) {
                        active[i] = true;
                        frontier[i] = true;
                    }
                }
            }

            pfree(frontier);

            for (i = 0; i < n; i++) {
                if (active[i]) activation_count[i]++;
            }

            if (sim % 10 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* Build results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        icstate = palloc(sizeof(ICState));
        icstate->entries = palloc_extended(n * sizeof(ICEntry), MCXT_ALLOC_HUGE);
        icstate->count = n;
        icstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            icstate->entries[i].node_id = node_ids[i];
            icstate->entries[i].activation_prob = (float8)activation_count[i] / num_sims;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = icstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    icstate = (ICState *) funcctx->user_fctx;

    if (icstate->call_idx < icstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = icstate->call_idx++;

        values[0] = Int64GetDatum(icstate->entries[idx].node_id);
        values[1] = Float8GetDatum(icstate->entries[idx].activation_prob);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_linear_threshold
 *
 * Simulate Linear Threshold model.
 * Each node has a random threshold; it activates when the fraction
 * of active neighbors reaches its threshold.
 *
 * Parameters:
 *   seeds: BIGINT[] seed nodes
 *   num_simulations: number of runs (default 100)
 *
 * Returns (node_id, activation_probability).
 */
Datum
pdb_linear_threshold(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64   node_id;
        float8  activation_prob;
    } LTEntry;

    typedef struct {
        LTEntry *entries;
        int count;
        int call_idx;
    } LTState;

    LTState *ltstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        ArrayType *arr_seeds = PG_GETARG_ARRAYTYPE_P(0);
        int num_sims = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 100;
        Datum *seed_elems;
        bool *seed_nulls;
        int num_seeds;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        deconstruct_array(arr_seeds, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE,
                          &seed_elems, &seed_nulls, &num_seeds);

        if (num_sims < 1) num_sims = 1;
        if (num_sims > 10000) num_sims = 10000;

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
                elog(ERROR, "lt: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_linear_threshold");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "lt: failed to load edges");
            pfree(q.data);
        }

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
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        bool *is_seed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < num_seeds; i++) {
            int64 sid;
            if (seed_nulls[i]) continue;
            sid = DatumGetInt64(seed_elems[i]);
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == sid) {
                    is_seed[j] = true;
                    break;
                }
            }
        }

        int *activation_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        unsigned int rng_seed = 42;
        int sim;
        bool *active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        float8 *thresholds = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);

        for (sim = 0; sim < num_sims; sim++) {
            memcpy(active, is_seed, n * sizeof(bool));

            /* Random thresholds for each node */
            for (i = 0; i < n; i++)
                thresholds[i] = prop_rand_float(&rng_seed);

            int changed = 1;
            while (changed) {
                changed = 0;
                for (i = 0; i < n; i++) {
                    int active_neighbors;
                    float8 fraction;
                    CHECK_FOR_INTERRUPTS();

                    if (active[i] || degrees[i] == 0) continue;

                    active_neighbors = 0;
                    for (j = 0; j < n; j++) {
                        if (adj[i * n + j] && active[j])
                            active_neighbors++;
                    }

                    fraction = (float8)active_neighbors / degrees[i];
                    if (fraction >= thresholds[i]) {
                        active[i] = true;
                        changed = 1;
                    }
                }
            }

            for (i = 0; i < n; i++) {
                if (active[i]) activation_count[i]++;
            }

            if (sim % 10 == 0) CHECK_FOR_INTERRUPTS();
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ltstate = palloc(sizeof(LTState));
        ltstate->entries = palloc_extended(n * sizeof(LTEntry), MCXT_ALLOC_HUGE);
        ltstate->count = n;
        ltstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            ltstate->entries[i].node_id = node_ids[i];
            ltstate->entries[i].activation_prob = (float8)activation_count[i] / num_sims;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ltstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ltstate = (LTState *) funcctx->user_fctx;

    if (ltstate->call_idx < ltstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = ltstate->call_idx++;

        values[0] = Int64GetDatum(ltstate->entries[idx].node_id);
        values[1] = Float8GetDatum(ltstate->entries[idx].activation_prob);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_sir_model
 *
 * Simulate SIR (Susceptible-Infected-Recovered) epidemic model.
 *
 * Parameters:
 *   seeds: BIGINT[] initially infected nodes
 *   infection_rate: probability of infecting a neighbor per step (default 0.3)
 *   recovery_rate: probability of recovering per step (default 0.1)
 *   max_steps: maximum simulation steps (default 100)
 *
 * Returns (step, susceptible, infected, recovered) at each time step.
 */
Datum
pdb_sir_model(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32   step;
        int32   susceptible;
        int32   infected;
        int32   recovered;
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
        ArrayType *arr_seeds = PG_GETARG_ARRAYTYPE_P(0);
        float8 inf_rate = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 0.3;
        float8 rec_rate = PG_NARGS() > 2 ? PG_GETARG_FLOAT8(2) : 0.1;
        int max_steps = PG_NARGS() > 3 ? PG_GETARG_INT32(3) : 100;
        Datum *seed_elems;
        bool *seed_nulls;
        int num_seeds;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        deconstruct_array(arr_seeds, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE,
                          &seed_elems, &seed_nulls, &num_seeds);

        if (inf_rate < 0) inf_rate = 0;
        if (inf_rate > 1) inf_rate = 1;
        if (rec_rate < 0) rec_rate = 0;
        if (rec_rate > 1) rec_rate = 1;
        if (max_steps < 1) max_steps = 1;
        if (max_steps > 1000) max_steps = 1000;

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

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_sir_model");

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

        /* 0=Susceptible, 1=Infected, 2=Recovered */
        int *state = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        /* Set seeds as infected */
        for (i = 0; i < num_seeds; i++) {
            int64 sid;
            if (seed_nulls[i]) continue;
            sid = DatumGetInt64(seed_elems[i]);
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == sid) {
                    state[j] = 1;
                    break;
                }
            }
        }

        /* Simulate */
        SIREntry *results = palloc_extended((max_steps + 1) * sizeof(SIREntry), MCXT_ALLOC_HUGE);
        int step_count = 0;
        unsigned int rng_seed = 42;
        int *new_state = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /* Record initial state */
        {
            int s = 0, inf = 0, r = 0;
            for (i = 0; i < n; i++) {
                if (state[i] == 0) s++;
                else if (state[i] == 1) inf++;
                else r++;
            }
            results[step_count].step = 0;
            results[step_count].susceptible = s;
            results[step_count].infected = inf;
            results[step_count].recovered = r;
            step_count++;
        }

        {
            int step;
            for (step = 1; step <= max_steps; step++) {
                int s_count = 0, i_count = 0, r_count = 0;
                int any_infected = 0;

                memcpy(new_state, state, n * sizeof(int));

                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (state[i] == 1) {
                        /* Try to infect neighbors */
                        for (j = 0; j < n; j++) {
                            if (adj[i * n + j] && state[j] == 0) {
                                if (prop_rand_float(&rng_seed) < inf_rate)
                                    new_state[j] = 1;
                            }
                        }
                        /* Try to recover */
                        if (prop_rand_float(&rng_seed) < rec_rate)
                            new_state[i] = 2;
                    }
                }

                memcpy(state, new_state, n * sizeof(int));

                for (i = 0; i < n; i++) {
                    if (state[i] == 0) s_count++;
                    else if (state[i] == 1) { i_count++; any_infected = 1; }
                    else r_count++;
                }

                results[step_count].step = step;
                results[step_count].susceptible = s_count;
                results[step_count].infected = i_count;
                results[step_count].recovered = r_count;
                step_count++;

                if (!any_infected) break;

                if (step % 10 == 0) CHECK_FOR_INTERRUPTS();
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sirstate = palloc(sizeof(SIRState));
        sirstate->entries = palloc_extended(step_count * sizeof(SIREntry), MCXT_ALLOC_HUGE);
        sirstate->count = step_count;
        sirstate->call_idx = 0;
        memcpy(sirstate->entries, results, step_count * sizeof(SIREntry));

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

        values[0] = Int32GetDatum(sirstate->entries[idx].step);
        values[1] = Int32GetDatum(sirstate->entries[idx].susceptible);
        values[2] = Int32GetDatum(sirstate->entries[idx].infected);
        values[3] = Int32GetDatum(sirstate->entries[idx].recovered);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
