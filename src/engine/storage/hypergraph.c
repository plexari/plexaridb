/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Hypergraph Operations
 * =====================
 * Simulate hypergraph analysis on the standard graph structure.
 *
 * A hypergraph allows edges (hyperedges) connecting more than two nodes.
 * This approximates that by detecting cliques and treating them as
 * hyperedges.
 *
 * A hyperedge is a maximal clique of the undirected simple graph
 * (direction and parallel relationships collapse, self-relationships are
 * ignored) with at least min_size members.  Both functions below answer
 * from the one enumeration, so the degree is always the count of the
 * hyperedges the detection lists.
 *
 * Provides:
 * - Hyperedge detection: list every such maximal clique
 * - Hypergraph degree: count hyperedge participation per node
 *
 * Use Cases:
 * - Collaboration networks (papers with multiple authors)
 * - Chemical reaction modeling
 * - Multi-way relationship analysis
 *
 * References:
 * - Berge (1973): "Graphs and Hypergraphs"
 * - Bretto (2013): "Hypergraph Theory: An Introduction"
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
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "graphview.h"   /* GraphView: whole-graph reads from the store */

PG_FUNCTION_INFO_V1(pdb_hyperedge_detect);
PG_FUNCTION_INFO_V1(pdb_hypergraph_degree);

/* The undirected simple graph both functions enumerate. */
typedef struct HyperGraph
{
    int         n;
    int64      *node_ids;   /* ascending, distinct */
    bool       *adj;        /* n x n, symmetric, false on the diagonal */
} HyperGraph;

/* The maximal cliques found: clique c is data[start[c] .. start[c] +
 * size[c] - 1], indexes into HyperGraph.node_ids. */
typedef struct HyperCliques
{
    int         count;
    int        *start;
    int        *size;
    int        *data;
} HyperCliques;

typedef struct HyperIndexEntry
{
    int64       node_id;    /* hash key */
    int         index;
} HyperIndexEntry;

