/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Robustness Extended
 * ===========================
 * Advanced network robustness and vulnerability analysis.
 *
 * Provides:
 * - Targeted attack simulation: remove highest-degree nodes sequentially
 * - Network fragmentation analysis: how quickly does the network break apart?
 *
 * Extends the basic network_resilience module with more detailed analysis.
 *
 * Use Cases:
 * - Critical infrastructure vulnerability assessment
 * - Network design for fault tolerance
 * - Comparing random vs targeted attack resilience
 *
 * References:
 * - Albert, Jeong & Barabási (2000): "Error and attack tolerance"
 * - Schneider et al. (2011): "Mitigation of malicious attacks on networks"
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

PG_FUNCTION_INFO_V1(pdb_targeted_attack);
PG_FUNCTION_INFO_V1(pdb_fragmentation_curve);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} RobIdEntry;

static int
robustness_largest_cc(bool *adj, bool *active, int n)
{
    int largest = 0;
    bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int i, j;

    for (i = 0; i < n; i++) {
        int comp_size, qh, qt;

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

static int
count_components(bool *adj, bool *active, int n)
{
    int count = 0;
    bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int i, j;

    for (i = 0; i < n; i++) {
        int qh, qt;

        if (!active[i] || visited[i]) continue;
        count++;
        qh = 0;
        qt = 0;
        visited[i] = true;
        queue[qt++] = i;

        while (qh < qt) {
            int u = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (active[j] && !visited[j] && adj[u * n + j]) {
                    visited[j] = true;
                    queue[qt++] = j;
                }
            }
        }
    }

    pfree(visited);
    pfree(queue);
    return count;
}

/*
 * pdb_targeted_attack
 *
 * Simulate targeted attack: sequentially remove the highest-degree node.
 * After each removal, report the largest connected component size.
 *
 * Parameters:
 *   max_removals: max nodes to remove (default: all nodes)
 *
 * Returns (step, removed_node, largest_component, num_components).
 */
Datum
pdb_targeted_attack(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int32  step;
        int64  removed_node;
        int32  largest_cc;
        int32  num_components;
    } AttackEntry;

    typedef struct {
        AttackEntry *entries;
        int count;
        int call_idx;
    } AttackState;

    AttackState *astate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        int max_removals = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 0;
        int n = 0;
        int64 *node_ids = NULL;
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
            gv = algo_view_under_row_security("targeted_attack", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_targeted_attack");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(RobIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("attack_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    RobIdEntry *ent = (RobIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        RobIdEntry *ent = (RobIdEntry *) hash_search(id_to_index, &nb[kk],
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
                elog(ERROR, "targeted_attack: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_targeted_attack");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "targeted_attack: failed to load edges");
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
        } /* end !used_csr */

        if (max_removals <= 0 || max_removals > n) max_removals = n;

        bool *active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        memset(active, 1, n * sizeof(bool));

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        astate = palloc(sizeof(AttackState));
        astate->entries = palloc_extended(max_removals * sizeof(AttackEntry), MCXT_ALLOC_HUGE);
        astate->count = max_removals;
        astate->call_idx = 0;

        for (i = 0; i < max_removals; i++) {
            /* Find active node with highest degree */
            int max_deg = -1, max_v = -1;
            for (j = 0; j < n; j++) {
                int deg, k;
                CHECK_FOR_INTERRUPTS();

                if (!active[j]) continue;
                deg = 0;
                for (k = 0; k < n; k++) {
                    if (active[k] && adj[j * n + k]) deg++;
                }
                if (deg > max_deg) {
                    max_deg = deg;
                    max_v = j;
                }
            }

            if (max_v < 0) {
                astate->count = i;
                break;
            }

            active[max_v] = false;

            astate->entries[i].step = i + 1;
            astate->entries[i].removed_node = node_ids[max_v];
            astate->entries[i].largest_cc = robustness_largest_cc(adj, active, n);
            astate->entries[i].num_components = count_components(adj, active, n);

            CHECK_FOR_INTERRUPTS();
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = astate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    astate = (AttackState *) funcctx->user_fctx;

    if (astate->call_idx < astate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = astate->call_idx++;

        values[0] = Int32GetDatum(astate->entries[idx].step);
        values[1] = Int64GetDatum(astate->entries[idx].removed_node);
        values[2] = Int32GetDatum(astate->entries[idx].largest_cc);
        values[3] = Int32GetDatum(astate->entries[idx].num_components);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_fragmentation_curve
 *
 * Compute the R-index (robustness measure) by repeatedly removing the
 * node with the highest degree among the nodes left, and tracking the
 * normalized giant component size.
 *
 * R = (1/N) * sum(s(q)) for q = 1/N, 2/N, ..., 1
 * where s(q) is the fraction of nodes in the largest component
 * after removing fraction q of nodes.
 *
 * Returns (fraction_removed, giant_component_fraction, r_index_cumulative).
 */
Datum
pdb_fragmentation_curve(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        float8 fraction_removed;
        float8 giant_fraction;
        float8 r_cumulative;
    } FragEntry;

    typedef struct {
        FragEntry *entries;
        int count;
        int call_idx;
    } FragState;

    FragState *fstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph through GraphView when the graph store can
         * serve it; otherwise the SQL below reads pdb_nodes and
         * pdb_edges. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("fragmentation_curve", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_fragmentation_curve");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(RobIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("frag_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    RobIdEntry *ent = (RobIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        RobIdEntry *ent = (RobIdEntry *) hash_search(id_to_index, &nb[kk],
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
                elog(ERROR, "frag_curve: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        (void)node_ids;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_fragmentation_curve");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "frag_curve: failed to load edges");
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
        } /* end !used_csr */

        bool *active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        memset(active, 1, n * sizeof(bool));

        /* Report at most 20 rows, one every n / 20 removals; the R-index
         * still sums over every removal. */
        int steps = (n < 20) ? n : 20;
        int step_size = (n > 20) ? n / 20 : 1;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fstate = palloc(sizeof(FragState));
        fstate->entries = palloc_extended(steps * sizeof(FragEntry), MCXT_ALLOC_HUGE);
        fstate->count = 0;
        fstate->call_idx = 0;

        float8 r_sum = 0;
        int removed = 0;

        for (i = 0; i < n; i++) {
            int max_deg, max_v, k;

            /* Remove highest degree node */
            max_deg = -1;
            max_v = -1;
            for (j = 0; j < n; j++) {
                int deg;
                CHECK_FOR_INTERRUPTS();

                if (!active[j]) continue;
                deg = 0;
                for (k = 0; k < n; k++) {
                    if (active[k] && adj[j * n + k]) deg++;
                }
                if (deg > max_deg) {
                    max_deg = deg;
                    max_v = j;
                }
            }
            if (max_v < 0) break;

            active[max_v] = false;
            removed++;

            float8 gc = robustness_largest_cc(adj, active, n);
            float8 frac = gc / n;
            r_sum += frac;

            /* Record at step boundaries */
            if (removed % step_size == 0 || removed == n) {
                int idx = fstate->count;
                if (idx < steps) {
                    fstate->entries[idx].fraction_removed = (float8)removed / n;
                    fstate->entries[idx].giant_fraction = frac;
                    fstate->entries[idx].r_cumulative = r_sum / n;
                    fstate->count++;
                }
            }

            CHECK_FOR_INTERRUPTS();
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fstate = (FragState *) funcctx->user_fctx;

    if (fstate->call_idx < fstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = fstate->call_idx++;

        values[0] = Float8GetDatum(fstate->entries[idx].fraction_removed);
        values[1] = Float8GetDatum(fstate->entries[idx].giant_fraction);
        values[2] = Float8GetDatum(fstate->entries[idx].r_cumulative);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
