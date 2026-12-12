/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graphlet Counting
 * =================
 * Count small subgraph patterns (graphlets) and assess their significance.
 *
 * Provides:
 * - Graphlet degree vector: count each graphlet orbit for every node
 * - Graphlet frequency: count occurrences of each graphlet type in the graph
 *
 * Graphlets are small connected subgraphs (2-4 nodes). They serve as
 * building blocks for understanding network structure at the local level.
 *
 * Use Cases:
 * - Network comparison via graphlet degree distributions
 * - Biological network analysis (protein interaction networks)
 * - Social network role classification
 *
 * References:
 * - Pržulj (2007): "Biological network comparison using graphlet degree distribution"
 * - Hočevar & Demšar (2014): "A combinatorial approach to graphlet counting"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_graphlet_degree_vector);
PG_FUNCTION_INFO_V1(pdb_graphlet_frequency);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} GraphletIdEntry;

/*
 * pdb_graphlet_degree_vector
 *
 * For each node, count the number of times it participates in each
 * type of graphlet orbit (up to 4-node graphlets).
 *
 * Orbits counted:
 *   orbit_0: edge endpoint (2-node path)
 *   orbit_1: path center (3-node path, center node)
 *   orbit_2: path endpoint (3-node path, end node)
 *   orbit_3: triangle participant
 *   orbit_4: star center (3-star center)
 *   orbit_5: 4-path endpoint
 *   orbit_6: 4-path internal
 *
 * Returns (node_id, orbit_0..orbit_6).
 */
