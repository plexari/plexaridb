/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Motifs
 * ==============
 * Enumerate and count network motifs (small subgraph patterns).
 *
 * Network motifs are recurring, statistically significant subgraph
 * patterns in a network. They serve as building blocks of complex networks.
 *
 * Provides:
 * - Motif census: count occurrences of 3-node and 4-node motifs
 * - Motif participation: how many motifs each node participates in
 *
 * Use Cases:
 * - Network topology characterization
 * - Biological network analysis (gene regulation, neural circuits)
 * - Social network pattern mining
 *
 * References:
 * - Milo et al. (2002): "Network Motifs: Simple Building Blocks of Complex Networks"
 * - Kashtan et al. (2004): "Efficient sampling algorithm for motif detection"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_motif_census);
PG_FUNCTION_INFO_V1(pdb_motif_participation);

/*
 * A directed graph has 13 distinct connected 3-node motifs (Milo et al.
 * 2002).  The census below does not classify them: for three nodes it
 * counts the two undirected shapes, open triads (paths of length 2) and
 * closed triads (triangles), and then counts node pairs joined in both
 * directions (mutual) or in one (asymmetric).
 */

/*
 * pdb_motif_census
 *
 * Count occurrences of small subgraph patterns.
 * For motif_size=3: counts triangles, open triads, mutual edges and
 * asymmetric edges.
 * For motif_size=4: counts paths, stars, cycles, diamonds and cliques.
 *
 * Returns (motif_type, motif_name, count).
 */
