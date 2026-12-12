/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graphview.c — GraphView implementations.
 *
 * A GraphView (graphview.h) is the read interface the whole-graph
 * algorithms use: node count, node list and neighbors.  This file holds
 * three: the default view over the graph store's base for the current
 * graph, the snapshot view for a graph whose base does not match the
 * caller's snapshot, and the view over a named projection.  The
 * property-filtered view is in graphview_property_filter.c.
 */

#include "postgres.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "utils/builtins.h"
#include "utils/memutils.h"

#include "plexaridb.h"
#include "graphview.h"
#include "projection_store.h"

/* ============================================================================
 * Default view: a thin layer over the graph_store_* functions.
 *
 * The default view is stateless: every operation calls a graph_store_*
 * function, which finds this database's store and the current graph.  The
 * view
 * struct itself is a static singleton (one per backend); algorithms get
 * a stable pointer.
 *
 * Why a singleton: the per-backend cost of constructing a fresh view on
 * every algorithm call adds up. The default case is the hot path.
 * ============================================================================ */

static int32
default_node_count(const GraphView *gv)
{
    (void) gv;
    return graph_store_node_count();
}

static int64 *
default_get_all_nodes(const GraphView *gv, int32 *count)
{
    (void) gv;
    return graph_store_get_all_nodes(count);
}

static int64 *
default_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    (void) gv;
    return graph_store_get_neighbors(node_id, count);
}

static int64 *
default_get_directed_neighbors(const GraphView *gv, int64 node_id,
                               int8 want_dir, int32 *count)
{
    (void) gv;
    return graph_store_get_directed_neighbors(node_id, want_dir, count);
}

static int64 *
default_get_typed_neighbors(const GraphView *gv, int64 node_id,
                            const int16 *type_ids, int type_count,
                            int32 *count)
{
    (void) gv;
    return graph_store_get_typed_neighbors(node_id, type_ids, type_count, count);
}

static int16
default_get_edge_type_id(const GraphView *gv, const char *type_name)
{
    (void) gv;
    return graph_store_get_edge_type_id(type_name);
}

static int64
default_total_neighbors(const GraphView *gv)
{
    (void) gv;
    return graph_store_total_neighbors();
}

static const char *
default_name(const GraphView *gv)
{
    (void) gv;
    /* A constant string, so the pointer stays valid for the caller. */
    return "graphview:default";
}

static const GraphViewOps default_ops = {
    .node_count          = default_node_count,
    .get_all_nodes       = default_get_all_nodes,
    .get_neighbors       = default_get_neighbors,
    .get_typed_neighbors = default_get_typed_neighbors,
    .get_edge_type_id    = default_get_edge_type_id,
    .total_neighbors     = default_total_neighbors,
    .name                = default_name,
    .destroy             = NULL,  /* nothing to free */
    .get_directed_neighbors = default_get_directed_neighbors,
};

static GraphView default_view = {
    .ops   = &default_ops,
    .state = NULL,
};

static int
graphview_cmp_int64(const void *a, const void *b)
{
    int64 x = *(const int64 *) a;
    int64 y = *(const int64 *) b;

    return (x > y) - (x < y);
}

int64 *
graphview_get_distinct_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    int64  *nbrs = graphview_get_neighbors(gv, node_id, count);
    int32   w = 0, r;

    if (nbrs == NULL || *count < 2)
        return nbrs;
    qsort(nbrs, *count, sizeof(int64), graphview_cmp_int64);
    for (r = 0; r < *count; r++)
        if (w == 0 || nbrs[r] != nbrs[w - 1])
            nbrs[w++] = nbrs[r];
    *count = w;
    return nbrs;
}