static int
hyper_int64_cmp(const void *a, const void *b)
{
    int64       x = *(const int64 *) a;
    int64       y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/*
 * hyper_min_size -- the smallest hyperedge the caller asked for.  Below 2
 * means the default, 3.  There is no upper bound: a clique of any size is
 * enumerated, so a minimum above the largest clique lists nothing.
 */
static int
hyper_min_size(int32 arg)
{
    return (arg < 2) ? 3 : arg;
}

/*
 * hyper_add_edge -- record an undirected edge between two node ids, by
 * their indexes in g->node_ids.  An endpoint outside the node list, and a
 * self-relationship, add nothing.
 */
static void
hyper_add_edge(HyperGraph *g, HTAB *index, int64 from, int64 to)
{
    HyperIndexEntry *a = hash_search(index, &from, HASH_FIND, NULL);
    HyperIndexEntry *b = hash_search(index, &to, HASH_FIND, NULL);

    if (a == NULL || b == NULL || a->index == b->index)
        return;
    g->adj[(Size) a->index * g->n + b->index] = true;
    g->adj[(Size) b->index * g->n + a->index] = true;
}

/*
 * hyper_load_graph -- the current graph's nodes and adjacency, allocated
 * in cxt (the caller's context: SPI's own is gone after SPI_finish).
 *
 * The store answers when it is current for the caller's snapshot
 * (graphview_default() is non-NULL); otherwise pdb_nodes and pdb_edges,
 * scoped to the current graph.  Either way the node ids are sorted and
 * deduplicated, so both paths number the nodes, and so the cliques, the
 * same way.  The adjacency matrix is n * n bytes: the size is computed in
 * Size so a large n is refused by the allocator instead of wrapping.
 */
static void
hyper_load_graph(HyperGraph *g, MemoryContext cxt)
{
    GraphView  *gv = graphview_default();
    int64      *ids = NULL;
    int32       count = 0;
    HASHCTL     hash_ctl;
    HTAB       *index;
    int         i,
                n;
    bool        spi = (gv == NULL);

    if (!spi)
    {
        int64      *all = graphview_get_all_nodes(gv, &count);

        if (count > 0)
        {
            ids = MemoryContextAllocExtended(cxt, (Size) count * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(ids, all, (Size) count * sizeof(int64));
        }
        if (all)
            pfree(all);
    }
    else
    {
        StringInfoData q;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");
        initStringInfo(&q);
        appendStringInfoString(&q, "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "hypergraph: failed to load nodes");
        pfree(q.data);
        count = (int32) SPI_processed;
        if (count > 0)
            ids = MemoryContextAllocExtended(cxt, (Size) count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < count; i++)
        {
            bool        isnull;

            ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                 SPI_tuptable->tupdesc, 1, &isnull));
        }
    }

    n = 0;
    if (count > 0)
    {
        qsort(ids, count, sizeof(int64), hyper_int64_cmp);
        for (i = 0; i < count; i++)
            if (n == 0 || ids[i] != ids[n - 1])
                ids[n++] = ids[i];
    }
    g->n = n;
    g->node_ids = ids;
    g->adj = MemoryContextAllocZero(cxt, Max((Size) n * (Size) n, 1));

    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(HyperIndexEntry);
    hash_ctl.hcxt = cxt;
    index = hash_create("hypergraph node index", Max(n, 16), &hash_ctl,
                        HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    for (i = 0; i < n; i++)
    {
        HyperIndexEntry *e = hash_search(index, &ids[i], HASH_ENTER, NULL);

        e->index = i;
    }

    if (!spi)
    {
        for (i = 0; i < n; i++)
        {
            int32       nc = 0;
            int64      *nb = graphview_get_neighbors(gv, ids[i], &nc);
            int         k;

            CHECK_FOR_INTERRUPTS();
            for (k = 0; k < nc; k++)
                hyper_add_edge(g, index, ids[i], nb[k]);
            if (nb)
                pfree(nb);
        }
    }
    else
    {
        StringInfoData q;
        uint64      e;

        initStringInfo(&q);
        appendStringInfoString(&q, "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "hypergraph: failed to load edges");
        pfree(q.data);
        for (e = 0; e < SPI_processed; e++)
        {
            bool        fnull,
                        tnull;
            Datum       f = SPI_getbinval(SPI_tuptable->vals[e], SPI_tuptable->tupdesc, 1, &fnull);
            Datum       t = SPI_getbinval(SPI_tuptable->vals[e], SPI_tuptable->tupdesc, 2, &tnull);

            CHECK_FOR_INTERRUPTS();
            if (!fnull && !tnull)
                hyper_add_edge(g, index, DatumGetInt64(f), DatumGetInt64(t));
        }
        SPI_finish();
    }
    hash_destroy(index);
}

/* One Bron-Kerbosch search frame: its candidates P and excluded X. */
typedef struct BKFrame
{
    int        *P_set;
    int         p_size;
    int        *X_set;
    int         x_size;
} BKFrame;

/*
 * hyper_maximal_cliques -- every maximal clique of g with at least
 * min_size members, by Bron-Kerbosch without a pivot, iterative.
 *
 * No cap: a listing stopped at a fixed count would answer a partial set
 * as the whole, so the arrays grow as cliques are found.  A branch whose
 * R and P together are smaller than min_size is cut, since every maximal
 * clique below it is too.  A search frame is allocated when the search
 * first reaches its depth, so there are as many as the largest clique's
 * size plus one, not n + 1.
 * Clique order follows the node index order (ascending node id).
 */
static void
hyper_maximal_cliques(const HyperGraph *g, int min_size, HyperCliques *out)
{
    int         n = g->n;
    const bool *adj = g->adj;
    int         clique_cap = 1024;
    int         data_cap = 1024;
    int         data_len = 0;
    int        *R = palloc_extended(Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE);
    BKFrame    *stack = palloc_extended((Size) (n + 1) * sizeof(BKFrame), MCXT_ALLOC_HUGE);
    int         frames = 1;     /* stack[0 .. frames - 1] have their sets */
    int         depth = 0;      /* also the size of R */
    int         i;

    out->count = 0;
    out->start = palloc_extended(clique_cap * sizeof(int), MCXT_ALLOC_HUGE);
    out->size = palloc_extended(clique_cap * sizeof(int), MCXT_ALLOC_HUGE);
    out->data = palloc_extended(data_cap * sizeof(int), MCXT_ALLOC_HUGE);

    stack[0].P_set = palloc_extended(Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE);
    stack[0].X_set = palloc_extended(Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE);
    stack[0].p_size = n;
    stack[0].x_size = 0;
    for (i = 0; i < n; i++)
        stack[0].P_set[i] = i;

    while (depth >= 0)
    {
        BKFrame    *f = &stack[depth];
        BKFrame    *nf;
        int         v;

        CHECK_FOR_INTERRUPTS();

        if (f->p_size == 0 && f->x_size == 0)
        {
            /* R is a maximal clique */
            if (depth >= min_size)
            {
                if (out->count == clique_cap)
                {
                    clique_cap *= 2;
                    out->start = repalloc_huge(out->start, clique_cap * sizeof(int));
                    out->size = repalloc_huge(out->size, clique_cap * sizeof(int));
                }
                while (data_len + depth > data_cap)
                {
                    data_cap *= 2;
                    out->data = repalloc_huge(out->data, data_cap * sizeof(int));
                }
                out->start[out->count] = data_len;
                out->size[out->count] = depth;
                memcpy(&out->data[data_len], R, depth * sizeof(int));
                data_len += depth;
                out->count++;
            }
            depth--;
            continue;
        }

        if (f->p_size == 0 || depth + f->p_size < min_size)
        {
            depth--;
            continue;
        }

        /* Branch on v = P[0]: R + v, P n N(v), X n N(v); then move v from
         * P to X for this frame's remaining branches. */
        v = f->P_set[0];
        if (depth + 1 == frames)
        {
            stack[frames].P_set = palloc_extended(Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            stack[frames].X_set = palloc_extended(Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            frames++;
        }
        nf = &stack[depth + 1];
        R[depth] = v;
        nf->p_size = 0;
        for (i = 1; i < f->p_size; i++)
        {
            int         u = f->P_set[i];

            if (adj[(Size) v * n + u])
                nf->P_set[nf->p_size++] = u;
        }
        nf->x_size = 0;
        for (i = 0; i < f->x_size; i++)
        {
            int         u = f->X_set[i];

            if (adj[(Size) v * n + u])
                nf->X_set[nf->x_size++] = u;
        }
        memmove(f->P_set, f->P_set + 1, (f->p_size - 1) * sizeof(int));
        f->p_size--;
        f->X_set[f->x_size++] = v;
        depth++;
    }
}

/*
 * pdb_hyperedge_detect
 *
 * Every maximal clique of size >= min_size, as a hyperedge.
 *
 * Returns (hyperedge_id, node_id, hyperedge_size): one row per member,
 * hyperedge_id numbering the cliques from 1 in the order found.
 */
Datum
pdb_hyperedge_detect(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  hyperedge_id;
        int64  node_id;
        int32  hyperedge_size;
    } HEEntry;

    typedef struct {
        HEEntry *entries;
        int64 count;
        int64 call_idx;
    } HEState;

    HEState *hestate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int min_size = hyper_min_size(PG_GETARG_INT32(0));
        HyperGraph g;
        HyperCliques c;
        int64 total_entries = 0;
        int64 idx = 0;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        hyper_load_graph(&g, caller_ctx);
        hyper_maximal_cliques(&g, min_size, &c);

        for (i = 0; i < c.count; i++)
            total_entries += c.size[i];

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hestate = palloc(sizeof(HEState));
        hestate->entries = palloc_extended(Max(total_entries, 1) * sizeof(HEEntry), MCXT_ALLOC_HUGE);
        hestate->count = total_entries;
        hestate->call_idx = 0;

        for (i = 0; i < c.count; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < c.size[i]; j++) {
                hestate->entries[idx].hyperedge_id = i + 1;
                hestate->entries[idx].node_id = g.node_ids[c.data[c.start[i] + j]];
                hestate->entries[idx].hyperedge_size = c.size[i];
                idx++;
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = hestate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    hestate = (HEState *) funcctx->user_fctx;

    if (hestate->call_idx < hestate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int64 idx = hestate->call_idx++;

        values[0] = Int32GetDatum(hestate->entries[idx].hyperedge_id);
        values[1] = Int64GetDatum(hestate->entries[idx].node_id);
        values[2] = Int32GetDatum(hestate->entries[idx].hyperedge_size);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_hypergraph_degree
 *
 * For each node, how many of the hyperedges pdb_hyperedge_detect(min_size)
 * lists it is a member of, the largest one's size and their mean size.
 * Counted from the same enumeration, so it is the grouped count of that
 * listing; a node in none has degree 0, sizes 0.
 *
 * Returns (node_id, hyperdegree, max_hyperedge_size, avg_hyperedge_size),
 * one row per node in ascending node_id.
 */
Datum
pdb_hypergraph_degree(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  hyperdegree;
        int32  max_size;
        float8 avg_size;
    } HDEntry;

    typedef struct {
        HDEntry *entries;
        int count;
        int call_idx;
    } HDState;

    HDState *hdstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int min_size = hyper_min_size(PG_GETARG_INT32(0));
        HyperGraph g;
        HyperCliques c;
        int32 *node_hyper_count;
        int32 *node_max_size;
        int64 *node_total_size;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        hyper_load_graph(&g, caller_ctx);
        hyper_maximal_cliques(&g, min_size, &c);

        node_hyper_count = palloc_extended(Max(g.n, 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        node_max_size = palloc_extended(Max(g.n, 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        node_total_size = palloc_extended(Max(g.n, 1) * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < c.count; i++)
        {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < c.size[i]; j++)
            {
                int m = c.data[c.start[i] + j];

                node_hyper_count[m]++;
                node_max_size[m] = Max(node_max_size[m], c.size[i]);
                node_total_size[m] += c.size[i];
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hdstate = palloc(sizeof(HDState));
        hdstate->entries = palloc_extended(Max(g.n, 1) * sizeof(HDEntry), MCXT_ALLOC_HUGE);
        hdstate->count = g.n;
        hdstate->call_idx = 0;

        for (i = 0; i < g.n; i++) {
            hdstate->entries[i].node_id = g.node_ids[i];
            hdstate->entries[i].hyperdegree = node_hyper_count[i];
            hdstate->entries[i].max_size = node_max_size[i];
            hdstate->entries[i].avg_size = (node_hyper_count[i] > 0) ?
                (float8) node_total_size[i] / node_hyper_count[i] : 0.0;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = hdstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    hdstate = (HDState *) funcctx->user_fctx;

    if (hdstate->call_idx < hdstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = hdstate->call_idx++;

        values[0] = Int64GetDatum(hdstate->entries[idx].node_id);
        values[1] = Int32GetDatum(hdstate->entries[idx].hyperdegree);
        values[2] = Int32GetDatum(hdstate->entries[idx].max_size);
        values[3] = Float8GetDatum(hdstate->entries[idx].avg_size);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
