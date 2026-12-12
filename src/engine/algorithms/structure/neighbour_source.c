/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * An algorithm's neighbour reads on the SQL path: the whole graph read once,
 * or one keyed read per node on a plan prepared once.  See pdb_neighbours.h.
 */
#include "postgres.h"

#include "catalog/pg_type.h"
#include "executor/spi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "fmgr.h"
#include "portability/instr_time.h"

#include "pdb_neighbours.h"
#include "plexaridb.h"
#include "structure.h"

struct PdbNbrSource
{
    PdbAdjMode  mode;
    bool        weighted;
    PdbNbrStrategy strategy;
    /* PDB_NBR_WHOLE: loaded on the first read */
    bool        loaded;
    DirectedAdjacency adj;
    /* PDB_NBR_KEYED: [0] reads targets (from_node = $1), [1] sources */
    SPIPlanPtr  plan[2];
    /*
     * PDB_NBR_KEYED on a named graph (any graph but the default one):
     * keyed reads up to the budget below, then the graph's edges are read
     * once, as sorted (key node, neighbour, weight) entries, and every
     * later read is a binary search.  A short walk pays for the nodes it
     * reads, a long one for one listing.
     */
    char       *weight_sql;
    bool        listed;
    int64       keyed_reads;    /* keyed reads made so far */
    int64       keyed_us;       /* time they have taken, in microseconds */
    struct NbrEdge *edges;
    int64       edge_count;
};

/*
 * The budget of keyed reads on a named graph before the source lists the
 * graph's edges instead.  A keyed read is an index probe per node, a
 * listing one read of every edge plus a sort, so the budget lets a short
 * walk pay only for the nodes it reads while a long walk switches to one
 * listing after a bounded number of probes.
 *
 * Ordinary plans switch by count: NBR_KEYED_BUDGET_READS reads, which take
 * some tens of milliseconds on an idle server, so when a walk switches
 * depends on the walk and not on how busy the server is.  The time limit
 * is only a guard against a degenerate keyed-read plan (one made under
 * settings such as enable_nestloop = off, where each read scans the whole
 * graph): its reads stop after NBR_KEYED_BUDGET_US however few they are.
 */
#define NBR_KEYED_BUDGET_READS 2048
#define NBR_KEYED_BUDGET_US 1000000

/* Session-local: how many times this backend listed a named graph's edges
 * after the keyed reads ran out (pdb_neighbour_listings). */
static int64 pdb_nbr_listing_count = 0;

/* a node, one neighbour and the weight of the edge between them */
typedef struct NbrEdge
{
    int64       key;
    int64       id;
    float8      weight;
} NbrEdge;

static int
cmp_edge(const void *a, const void *b)
{
    const NbrEdge *x = (const NbrEdge *) a;
    const NbrEdge *y = (const NbrEdge *) b;

    if (x->key != y->key)
        return (x->key > y->key) - (x->key < y->key);
    if (x->id != y->id)
        return (x->id > y->id) - (x->id < y->id);
    return (x->weight > y->weight) - (x->weight < y->weight);
}

/* one neighbour and the weight of the edge to it */
typedef struct NbrPair
{
    int64       id;
    float8      weight;
} NbrPair;

static int
cmp_pair(const void *a, const void *b)
{
    const NbrPair *x = (const NbrPair *) a;
    const NbrPair *y = (const NbrPair *) b;

    if (x->id != y->id)
        return (x->id > y->id) - (x->id < y->id);
    return (x->weight > y->weight) - (x->weight < y->weight);
}

PdbAdjMode
pdb_adj_mode(bool outgoing, bool incoming)
{
    if (outgoing && incoming)
        return PDB_ADJ_BOTH;
    if (outgoing)
        return PDB_ADJ_OUT;
    if (incoming)
        return PDB_ADJ_IN;
    elog(ERROR, "At least one direction must be true");
    return PDB_ADJ_BOTH;        /* keep compiler quiet */
}

/*
 * The keyed read of one direction: the neighbour across the edge, and, when
 * weight_sql is given (an expression over the edge e), its weight, for edges
 * whose key end is $1.  Generic, so a walk of many nodes plans it once.  A
 * NULL weight reads as 1, the walks' default.
 *
 * On a named graph the read goes to pdb_edges_topology, whose join to the
 * membership probes by index.  Through the pdb_edges view, the payload join
 * and the endpoint index's estimate lead the planner to hash the whole of
 * pdb_edge_scope into every read.  A weighted read takes the edge ids from
 * the topology that way, then the weight from pdb_edges by those ids.
 */