int64 *
graphview_sorted_nodes(const GraphView *gv, int32 *count)
{
    MemoryContext   cxt = CurrentMemoryContext;
    StringInfoData  q;
    int64          *ids;
    int32           i;

    *count = 0;
    if (gv != NULL)
    {
        ids = graphview_get_all_nodes(gv, count);
        if (ids != NULL && *count > 0)
        {
            qsort(ids, *count, sizeof(int64), graphview_cmp_int64);
            return ids;
        }
        if (ids != NULL)
            pfree(ids);
        *count = 0;
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    initStringInfo(&q);
    appendStringInfoString(&q, "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, get_current_graph_id());
    appendStringInfoString(&q, "ORDER BY n.node_id");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "failed to fetch nodes");
    pfree(q.data);

    *count = (int32) SPI_processed;
    ids = (int64 *) MemoryContextAllocHuge(cxt, Max(*count, 1) * sizeof(int64));
    for (i = 0; i < *count; i++)
    {
        bool    isnull;

        ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                             SPI_tuptable->tupdesc, 1, &isnull));
    }
    SPI_finish();
    return ids;
}

GraphPair *
graphview_undirected_pairs(const GraphView *gv, const int64 *node_ids,
                           int32 node_count, bool self_pairs, int32 *count)
{
    MemoryContext   cxt = CurrentMemoryContext;
    StringInfoData  q;
    GraphPair      *pairs;
    int64           cap = Max(node_count, 16);
    int32           n = 0;
    int32           i;

    if (gv != NULL)
    {
        pairs = (GraphPair *) MemoryContextAllocHuge(cxt, cap * sizeof(GraphPair));
        for (i = 0; i < node_count; i++)
        {
            int32   nc = 0;
            int64  *nb = graphview_get_distinct_neighbors(gv, node_ids[i], &nc);
            int32   k;

            CHECK_FOR_INTERRUPTS();
            if (nb == NULL)
                continue;
            for (k = 0; k < nc; k++)
            {
                const int64 *hit;

                if (nb[k] < node_ids[i] || (nb[k] == node_ids[i] && !self_pairs))
                    continue;
                hit = bsearch(&nb[k], node_ids, node_count, sizeof(int64),
                              graphview_cmp_int64);
                if (hit == NULL)
                    continue;
                if (n == cap)
                {
                    cap *= 2;
                    pairs = (GraphPair *) repalloc_huge(pairs, cap * sizeof(GraphPair));
                }
                pairs[n].a = i;
                pairs[n].b = (int32) (hit - node_ids);
                n++;
            }
            pfree(nb);
        }
        *count = n;
        return pairs;
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT DISTINCT least(e.from_node, e.to_node), greatest(e.from_node, e.to_node) "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
    appendStringInfoString(&q, "ORDER BY 1, 2");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "failed to fetch relationships");
    pfree(q.data);

    pairs = (GraphPair *) MemoryContextAllocHuge(cxt, Max(SPI_processed, 1) * sizeof(GraphPair));
    for (i = 0; i < (int32) SPI_processed; i++)
    {
        bool    isnull;
        int64   lo = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 1, &isnull));
        int64   hi = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 2, &isnull));
        const int64 *lo_hit;
        const int64 *hi_hit;

        CHECK_FOR_INTERRUPTS();
        if (lo == hi && !self_pairs)
            continue;
        lo_hit = bsearch(&lo, node_ids, node_count, sizeof(int64), graphview_cmp_int64);
        hi_hit = bsearch(&hi, node_ids, node_count, sizeof(int64), graphview_cmp_int64);
        if (lo_hit == NULL || hi_hit == NULL)
            continue;
        pairs[n].a = (int32) (lo_hit - node_ids);
        pairs[n].b = (int32) (hi_hit - node_ids);
        n++;
    }
    SPI_finish();
    *count = n;
    return pairs;
}