Datum
pdb_motif_census(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  motif_type;
        char   motif_name[32];
        int64  count;
    } MCEntry;

    typedef struct {
        MCEntry *entries;
        int count;
        int call_idx;
    } MCState;

    MCState *mcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int motif_size = PG_GETARG_INT32(0);

        if (motif_size < 3) motif_size = 3;
        if (motif_size > 4) motif_size = 4;

        funcctx = SRF_FIRSTCALL_INIT();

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
                elog(ERROR, "motif_census: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_motif_census");
        bool *dir_adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_motif_census");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "motif_census: failed to load edges");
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
                dir_adj[fi * n + ti] = true;
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        (void)node_ids;

        MCEntry results[10];
        int result_count = 0;

        if (motif_size == 3) {
            /* Count triangles */
            int64 triangles = 0;
            int64 open_triads = 0;

            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (int k = j + 1; k < n; k++) {
                        if (!adj[i * n + k]) continue;
                        if (adj[j * n + k]) {
                            triangles++;
                        }
                    }
                }
            }

            /* Open triads: paths of length 2 (u-v-w where u and w not connected) */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                /* Count pairs of neighbors that are not connected */
                int *neighbors = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
                int ndeg = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j]) neighbors[ndeg++] = j;
                }
                for (int a = 0; a < ndeg; a++) {
                    CHECK_FOR_INTERRUPTS();
                    for (int b = a + 1; b < ndeg; b++) {
                        if (!adj[neighbors[a] * n + neighbors[b]])
                            open_triads++;
                    }
                }
                pfree(neighbors);
            }

            results[0].motif_type = 1;
            strcpy(results[0].motif_name, "triangle");
            results[0].count = triangles;
            results[1].motif_type = 2;
            strcpy(results[1].motif_name, "open_triad");
            results[1].count = open_triads;
            result_count = 2;

            /* Directed motifs: mutual edges, asymmetric edges */
            int64 mutual = 0, asymmetric = 0;
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < n; j++) {
                    if (dir_adj[i * n + j] && dir_adj[j * n + i])
                        mutual++;
                    else if (dir_adj[i * n + j] || dir_adj[j * n + i])
                        asymmetric++;
                }
            }
            results[2].motif_type = 3;
            strcpy(results[2].motif_name, "mutual_edge");
            results[2].count = mutual;
            results[3].motif_type = 4;
            strcpy(results[3].motif_name, "asymmetric_edge");
            results[3].count = asymmetric;
            result_count = 4;

        } else {
            /* 4-node motifs */
            int64 paths_4 = 0;      /* P4: 4-node path */
            int64 stars_4 = 0;      /* S3: 3-star (one center, 3 leaves) */
            int64 cycles_4 = 0;     /* C4: 4-cycle */
            int64 cliques_4 = 0;    /* K4: complete subgraph */
            int64 diamonds = 0;     /* K4-e: clique minus one edge */

            for (i = 0; i < n; i++) {
                /* Count 3-stars centered at i */
                int deg_i = 0;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j]) deg_i++;
                }
                if (deg_i >= 3) {
                    /* C(deg, 3) = deg*(deg-1)*(deg-2)/6 */
                    stars_4 += (int64)deg_i * (deg_i - 1) * (deg_i - 2) / 6;
                }
            }

            /*
             * Count K4, diamonds and 4-cycles, each as an induced
             * subgraph.  K4 is enumerated directly: a triangle i < j < k
             * and a later node l joined to all three.  The other two come
             * from common-neighbour counts c(u, v) and their known overlaps:
             *   - an edge u-v with c(u, v) common neighbours is the chord
             *     of C(c, 2) diamonds, not necessarily induced; a K4 holds
             *     six of them, so induced diamonds = sum - 6 * K4;
             *   - a pair u, v (joined or not) with c(u, v) common
             *     neighbours is a diagonal of C(c, 2) four-cycles, and each
             *     cycle has two diagonals; a diamond holds one such cycle
             *     and a K4 three, so induced 4-cycles = sum / 2 - diamonds
             *     - 3 * K4.
             */
            {
                int64 diamond_sum = 0, cycle_sum = 0;

                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    for (j = i + 1; j < n; j++) {
                        int64 c = 0;

                        CHECK_FOR_INTERRUPTS();
                        for (int k = 0; k < n; k++) {
                            if (k != i && k != j && adj[i * n + k] && adj[j * n + k])
                                c++;
                        }
                        cycle_sum += c * (c - 1) / 2;
                        if (adj[i * n + j])
                            diamond_sum += c * (c - 1) / 2;

                        if (!adj[i * n + j]) continue;
                        for (int k = j + 1; k < n; k++) {
                            CHECK_FOR_INTERRUPTS();
                            if (!adj[i * n + k] || !adj[j * n + k]) continue;
                            for (int l = k + 1; l < n; l++) {
                                if (adj[i * n + l] && adj[j * n + l] && adj[k * n + l])
                                    cliques_4++;
                            }
                        }
                    }
                }
                diamonds = diamond_sum - 6 * cliques_4;
                cycles_4 = cycle_sum / 2 - diamonds - 3 * cliques_4;
            }

            /* Count induced 4-node paths: i-j-k-l with none of the
             * chords i-k, i-l or j-l. */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (i == j || !adj[i * n + j]) continue;
                    for (int k = 0; k < n; k++) {
                        CHECK_FOR_INTERRUPTS();
                        if (k == i || k == j || !adj[j * n + k]) continue;
                        for (int l = 0; l < n; l++) {
                            if (l == i || l == j || l == k || !adj[k * n + l]) continue;
                            /* i-j-k-l is one walk order of the path */
                            if (!adj[i * n + k] && !adj[i * n + l] && !adj[j * n + l])
                                paths_4++;
                        }
                    }
                }
            }
            paths_4 /= 2; /* each path counted twice (forward and reverse) */

            results[0].motif_type = 1;
            strcpy(results[0].motif_name, "4-path");
            results[0].count = paths_4;
            results[1].motif_type = 2;
            strcpy(results[1].motif_name, "3-star");
            results[1].count = stars_4;
            results[2].motif_type = 3;
            strcpy(results[2].motif_name, "4-cycle");
            results[2].count = cycles_4;
            results[3].motif_type = 4;
            strcpy(results[3].motif_name, "diamond");
            results[3].count = diamonds;
            results[4].motif_type = 5;
            strcpy(results[4].motif_name, "4-clique");
            results[4].count = cliques_4;
            result_count = 5;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        mcstate = palloc(sizeof(MCState));
        mcstate->entries = palloc_extended(result_count * sizeof(MCEntry), MCXT_ALLOC_HUGE);
        mcstate->count = result_count;
        mcstate->call_idx = 0;
        memcpy(mcstate->entries, results, result_count * sizeof(MCEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = mcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    mcstate = (MCState *) funcctx->user_fctx;

    if (mcstate->call_idx < mcstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = mcstate->call_idx++;

        values[0] = Int32GetDatum(mcstate->entries[idx].motif_type);
        values[1] = CStringGetTextDatum(mcstate->entries[idx].motif_name);
        values[2] = Int64GetDatum(mcstate->entries[idx].count);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_motif_participation
 *
 * Count how many motifs of each type each node participates in.
 * Returns (node_id, triangles, open_triads, total_motifs).
 */
Datum
pdb_motif_participation(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  triangles;
        int32  open_triads;
        int32  total_motifs;
    } MPEntry;

    typedef struct {
        MPEntry *entries;
        int count;
        int call_idx;
    } MPState;

    MPState *mpstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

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
                elog(ERROR, "motif_part: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_motif_participation");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "motif_part: failed to load edges");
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

        /* Count per-node triangle and open triad participation */
        int *tri_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *open_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (int k = j + 1; k < n; k++) {
                    if (!adj[i * n + k]) continue;
                    if (adj[j * n + k]) {
                        tri_count[i]++;
                        tri_count[j]++;
                        tri_count[k]++;
                    }
                }
            }
        }

        /* Open triads: node i is center of path j-i-k where j,k not connected */
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            int *neighbors = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            int ndeg = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j]) neighbors[ndeg++] = j;
            }
            for (int a = 0; a < ndeg; a++) {
                CHECK_FOR_INTERRUPTS();
                for (int b = a + 1; b < ndeg; b++) {
                    if (!adj[neighbors[a] * n + neighbors[b]])
                        open_count[i]++;
                }
            }
            pfree(neighbors);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        mpstate = palloc(sizeof(MPState));
        mpstate->entries = palloc_extended(n * sizeof(MPEntry), MCXT_ALLOC_HUGE);
        mpstate->count = n;
        mpstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            mpstate->entries[i].node_id = node_ids[i];
            mpstate->entries[i].triangles = tri_count[i];
            mpstate->entries[i].open_triads = open_count[i];
            mpstate->entries[i].total_motifs = tri_count[i] + open_count[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = mpstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    mpstate = (MPState *) funcctx->user_fctx;

    if (mpstate->call_idx < mpstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = mpstate->call_idx++;

        values[0] = Int64GetDatum(mpstate->entries[idx].node_id);
        values[1] = Int32GetDatum(mpstate->entries[idx].triangles);
        values[2] = Int32GetDatum(mpstate->entries[idx].open_triads);
        values[3] = Int32GetDatum(mpstate->entries[idx].total_motifs);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