static SPIPlanPtr
prepare_keyed(bool targets, const char *weight_sql)
{
    int         gid = get_current_graph_id();
    const char *nbr = targets ? "to_node" : "from_node";
    const char *key = targets ? "from_node" : "to_node";
    StringInfoData q;
    Oid         argtypes[1] = {INT8OID};
    SPIPlanPtr  plan;

    initStringInfo(&q);
    if (gid != 1 && weight_sql == NULL)
    {
        appendStringInfo(&q, "SELECT e.%s FROM pdb_edges_topology e ", nbr);
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&q, "WHERE e.%s = $1", key);
    }
    else if (gid != 1)
    {
        appendStringInfo(&q, "SELECT e.%s, coalesce((%s)::float8, 1) FROM pdb_edges e "
                         "WHERE e.%s = $1 AND e.edge_id = ANY (ARRAY("
                         "SELECT t.edge_id FROM pdb_edges_topology t ",
                         nbr, weight_sql, key);
        pdb_scope_join(&q, "t", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&q, "WHERE t.%s = $1))", key);
    }
    else
    {
        appendStringInfo(&q, "SELECT e.%s", nbr);
        if (weight_sql)
            appendStringInfo(&q, ", coalesce((%s)::float8, 1)", weight_sql);
        appendStringInfoString(&q, " FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&q, "WHERE e.%s = $1", key);
    }
    plan = SPI_prepare_cursor(q.data, 1, argtypes, CURSOR_OPT_GENERIC_PLAN);
    if (plan == NULL)
        elog(ERROR, "neighbour read: SPI_prepare failed: %s",
             SPI_result_code_string(SPI_result));
    pfree(q.data);
    return plan;
}

static PdbNbrSource *
nbr_open(PdbAdjMode mode, const char *weight_sql, PdbNbrStrategy strategy)
{
    PdbNbrSource *src = palloc0(sizeof(PdbNbrSource));

    if (weight_sql && strategy != PDB_NBR_KEYED)
        elog(ERROR, "neighbour read: a weighted source must be keyed");
    src->mode = mode;
    src->weighted = weight_sql != NULL;
    src->strategy = strategy;
    if (strategy == PDB_NBR_KEYED && get_current_graph_id() != 1)
    {
        src->listed = true;
        src->weight_sql = weight_sql ? pstrdup(weight_sql) : NULL;
    }
    if (strategy == PDB_NBR_KEYED)
    {
        if (mode != PDB_ADJ_IN)
            src->plan[0] = prepare_keyed(true, weight_sql);
        if (mode != PDB_ADJ_OUT)
            src->plan[1] = prepare_keyed(false, weight_sql);
    }
    return src;
}

PdbNbrSource *
pdb_nbr_open(PdbAdjMode mode, bool weighted, PdbNbrStrategy strategy)
{
    return nbr_open(mode, weighted ? "e.weight" : NULL, strategy);
}

PdbNbrSource *
pdb_nbr_open_weight_expr(PdbAdjMode mode, const char *weight_sql)
{
    return nbr_open(mode, weight_sql, PDB_NBR_KEYED);
}

/* Append one keyed read's rows to pairs[*count..]. */
static void
read_keyed(PdbNbrSource *src, SPIPlanPtr plan, int64 node_id,
           NbrPair **pairs, int32 *count, int32 *cap)
{
    Datum       values[1];
    uint64      i;

    values[0] = Int64GetDatum(node_id);
    if (SPI_execute_plan(plan, values, NULL, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "neighbour read: the keyed read failed");

    /* the rows are copied out before anything else reads through SPI */
    for (i = 0; i < SPI_processed; i++)
    {
        bool        isnull;
        int64       id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 1, &isnull));

        if (isnull)
            continue;
        if (*count >= *cap)
        {
            *cap = *cap * 2;
            *pairs = repalloc_huge(*pairs, (Size) *cap * sizeof(NbrPair));
        }
        (*pairs)[*count].id = id;
        (*pairs)[*count].weight = src->weighted
            ? DatumGetFloat8(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2,
                                           &isnull))
            : 0;
        (*count)++;
    }
    SPI_freetuptable(SPI_tuptable);
}

/*
 * A named graph's edges, once: each as its key node's entry (both ways for
 * PDB_ADJ_BOTH, a self-loop once), sorted and distinct, so a node's
 * neighbours are one binary search.  The same rows the keyed plan reads.
 */
