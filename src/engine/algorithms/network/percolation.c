/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Percolation Analysis
 * ====================
 * Analyze network robustness through percolation theory.
 *
 * Percolation studies how networks break apart when nodes or edges
 * are randomly removed. Key questions:
 * - At what fraction of removal does the giant component disappear?
 * - How resilient is the network to random vs targeted attacks?
 *
 * Provides:
 * - Bond percolation: random edge removal
 * - Site percolation: random node removal
 * - Percolation threshold estimation
 *
 * Use Cases:
 * - Network robustness assessment
 * - Epidemic threshold estimation (SIR on networks)
 * - Infrastructure vulnerability analysis
 *
 * References:
 * - Albert, Jeong & Barabási (2000): "Error and attack tolerance of complex networks"
 * - Cohen et al. (2000): "Resilience of the Internet to Random Breakdowns"
 * - Newman (2003): "The Structure and Function of Complex Networks"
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
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_bond_percolation);
PG_FUNCTION_INFO_V1(pdb_site_percolation);
PG_FUNCTION_INFO_V1(pdb_percolation_threshold);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} PercIdEntry;

static unsigned int
perc_rand(unsigned int *seed)
{
    *seed = (*seed * 1103515245 + 12345) & 0x7fffffff;
    return *seed;
}

static float8
perc_rand_float(unsigned int *seed)
{
    return (float8)perc_rand(seed) / 0x7fffffff;
}

/*
 * Find the size of the largest connected component.
 * Uses BFS on the given adjacency matrix with node mask.
 */
static int
largest_component(bool *adj, bool *active, int n)
{
    int largest = 0;
    bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int i, j;

    for (i = 0; i < n; i++) {
        int comp_size;
        int qh, qt;

        if (!active[i] || visited[i]) continue;

        comp_size = 0;
        qh = 0;
        qt = 0;
        visited[i] = true;
        queue[qt++] = i;

        while (qh < qt) {
            int u = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            comp_size++;
            for (j = 0; j < n; j++) {
                if (active[j] && !visited[j] && adj[u * n + j]) {
                    visited[j] = true;
                    queue[qt++] = j;
                }
            }
        }

        if (comp_size > largest) largest = comp_size;
    }

    pfree(visited);
    pfree(queue);
    return largest;
}

/*
 * pdb_bond_percolation
 *
 * Simulate bond percolation: remove edges with probability (1-p).
 * Report size of largest component at each probability step.
 *
 * Parameters:
 *   steps: number of probability steps (default 20)
 *   num_simulations: Monte Carlo runs per step (default 10)
 *
 * Returns (probability, avg_giant_component, avg_fraction).
 */
