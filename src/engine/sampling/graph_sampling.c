/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Sampling
 * ==============
 * Generate representative subgraphs via various sampling strategies.
 *
 * Provides:
 * - Random Node Sampling: select k random nodes and their induced subgraph
 * - Snowball Sampling: BFS-based sampling from one seed node
 *
 * Use Cases:
 * - Analyzing large graphs through representative samples
 * - Graph summarization
 * - Scalable approximate algorithm computation
 *
 * References:
 * - Leskovec & Faloutsos (2006): "Sampling from Large Graphs"
 * - Lee, Kim & Jeong (2006): "Statistical properties of sampled networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "graphview.h"   /* GraphView: whole-graph reads from the store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_random_node_sample);
PG_FUNCTION_INFO_V1(pdb_snowball_sample);

static unsigned int
samp_rand(unsigned int *seed)
{
    *seed = (*seed * 1103515245 + 12345) & 0x7fffffff;
    return *seed;
}

/*
 * Fisher-Yates partial shuffle to select k random indices from n
 */
static void
random_select(int n, int k, int *result, unsigned int *seed)
{
    int *indices;
    int i;

    indices = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
        indices[i] = i;

    for (i = 0; i < k && i < n; i++) {
        int j = i + (samp_rand(seed) % (n - i));
        int tmp = indices[i];
        indices[i] = indices[j];
        indices[j] = tmp;
        result[i] = indices[i];
    }

    pfree(indices);
}

/*
 * pdb_random_node_sample
 *
 * Select k random nodes and return the induced subgraph edges.
 *
 * Parameters:
 *   sample_size: number of nodes to sample (default 10)
 *   seed: random seed for reproducibility (default 42)
 *
 * Returns (from_node, to_node) edges in the sampled subgraph.
 */
Datum
pdb_random_node_sample(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
    } EdgeEntry;

    typedef struct {
        EdgeEntry *entries;
        int count;
        int call_idx;
    } SampleState;

    SampleState *sstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int sample_size = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        unsigned int rng_seed = PG_NARGS() > 1 ? (unsigned int)PG_GETARG_INT32(1) : 42;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (sample_size < 1) sample_size = 1;

        int n = 0;
        int64 *node_ids = NULL;
        EdgeEntry *edges = NULL;
        int edge_count = 0;
        int k;
        int *selected = NULL;
        bool *in_sample = NULL;
        bool used_csr = false;

        /* Read the graph store when graphview_default() serves this
         * snapshot; otherwise read the tables through SPI below. */
        {
        GraphView *gv = graphview_default();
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
                int total_dir = 0;

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);

                k = sample_size < n ? sample_size : n;
                selected = palloc_extended(k * sizeof(int), MCXT_ALLOC_HUGE);
                random_select(n, k, selected, &rng_seed);
                in_sample = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                for (i = 0; i < k; i++)
                    in_sample[selected[i]] = true;

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("samp_id_to_index", n, &hash_ctl,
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
                    (void) graphview_get_neighbors(gv, node_ids[i], &nc);
                    total_dir += nc;
                }
                edges = palloc_extended(Max(total_dir, 1) * sizeof(EdgeEntry), MCXT_ALLOC_HUGE);

                for (i = 0; i < n; i++)
                {
                    int32 nc = 0;
                    int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                    int kk;
                    CHECK_FOR_INTERRUPTS();
                    if (!nb) continue;
                    if (!in_sample[i]) continue;
                    for (kk = 0; kk < nc; kk++)
                    {
                        int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent[1];
                            if (in_sample[idx])
                            {
                                edges[edge_count].from_node = node_ids[i];
                                edges[edge_count].to_node   = node_ids[idx];
                                edge_count++;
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
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sample: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        k = sample_size < n ? sample_size : n;

        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Select random nodes */
        selected = palloc_extended(k * sizeof(int), MCXT_ALLOC_HUGE);
        random_select(n, k, selected, &rng_seed);

        /* Mark selected nodes */
        in_sample = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < k; i++)
            in_sample[selected[i]] = true;

        /* Find edges within sample */
        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sample: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        edges = MemoryContextAllocExtended(caller_ctx, Max(num_edges, 1) * sizeof(EdgeEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int fi = -1, ti = -1;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && in_sample[fi] && in_sample[ti]) {
                edges[edge_count].from_node = fn;
                edges[edge_count].to_node = tn;
                edge_count++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sstate = palloc(sizeof(SampleState));
        sstate->entries = palloc_extended(edge_count * sizeof(EdgeEntry), MCXT_ALLOC_HUGE);
        sstate->count = edge_count;
        sstate->call_idx = 0;
        if (edge_count > 0)
            memcpy(sstate->entries, edges, edge_count * sizeof(EdgeEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sstate = (SampleState *) funcctx->user_fctx;

    if (sstate->call_idx < sstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = sstate->call_idx++;

        values[0] = Int64GetDatum(sstate->entries[idx].from_node);
        values[1] = Int64GetDatum(sstate->entries[idx].to_node);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_snowball_sample
 *
 * BFS-based snowball sampling: start from a random seed and expand
 * to neighbors up to sample_size nodes.
 *
 * Parameters:
 *   sample_size: target number of nodes (default 10)
 *
 * The start node is picked by a pseudo-random generator with a fixed seed,
 * so repeated calls on an unchanged graph return the same sample.
 *
 * Returns sampled node IDs.
 */
Datum
pdb_snowball_sample(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  *node_ids;
        int     count;
        int     call_idx;
    } SnowballState;

    SnowballState *sbstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int sample_size = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (sample_size < 1) sample_size = 1;

        int n = 0;
        int k;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        /* Read the graph store when graphview_default() serves this
         * snapshot; otherwise read the tables through SPI below. */
        {
        GraphView *gv = graphview_default();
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
                k = sample_size < n ? sample_size : n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_snowball_sample");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("snow_id_to_index", n, &hash_ctl,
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

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "snowball: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        k = sample_size < n ? sample_size : n;

        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency */
        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_snowball_sample");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "snowball: failed to load edges");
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

        /* BFS from random seed; an empty graph has no seed and no sample */
        unsigned int rng_seed = 42;
        int64 *sampled = palloc_extended(Max(k, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        int count = 0;

        if (n > 0) {
        int start = samp_rand(&rng_seed) % n;
        bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int qh = 0, qt = 0;

        visited[start] = true;
        queue[qt++] = start;
        sampled[count++] = node_ids[start];

        while (qh < qt && count < k) {
            int u = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n && count < k; j++) {
                if (adj[u * n + j] && !visited[j]) {
                    visited[j] = true;
                    queue[qt++] = j;
                    sampled[count++] = node_ids[j];
                }
            }
        }
        }   /* n > 0 */

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sbstate = palloc(sizeof(SnowballState));
        sbstate->node_ids = palloc_extended(count * sizeof(int64), MCXT_ALLOC_HUGE);
        sbstate->count = count;
        sbstate->call_idx = 0;
        memcpy(sbstate->node_ids, sampled, count * sizeof(int64));

        funcctx->user_fctx = sbstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sbstate = (SnowballState *) funcctx->user_fctx;

    if (sbstate->call_idx < sbstate->count) {
        int idx = sbstate->call_idx++;
        SRF_RETURN_NEXT(funcctx, Int64GetDatum(sbstate->node_ids[idx]));
    }

    SRF_RETURN_DONE(funcctx);
}