static void
list_edges(PdbNbrSource *src)
{
    int         gid = get_current_graph_id();
    StringInfoData q;
    uint64      m;
    uint64      i;
    int64       n = 0;
    int64       kept = 0;

    /* unweighted, the topology alone: the view's payload join costs more
     * than the read */
    initStringInfo(&q);
    appendStringInfoString(&q, "SELECT e.from_node, e.to_node");
    if (src->weight_sql)
        appendStringInfo(&q, ", coalesce((%s)::float8, 1)", src->weight_sql);
    appendStringInfo(&q, " FROM %s e ", src->weight_sql ? "pdb_edges" : "pdb_edges_topology");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "neighbour read: the edge read failed");
    pfree(q.data);
    m = SPI_processed;

    src->edges = palloc_extended(Max(2 * m, 1) * sizeof(NbrEdge), MCXT_ALLOC_HUGE);
    /* the rows are copied out before anything else reads through SPI */
    for (i = 0; i < m; i++)
    {
        bool        n1, n2, n3;
        int64       f = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &n1));
        int64       t = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &n2));
        float8      w = src->weight_sql
            ? DatumGetFloat8(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 3, &n3))
            : 0;

        if ((i & 0xFFFF) == 0)
            CHECK_FOR_INTERRUPTS();
        if (n1 || n2)
            continue;
        if (src->mode != PDB_ADJ_IN)
            src->edges[n++] = (NbrEdge) {f, t, w};
        if (src->mode == PDB_ADJ_IN || (src->mode == PDB_ADJ_BOTH && f != t))
            src->edges[n++] = (NbrEdge) {t, f, w};
    }
    SPI_freetuptable(SPI_tuptable);

    if (n > 1)
        qsort(src->edges, n, sizeof(NbrEdge), cmp_edge);
    for (i = 0; i < (uint64) n; i++)
        if (kept == 0 || cmp_edge(&src->edges[kept - 1], &src->edges[i]) != 0)
            src->edges[kept++] = src->edges[i];
    src->edge_count = kept;
}

