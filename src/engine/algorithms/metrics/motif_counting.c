/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Motif Counting
 * ====================
 * Count occurrences of small subgraph patterns (motifs) in the graph.
 *
 * Motifs are fundamental building blocks of complex networks.
 * Different networks exhibit different motif profiles.
 *
 * Supported motifs (for undirected graphs):
 * - Edges: count of edges
 * - Triangles: 3-cliques (already available but included for profile)
 * - Paths of length 2: a-b-c where a and c not connected
 * - Stars (k=3): node with 3+ connections
 * - Squares (4-cycles): a-b-c-d-a
 *
 * Use Cases:
 * - Network classification (social vs biological vs technological)
 * - Anomaly detection through motif profile comparison
 * - Understanding local network organization
 *
 * References:
 * - Milo et al. (2002): "Network Motifs: Simple Building Blocks of Complex Networks"
 * - Shen-Orr et al. (2002): "Network motifs in the transcriptional regulation network of E. coli"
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

PG_FUNCTION_INFO_V1(pdb_motif_counts);
PG_FUNCTION_INFO_V1(pdb_count_squares);

typedef struct {
    char   *motif_name;
    int64   count;
} MotifEntry;

typedef struct {
    MotifEntry *entries;
    int         count;
    int         call_idx;
} MotifState;

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} MotifIdEntry;

/*
 * pdb_count_squares
 *
 * Count the number of 4-cycles (squares) in the undirected graph.
 * A square is a-b-c-d where edges ab, bc, cd, da exist.
 */
Datum
pdb_count_squares(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    bool *adj = NULL;
    bool used_csr = false;

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("count_squares", reads, lengthof(reads));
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
            int64 *node_ids_local;

            n = all_n;
            if (n < 4) {
                pfree(all_nodes);
                PG_RETURN_INT64(0);
            }

            node_ids_local = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids_local, all_nodes, n * sizeof(int64));
            pfree(all_nodes);
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_count_squares");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(MotifIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("squares_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                MotifIdEntry *ent = (MotifIdEntry *) hash_search(id_to_index, &node_ids_local[i],
                                                   HASH_ENTER, &found);
                if (!found) ent->idx = i;
            }

            for (i = 0; i < n; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_neighbors(gv, node_ids_local[i], &nc);
                int kk;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (kk = 0; kk < nc; kk++)
                {
                    MotifIdEntry *ent = (MotifIdEntry *) hash_search(id_to_index, &nb[kk],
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
        elog(ERROR, "motif: failed to load nodes");

    n = SPI_processed;
    if (n < 4) {
        SPI_finish();
        PG_RETURN_INT64(0);
    }

    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Build adjacency matrix */
    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_count_squares");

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
        elog(ERROR, "motif: failed to load edges");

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

    /* Count 4-cycles: for each pair (i,j), count common neighbors,
     * then C(common,2) gives number of squares through edge (i,j) */
    int64 squares = 0;
    for (i = 0; i < n; i++) {
        for (j = i + 1; j < n; j++) {
            int common = 0;
            int k;
            CHECK_FOR_INTERRUPTS();
            for (k = 0; k < n; k++) {
                if (k != i && k != j && adj[i * n + k] && adj[j * n + k])
                    common++;
            }
            /* Each pair of common neighbors forms a square with (i,j) */
            squares += (int64)common * (common - 1) / 2;
        }
        if (i % 50 == 0) CHECK_FOR_INTERRUPTS();
    }

    /* Each C4 (a-b-c-d-a) is counted exactly twice:
     * once by the pair of opposite vertices (a,c) which share common neighbors {b,d},
     * and once by pair (b,d) which share common neighbors {a,c}.
     * This holds regardless of whether chord edges exist. Divide by 2. */

    PG_RETURN_INT64(squares / 2);
}

/*
 * pdb_motif_counts
 *
 * Count all standard motifs in the graph and return as (motif, count) pairs.
 */
Datum
pdb_motif_counts(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;
    MotifState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int32 *degree = NULL;
        int undirected_edges = 0;
        int i;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("motif_counts", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_motif_counts");
                degree = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(MotifIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("motif_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    MotifIdEntry *ent = (MotifIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        MotifIdEntry *ent = (MotifIdEntry *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            if (!adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                degree[i]++;
                                degree[idx]++;
                                undirected_edges++;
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
            elog(ERROR, "motif: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency matrix */
        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_motif_counts");
        degree = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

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
            elog(ERROR, "motif: failed to load edges");

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            int j;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                degree[fi]++;
                degree[ti]++;
                undirected_edges++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Count triangles */
        int64 triangles = 0;
        for (i = 0; i < n; i++) {
            int j, k;
            for (j = i + 1; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        triangles++;
                }
            }
            if (i % 50 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* Count open paths of length 2 (wedges that don't close into triangles) */
        /* Total wedges = sum_i C(d_i, 2), open = wedges - 3*triangles */
        int64 total_wedges = 0;
        for (i = 0; i < n; i++) {
            total_wedges += (int64)degree[i] * (degree[i] - 1) / 2;
        }
        int64 open_paths = total_wedges - 3 * triangles;

        /* Count 3-stars (nodes with degree >= 3): C(d, 3) for each */
        int64 three_stars = 0;
        for (i = 0; i < n; i++) {
            if (degree[i] >= 3)
                three_stars += (int64)degree[i] * (degree[i] - 1) * (degree[i] - 2) / 6;
        }

        /* Count 4-cycles (squares) */
        int64 squares = 0;
        for (i = 0; i < n; i++) {
            int j;
            for (j = i + 1; j < n; j++) {
                int common = 0;
                int k;
                CHECK_FOR_INTERRUPTS();
                for (k = 0; k < n; k++) {
                    if (k != i && k != j && adj[i * n + k] && adj[j * n + k])
                        common++;
                }
                squares += (int64)common * (common - 1) / 2;
            }
            if (i % 50 == 0) CHECK_FOR_INTERRUPTS();
        }
        squares /= 2;

        /* Build result */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(MotifState));
        state->count = 6;
        state->call_idx = 0;
        state->entries = palloc(6 * sizeof(MotifEntry));

        state->entries[0].motif_name = pstrdup("nodes");
        state->entries[0].count = n;
        state->entries[1].motif_name = pstrdup("edges");
        state->entries[1].count = undirected_edges;
        state->entries[2].motif_name = pstrdup("triangles");
        state->entries[2].count = triangles;
        state->entries[3].motif_name = pstrdup("open_triads");
        state->entries[3].count = open_paths;
        state->entries[4].motif_name = pstrdup("three_stars");
        state->entries[4].count = three_stars;
        state->entries[5].motif_name = pstrdup("four_cycles");
        state->entries[5].count = squares;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (MotifState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = CStringGetTextDatum(state->entries[idx].motif_name);
        values[1] = Int64GetDatum(state->entries[idx].count);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
