/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Structural Holes (Burt's Constraint)
 * =====================================
 * Measure each node's position as a broker/bridge in the network.
 *
 * Burt's constraint C_i for node i measures how constrained i is by its
 * neighbors' interconnections:
 *   C_i = sum_j (p_ij + sum_q p_iq * p_qj)^2
 * where p_ij = weight of i-j tie / sum of i's tie weights.
 *
 * Low constraint = node bridges structural holes (broker position)
 * High constraint = node is embedded in a tight clique
 *
 * Also computes:
 * - Effective size: n_i - 2t_i/n_i (redundancy-adjusted neighborhood)
 * - Efficiency: effective_size / degree
 *
 * Use Cases:
 * - Identifying brokers and gatekeepers
 * - Measuring information advantage in organizations
 * - Detecting bridging positions in social networks
 *
 * References:
 * - Burt (1992): "Structural Holes: The Social Structure of Competition"
 * - Burt (2004): "Structural Holes and Good Ideas"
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

PG_FUNCTION_INFO_V1(pdb_structural_holes);
PG_FUNCTION_INFO_V1(pdb_burt_constraint);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} BurtIdEntry;

typedef struct {
    int64  *node_ids;
    float8 *constraint;
    float8 *effective_size;
    float8 *efficiency;
    int     count;
    int     call_idx;
} HolesState;

/*
 * pdb_burt_constraint
 *
 * Compute Burt's constraint for a single node.
 *
 * Parameters:
 *   node_id: the node to compute constraint for
 *
 * Returns:
 *   DOUBLE PRECISION - constraint value (0 to ~1, lower = more brokerage)
 */
Datum
pdb_burt_constraint(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    int64 target_id = PG_GETARG_INT64(0);
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j, q;
    int n = 0;
    int64 *node_ids = NULL;
    int target_idx = -1;
    bool *adj = NULL;
    bool used_csr = false;

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("burt_constraint", reads, lengthof(reads));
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
            node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, n * sizeof(int64));
            pfree(all_nodes);
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_burt_constraint");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(BurtIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("burt_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                BurtIdEntry *ent = (BurtIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                               HASH_ENTER, &found);
                if (!found) ent->idx = i;
                if (node_ids[i] == target_id)
                    target_idx = i;
            }

            if (target_idx < 0) {
                hash_destroy(id_to_index);
                elog(ERROR, "node " INT64_FORMAT " not found", target_id);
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
                    BurtIdEntry *ent = (BurtIdEntry *) hash_search(id_to_index, &nb[kk],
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

    if (used_csr && n == 0)
        PG_RETURN_NULL();

    if (!used_csr) {
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Load nodes */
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
        elog(ERROR, "structural_holes: failed to load nodes");

    n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == target_id)
            target_idx = i;
    }

    if (target_idx < 0) {
        SPI_finish();
        elog(ERROR, "node " INT64_FORMAT " not found", target_id);
    }

    /* Build adjacency matrix (unweighted: 0/1) */
    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_burt_constraint");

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
        elog(ERROR, "structural_holes: failed to load edges");

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        int64 from_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                       SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 2, &isnull));
        int fi = -1, ti = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (node_ids[j] == from_node) fi = j;
            if (node_ids[j] == to_node) ti = j;
            if (fi >= 0 && ti >= 0) break;
        }
        if (fi >= 0 && ti >= 0) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    /* Find neighbors of target */
    int32 *neighbors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    int neighbor_count = 0;
    for (j = 0; j < n; j++) {
        if (j != target_idx && adj[target_idx * n + j])
            neighbors[neighbor_count++] = j;
    }

    if (neighbor_count == 0) {
        pfree(neighbors);
        PG_RETURN_FLOAT8(0.0);
    }

    /* Compute proportional tie strengths p_ij (unweighted: 1/degree) */
    float8 total_weight = (float8)neighbor_count;

    /* Compute constraint */
    float8 constraint = 0.0;
    for (j = 0; j < neighbor_count; j++) {
        int32 nj = neighbors[j];
        float8 p_ij = 1.0 / total_weight;

        /* Indirect constraint: sum over mutual contacts */
        float8 indirect = 0.0;
        for (q = 0; q < neighbor_count; q++) {
            CHECK_FOR_INTERRUPTS();
            if (q == j) continue;
            int32 nq = neighbors[q];
            /* p_iq * p_qj: does q connect to j? */
            if (adj[nq * n + nj]) {
                /* p_iq = 1/degree(i), p_qj = proportion of q's ties going to j */
                /* For unweighted: p_iq = 1/degree_i */
                float8 p_iq = 1.0 / total_weight;

                /* p_qj: proportion of q's ties to j */
                int32 q_degree = 0;
                int kk;
                for (kk = 0; kk < n; kk++) {
                    if (kk != nq && adj[nq * n + kk]) q_degree++;
                }
                float8 p_qj = (q_degree > 0) ? 1.0 / q_degree : 0.0;

                indirect += p_iq * p_qj;
            }
        }

        float8 term = p_ij + indirect;
        constraint += term * term;
    }

    pfree(neighbors);

    PG_RETURN_FLOAT8(constraint);
}