GraphPair *
graphview_undirected_multipairs(const GraphView *gv, const int64 *node_ids,
                                int32 node_count, int32 *count)
{
    MemoryContext   cxt = CurrentMemoryContext;
    StringInfoData  q;
    GraphPair      *pairs;
    int64           cap = Max(node_count, 16);
    int64           n = 0;
    int32           i;

    pairs = (GraphPair *) MemoryContextAllocHuge(cxt, cap * sizeof(GraphPair));
    if (gv != NULL)
    {
        /*
         * A node's list holds each relationship to another node once (the
         * forward entry at one end, the reverse at the other) and a
         * self-loop twice, so a relationship is taken from its lower end
         * and a self-loop from every second entry.  Sorting the list puts
         * the pairs in ascending order.
         */
        for (i = 0; i < node_count; i++)
        {
            int32   nc = 0;
            int64  *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
            int32   k;
            int32   selves = 0;

            CHECK_FOR_INTERRUPTS();
            if (nb == NULL)
                continue;
            qsort(nb, nc, sizeof(int64), graphview_cmp_int64);
            for (k = 0; k < nc; k++)
            {
                const int64 *hit;

                if (nb[k] < node_ids[i])
                    continue;
                if (nb[k] == node_ids[i] && (selves++ % 2) == 1)
                    continue;
                hit = bsearch(&nb[k], node_ids, node_count, sizeof(int64),
                              graphview_cmp_int64);
                if (hit == NULL)
                    continue;
                if (n == cap)
                {
                    cap *= 2;
                    pairs = (GraphPair *) repalloc_huge(pairs, cap * sizeof(GraphPair));
                }
                pairs[n].a = i;
                pairs[n].b = (int32) (hit - node_ids);
                n++;
            }
            pfree(nb);
        }
        *count = (int32) n;
        return pairs;
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT least(e.from_node, e.to_node), greatest(e.from_node, e.to_node) "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
    appendStringInfoString(&q, "ORDER BY 1, 2");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "failed to fetch relationships");
    pfree(q.data);

    for (i = 0; i < (int32) SPI_processed; i++)
    {
        bool    isnull;
        int64   lo = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 1, &isnull));
        int64   hi = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 2, &isnull));
        const int64 *lo_hit;
        const int64 *hi_hit;

        CHECK_FOR_INTERRUPTS();
        lo_hit = bsearch(&lo, node_ids, node_count, sizeof(int64), graphview_cmp_int64);
        hi_hit = bsearch(&hi, node_ids, node_count, sizeof(int64), graphview_cmp_int64);
        if (lo_hit == NULL || hi_hit == NULL)
            continue;
        if (n == cap)
        {
            cap *= 2;
            pairs = (GraphPair *) repalloc_huge(pairs, cap * sizeof(GraphPair));
        }
        pairs[n].a = (int32) (lo_hit - node_ids);
        pairs[n].b = (int32) (hi_hit - node_ids);
        n++;
    }
    SPI_finish();
    *count = (int32) n;
    return pairs;
}