Datum
pdb_graphlet_degree_vector(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  orbits[7];
    } GDVEntry;

    typedef struct {
        GDVEntry *entries;
        int count;
        int call_idx;
    } GDVState;

    GDVState *gstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int32 *degrees = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("graphlet_degree_vector", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graphlet_degree_vector");
                degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(GraphletIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("gdv_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    GraphletIdEntry *ent = (GraphletIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        GraphletIdEntry *ent = (GraphletIdEntry *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            if (!adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                degrees[i]++;
                                degrees[idx]++;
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
            elog(ERROR, "graphlet_gdv: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graphlet_degree_vector");
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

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
            elog(ERROR, "graphlet_gdv: failed to load edges");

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
        } /* end !used_csr */

        /* Compute graphlet degree vectors */
        int32 (*orbits)[7] = palloc_extended(n * 7 * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            /* orbit_0: degree (edge endpoints) */
            orbits[i][0] = degrees[i];

            /* orbit_3: triangles through this node */
            int tri_count = 0;
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        tri_count++;
                }
            }
            orbits[i][3] = tri_count;

            /* orbit_1: path center (node is middle of 3-path) */
            /* Number of pairs of neighbors = C(degree, 2) - triangles */
            if (degrees[i] >= 2)
                orbits[i][1] = (degrees[i] * (degrees[i] - 1)) / 2 - tri_count;

            /* orbit_2: path endpoint (node is end of 3-path) */
            /* For each neighbor, count its OTHER neighbors (minus those forming triangles) */
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (k = 0; k < n; k++) {
                    if (k == i || !adj[j * n + k]) continue;
                    if (!adj[i * n + k])  /* Not a triangle */
                        orbits[i][2]++;
                }
            }

            /* orbit_4: star center (3-star = K_{1,3}) */
            if (degrees[i] >= 3)
                orbits[i][4] = (degrees[i] * (degrees[i] - 1) * (degrees[i] - 2)) / 6;

            /* orbit_5 and orbit_6: 4-node paths */
            /* orbit_5: endpoint of 4-path (P4) */
            /* orbit_6: internal node of 4-path */
            for (j = 0; j < n; j++) {
                int m;

                if (!adj[i * n + j]) continue;
                for (k = 0; k < n; k++) {
                    CHECK_FOR_INTERRUPTS();
                    if (k == i || !adj[j * n + k]) continue;
                    if (adj[i * n + k]) continue;  /* Skip if triangle */
                    for (m = 0; m < n; m++) {
                        if (m == i || m == j || !adj[k * n + m]) continue;
                        if (adj[i * n + m] || adj[j * n + m]) continue;
                        /* i-j-k-m is a 4-path, i is endpoint */
                        orbits[i][5]++;
                    }
                    /* i-?-j-k where i is an internal node */
                    /* Already counted via orbit_6 logic below */
                }
            }
            /* orbit_6: i is internal in some 4-path a-i-j-k */
            for (j = 0; j < n; j++) {
                int m;

                if (!adj[i * n + j]) continue;
                /* Find a neighbor of i (not j) and a neighbor of j (not i) */
                for (k = 0; k < n; k++) {
                    CHECK_FOR_INTERRUPTS();
                    if (k == j || !adj[i * n + k]) continue;
                    if (adj[j * n + k]) continue;  /* No shortcut */
                    for (m = 0; m < n; m++) {
                        if (m == i || m == k || !adj[j * n + m]) continue;
                        if (adj[i * n + m] || adj[k * n + m]) continue;
                        /* k-i-j-m is a 4-path, i is internal */
                        orbits[i][6]++;
                    }
                }
            }
            /* Each 4-path is counted from both internal nodes, divide by 2 */
            orbits[i][6] /= 2;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        gstate = palloc(sizeof(GDVState));
        gstate->entries = palloc_extended(n * sizeof(GDVEntry), MCXT_ALLOC_HUGE);
        gstate->count = n;
        gstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            gstate->entries[i].node_id = node_ids[i];
            memcpy(gstate->entries[i].orbits, orbits[i], 7 * sizeof(int32));
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = gstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    gstate = (GDVState *) funcctx->user_fctx;

    if (gstate->call_idx < gstate->count) {
        Datum values[8];
        bool nulls[8] = {false, false, false, false, false, false, false, false};
        HeapTuple tuple;
        int idx = gstate->call_idx++;

        values[0] = Int64GetDatum(gstate->entries[idx].node_id);
        values[1] = Int32GetDatum(gstate->entries[idx].orbits[0]);
        values[2] = Int32GetDatum(gstate->entries[idx].orbits[1]);
        values[3] = Int32GetDatum(gstate->entries[idx].orbits[2]);
        values[4] = Int32GetDatum(gstate->entries[idx].orbits[3]);
        values[5] = Int32GetDatum(gstate->entries[idx].orbits[4]);
        values[6] = Int32GetDatum(gstate->entries[idx].orbits[5]);
        values[7] = Int32GetDatum(gstate->entries[idx].orbits[6]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_graphlet_frequency
 *
 * Count the total frequency of each graphlet type in the graph.
 *
 * Graphlet types (up to 4 nodes):
 *   G0: edge (2 nodes)
 *   G1: 3-path (P3)
 *   G2: triangle (K3)
 *   G3: 4-path (P4)
 *   G4: 3-star (K_{1,3})
 *   G5: 4-cycle (C4)
 *   G6: tailed triangle
 *   G7: 4-clique (K4)
 *
 * Returns (graphlet_name, count).
 */
Datum
pdb_graphlet_frequency(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        char   *name;
        int64   count;
    } FreqEntry;

    typedef struct {
        FreqEntry *entries;
        int count;
        int call_idx;
    } FreqState;

    FreqState *fstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k, m;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int32 *degrees = NULL;
        int undirected = 0;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("graphlet_frequency", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graphlet_frequency");
                degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(GraphletIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("graphlet_freq_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    GraphletIdEntry *ent = (GraphletIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        GraphletIdEntry *ent = (GraphletIdEntry *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            if (!adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                degrees[i]++;
                                degrees[idx]++;
                                undirected++;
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
            elog(ERROR, "graphlet_freq: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        (void)node_ids;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graphlet_frequency");
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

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
            elog(ERROR, "graphlet_freq: failed to load edges");

        int num_edges_raw = SPI_processed;
        for (i = 0; i < num_edges_raw; i++) {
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
                undirected++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Count graphlets */
        int64 g0_edges = undirected;
        int64 g1_paths = 0;       /* P3 (3-node path) */
        int64 g2_triangles = 0;   /* K3 */
        int64 g3_4paths = 0;      /* P4 */
        int64 g4_stars = 0;       /* K_{1,3} */
        int64 g5_4cycles = 0;     /* C4 */
        int64 g6_tailed_tri = 0;  /* Triangle with tail */
        int64 g7_4cliques = 0;    /* K4 */

        /* Triangles */
        for (i = 0; i < n; i++) {
            for (j = i + 1; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        g2_triangles++;
                }
            }
        }

        /* 3-paths: for each node, C(degree, 2) - triangles through it */
        for (i = 0; i < n; i++) {
            if (degrees[i] >= 2) {
                /* Count triangles through i */
                int tri = 0;
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (k = j + 1; k < n; k++) {
                        if (adj[i * n + k] && adj[j * n + k])
                            tri++;
                    }
                }
                g1_paths += (degrees[i] * (degrees[i] - 1)) / 2 - tri;
            }
        }

        /* 3-stars: for each node, C(degree, 3) */
        for (i = 0; i < n; i++) {
            if (degrees[i] >= 3) {
                g4_stars += (int64)degrees[i] * (degrees[i] - 1) * (degrees[i] - 2) / 6;
            }
        }

        /* 4-node subgraph counts */
        for (i = 0; i < n; i++) {
            for (j = i + 1; j < n; j++) {
                if (!adj[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    CHECK_FOR_INTERRUPTS();
                    for (m = k + 1; m < n; m++) {
                        int edge_count = 0;
                        if (adj[i * n + j]) edge_count++;
                        if (adj[i * n + k]) edge_count++;
                        if (adj[i * n + m]) edge_count++;
                        if (adj[j * n + k]) edge_count++;
                        if (adj[j * n + m]) edge_count++;
                        if (adj[k * n + m]) edge_count++;

                        if (edge_count == 6) {
                            g7_4cliques++;
                        } else if (edge_count == 5) {
                            /* Tailed triangle or almost-clique */
                            g6_tailed_tri++;
                        } else if (edge_count == 4) {
                            /* Check if it's a 4-cycle or other */
                            /* 4-cycle: each node has degree exactly 2 in the subgraph */
                            int d0 = (adj[i*n+j]?1:0)+(adj[i*n+k]?1:0)+(adj[i*n+m]?1:0);
                            int d1 = (adj[j*n+i]?1:0)+(adj[j*n+k]?1:0)+(adj[j*n+m]?1:0);
                            int d2 = (adj[k*n+i]?1:0)+(adj[k*n+j]?1:0)+(adj[k*n+m]?1:0);
                            int d3 = (adj[m*n+i]?1:0)+(adj[m*n+j]?1:0)+(adj[m*n+k]?1:0);
                            if (d0 == 2 && d1 == 2 && d2 == 2 && d3 == 2)
                                g5_4cycles++;
                            else
                                g6_tailed_tri++;  /* 4 edges but not cycle = tailed triangle variant */
                        } else if (edge_count == 3) {
                            /* P4 (path) or star: check connectivity */
                            /* A 4-path has max degree 2; a star has one degree-3 node */
                            int d0 = (adj[i*n+j]?1:0)+(adj[i*n+k]?1:0)+(adj[i*n+m]?1:0);
                            int d1 = (adj[j*n+i]?1:0)+(adj[j*n+k]?1:0)+(adj[j*n+m]?1:0);
                            int d2 = (adj[k*n+i]?1:0)+(adj[k*n+j]?1:0)+(adj[k*n+m]?1:0);
                            int d3 = (adj[m*n+i]?1:0)+(adj[m*n+j]?1:0)+(adj[m*n+k]?1:0);
                            if (d0 == 3 || d1 == 3 || d2 == 3 || d3 == 3) {
                                /* Already counted in g4_stars */
                            } else {
                                g3_4paths++;
                            }
                        }
                    }
                }
            }

            CHECK_FOR_INTERRUPTS();
        }

        /* Build results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fstate = palloc(sizeof(FreqState));
        fstate->count = 8;
        fstate->call_idx = 0;
        fstate->entries = palloc(8 * sizeof(FreqEntry));

        fstate->entries[0].name = pstrdup("edge"); fstate->entries[0].count = g0_edges;
        fstate->entries[1].name = pstrdup("3-path"); fstate->entries[1].count = g1_paths;
        fstate->entries[2].name = pstrdup("triangle"); fstate->entries[2].count = g2_triangles;
        fstate->entries[3].name = pstrdup("4-path"); fstate->entries[3].count = g3_4paths;
        fstate->entries[4].name = pstrdup("3-star"); fstate->entries[4].count = g4_stars;
        fstate->entries[5].name = pstrdup("4-cycle"); fstate->entries[5].count = g5_4cycles;
        fstate->entries[6].name = pstrdup("tailed-triangle"); fstate->entries[6].count = g6_tailed_tri;
        fstate->entries[7].name = pstrdup("4-clique"); fstate->entries[7].count = g7_4cliques;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fstate = (FreqState *) funcctx->user_fctx;

    if (fstate->call_idx < fstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = fstate->call_idx++;

        values[0] = CStringGetTextDatum(fstate->entries[idx].name);
        values[1] = Int64GetDatum(fstate->entries[idx].count);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
