/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Vertex Cover Approximation
 * ===========================
 * Find an approximate minimum vertex cover using a 2-approximation algorithm.
 *
 * A vertex cover is a set of vertices such that every edge in the graph
 * has at least one endpoint in the set. Finding the minimum vertex cover
 * is NP-hard, but a 2-approximation can be computed in polynomial time.
 *
 * Algorithm (2-approximation via maximal matching):
 * - Find a maximal matching (set of edges with no shared endpoints)
 * - Include both endpoints of each matched edge in the cover
 * - This gives at most 2x the optimal vertex cover size
 *
 * Complexity: O(V + E log E): the pairs are read in order
 *
 * References:
 * - Garey & Johnson (1979): Computers and Intractability
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 35.1
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_vertex_cover);
PG_FUNCTION_INFO_V1(pdb_vertex_cover_size);

/*
 * Compute the vertex cover: return its node ids and set *cover_size_out.
 * Caller must have SPI connected.
 *
 * IMPORTANT: The returned array is allocated in result_ctx so it survives
 * SPI_finish(). node_ids must remain valid during this call.
 */
static int64 *
compute_vertex_cover(int64 *node_ids, int32 node_count,
                     int32 *cover_size_out, MemoryContext result_ctx)
{
    /* every graph relation the SQL path reads */
    GraphView *gv;
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    bool *matched;
    bool *in_cover;
    int64 *cover;
    int32 cover_size;
    GraphPair *pairs;
    int32 pair_count = 0;
    int i, j;

    matched = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    in_cover = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* A maximal matching over one pair list, so both paths match alike.  A
     * node's relationship to itself has to be covered too. */
    gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("vertex_cover", reads, lengthof(reads));
    pairs = graphview_undirected_pairs(gv, node_ids, node_count,
                                       true, &pair_count);
    for (i = 0; i < pair_count; i++)
    {
        int32 a = pairs[i].a;
        int32 b = pairs[i].b;

        CHECK_FOR_INTERRUPTS();
        if (!matched[a] && !matched[b])
        {
            matched[a] = true;
            matched[b] = true;
            in_cover[a] = true;
            in_cover[b] = true;
        }
    }
    pfree(pairs);

    cover_size = 0;
    for (i = 0; i < node_count; i++) {
        if (in_cover[i])
            cover_size++;
    }

    /* Allocate result in the caller-specified context so it survives SPI_finish */
    cover = (int64 *) MemoryContextAllocExtended(result_ctx, Max(cover_size, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    j = 0;
    for (i = 0; i < node_count; i++) {
        if (in_cover[i])
            cover[j++] = node_ids[i];
    }

    pfree(matched);
    pfree(in_cover);

    *cover_size_out = cover_size;
    return cover;
}

/*
 * pdb_vertex_cover
 *
 * Find an approximate minimum vertex cover (2-approximation).
 * Returns an array of vertex IDs in the cover.
 *
 * Returns:
 *   BIGINT[] - Array of vertex IDs in the cover.
 */
Datum
pdb_vertex_cover(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    int64 *cover;
    int32 cover_size;
    Datum *cover_datums;
    ArrayType *result;
    MemoryContext caller_ctx;
    int i, ret;

    /* Remember caller's memory context before SPI changes it */
    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Compute cover - result allocated in caller_ctx so it survives SPI_finish */
    cover = compute_vertex_cover(node_ids, node_count, &cover_size, caller_ctx);

    SPI_finish();

    if (cover_size == 0) {
        pfree(cover);
        PG_RETURN_NULL();
    }

    /* Build result array - cover is safe to access since it's in caller_ctx */
    cover_datums = (Datum *) palloc_extended(cover_size * sizeof(Datum), MCXT_ALLOC_HUGE);
    for (i = 0; i < cover_size; i++)
        cover_datums[i] = Int64GetDatum(cover[i]);

    result = construct_array(cover_datums, cover_size, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);

    pfree(cover_datums);
    pfree(cover);

    PG_RETURN_ARRAYTYPE_P(result);
}

/*
 * pdb_vertex_cover_size
 *
 * Returns the size of an approximate minimum vertex cover.
 *
 * Returns:
 *   INTEGER - Size of the vertex cover.
 */
Datum
pdb_vertex_cover_size(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    int32 cover_size;
    MemoryContext caller_ctx;
    int i, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_INT32(0);
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* cover_size is on the stack, so it survives SPI_finish */
    compute_vertex_cover(node_ids, node_count, &cover_size, caller_ctx);

    SPI_finish();

    PG_RETURN_INT32(cover_size);
}