GraphPair *
graphview_directed_pairs(const GraphView *gv, const int64 *node_ids,
                         int32 node_count, int32 *count)
{
    MemoryContext   cxt = CurrentMemoryContext;
    StringInfoData  q;
    GraphPair      *pairs;
    int64           cap = Max(node_count, 16);
    int64           n = 0;
    int32           i;

    pairs = (GraphPair *) MemoryContextAllocHuge(cxt, cap * sizeof(GraphPair));
    if (gv != NULL)
    {
        bool    answered = true;

        /*
         * Each node's outgoing list holds every relationship it is the
         * source of once, a self-loop included, so walking the nodes in
         * ascending order with each list sorted gives the pairs in
         * ascending (source, target) order.  A view that cannot read one
         * direction (count -1) sends the whole read to SQL, so the answer
         * never mixes the two paths.
         */
        for (i = 0; i < node_count && answered; i++)
        {
            int32   nc = 0;
            int64  *nb = graphview_get_directed_neighbors(gv, node_ids[i], 0, &nc);
            int32   k;

            CHECK_FOR_INTERRUPTS();
            if (nc < 0)
            {
                answered = false;
                break;
            }
            if (nb == NULL)
                continue;
            qsort(nb, nc, sizeof(int64), graphview_cmp_int64);
            for (k = 0; k < nc; k++)
            {
                const int64 *hit = bsearch(&nb[k], node_ids, node_count, sizeof(int64),
                                           graphview_cmp_int64);

                if (hit == NULL)
                    continue;
                if (n == cap)
                {
                    cap *= 2;
                    pairs = (GraphPair *) repalloc_huge(pairs, cap * sizeof(GraphPair));
                }
                pairs[n].a = i;
                pairs[n].b = (int32) (hit - node_ids);
                n++;
            }
            pfree(nb);
        }
        if (answered)
        {
            *count = (int32) n;
            return pairs;
        }
        n = 0;
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    initStringInfo(&q);
    appendStringInfoString(&q, "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
    appendStringInfoString(&q, "ORDER BY 1, 2");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "failed to fetch relationships");
    pfree(q.data);

    for (i = 0; i < (int32) SPI_processed; i++)
    {
        bool    isnull;
        int64   from = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                   SPI_tuptable->tupdesc, 1, &isnull));
        int64   to = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 2, &isnull));
        const int64 *from_hit;
        const int64 *to_hit;

        CHECK_FOR_INTERRUPTS();
        from_hit = bsearch(&from, node_ids, node_count, sizeof(int64), graphview_cmp_int64);
        to_hit = bsearch(&to, node_ids, node_count, sizeof(int64), graphview_cmp_int64);
        if (from_hit == NULL || to_hit == NULL)
            continue;
        if (n == cap)
        {
            cap *= 2;
            pairs = (GraphPair *) repalloc_huge(pairs, cap * sizeof(GraphPair));
        }
        pairs[n].a = (int32) (from_hit - node_ids);
        pairs[n].b = (int32) (to_hit - node_ids);
        n++;
    }
    SPI_finish();
    *count = (int32) n;
    return pairs;
}

static int
graphview_cmp_pair(const void *x, const void *y)
{
    const GraphPair *p = (const GraphPair *) x;
    const GraphPair *q = (const GraphPair *) y;

    if (p->a != q->a)
        return (p->a > q->a) - (p->a < q->a);
    return (p->b > q->b) - (p->b < q->b);
}

/*
 * pdb_direction_cstring - the canonical spelling of a direction argument.
 * 'outgoing' or 'out', 'incoming' or 'in', and 'both' are accepted in any
 * letter case; the answer is the word the caller's code compares against,
 * the long form ('outgoing', 'incoming') or the short one ('out', 'in'),
 * or 'both'.  Any other value raises invalid_parameter_value naming the
 * accepted values: a direction that is not understood is never read as
 * another one.
 */
char *
pdb_direction_cstring(const char *arg, PdbDirectionWords words)
{
    bool        is_long = (words == PDB_DIRECTION_WORDS_LONG);

    if (pg_strcasecmp(arg, "outgoing") == 0 || pg_strcasecmp(arg, "out") == 0)
        return pstrdup(is_long ? "outgoing" : "out");
    if (pg_strcasecmp(arg, "incoming") == 0 || pg_strcasecmp(arg, "in") == 0)
        return pstrdup(is_long ? "incoming" : "in");
    if (pg_strcasecmp(arg, "both") == 0)
        return pstrdup("both");
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("direction \"%s\" is not one this function accepts", arg),
             errhint("Pass 'outgoing' (or 'out'), 'incoming' (or 'in'), or 'both'.")));
    return NULL;                /* not reached */
}

/* pdb_direction_cstring for a text argument. */
char *
pdb_direction_text(text *arg, PdbDirectionWords words)
{
    char       *s = text_to_cstring(arg);
    char       *d = pdb_direction_cstring(s, words);

    pfree(s);
    return d;
}

GraphDirection
graphview_parse_direction(const char *arg)
{
    char       *direction = pdb_direction_cstring(arg, PDB_DIRECTION_WORDS_LONG);

    if (strcmp(direction, "outgoing") == 0)
        return GRAPH_DIR_OUTGOING;
    if (strcmp(direction, "incoming") == 0)
        return GRAPH_DIR_INCOMING;
    return GRAPH_DIR_BOTH;      /* the reader refused anything else */
}