/*
 * pdb_structural_holes
 *
 * Compute structural holes metrics for all nodes:
 * - constraint: Burt's constraint (lower = more brokerage)
 * - effective_size: degree - 2t/degree where t = number of ties among neighbors
 * - efficiency: effective_size / degree
 *
 * Returns (node_id, constraint, effective_size, efficiency)
 */
Datum
pdb_structural_holes(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    HolesState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        /* Load nodes */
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
            elog(ERROR, "structural_holes: failed to load nodes");

        int n = SPI_processed;

        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(HolesState));
            state->count = 0;
            state->call_idx = 0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        /* Read after SPI_finish: in the caller's context, as adj is. */
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int i;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency matrix */
        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_structural_holes");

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
            elog(ERROR, "structural_holes: failed to load edges");

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 from_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                           SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                         SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            int j;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == from_node) fi = j;
                if (node_ids[j] == to_node) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Allocate results in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(HolesState));
        state->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        state->constraint = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        state->effective_size = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        state->efficiency = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        state->count = n;
        state->call_idx = 0;

        MemoryContextSwitchTo(oldcontext);

        /* Compute metrics for each node */
        for (i = 0; i < n; i++) {
            /* Find neighbors */
            int32 *neighbors = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
            int neighbor_count = 0;
            int j;

            for (j = 0; j < n; j++) {
                if (j != i && adj[i * n + j])
                    neighbors[neighbor_count++] = j;
            }

            state->node_ids[i] = node_ids[i];

            if (neighbor_count == 0) {
                state->constraint[i] = 0.0;
                state->effective_size[i] = 0.0;
                state->efficiency[i] = 0.0;
            } else {
                float8 total_weight = (float8)neighbor_count;

                /* Constraint */
                float8 constraint = 0.0;
                int jj, q;
                for (jj = 0; jj < neighbor_count; jj++) {
                    int32 nj = neighbors[jj];
                    float8 p_ij = 1.0 / total_weight;
                    float8 indirect = 0.0;

                    for (q = 0; q < neighbor_count; q++) {
                        CHECK_FOR_INTERRUPTS();
                        if (q == jj) continue;
                        int32 nq = neighbors[q];
                        if (adj[nq * n + nj]) {
                            float8 p_iq = 1.0 / total_weight;
                            int32 q_degree = 0;
                            int kk;
                            for (kk = 0; kk < n; kk++) {
                                if (kk != nq && adj[nq * n + kk]) q_degree++;
                            }
                            float8 p_qj = (q_degree > 0) ? 1.0 / q_degree : 0.0;
                            indirect += p_iq * p_qj;
                        }
                    }

                    float8 term = p_ij + indirect;
                    constraint += term * term;
                }
                state->constraint[i] = constraint;

                /* Effective size: degree - 2t/degree */
                /* t = number of ties among i's neighbors (counted once per edge) */
                int32 t = 0;
                for (jj = 0; jj < neighbor_count; jj++) {
                    int qq;
                    CHECK_FOR_INTERRUPTS();
                    for (qq = jj + 1; qq < neighbor_count; qq++) {
                        if (adj[neighbors[jj] * n + neighbors[qq]])
                            t++;
                    }
                }
                float8 eff_size = neighbor_count - (2.0 * t) / neighbor_count;
                state->effective_size[i] = eff_size;
                state->efficiency[i] = eff_size / neighbor_count;
            }

            pfree(neighbors);
            if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* The row descriptor is read on every later call, so it is built in
         * the multi-call context and not in this call's. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;
        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (HolesState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Float8GetDatum(state->constraint[idx]);
        values[2] = Float8GetDatum(state->effective_size[idx]);
        values[3] = Float8GetDatum(state->efficiency[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
