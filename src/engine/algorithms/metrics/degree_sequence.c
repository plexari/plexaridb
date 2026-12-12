/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Degree Sequence Analysis
 * ========================
 * Analyze the degree sequence properties of graphs.
 *
 * Provides:
 * - Degree distribution: full histogram of node degrees
 * - Power-law fit: test if degree distribution follows power law
 *
 * The degree distribution is the most fundamental graph property
 * and reveals whether a network is random, scale-free, or regular.
 *
 * Use Cases:
 * - Network classification (Erdős-Rényi vs Barabási-Albert)
 * - Scale-free network detection
 * - Degree heterogeneity analysis
 *
 * References:
 * - Barabási & Albert (1999): "Emergence of Scaling in Random Networks"
 * - Clauset, Shalizi & Newman (2009): "Power-Law Distributions in Empirical Data"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_degree_cdf);
PG_FUNCTION_INFO_V1(pdb_power_law_fit);

/*
 * pdb_degree_cdf
 *
 * Compute the full degree distribution histogram.
 *
 * Returns (degree, count, fraction, cumulative_fraction) for each
 * degree value present in the graph.
 */
Datum
pdb_degree_cdf(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  degree;
        int32  cnt;
        float8 fraction;
        float8 cumulative;
    } DDEntry;

    typedef struct {
        DDEntry *entries;
        int count;
        int call_idx;
    } DDState;

    DDState *ddstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int i;
        int n = 0;
        int32 *degrees = NULL;

        funcctx = SRF_FIRSTCALL_INIT();

        /* A degree counts every relationship at both ends and a self-loop
         * twice, read alike from the store and through SQL
         * (graphview_multigraph_degrees); for a caller row security
         * restricts, the masked view of what its policies admit. */
        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            GraphView  *gv = graphview_default();
            int64      *node_ids;

            if (gv == NULL)
                gv = algo_view_under_row_security("degree_cdf", reads, lengthof(reads));
            degrees = graphview_multigraph_degrees(gv, &node_ids, &n);
            pfree(node_ids);
        }

        /* Find max degree */
        int32 max_deg = 0;
        for (i = 0; i < n; i++) {
            if (degrees[i] > max_deg) max_deg = degrees[i];
        }

        /* Build histogram */
        int *freq = palloc_extended((max_deg + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++)
            freq[degrees[i]]++;

        /* Count non-zero entries */
        int num_entries = 0;
        for (i = 0; i <= max_deg; i++) {
            if (freq[i] > 0) num_entries++;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ddstate = palloc(sizeof(DDState));
        ddstate->entries = palloc_extended(num_entries * sizeof(DDEntry), MCXT_ALLOC_HUGE);
        ddstate->count = num_entries;
        ddstate->call_idx = 0;

        int idx = 0;
        float8 cumul = 0;
        for (i = 0; i <= max_deg; i++) {
            if (freq[i] > 0) {
                float8 frac = (float8)freq[i] / n;
                cumul += frac;
                ddstate->entries[idx].degree = i;
                ddstate->entries[idx].cnt = freq[i];
                ddstate->entries[idx].fraction = frac;
                ddstate->entries[idx].cumulative = cumul;
                idx++;
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ddstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ddstate = (DDState *) funcctx->user_fctx;

    if (ddstate->call_idx < ddstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = ddstate->call_idx++;

        values[0] = Int32GetDatum(ddstate->entries[idx].degree);
        values[1] = Int32GetDatum(ddstate->entries[idx].cnt);
        values[2] = Float8GetDatum(ddstate->entries[idx].fraction);
        values[3] = Float8GetDatum(ddstate->entries[idx].cumulative);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_power_law_fit
 *
 * Test if the degree distribution follows a power law: P(k) ~ k^(-gamma).
 * Uses maximum likelihood estimation (MLE) for the exponent gamma.
 *
 * Returns (gamma, xmin, ks_statistic, is_power_law).
 * gamma: estimated power-law exponent
 * xmin: minimum degree for power-law regime
 * ks_statistic: Kolmogorov-Smirnov (KS) goodness of fit
 * is_power_law: true if the KS statistic is below 0.1 (a rough heuristic)
 */
Datum
pdb_power_law_fit(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    int i, j;
    int n = 0;
    int32 *degrees = NULL;

    /* A degree counts every relationship at both ends and a self-loop
     * twice, read alike from the store and through SQL
     * (graphview_multigraph_degrees); for a caller row security
     * restricts, the masked view of what its policies admit. */
    {
        static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
        GraphView  *gv = graphview_default();
        int64      *node_ids;

        if (gv == NULL)
            gv = algo_view_under_row_security("power_law_fit", reads, lengthof(reads));
        degrees = graphview_multigraph_degrees(gv, &node_ids, &n);
        pfree(node_ids);
    }

    /* Sort degrees descending */
    int32 *sorted_deg = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    memcpy(sorted_deg, degrees, n * sizeof(int32));
    for (i = 0; i < n - 1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < n; j++) {
            if (sorted_deg[j] > sorted_deg[i]) {
                int32 tmp = sorted_deg[i];
                sorted_deg[i] = sorted_deg[j];
                sorted_deg[j] = tmp;
            }
        }
    }

    /* xmin is the smallest positive degree. */
    int32 xmin = 1;
    for (i = n - 1; i >= 0; i--) {
        if (sorted_deg[i] >= 1) {
            xmin = sorted_deg[i];
            break;
        }
    }

    /* MLE for gamma: gamma = 1 + n * [sum ln(x_i / (xmin - 0.5))]^(-1) */
    float8 sum_log = 0;
    int count_above = 0;
    for (i = 0; i < n; i++) {
        if (degrees[i] >= xmin) {
            sum_log += log((float8)degrees[i] / (xmin - 0.5));
            count_above++;
        }
    }

    float8 gamma = (count_above > 0 && sum_log > 0) ?
                    1.0 + count_above / sum_log : 2.0;

    /* KS statistic: max difference between empirical and theoretical CDF */
    float8 ks_stat = 0;
    if (count_above > 0) {
        /* Sort values >= xmin */
        int32 *above = palloc_extended(count_above * sizeof(int32), MCXT_ALLOC_HUGE);
        int ai = 0;
        for (i = 0; i < n; i++) {
            if (degrees[i] >= xmin)
                above[ai++] = degrees[i];
        }
        /* Sort ascending */
        for (i = 0; i < ai - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < ai; j++) {
                if (above[j] < above[i]) {
                    int32 tmp = above[i];
                    above[i] = above[j];
                    above[j] = tmp;
                }
            }
        }

        for (i = 0; i < ai; i++) {
            float8 empirical_cdf = (float8)(i + 1) / ai;
            /* Theoretical CDF: 1 - (x/xmin)^(1-gamma) */
            float8 theoretical_cdf = 1.0 - pow((float8)above[i] / xmin, 1.0 - gamma);
            float8 diff = fabs(empirical_cdf - theoretical_cdf);
            if (diff > ks_stat) ks_stat = diff;
        }
        pfree(above);
    }

    bool is_power_law = (ks_stat < 0.1 && count_above >= 5);

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Float8GetDatum(gamma);
    values[1] = Int32GetDatum(xmin);
    values[2] = Float8GetDatum(ks_stat);
    values[3] = BoolGetDatum(is_power_law);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