GraphPair *
graphview_oriented_pairs(const GraphView *gv, const int64 *node_ids, int32 node_count,
                         GraphDirection direction, int32 *count)
{
    int32       n = 0;
    GraphPair  *pairs = graphview_directed_pairs(gv, node_ids, node_count, &n);
    int32       k;

    if (direction == GRAPH_DIR_INCOMING)
    {
        for (k = 0; k < n; k++)
        {
            int32   a = pairs[k].a;

            pairs[k].a = pairs[k].b;
            pairs[k].b = a;
        }
    }
    else if (direction == GRAPH_DIR_BOTH)
    {
        int32   m = n;

        /* every relationship both ways; a self-loop already is */
        pairs = (GraphPair *) repalloc_huge(pairs, (Size) Max(2 * (int64) n, 1) * sizeof(GraphPair));
        for (k = 0; k < n; k++)
        {
            if (pairs[k].a == pairs[k].b)
                continue;
            pairs[m].a = pairs[k].b;
            pairs[m].b = pairs[k].a;
            m++;
        }
        n = m;
    }
    if (direction != GRAPH_DIR_OUTGOING)
        qsort(pairs, n, sizeof(GraphPair), graphview_cmp_pair);
    *count = n;
    return pairs;
}

int32 *
graphview_multigraph_degrees(const GraphView *gv, int64 **node_ids, int32 *node_count)
{
    int32      *degrees;
    GraphPair  *pairs;
    int32       npairs = 0;
    int32       k;

    *node_ids = graphview_sorted_nodes(gv, node_count);
    degrees = (int32 *) MemoryContextAllocExtended(CurrentMemoryContext,
                                                   Max(*node_count, 1) * sizeof(int32),
                                                   MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    pairs = graphview_undirected_multipairs(gv, *node_ids, *node_count, &npairs);
    for (k = 0; k < npairs; k++)
    {
        degrees[pairs[k].a]++;
        degrees[pairs[k].b]++;
    }
    pfree(pairs);
    return degrees;
}

/* ============================================================================
 * Snapshot view: the default view on a graph taking writes.
 *
 * The same answers for the caller's snapshot, read through the store's
 * snapshot graph, which outlives the call: the view is kept with it, so an
 * outer frame holding an older snapshot's view is not moved by an inner call.
 * ============================================================================ */

static int32
snapshot_node_count(const GraphView *gv)
{
    return graph_store_sg_node_count((const GsSnapshotGraph *) gv->state);
}

static int64 *
snapshot_get_all_nodes(const GraphView *gv, int32 *count)
{
    return graph_store_sg_all_nodes((const GsSnapshotGraph *) gv->state, count);
}

static int64 *
snapshot_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    return graph_store_sg_neighbors((const GsSnapshotGraph *) gv->state, node_id, -1, count);
}

static int64 *
snapshot_get_directed_neighbors(const GraphView *gv, int64 node_id,
                                int8 want_dir, int32 *count)
{
    return graph_store_sg_neighbors((const GsSnapshotGraph *) gv->state, node_id,
                                    want_dir, count);
}

static int64 *
snapshot_get_typed_neighbors(const GraphView *gv, int64 node_id,
                             const int16 *type_ids, int type_count, int32 *count)
{
    return graph_store_sg_typed_neighbors((const GsSnapshotGraph *) gv->state, node_id,
                                          type_ids, type_count, count);
}

static int64
snapshot_total_neighbors(const GraphView *gv)
{
    return graph_store_sg_total_neighbors((const GsSnapshotGraph *) gv->state);
}

