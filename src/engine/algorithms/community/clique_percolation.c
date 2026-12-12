/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Clique Percolation Method (CPM)
 * ================================
 * Detect overlapping communities using k-clique percolation.
 *
 * A k-clique community is the maximal union of k-cliques that can
 * be reached from each other through a series of adjacent k-cliques
 * (sharing k-1 nodes).
 *
 * Provides:
 * - k-clique communities: overlapping community detection
 * - k-clique membership: per-node community assignment
 *
 * Use Cases:
 * - Protein complex detection in PPI networks
 * - Overlapping social community detection
 * - Dense subgraph discovery
 *
 * References:
 * - Palla et al. (2005): "Uncovering the overlapping community structure"
 * - Derényi et al. (2005): "Clique percolation in random networks"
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

PG_FUNCTION_INFO_V1(pdb_clique_percolation);
PG_FUNCTION_INFO_V1(pdb_clique_membership);

/*
 * Helper: find all cliques of size k using Bron-Kerbosch
 * Stores results in cliques array. Each clique is k consecutive ints.
 */
static int
find_k_cliques(bool *adj, int n, int k, int **out_cliques)
{
    int *cliques = *out_cliques;
    int count = 0;
    int cap = 1024;     /* cliques the array holds; it grows, no cap */

    /* Stack-based Bron-Kerbosch */
    int *R = palloc_extended(k * sizeof(int), MCXT_ALLOC_HUGE);
    int *P = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    /* Stack frames */
    int max_depth = k + 1;
    int *R_sizes = palloc_extended(max_depth * sizeof(int), MCXT_ALLOC_HUGE);
    int **P_stacks = palloc_extended(max_depth * sizeof(int *), MCXT_ALLOC_HUGE);
    int *P_sizes = palloc_extended(max_depth * sizeof(int), MCXT_ALLOC_HUGE);
    int **X_stacks = palloc_extended(max_depth * sizeof(int *), MCXT_ALLOC_HUGE);
    int *X_sizes = palloc_extended(max_depth * sizeof(int), MCXT_ALLOC_HUGE);
    int *pivots = palloc_extended(max_depth * sizeof(int), MCXT_ALLOC_HUGE);

    for (int d = 0; d < max_depth; d++) {
        P_stacks[d] = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        X_stacks[d] = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    }

    /* Initialize: R={}, P=all vertices, X={} */
    int p_size = 0;
    for (int i = 0; i < n; i++)
        P[p_size++] = i;

    R_sizes[0] = 0;
    memcpy(P_stacks[0], P, p_size * sizeof(int));
    P_sizes[0] = p_size;
    X_sizes[0] = 0;
    pivots[0] = 0;

    int depth = 0;

    while (depth >= 0) {
        CHECK_FOR_INTERRUPTS();

        int r_size = R_sizes[depth];

        /* If R has k elements, record clique */
        if (r_size == k) {
            if (count == cap) {
                cap *= 2;
                cliques = repalloc(cliques, (Size) cap * k * sizeof(int));
            }
            memcpy(&cliques[count * k], R, k * sizeof(int));
            count++;
            depth--;
            continue;
        }

        /* If no more candidates at this level */
        if (pivots[depth] >= P_sizes[depth]) {
            depth--;
            continue;
        }

        /* Prune: if R + remaining P < k, skip */
        if (r_size + (P_sizes[depth] - pivots[depth]) < k) {
            depth--;
            continue;
        }

        int pi = pivots[depth];
        pivots[depth]++;
        int v = P_stacks[depth][pi];

        /* R' = R + {v} */
        R[r_size] = v;

        if (r_size + 1 == k) {
            /* Found a k-clique */
            if (count == cap) {
                cap *= 2;
                cliques = repalloc(cliques, (Size) cap * k * sizeof(int));
            }
            memcpy(&cliques[count * k], R, (r_size + 1) * sizeof(int));
            count++;
            continue;
        }

        /* P' = P ∩ N(v) */
        int new_p = 0, new_x = 0;
        if (depth + 1 < max_depth) {
            for (int i = pi + 1; i < P_sizes[depth]; i++) {
                int u = P_stacks[depth][i];
                if (adj[v * n + u])
                    P_stacks[depth + 1][new_p++] = u;
            }
            for (int i = 0; i < X_sizes[depth]; i++) {
                int u = X_stacks[depth][i];
                if (adj[v * n + u])
                    X_stacks[depth + 1][new_x++] = u;
            }

            /* Move v to X for remaining iterations at this depth */
            X_stacks[depth][X_sizes[depth]++] = v;

            depth++;
            R_sizes[depth] = r_size + 1;
            P_sizes[depth] = new_p;
            X_sizes[depth] = new_x;
            pivots[depth] = 0;
        }
    }

    *out_cliques = cliques;
    return count;
}