Datum
pdb_bond_percolation(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        float8  probability;
        float8  avg_giant;
        float8  avg_fraction;
    } BondEntry;

    typedef struct {
        BondEntry *entries;
        int count;
        int call_idx;
    } BondState;

    BondState *bstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int steps = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 20;
        int num_sims = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 10;
        int i, j;
        int n = 0;
        int64 *node_ids = NULL;
        int *edge_i = NULL;
        int *edge_j = NULL;
        int undirected_count = 0;

        funcctx = SRF_FIRSTCALL_INIT();

        if (steps < 2) steps = 2;
        if (steps > 100) steps = 100;
        if (num_sims < 1) num_sims = 1;
        if (num_sims > 100) num_sims = 100;

        /* The bonds, read alike from the store and through SQL: nodes in
         * ascending id order and each pair of neighbours once, lower id
         * first, in ascending order (a relationship repeated or reciprocated
         * is one bond, a self-loop none).  Each bond takes the next draw of
         * the seeded generator, so the same order on both paths gives the
         * same answer.  For a caller row security restricts, the masked view
         * of what its policies admit. */
        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            MemoryContext old = MemoryContextSwitchTo(caller_ctx);
            GraphView  *gv = graphview_default();
            GraphPair  *pairs;
            int32       nn = 0;
            int32       npairs = 0;

            if (gv == NULL)
                gv = algo_view_under_row_security("bond_percolation", reads, lengthof(reads));
            node_ids = graphview_sorted_nodes(gv, &nn);
            n = nn;
            pairs = graphview_undirected_pairs(gv, node_ids, nn, false, &npairs);
            edge_i = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            edge_j = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            for (i = 0; i < npairs; i++)
            {
                edge_i[i] = pairs[i].a;
                edge_j[i] = pairs[i].b;
            }
            undirected_count = npairs;
            pfree(pairs);
            MemoryContextSwitchTo(old);
        }

        /* Simulate at each probability step */
        bool *active_nodes = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        bool *adj_perc = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(bool), false, "pdb_bond_percolation");
        unsigned int rng_seed = 42;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bstate = palloc(sizeof(BondState));
        bstate->entries = palloc_extended(steps * sizeof(BondEntry), MCXT_ALLOC_HUGE);
        bstate->count = steps;
        bstate->call_idx = 0;

        for (i = 0; i < steps; i++) {
            float8 p = (float8)(i + 1) / steps;
            float8 total_giant = 0;
            int sim;

            for (sim = 0; sim < num_sims; sim++) {
                int gc;
                CHECK_FOR_INTERRUPTS();

                /* Start with no edges, add each with probability p */
                memset(adj_perc, 0, pdb_dense_bytes(n, sizeof(bool), "pdb_bond_percolation"));
                memset(active_nodes, 1, n * sizeof(bool));

                for (j = 0; j < undirected_count; j++) {
                    if (perc_rand_float(&rng_seed) < p) {
                        adj_perc[edge_i[j] * n + edge_j[j]] = true;
                        adj_perc[edge_j[j] * n + edge_i[j]] = true;
                    }
                }

                gc = largest_component(adj_perc, active_nodes, n);
                total_giant += gc;
            }

            bstate->entries[i].probability = p;
            bstate->entries[i].avg_giant = total_giant / num_sims;
            bstate->entries[i].avg_fraction = (total_giant / num_sims) / (n > 0 ? n : 1);

            CHECK_FOR_INTERRUPTS();
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = bstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    bstate = (BondState *) funcctx->user_fctx;

    if (bstate->call_idx < bstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = bstate->call_idx++;

        values[0] = Float8GetDatum(bstate->entries[idx].probability);
        values[1] = Float8GetDatum(bstate->entries[idx].avg_giant);
        values[2] = Float8GetDatum(bstate->entries[idx].avg_fraction);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_site_percolation
 *
 * Simulate site percolation: remove nodes with probability (1-p).
 * Report size of largest component at each probability step.
 *
 * Parameters:
 *   steps: number of probability steps (default 20)
 *   num_simulations: Monte Carlo runs per step (default 10)
 *
 * Returns (probability, avg_giant_component, avg_fraction).
 */
Datum
pdb_site_percolation(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        float8  probability;
        float8  avg_giant;
        float8  avg_fraction;
    } SiteEntry;

    typedef struct {
        SiteEntry *entries;
        int count;
        int call_idx;
    } SiteState;

    SiteState *sstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int steps = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 20;
        int num_sims = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 10;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (steps < 2) steps = 2;
        if (steps > 100) steps = 100;
        if (num_sims < 1) num_sims = 1;
        if (num_sims > 100) num_sims = 100;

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
                elog(ERROR, "site_perc: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_site_percolation");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "site_perc: failed to load edges");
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

        bool *active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        unsigned int rng_seed = 42;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sstate = palloc(sizeof(SiteState));
        sstate->entries = palloc_extended(steps * sizeof(SiteEntry), MCXT_ALLOC_HUGE);
        sstate->count = steps;
        sstate->call_idx = 0;

        for (i = 0; i < steps; i++) {
            float8 p = (float8)(i + 1) / steps;
            float8 total_giant = 0;
            int sim;

            for (sim = 0; sim < num_sims; sim++) {
                int gc;
                CHECK_FOR_INTERRUPTS();

                /* Keep each node with probability p */
                for (j = 0; j < n; j++)
                    active[j] = (perc_rand_float(&rng_seed) < p);

                gc = largest_component(adj, active, n);
                total_giant += gc;
            }

            sstate->entries[i].probability = p;
            sstate->entries[i].avg_giant = total_giant / num_sims;
            sstate->entries[i].avg_fraction = (total_giant / num_sims) / (n > 0 ? n : 1);

            CHECK_FOR_INTERRUPTS();
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sstate = (SiteState *) funcctx->user_fctx;

    if (sstate->call_idx < sstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = sstate->call_idx++;

        values[0] = Float8GetDatum(sstate->entries[idx].probability);
        values[1] = Float8GetDatum(sstate->entries[idx].avg_giant);
        values[2] = Float8GetDatum(sstate->entries[idx].avg_fraction);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_percolation_threshold
 *
 * Estimate the percolation threshold: the critical probability
 * at which a giant component emerges.
 *
 * Uses binary search over bond percolation to find the transition point.
 * The site threshold is not simulated: it is the bond threshold times
 * 1.2, capped at 1.
 *
 * Returns (bond_threshold, site_threshold, mean_degree, theoretical_bond_threshold).
 * The theoretical threshold is the Molloy-Reed value <k> / (<k^2> - <k>),
 * which is 1/<k> for an Erdős-Rényi random graph.
 */
Datum
pdb_percolation_threshold(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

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
            elog(ERROR, "perc_threshold: failed to load nodes");
        pfree(q.data);
    }

    int n = SPI_processed;
    if (n <= 1) {
        SPI_finish();
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Float8GetDatum(0.0);
        values[1] = Float8GetDatum(0.0);
        values[2] = Float8GetDatum(0.0);
        values[3] = Float8GetDatum(0.0);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_percolation_threshold");
    /* Read after SPI_finish: in the caller's context, as adj is. */
    int *edge_a = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_percolation_threshold");
    int *edge_b = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_percolation_threshold");
    int undirected = 0;

    {
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "perc_threshold: failed to load edges");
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
        /* Undirected: an edge stored high-to-low is the same edge */
        if (fi > ti) { int t_ = fi; fi = ti; ti = t_; }
        if (fi >= 0 && fi != ti && !adj[fi * n + ti]) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
            degrees[fi]++;
            degrees[ti]++;
            edge_a[undirected] = fi;
            edge_b[undirected] = ti;
            undirected++;
        }
    }

    SPI_finish();

    float8 mean_deg = 0;
    float8 mean_deg_sq = 0;
    for (i = 0; i < n; i++) {
        mean_deg += degrees[i];
        mean_deg_sq += (float8)degrees[i] * degrees[i];
    }
    mean_deg /= n;
    mean_deg_sq /= n;

    /* Theoretical threshold for Molloy-Reed criterion: <k> / (<k²> - <k>) */
    float8 theoretical = (mean_deg_sq - mean_deg > 1e-10) ?
                          mean_deg / (mean_deg_sq - mean_deg) : 1.0;
    if (theoretical > 1.0) theoretical = 1.0;

    /* Binary search for the bond probability at which the average giant
     * component first holds more than half the nodes. */
    float8 lo = 0.0, hi = 1.0;
    float8 bond_threshold = 0.5;
    unsigned int rng_seed = 42;
    int num_sims = 20;
    bool *active_nodes = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
    bool *adj_perc = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(bool), false, "pdb_percolation_threshold");

    memset(active_nodes, 1, n * sizeof(bool));

    for (i = 0; i < 15; i++) {  /* 15 iterations of binary search */
        float8 mid = (lo + hi) / 2.0;
        float8 avg_giant = 0;
        int sim;

        for (sim = 0; sim < num_sims; sim++) {
            CHECK_FOR_INTERRUPTS();
            memset(adj_perc, 0, pdb_dense_bytes(n, sizeof(bool), "pdb_percolation_threshold"));
            for (j = 0; j < undirected; j++) {
                if (perc_rand_float(&rng_seed) < mid) {
                    adj_perc[edge_a[j] * n + edge_b[j]] = true;
                    adj_perc[edge_b[j] * n + edge_a[j]] = true;
                }
            }
            avg_giant += largest_component(adj_perc, active_nodes, n);
        }
        avg_giant /= num_sims;

        if (avg_giant > n * 0.5)
            hi = mid;
        else
            lo = mid;

        bond_threshold = mid;
    }

    /* Site percolation usually needs a higher occupation probability than
     * bond percolation; 1.2 times the bond threshold is a rough estimate,
     * not a measurement. */
    float8 site_threshold = bond_threshold * 1.2;
    if (site_threshold > 1.0) site_threshold = 1.0;

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Float8GetDatum(bond_threshold);
    values[1] = Float8GetDatum(site_threshold);
    values[2] = Float8GetDatum(mean_deg);
    values[3] = Float8GetDatum(theoretical);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