static const GraphViewOps snapshot_ops = {
    .node_count          = snapshot_node_count,
    .get_all_nodes       = snapshot_get_all_nodes,
    .get_neighbors       = snapshot_get_neighbors,
    .get_typed_neighbors = snapshot_get_typed_neighbors,
    .get_edge_type_id    = default_get_edge_type_id,
    .total_neighbors     = snapshot_total_neighbors,
    .name                = default_name,
    .destroy             = NULL,  /* freed with the snapshot graph's memory */
    .get_directed_neighbors = snapshot_get_directed_neighbors,
};

static GraphView *
snapshot_view(const GsSnapshotGraph *sg)
{
    void      **slot = graph_store_sg_view_slot((GsSnapshotGraph *) sg);

    if (*slot == NULL)
    {
        GraphView *gv = MemoryContextAlloc(GetMemoryChunkContext((void *) sg),
                                           sizeof(GraphView));

        gv->ops = &snapshot_ops;
        gv->state = (void *) sg;
        *slot = gv;
    }
    return (GraphView *) *slot;
}

/* ============================================================================
 * Masked view: the base as a restricted caller's masks admit it
 * (graphview_for_caller).
 * ============================================================================ */

static int32
masked_node_count(const GraphView *gv)
{
    return gs_masks_admitted((const GsMasks *) gv->state);
}

static int64 *
masked_get_all_nodes(const GraphView *gv, int32 *count)
{
    return graph_store_masked_all_nodes((GsMasks *) gv->state, count);
}

static int64 *
masked_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    int64      *out = graph_store_masked_neighbors((GsMasks *) gv->state, node_id, -1,
                                                   NULL, 0, count);

    if (*count < 0)
        *count = 0;
    return out;
}

static int64 *
masked_get_directed_neighbors(const GraphView *gv, int64 node_id,
                              int8 want_dir, int32 *count)
{
    return graph_store_masked_neighbors((GsMasks *) gv->state, node_id, want_dir,
                                        NULL, 0, count);
}

static int64 *
masked_get_typed_neighbors(const GraphView *gv, int64 node_id,
                           const int16 *type_ids, int type_count, int32 *count)
{
    int64      *out = graph_store_masked_neighbors((GsMasks *) gv->state, node_id, -1,
                                                   type_ids, type_count, count);

    if (*count < 0)
        *count = 0;
    return out;
}

static int64
masked_total_neighbors(const GraphView *gv)
{
    return graph_store_masked_total_neighbors((GsMasks *) gv->state);
}

static const char *
masked_name(const GraphView *gv)
{
    (void) gv;
    return "graphview:masked";
}

static const GraphViewOps masked_ops = {
    .node_count          = masked_node_count,
    .get_all_nodes       = masked_get_all_nodes,
    .get_neighbors       = masked_get_neighbors,
    .get_typed_neighbors = masked_get_typed_neighbors,
    .get_edge_type_id    = default_get_edge_type_id,
    .total_neighbors     = masked_total_neighbors,
    .name                = masked_name,
    .destroy             = NULL,  /* the masks belong to the caller's gate */
    .get_directed_neighbors = masked_get_directed_neighbors,
};

GraphView *
graphview_for_caller(struct GsMasks *m)
{
    GraphView  *gv;

    graph_store_masks_prepare(m);
    gv = palloc(sizeof(GraphView));
    gv->ops = &masked_ops;
    gv->state = m;
    return gv;
}

GraphView *
graphview_default(void)
{
    /* The default view reads the base alone, so it serves only when the
     * base answers the caller's snapshot: no write since the build, the
     * mapping current, and the base not newer than the snapshot.
     * graph_store_answers_snapshot() is that test; the store fast paths in
     * graph_analytics.c that do not go through this view call it
     * themselves.  Otherwise the snapshot view reads the base with the
     * changes this snapshot sees; when graph_store_snapshot_graph() cannot
     * build one either, NULL sends the caller to its SQL path.  The store holds every row and no policy filters it, so under
     * row security this returns NULL and the SQL path answers under the
     * caller's policies; under a graph projection's restriction likewise,
     * since the store knows no projection. */
    if (pdb_row_security_restricts())
        return NULL;
    if (pdb_gds_projection_in_force)
        return NULL;
    if (graph_store_answers_snapshot())
        return &default_view;
    {
        const GsSnapshotGraph *sg = graph_store_snapshot_graph();

        return sg ? snapshot_view(sg) : NULL;
    }
}