/* The first entry of key in the sorted edge list, or edge_count. */
static int64
first_edge(const PdbNbrSource *src, int64 key)
{
    int64       lo = 0;
    int64       hi = src->edge_count;

    while (lo < hi)
    {
        int64       mid = lo + (hi - lo) / 2;

        if (src->edges[mid].key < key)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

/* One keyed read of node_id's lists, ascending and distinct */
static int32
keyed_get(PdbNbrSource *src, int64 node_id, int64 **ids, float8 **weights)
{
    int32       cap = 16;
    int32       count = 0;
    int32       kept = 0;
    NbrPair    *pairs = palloc_extended(cap * sizeof(NbrPair), MCXT_ALLOC_HUGE);
    int32       k;

    if (src->plan[0])
        read_keyed(src, src->plan[0], node_id, &pairs, &count, &cap);
    if (src->plan[1])
        read_keyed(src, src->plan[1], node_id, &pairs, &count, &cap);

    /* ascending and distinct, as SELECT DISTINCT gave */
    if (count > 1)
        qsort(pairs, count, sizeof(NbrPair), cmp_pair);
    for (k = 0; k < count; k++)
        if (kept == 0 || pairs[k].id != pairs[kept - 1].id ||
            (src->weighted && pairs[k].weight != pairs[kept - 1].weight))
            pairs[kept++] = pairs[k];

    if (kept > 0)
    {
        *ids = palloc_extended(kept * sizeof(int64), MCXT_ALLOC_HUGE);
        if (src->weighted && weights)
            *weights = palloc_extended(kept * sizeof(float8), MCXT_ALLOC_HUGE);
        for (k = 0; k < kept; k++)
        {
            (*ids)[k] = pairs[k].id;
            if (src->weighted && weights)
                (*weights)[k] = pairs[k].weight;
        }
    }
    pfree(pairs);
    return kept;
}

int32
pdb_nbr_get(PdbNbrSource *src, int64 node_id, int64 **ids, float8 **weights)
{
    *ids = NULL;
    if (weights)
        *weights = NULL;

    if (src->listed && src->edges == NULL &&
        src->keyed_reads < NBR_KEYED_BUDGET_READS &&
        src->keyed_us < NBR_KEYED_BUDGET_US)
    {
        instr_time  start;
        instr_time  spent;
        int32       count;

        INSTR_TIME_SET_CURRENT(start);
        count = keyed_get(src, node_id, ids, weights);
        INSTR_TIME_SET_CURRENT(spent);
        INSTR_TIME_SUBTRACT(spent, start);
        src->keyed_reads++;
        src->keyed_us += (int64) INSTR_TIME_GET_MICROSEC(spent);
        return count;
    }
    if (src->listed)
    {
        int64       lo;
        int64       hi;
        int32       count;
        int32       k;

        if (src->edges == NULL)
        {
            list_edges(src);
            pdb_nbr_listing_count++;
        }
        lo = first_edge(src, node_id);
        for (hi = lo; hi < src->edge_count && src->edges[hi].key == node_id; hi++)
            ;
        count = (int32) (hi - lo);
        if (count == 0)
            return 0;
        *ids = palloc_extended(count * sizeof(int64), MCXT_ALLOC_HUGE);
        if (src->weighted && weights)
            *weights = palloc_extended(count * sizeof(float8), MCXT_ALLOC_HUGE);
        for (k = 0; k < count; k++)
        {
            (*ids)[k] = src->edges[lo + k].id;
            if (src->weighted && weights)
                (*weights)[k] = src->edges[lo + k].weight;
        }
        return count;
    }

    if (src->strategy == PDB_NBR_WHOLE)
    {
        int32       u;
        int64       lo;
        int32       count;
        int32       k;

        if (!src->loaded)
        {
            pdb_adjacency_load(&src->adj, src->mode, NULL, 0);
            src->loaded = true;
        }
        u = pdb_directed_adjacency_index(&src->adj, node_id);
        if (u < 0)
            return 0;
        lo = src->adj.out_start[u];
        count = (int32) (src->adj.out_start[u + 1] - lo);
        if (count == 0)
            return 0;
        *ids = palloc_extended(count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (k = 0; k < count; k++)
            (*ids)[k] = src->adj.node_ids[src->adj.out_adj[lo + k]];
        return count;
    }
    return keyed_get(src, node_id, ids, weights);
}

void
pdb_nbr_close(PdbNbrSource *src)
{
    if (src == NULL)
        return;
    if (src->edges)
        pfree(src->edges);
    if (src->weight_sql)
        pfree(src->weight_sql);
    if (src->plan[0])
        SPI_freeplan(src->plan[0]);
    if (src->plan[1])
        SPI_freeplan(src->plan[1]);
    if (src->loaded)
    {
        pfree(src->adj.node_ids);
        pfree(src->adj.out_start);
        pfree(src->adj.out_adj);
    }
    pfree(src);
}

/* ---------------------------------------------------------------- id index */

typedef struct IdSlot
{
    int64       id;
    int32       idx;
} IdSlot;

struct PdbIdIndex
{
    IdSlot     *slots;          /* ascending by id, one per distinct id */
    int32       count;
};

static int
cmp_slot(const void *a, const void *b)
{
    const IdSlot *x = (const IdSlot *) a;
    const IdSlot *y = (const IdSlot *) b;

    if (x->id != y->id)
        return (x->id > y->id) - (x->id < y->id);
    return (x->idx > y->idx) - (x->idx < y->idx);
}

PdbIdIndex *
pdb_id_index_build(const int64 *ids, int32 count)
{
    PdbIdIndex *index = palloc(sizeof(PdbIdIndex));
    int32       kept = 0;
    int32       i;

    index->slots = palloc_extended(Max(count, 1) * sizeof(IdSlot), MCXT_ALLOC_HUGE);
    for (i = 0; i < count; i++)
    {
        index->slots[i].id = ids[i];
        index->slots[i].idx = i;
    }
    if (count > 1)
        qsort(index->slots, count, sizeof(IdSlot), cmp_slot);
    for (i = 0; i < count; i++)
        if (kept == 0 || index->slots[kept - 1].id != index->slots[i].id)
            index->slots[kept++] = index->slots[i];
    index->count = kept;
    return index;
}

int32
pdb_id_index_find(const PdbIdIndex *index, int64 id)
{
    int32       lo = 0;
    int32       hi = index->count - 1;

    while (lo <= hi)
    {
        int32       mid = lo + (hi - lo) / 2;
        int64       m = index->slots[mid].id;

        if (m == id)
            return index->slots[mid].idx;
        if (m < id)
            lo = mid + 1;
        else
            hi = mid - 1;
    }
    return -1;
}

void
pdb_id_index_free(PdbIdIndex *index)
{
    if (index == NULL)
        return;
    pfree(index->slots);
    pfree(index);
}

/* The session's count of named-graph listings (pdb_neighbour_listings):
 * tests read it to check when a walk stops reading node by node and lists
 * the graph instead. */
PG_FUNCTION_INFO_V1(pdb_neighbour_listings);
Datum
pdb_neighbour_listings(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT64(pdb_nbr_listing_count);
}
