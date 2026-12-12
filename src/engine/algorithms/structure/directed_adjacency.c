/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * The current graph's scope as adjacency lists, read once: every node in
 * node-id order and each node's neighbours as indexes into that order,
 * ascending and distinct.  The neighbours are a node's targets, its
 * sources, or both (the undirected graph); a self-loop is kept, parallel
 * edges collapse to one neighbour.
 *
 * The edges are read in one query and sorted here, so an algorithm that
 * walks these lists gives the same answer whatever plan the read took (for
 * example, Tarjan's component numbers do not follow the plan's row order).
 * The lists are plain memory, so a recursive walk cannot lose a neighbour
 * list to a later SPI call that replaces SPI_tuptable.  A node id is
 * resolved by binary search, not by a pass over the node list.
 */
#include "postgres.h"

#include "catalog/pg_type.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/array.h"

#include "graphview.h"
#include "plexaridb.h"
#include "structure.h"

static int
cmp_int64(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return (x > y) - (x < y);
}

static int
cmp_int32(const void *a, const void *b)
{
    int32       x = *(const int32 *) a;
    int32       y = *(const int32 *) b;

    return (x > y) - (x < y);
}

int32
pdb_directed_adjacency_index(const DirectedAdjacency *adj, int64 node_id)
{
    const int64 *hit;

    if (adj->node_count == 0)
        return -1;
    hit = bsearch(&node_id, adj->node_ids, adj->node_count, sizeof(int64), cmp_int64);
    return hit ? (int32) (hit - adj->node_ids) : -1;
}

static void
check_node_count(uint64 n)
{
    if (n > (uint64) PG_INT32_MAX)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("graph adjacency: %llu nodes is more than this algorithm holds",
                        (unsigned long long) n)));
}

/*
 * The node set: the given ids sorted and distinct, or every node in the
 * scope by id.
 */
static void
load_nodes(DirectedAdjacency *adj, const int64 *ids, int32 id_count)
{
    if (ids != NULL)
    {
        int32       kept = 0;
        int32       i;

        adj->node_ids = (int64 *) pdb_spi_palloc_huge(Max(id_count, 1) * sizeof(int64));
        if (id_count > 0)
            memcpy(adj->node_ids, ids, id_count * sizeof(int64));
        if (id_count > 1)
            qsort(adj->node_ids, id_count, sizeof(int64), cmp_int64);
        for (i = 0; i < id_count; i++)
            if (kept == 0 || adj->node_ids[kept - 1] != adj->node_ids[i])
                adj->node_ids[kept++] = adj->node_ids[i];
        adj->node_count = kept;
    }
    else
    {
        int         gid = get_current_graph_id();
        StringInfoData q;
        uint64      n;
        uint64      i;

        initStringInfo(&q);
        appendStringInfoString(&q, "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q, "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "graph adjacency: the node read failed");
        pfree(q.data);
        n = SPI_processed;
        check_node_count(n);
        adj->node_count = (int32) n;
        adj->node_ids = (int64 *) pdb_spi_palloc_huge(Max(n, 1) * sizeof(int64));
        for (i = 0; i < n; i++)
        {
            bool        isnull;

            adj->node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                           SPI_tuptable->tupdesc, 1, &isnull));
        }
        SPI_freetuptable(SPI_tuptable);
    }
}

/*
 * Load under an open SPI connection.  ids, when not NULL, is the node set
 * (any order, repeats allowed); NULL reads the scope's nodes.  An edge with
 * an end outside the node set is left out.  The arrays are allocated in the
 * context that was current at SPI_connect, so the caller may read them after
 * SPI_finish.
 */