/*
 * pdb_clique_percolation
 *
 * Detect communities using k-clique percolation method.
 * Two k-cliques are adjacent if they share k-1 nodes.
 * A community is the union of connected k-cliques.
 *
 * Returns (node_id, community_id, num_cliques_in).
 */
Datum
pdb_clique_percolation(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  community_id;
        int32  num_cliques;
    } CPEntry;

    typedef struct {
        CPEntry *entries;
        int count;
        int call_idx;
    } CPState;

    CPState *cpstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int k_val = PG_GETARG_INT32(0);

        if (k_val < 3) k_val = 3;
        if (k_val > 6) k_val = 6;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() offers a
         * view; otherwise the SQL path below reads it through SPI. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("clique_percolation", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_clique_percolation");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("cpm_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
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
                        int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent[1];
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

        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "cpm: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_clique_percolation");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "cpm: failed to load edges");
        pfree(q.data);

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
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Find all k-cliques */
        int *cliques = palloc_extended(1024 * k_val * sizeof(int), MCXT_ALLOC_HUGE);
        int num_cliques = find_k_cliques(adj, n, k_val, &cliques);

        /* Build clique adjacency: two cliques are adjacent if they share k-1 nodes */
        int *clique_community = palloc_extended(num_cliques * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < num_cliques; i++)
            clique_community[i] = i;

        /* Union-Find for clique communities */
        for (i = 0; i < num_cliques; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < num_cliques; j++) {
                /* Count shared nodes */
                int shared = 0;
                for (int a = 0; a < k_val; a++) {
                    CHECK_FOR_INTERRUPTS();
                    for (int b = 0; b < k_val; b++) {
                        if (cliques[i * k_val + a] == cliques[j * k_val + b]) {
                            shared++;
                            break;
                        }
                    }
                }
                if (shared >= k_val - 1) {
                    /* Union */
                    int ci = i, cj = j;
                    while (clique_community[ci] != ci) ci = clique_community[ci];
                    while (clique_community[cj] != cj) cj = clique_community[cj];
                    if (ci != cj) clique_community[cj] = ci;
                }
            }
        }

        /* Flatten union-find */
        for (i = 0; i < num_cliques; i++) {
            int r = i;
            CHECK_FOR_INTERRUPTS();
            while (clique_community[r] != r) r = clique_community[r];
            clique_community[i] = r;
        }

        /* Map nodes to communities */
        int *node_comm = palloc_extended(n * sizeof(int) * 10, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO); /* up to 10 communities per node */
        int *node_ncomm = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        /* Renumber communities */
        int *comm_map = palloc_extended(num_cliques * sizeof(int), MCXT_ALLOC_HUGE);
        memset(comm_map, -1, num_cliques * sizeof(int));
        int next_comm = 1;

        for (i = 0; i < num_cliques; i++) {
            int root = clique_community[i];
            if (comm_map[root] < 0)
                comm_map[root] = next_comm++;

            int cid = comm_map[root];
            for (int a = 0; a < k_val; a++) {
                int v = cliques[i * k_val + a];
                /* Check if already in this community */
                bool found = false;
                CHECK_FOR_INTERRUPTS();
                for (int c = 0; c < node_ncomm[v]; c++) {
                    if (node_comm[v * 10 + c] == cid) { found = true; break; }
                }
                if (!found && node_ncomm[v] < 10) {
                    node_comm[v * 10 + node_ncomm[v]] = cid;
                    node_ncomm[v]++;
                }
            }
        }

        /* Build result: one row per (node, community) pair */
        int total = 0;
        for (i = 0; i < n; i++)
            total += node_ncomm[i];

        /* Count cliques per node */
        int *node_clique_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < num_cliques; i++) {
            CHECK_FOR_INTERRUPTS();
            for (int a = 0; a < k_val; a++)
                node_clique_count[cliques[i * k_val + a]]++;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        cpstate = palloc(sizeof(CPState));
        cpstate->entries = palloc_extended(Max(total, 1) * sizeof(CPEntry), MCXT_ALLOC_HUGE);
        cpstate->count = total;
        cpstate->call_idx = 0;

        int idx = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < node_ncomm[i]; j++) {
                cpstate->entries[idx].node_id = node_ids[i];
                cpstate->entries[idx].community_id = node_comm[i * 10 + j];
                cpstate->entries[idx].num_cliques = node_clique_count[i];
                idx++;
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = cpstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    cpstate = (CPState *) funcctx->user_fctx;

    if (cpstate->call_idx < cpstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = cpstate->call_idx++;

        values[0] = Int64GetDatum(cpstate->entries[idx].node_id);
        values[1] = Int32GetDatum(cpstate->entries[idx].community_id);
        values[2] = Int32GetDatum(cpstate->entries[idx].num_cliques);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_clique_membership
 *
 * Per-node summary of clique percolation results.
 * Returns (node_id, num_communities, num_cliques, overlap_score).
 */
Datum
pdb_clique_membership(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  num_communities;
        int32  num_cliques;
        float8 overlap_score;
    } CMEntry;

    typedef struct {
        CMEntry *entries;
        int count;
        int call_idx;
    } CMState;

    CMState *cmstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int k_val = PG_GETARG_INT32(0);

        if (k_val < 3) k_val = 3;
        if (k_val > 6) k_val = 6;

        funcctx = SRF_FIRSTCALL_INIT();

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
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "clique_mem: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_clique_membership");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "clique_mem: failed to load edges");
        pfree(q.data);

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
            }
        }

        SPI_finish();

        /* Find cliques and communities (same as above) */
        int *cliques = palloc_extended(1024 * k_val * sizeof(int), MCXT_ALLOC_HUGE);
        int num_cliques = find_k_cliques(adj, n, k_val, &cliques);

        int *clique_community = palloc_extended(num_cliques * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < num_cliques; i++)
            clique_community[i] = i;

        for (i = 0; i < num_cliques; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < num_cliques; j++) {
                int shared = 0;
                for (int a = 0; a < k_val; a++) {
                    CHECK_FOR_INTERRUPTS();
                    for (int b = 0; b < k_val; b++) {
                        if (cliques[i * k_val + a] == cliques[j * k_val + b]) {
                            shared++;
                            break;
                        }
                    }
                }
                if (shared >= k_val - 1) {
                    int ci = i, cj = j;
                    while (clique_community[ci] != ci) ci = clique_community[ci];
                    while (clique_community[cj] != cj) cj = clique_community[cj];
                    if (ci != cj) clique_community[cj] = ci;
                }
            }
        }

        for (i = 0; i < num_cliques; i++) {
            int r = i;
            CHECK_FOR_INTERRUPTS();
            while (clique_community[r] != r) r = clique_community[r];
            clique_community[i] = r;
        }

        /* Count communities and cliques per node */
        int *node_ncomm = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *node_comm = palloc_extended(n * 10 * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *node_clique_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        int *comm_map = palloc_extended(num_cliques * sizeof(int), MCXT_ALLOC_HUGE);
        memset(comm_map, -1, num_cliques * sizeof(int));
        int next_comm = 1;

        for (i = 0; i < num_cliques; i++) {
            int root = clique_community[i];
            if (comm_map[root] < 0)
                comm_map[root] = next_comm++;

            int cid = comm_map[root];
            for (int a = 0; a < k_val; a++) {
                int v = cliques[i * k_val + a];
                CHECK_FOR_INTERRUPTS();
                node_clique_count[v]++;
                bool found = false;
                for (int c = 0; c < node_ncomm[v]; c++) {
                    if (node_comm[v * 10 + c] == cid) { found = true; break; }
                }
                if (!found && node_ncomm[v] < 10) {
                    node_comm[v * 10 + node_ncomm[v]] = cid;
                    node_ncomm[v]++;
                }
            }
        }

        int total_comms = next_comm - 1;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        cmstate = palloc(sizeof(CMState));
        cmstate->entries = palloc_extended(n * sizeof(CMEntry), MCXT_ALLOC_HUGE);
        cmstate->count = n;
        cmstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            cmstate->entries[i].node_id = node_ids[i];
            cmstate->entries[i].num_communities = node_ncomm[i];
            cmstate->entries[i].num_cliques = node_clique_count[i];
            cmstate->entries[i].overlap_score = (total_comms > 0) ?
                (float8)node_ncomm[i] / total_comms : 0.0;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = cmstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    cmstate = (CMState *) funcctx->user_fctx;

    if (cmstate->call_idx < cmstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = cmstate->call_idx++;

        values[0] = Int64GetDatum(cmstate->entries[idx].node_id);
        values[1] = Int32GetDatum(cmstate->entries[idx].num_communities);
        values[2] = Int32GetDatum(cmstate->entries[idx].num_cliques);
        values[3] = Float8GetDatum(cmstate->entries[idx].overlap_score);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
