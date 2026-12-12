/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * HITS Algorithm (Hyperlink-Induced Topic Search)
 * =================================================
 * Compute hub and authority scores for all nodes.
 *
 * HITS (Kleinberg, 1999) identifies two types of important nodes:
 * - Authorities: nodes that contain valuable information (pointed to by hubs)
 * - Hubs: nodes that point to good authorities
 *
 * Algorithm:
 * 1. Initialize all hub and authority scores to 1
 * 2. Authority update: auth(v) = sum of hub(u) for all u pointing to v
 * 3. Hub update: hub(v) = sum of auth(u) for all u pointed to by v
 * 4. Normalize both vectors
 * 5. Repeat until convergence
 *
 * Complexity: O(iterations * E)
 *
 * Use Cases:
 * - Web search ranking (original application)
 * - Citation network analysis
 * - Social network influence detection
 * - Expert/resource identification
 *
 * References:
 * - Kleinberg (1999): "Authoritative sources in a hyperlinked environment"
 * - Langville & Meyer (2006): Google's PageRank and Beyond, Chapter 7
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* the store's directed neighbour read */

PG_FUNCTION_INFO_V1(pdb_hits);

typedef struct HITSEdge {
    int32 from_idx;
    int32 to_idx;
} HITSEdge;

typedef struct HITSNodeIndex {
    int64 node_id;
    int32 array_index;
} HITSNodeIndex;

typedef struct HITSState {
    int64 *node_ids;
    float8 *hub_scores;
    float8 *auth_scores;
    int32 node_count;
} HITSState;