/* ============================================================================
 * Projection view: reads a named projection's CSR (compressed sparse row)
 * file.
 *
 * The view holds the projection's CSR handle, taken when the view is made:
 * every op answers from that one file, so a rebuild of the name while the
 * view is in use cannot mix two files' node counts and ids.  The handle,
 * and so the view, lives until the transaction that made it ends.
 * ============================================================================ */

typedef struct {
    char         *name;  /* palloc'd in the view's MemoryContext */
    ProjectionCSR csr;   /* the file the view reads, for its life */
} ProjectionViewState;

static int32
projection_node_count(const GraphView *gv)
{
    ProjectionViewState *s = (ProjectionViewState *) gv->state;
    return s->csr.node_count;
}

static int64 *
projection_get_all_nodes(const GraphView *gv, int32 *count)
{
    ProjectionViewState *s = (ProjectionViewState *) gv->state;
    int64 *result;

    *count = 0;
    if (s->csr.node_count <= 0)
        return NULL;
    result = (int64 *) palloc_extended(s->csr.node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    memcpy(result, s->csr.node_ids, s->csr.node_count * sizeof(int64));
    *count = s->csr.node_count;
    return result;
}

static int64 *
projection_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    ProjectionViewState *s = (ProjectionViewState *) gv->state;
    int32  idx = projection_csr_idx_of(&s->csr, node_id);
    int64  start, end, i;
    int64 *result;

    *count = 0;
    if (idx < 0)
        return NULL;
    start = s->csr.fwd_offsets[idx];
    end   = s->csr.fwd_offsets[idx + 1];
    if (end <= start)
        return NULL;
    /* The file stores dense indices; map them back to node ids. */
    result = (int64 *) palloc_extended((end - start) * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = start; i < end; i++)
        result[i - start] = s->csr.node_ids[s->csr.fwd_neighbors[i]];
    *count = (int32) (end - start);
    return result;
}

static int64 *
projection_get_typed_neighbors(const GraphView *gv, int64 node_id,
                               const int16 *type_ids, int type_count,
                               int32 *count)
{
    /* A projection stores no edge types, so the type filter is ignored and
     * every neighbor is returned.  A projection made with an edge_types
     * setting holds only that type's edges; one made without it holds
     * edges of every type, which this returns whatever the filter asks. */
    (void) type_ids;
    (void) type_count;
    return projection_get_neighbors(gv, node_id, count);
}

static int16
projection_get_edge_type_id(const GraphView *gv, const char *type_name)
{
    /* A projection stores no edge types: -1 tells the caller the type is
     * unknown, which callers usually treat as matching any type. */
    (void) gv;
    (void) type_name;
    return -1;
}

static int64
projection_total_neighbors(const GraphView *gv)
{
    ProjectionViewState *s = (ProjectionViewState *) gv->state;
    return s->csr.edge_count;
}

static const char *
projection_name_op(const GraphView *gv)
{
    /* A static buffer, overwritten by the next call.  Callers use the name
     * only for logs and identity and never hold two at once. */
    static char buf[NAMEDATALEN + 16];
    ProjectionViewState *s = (ProjectionViewState *) gv->state;
    snprintf(buf, sizeof(buf), "graphview:proj:%s", s->name);
    return buf;
}

static void
projection_destroy(GraphView *gv)
{
    /* The state struct itself and its name string are palloc'd in the
     * caller's MemoryContext; PG frees them when the context resets.
     * Nothing extra to free here. The projection itself outlives the
     * view (it's owned by the projection catalog, not the view). */
    (void) gv;
}