void
pdb_adjacency_load(DirectedAdjacency *adj, PdbAdjMode mode,
                   const int64 *ids, int32 id_count)
{
    int         gid = get_current_graph_id();
    StringInfoData q;
    uint64      m;
    uint64      i;
    int32       n;
    int32      *src;
    int32      *dst;
    int64       pairs = 0;
    int64      *fill;
    int64       kept;
    int32       u;

    memset(adj, 0, sizeof(*adj));
    load_nodes(adj, ids, id_count);
    n = adj->node_count;

    initStringInfo(&q);
    appendStringInfoString(&q, "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    if (ids == NULL)
    {
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "graph adjacency: the edge read failed");
    }
    else
    {
        /*
         * A given node set reads only the edges among it: a few ids on a
         * large graph are an index read, not the whole edge table.  The
         * one-shot plan folds the array to a constant, which the executor
         * hashes.
         */
        Oid         argtypes[1] = {INT8ARRAYOID};
        Datum       args[1];

        args[0] = PointerGetDatum(construct_array((Datum *) adj->node_ids, n, INT8OID,
                                                  sizeof(int64), FLOAT8PASSBYVAL,
                                                  TYPALIGN_DOUBLE));
        appendStringInfoString(&q, "WHERE e.from_node = ANY($1) AND e.to_node = ANY($1)");
        if (SPI_execute_with_args(q.data, 1, argtypes, args, NULL, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "graph adjacency: the edge read failed");
    }
    pfree(q.data);
    m = SPI_processed;

    /* each edge as its neighbour pairs, both directions for BOTH */
    src = (int32 *) palloc_extended(Max(2 * m, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    dst = (int32 *) palloc_extended(Max(2 * m, 1) * sizeof(int32), MCXT_ALLOC_HUGE);

    /* the rows are copied out before anything else reads through SPI */
    for (i = 0; i < m; i++)
    {
        bool        n1, n2;
        int64       f = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &n1));
        int64       t = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &n2));
        int32       fi, ti;

        if ((i & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        if (n1 || n2)
            continue;
        fi = pdb_directed_adjacency_index(adj, f);
        ti = pdb_directed_adjacency_index(adj, t);
        if (fi < 0 || ti < 0)
            continue;
        if (mode != PDB_ADJ_IN)
        {
            src[pairs] = fi;
            dst[pairs++] = ti;
        }
        if (mode == PDB_ADJ_IN || (mode == PDB_ADJ_BOTH && fi != ti))
        {
            src[pairs] = ti;
            dst[pairs++] = fi;
        }
    }
    SPI_freetuptable(SPI_tuptable);

    /* bucket the pairs by source */
    adj->out_start = (int64 *) pdb_spi_palloc_huge(((Size) n + 1) * sizeof(int64));
    memset(adj->out_start, 0, ((Size) n + 1) * sizeof(int64));
    for (i = 0; i < (uint64) pairs; i++)
        adj->out_start[src[i] + 1]++;
    for (u = 0; u < n; u++)
        adj->out_start[u + 1] += adj->out_start[u];
    adj->out_adj = (int32 *) pdb_spi_palloc_huge(Max(pairs, 1) * sizeof(int32));
    fill = (int64 *) palloc_extended(Max(n, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(fill, adj->out_start, Max(n, 1) * sizeof(int64));
    for (i = 0; i < (uint64) pairs; i++)
        adj->out_adj[fill[src[i]]++] = dst[i];
    pfree(fill);
    pfree(src);
    pfree(dst);

    /* each list ascending and distinct, compacted in place */
    kept = 0;
    for (u = 0; u < n; u++)
    {
        int64       lo = adj->out_start[u];
        int64       hi = adj->out_start[u + 1];
        int64       j;

        if ((u & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        if (hi - lo > 1)
            qsort(adj->out_adj + lo, hi - lo, sizeof(int32), cmp_int32);
        adj->out_start[u] = kept;
        for (j = lo; j < hi; j++)
            if (j == lo || adj->out_adj[j] != adj->out_adj[j - 1])
                adj->out_adj[kept++] = adj->out_adj[j];
    }
    adj->out_start[n] = kept;
    adj->edge_count = kept;
}

/*
 * The targets among a given node set, read from the store when it answers
 * for the caller (graphview_default: current, under no row security, the
 * current graph's edge scope applied as pdb_scope_join applies it): the same
 * lists as pdb_adjacency_load(PDB_ADJ_OUT, ids), without a query.  False,
 * with nothing loaded, when the store cannot answer; the caller then reads
 * SQL.  Allocates in the current context.
 */
bool
pdb_adjacency_load_store_out(DirectedAdjacency *adj, const int64 *ids, int32 id_count)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    GraphView  *gv;
    int64       cap = 64;
    int32       n;
    int32       u;

    (void) graph_store_ensure_loaded();
    gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("directed_adjacency", reads, lengthof(reads));
    if (gv == NULL)
        return false;

    memset(adj, 0, sizeof(*adj));
    adj->node_ids = palloc_extended(Max(id_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    if (id_count > 0)
        memcpy(adj->node_ids, ids, id_count * sizeof(int64));
    if (id_count > 1)
        qsort(adj->node_ids, id_count, sizeof(int64), cmp_int64);
    n = 0;
    for (u = 0; u < id_count; u++)
        if (n == 0 || adj->node_ids[n - 1] != adj->node_ids[u])
            adj->node_ids[n++] = adj->node_ids[u];
    adj->node_count = n;

    adj->out_start = palloc_extended(((Size) n + 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    adj->out_adj = palloc_extended(cap * sizeof(int32), MCXT_ALLOC_HUGE);
    for (u = 0; u < n; u++)
    {
        int32       count;
        int64      *nb = graphview_get_directed_neighbors(gv, adj->node_ids[u], 0, &count);
        int64       lo = adj->edge_count;
        int64       end;
        int64       j;
        int32       k;

        if (count < 0)
        {
            pfree(adj->node_ids);
            pfree(adj->out_start);
            pfree(adj->out_adj);
            memset(adj, 0, sizeof(*adj));
            return false;
        }
        if ((u & 0x3FFF) == 0)
            CHECK_FOR_INTERRUPTS();
        adj->out_start[u] = lo;
        for (k = 0; k < count; k++)
        {
            int32       v = pdb_directed_adjacency_index(adj, nb[k]);

            if (v < 0)
                continue;
            if (adj->edge_count >= cap)
            {
                cap *= 2;
                adj->out_adj = repalloc_huge(adj->out_adj, cap * sizeof(int32));
            }
            adj->out_adj[adj->edge_count++] = v;
        }
        if (nb)
            pfree(nb);
        /* ascending and distinct, as the SQL read's lists are */
        end = adj->edge_count;
        if (end - lo > 1)
            qsort(adj->out_adj + lo, end - lo, sizeof(int32), cmp_int32);
        adj->edge_count = lo;
        for (j = lo; j < end; j++)
            if (j == lo || adj->out_adj[j] != adj->out_adj[j - 1])
                adj->out_adj[adj->edge_count++] = adj->out_adj[j];
    }
    adj->out_start[n] = adj->edge_count;
    return true;
}

/* The scope's directed graph: every node, each node's targets. */
void
pdb_directed_adjacency_load(DirectedAdjacency *adj)
{
    pdb_adjacency_load(adj, PDB_ADJ_OUT, NULL, 0);
}