Datum
pdb_hits(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int32 max_iter = PG_NARGS() > 0 && !PG_ARGISNULL(0) ? PG_GETARG_INT32(0) : 100;
        float8 tolerance = PG_NARGS() > 1 && !PG_ARGISNULL(1) ? PG_GETARG_FLOAT8(1) : 1e-6;
        int64 *node_ids = NULL;
        int32 node_count = 0;
        HITSEdge *edges = NULL;
        int32 edge_count = 0;
        float8 *hub, *auth, *hub_new, *auth_new;
        int i, ret, iter;
        HITSState *state;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        /* Hubs point at authorities, so HITS needs each edge's direction.
         * The nodes are the current graph's, read by SQL; the edges are
         * each node's outgoing neighbours from the store when it answers
         * for the caller (graphview_default), under the same edge scope,
         * else pdb_edges, from_node -> to_node. */
        {
            HASHCTL hash_ctl;
            HTAB *id_to_index;
            bool found;
            GraphView *gv;

            if (SPI_connect() != SPI_OK_CONNECT)
                elog(ERROR, "SPI_connect failed");

            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
            if (ret != SPI_OK_SELECT)
                elog(ERROR, "Failed to fetch nodes");

            node_count = SPI_processed;
            if (node_count == 0) {
                SPI_finish();
                funcctx->max_calls = 0;
                SRF_RETURN_DONE(funcctx);
            }

            node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(HITSNodeIndex);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("hits_id_to_index", node_count, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < node_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                HITSNodeIndex *e;

                node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                e = (HITSNodeIndex *) hash_search(id_to_index, &node_ids[i], HASH_ENTER, &found);
                if (!found)
                    e->array_index = i;
            }

            (void) graph_store_ensure_loaded();     /* map it in a fresh session */
            gv = graphview_default();
            /* a caller row security restricts: the masked view of what its
             * policies admit, where the store can give one */
            if (gv == NULL)
                gv = algo_view_under_row_security("hits", reads, lengthof(reads));
            if (gv != NULL) {
                int32 cap = Max(node_count, 16);

                edges = (HITSEdge *) MemoryContextAllocExtended(caller_ctx, cap * sizeof(HITSEdge), MCXT_ALLOC_HUGE);
                for (i = 0; i < node_count; i++) {
                    int32 nc = 0;
                    int64 *nb = graphview_get_directed_neighbors(gv, node_ids[i], 0, &nc);
                    int32 k;

                    CHECK_FOR_INTERRUPTS();
                    if (nc < 0)
                        break;          /* the store cannot answer: use SQL */
                    for (k = 0; k < nc; k++) {
                        /* An edge to a node outside the set is dropped, as
                         * the SQL path's index -1 drops it. */
                        HITSNodeIndex *h = (HITSNodeIndex *) hash_search(id_to_index, &nb[k],
                                                                         HASH_FIND, NULL);
                        if (h == NULL)
                            continue;
                        if (edge_count == cap) {
                            if (cap > (int32) (MaxAllocSize / sizeof(HITSEdge) / 2))
                                ereport(ERROR,
                                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                         errmsg("pdb_hits: too many edges")));
                            cap *= 2;
                            edges = (HITSEdge *) repalloc_huge(edges, cap * sizeof(HITSEdge));
                        }
                        edges[edge_count].from_idx = i;
                        edges[edge_count].to_idx = h->array_index;
                        edge_count++;
                    }
                    if (nb)
                        pfree(nb);
                }
                if (i < node_count) {
                    pfree(edges);
                    edges = NULL;
                    edge_count = 0;
                }
            }

            if (edges == NULL) {
                initStringInfo(&q);
                appendStringInfoString(&q,
                    "SELECT e.from_node, e.to_node "
                    "FROM pdb_edges e ");
                pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
                ret = SPI_execute(q.data, true, 0);
                pfree(q.data);

                edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
                edges = (HITSEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(HITSEdge), MCXT_ALLOC_HUGE);

                if (ret == SPI_OK_SELECT) {
                    for (i = 0; i < edge_count; i++) {
                        bool isnull;
                        HeapTuple tuple = SPI_tuptable->vals[i];
                        int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                        int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                        HITSNodeIndex *h;
                        CHECK_FOR_INTERRUPTS();

                        h = (HITSNodeIndex *) hash_search(id_to_index, &from_id, HASH_FIND, NULL);
                        edges[i].from_idx = h ? h->array_index : -1;
                        h = (HITSNodeIndex *) hash_search(id_to_index, &to_id, HASH_FIND, NULL);
                        edges[i].to_idx = h ? h->array_index : -1;
                    }
                }
            }

            hash_destroy(id_to_index);
            SPI_finish();
        }

        if (node_count == 0) {
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Iterate HITS */
        hub = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        auth = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        hub_new = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        auth_new = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

        for (i = 0; i < node_count; i++) {
            hub[i] = 1.0;
            auth[i] = 1.0;
        }

        for (iter = 0; iter < max_iter; iter++) {
            float8 norm, diff = 0.0;

            /* Authority update: auth(v) = sum hub(u) for u->v */
            for (i = 0; i < node_count; i++)
                auth_new[i] = 0.0;

            for (i = 0; i < edge_count; i++) {
                if (edges[i].from_idx >= 0 && edges[i].to_idx >= 0)
                    auth_new[edges[i].to_idx] += hub[edges[i].from_idx];
            }

            /* Normalize authority */
            norm = 0.0;
            for (i = 0; i < node_count; i++)
                norm += auth_new[i] * auth_new[i];
            norm = sqrt(norm);
            if (norm > 0.0)
                for (i = 0; i < node_count; i++)
                    auth_new[i] /= norm;

            /* Hub update: hub(v) = sum auth(u) for v->u */
            for (i = 0; i < node_count; i++)
                hub_new[i] = 0.0;

            for (i = 0; i < edge_count; i++) {
                if (edges[i].from_idx >= 0 && edges[i].to_idx >= 0)
                    hub_new[edges[i].from_idx] += auth_new[edges[i].to_idx];
            }

            /* Normalize hub */
            norm = 0.0;
            for (i = 0; i < node_count; i++)
                norm += hub_new[i] * hub_new[i];
            norm = sqrt(norm);
            if (norm > 0.0)
                for (i = 0; i < node_count; i++)
                    hub_new[i] /= norm;

            /* Check convergence */
            for (i = 0; i < node_count; i++) {
                float8 d1 = fabs(hub_new[i] - hub[i]);
                float8 d2 = fabs(auth_new[i] - auth[i]);
                if (d1 > diff) diff = d1;
                if (d2 > diff) diff = d2;
            }

            memcpy(hub, hub_new, node_count * sizeof(float8));
            memcpy(auth, auth_new, node_count * sizeof(float8));

            if (diff < tolerance)
                break;

            CHECK_FOR_INTERRUPTS();
        }

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (HITSState *) palloc(sizeof(HITSState));
        state->node_count = node_count;
        state->node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->hub_scores = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        state->auth_scores = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

        memcpy(state->node_ids, node_ids, node_count * sizeof(int64));
        memcpy(state->hub_scores, hub, node_count * sizeof(float8));
        memcpy(state->auth_scores, auth, node_count * sizeof(float8));

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "hub_score", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "authority_score", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(hub);
        pfree(auth);
        pfree(hub_new);
        pfree(auth_new);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        HITSState *state = (HITSState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Float8GetDatum(state->hub_scores[idx]);
        values[2] = Float8GetDatum(state->auth_scores[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