static const GraphViewOps projection_ops = {
    .node_count          = projection_node_count,
    .get_all_nodes       = projection_get_all_nodes,
    .get_neighbors       = projection_get_neighbors,
    .get_typed_neighbors = projection_get_typed_neighbors,
    .get_edge_type_id    = projection_get_edge_type_id,
    .total_neighbors     = projection_total_neighbors,
    .name                = projection_name_op,
    .destroy             = projection_destroy,
    /* The projection's adjacency is read as is, with no direction kept
     * apart: directed readers take their SQL path. */
    .get_directed_neighbors = NULL,
};

GraphView *
graphview_projection(const char *name)
{
    GraphView *gv;
    ProjectionViewState *state;

    if (name == NULL || name[0] == '\0')
        return NULL;

    state = (ProjectionViewState *) palloc(sizeof(ProjectionViewState));
    if (!projection_store_get_csr(name, &state->csr))
    {
        pfree(state);
        return NULL;
    }
    state->name = pstrdup(name);

    gv = (GraphView *) palloc(sizeof(GraphView));
    gv->ops   = &projection_ops;
    gv->state = state;
    return gv;
}

/* ============================================================================
 * SQL test helpers — exercise the GraphView abstraction over a projection
 * end-to-end from SQL, so pg_regress can gate the projection-view code
 * path. Returns counts; -1 when the projection doesn't exist.
 * ============================================================================ */

/* Match validate_projection_name in projection_store.c — same path-
 * traversal risk via name → filesystem path.  Copied (rather than
 * exposing the function from projection_store.c) to keep modules
 * decoupled; any change there should be mirrored here. */
static void
gv_validate_projection_name(const char *name)
{
    if (name == NULL || name[0] == '\0')
        elog(ERROR, "projection name cannot be empty");
    if (strlen(name) >= 64)        /* PROJECTION_NAME_MAX */
        elog(ERROR, "projection name too long");
    for (const char *p = name; *p; p++) {
        unsigned char c = (unsigned char) *p;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '_' || c == '-'))
            elog(ERROR,
                 "projection name must contain only alphanumeric, "
                 "underscore, or dash characters");
    }
}

PG_FUNCTION_INFO_V1(pdb_graphview_projection_node_count_pg);
Datum
pdb_graphview_projection_node_count_pg(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    char *name = text_to_cstring(name_text);
    GraphView *gv;
    int32 count;

    gv_validate_projection_name(name);

    gv = graphview_projection(name);
    if (gv == NULL)
    {
        pfree(name);
        PG_RETURN_INT32(-1);  /* projection doesn't exist */
    }

    count = graphview_node_count(gv);
    graphview_drop(gv);
    pfree(name);
    PG_RETURN_INT32(count);
}

PG_FUNCTION_INFO_V1(pdb_graphview_projection_neighbor_count_pg);
Datum
pdb_graphview_projection_neighbor_count_pg(PG_FUNCTION_ARGS)
{
    text *name_text = PG_GETARG_TEXT_PP(0);
    int64 node_id = PG_GETARG_INT64(1);
    char *name = text_to_cstring(name_text);
    GraphView *gv;
    int64 *nbrs;
    int32 count;

    gv_validate_projection_name(name);

    gv = graphview_projection(name);
    if (gv == NULL)
    {
        pfree(name);
        PG_RETURN_INT32(-1);
    }

    nbrs = graphview_get_neighbors(gv, node_id, &count);
    if (nbrs)
        pfree(nbrs);
    graphview_drop(gv);
    pfree(name);
    PG_RETURN_INT32(count);
}

/* ============================================================================
 * Lifecycle
 * ============================================================================ */

void
graphview_drop(GraphView *gv)
{
    if (gv == NULL)
        return;
    if (gv->ops->destroy != NULL)
        gv->ops->destroy(gv);
    /* The view struct itself: static singletons (default_view) live in
     * BSS; constructed views are palloc'd and freed when the
     * MemoryContext they live in is reset. The destroy callback is for
     * non-context-managed resources (open file descriptors, shmem
     * registrations, etc). */
}
