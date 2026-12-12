/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graph_reader.c — the four GraphReader implementations
 *
 * A GraphReader streams one node's neighbors to a Cypher Expand, one row
 * at a time (graphreader.h describes the interface).  This file holds:
 *
 *   graph_reader_csr      reads the node's run straight from the graph
 *                         store's base.  Cypher's Expand uses it when the
 *                         delta is empty.
 *   graph_reader_csr_overlay
 *                         adds the edges written since the base was built.
 *                         Expand uses it when the delta holds changes.
 *   graph_reader_heap     runs a SELECT against pdb_edges.
 *   graph_reader_null     never returns rows.
 *
 * Expand turns the readers on with plexaridb.expand_use_graph_reader.
 * When a reader declines, Expand reads the store itself, the way it does
 * with the setting off, so a reader only ever changes how the rows are
 * read, never which rows come back.  The heap and null readers have no
 * caller in the executor: the SQL functions at the end of this file run
 * every reader directly, for test/sql/plexaridb_graph_reader*.sql.
 */

#include "postgres.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "catalog/pg_type_d.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/tuplestore.h"
#include "utils/snapmgr.h"       /* GetActiveSnapshot, for the overlay's view */

#include "graphreader.h"
#include "plexaridb.h"
#include "pdb_args.h"

/* ============================================================================
 * Null reader
 *
 * Advertises no capabilities and declines every request.  The test
 * function pdb_graph_reader_test_null() checks that contract.
 * ============================================================================ */

static GraphReaderCaps
null_caps(GraphReader *self pg_attribute_unused())
{
    return 0;
}

static GraphReaderIter *
null_open(GraphReader *self pg_attribute_unused(),
          const NeighborRequest *req pg_attribute_unused())
{
    return NULL;
}

static void
null_release(GraphReader *self)
{
    pfree(self);
}

GraphReader *
graph_reader_null_new(void)
{
    GraphReader *r = (GraphReader *) palloc(sizeof(GraphReader));
    r->caps = null_caps;
    r->open_neighbors = null_open;
    r->release = null_release;
    return r;
}

/* ============================================================================
 * CSR reader
 *
 * Reads each source node's run from the graph store's base, which keeps
 * adjacency in CSR (compressed sparse row) form: a node's neighbors, their
 * edge types, edge ids and directions sit side by side.  The reader filters
 * by direction and edge type and declines everything else (labels,
 * properties, WHERE predicates), so the caller can use it only for an
 * Expand that needs nothing but the topology.
 *
 * It walks the sources in order and emits every matching neighbor of
 * each.  It doesn't remove duplicates: two edges to one neighbor are two
 * rows, as they are in Cypher.
 * ============================================================================ */

typedef struct CsrIterState
{
    GraphReaderIter base;             /* must be first */

    const NeighborRequest *req;       /* the caller's; must outlive the iterator */
    int                    src_idx;   /* next source in req->src_ids */

    /*
     * The current source's run, from graph_store_get_raw_neighbors_full().
     * The arrays are borrowed and never freed here.  They point into the
     * mapped base, or, when the read merges pending changes or applies a
     * scope, into a copy in the current memory context.  Each lookup may
     * map a newer base first, so the arrays are read only until the next
     * source's lookup.
     */
    int64                 *neighbors; /* NULL when the base stores no neighbor
                                       * ids for the run; read through
                                       * GS_RUN_ID */
    int64                  run_base;  /* the run's first position in the base,
                                       * or -1 for a merged copy */
    int16                 *types;
    int64                 *edge_ids;
    int8                  *dirs;
    int32                  count;
    int32                  cursor;    /* next index to emit, in [0, count) */

    /* The requested edge types as the store's type ids, resolved at open. */
    int16                 *want_types;
    int                    want_type_count;
} CsrIterState;

static bool
csr_dir_matches(int8 stored_dir, GraphReaderDir wanted)
{
    /* The store records 0 for an edge leaving the source and 1 for an
     * edge arriving at it. */
    switch (wanted)
    {
        case GR_DIR_RIGHT: return stored_dir == 0;
        case GR_DIR_LEFT:  return stored_dir == 1;
        case GR_DIR_BOTH:  return true;
    }
    return false;
}

static bool
csr_type_matches(const CsrIterState *s, int16 type_id)
{
    int i;
    if (s->want_type_count == 0)
        return true;        /* no type named: every type matches */
    for (i = 0; i < s->want_type_count; i++)
        if (s->want_types[i] == type_id)
            return true;
    return false;
}

/* Load the run of the next source that has any neighbors.  Returns false
 * when no source is left. */
static bool
csr_advance_source(CsrIterState *s)
{
    while (s->src_idx < s->req->src_count)
    {
        int64 src = s->req->src_ids[s->src_idx];
        s->src_idx++;

        if (graph_store_get_raw_neighbors_full(src,
                                                &s->neighbors,
                                                &s->types,
                                                &s->edge_ids,
                                                &s->dirs,
                                                &s->count,
                                                &s->run_base))
        {
            s->cursor = 0;
            return true;
        }
    }
    return false;
}

static bool
csr_iter_next(GraphReaderIter *self, NeighborRow *out)
{
    CsrIterState *s = (CsrIterState *) self;

    for (;;)
    {
        if (s->cursor >= s->count)
        {
            if (!csr_advance_source(s))
                return false;
        }

        while (s->cursor < s->count)
        {
            int8  d  = s->dirs ? s->dirs[s->cursor] : 0;
            int16 ty = s->types ? s->types[s->cursor] : -1;

            if (csr_dir_matches(d, s->req->direction) &&
                csr_type_matches(s, ty))
            {
                out->neighbor_id   = GS_RUN_ID(s->neighbors, s->run_base, s->cursor);
                out->edge_id       = (s->edge_ids && s->req->need_edge_id)
                                     ? s->edge_ids[s->cursor] : 0;
                out->edge_type     = (ty >= 0)
                                     ? graph_store_get_edge_type_name(ty)
                                     : NULL;
                /* The base keeps no properties; csr_open declined any
                 * request that needs them. */
                out->edge_props    = NULL;
                out->dst_props     = NULL;
                s->cursor++;
                return true;
            }
            s->cursor++;
        }
    }
}

static void
csr_iter_close(GraphReaderIter *self)
{
    CsrIterState *s = (CsrIterState *) self;
    if (s->want_types)
        pfree(s->want_types);
    pfree(s);
}

static GraphReaderCaps
csr_caps(GraphReader *self pg_attribute_unused())
{
    /* The reader also filters by edge type, but no capability bit names
     * that, so it isn't advertised. */
    return GR_CAP_DIRECTION_RIGHT |
           GR_CAP_DIRECTION_LEFT  |
           GR_CAP_DIRECTION_BOTH;
}

static GraphReaderIter *
csr_open(GraphReader *self pg_attribute_unused(),
         const NeighborRequest *req)
{
    CsrIterState *s;
    int           i;

    if (req->need_edge_props || req->need_dst_props)
        return NULL;
    if (req->src_count == 0)
        return NULL;
    if (!graph_store_is_loaded())
        return NULL;

    s = (CsrIterState *) palloc0(sizeof(CsrIterState));
    s->base.next  = csr_iter_next;
    s->base.close = csr_iter_close;
    s->req     = req;
    s->src_idx = 0;
    s->cursor  = 0;
    s->count   = 0;

    /* A type the store has never seen resolves to -1, which matches no
     * edge, so asking for it returns no rows. */
    if (req->edge_type_count > 0)
    {
        s->want_types = (int16 *) palloc_extended(req->edge_type_count * sizeof(int16), MCXT_ALLOC_HUGE);
        for (i = 0; i < req->edge_type_count; i++)
            s->want_types[i] =
                graph_store_get_edge_type_id(req->edge_types[i]);
        s->want_type_count = req->edge_type_count;
    }

    return (GraphReaderIter *) s;
}

static void
csr_release(GraphReader *self)
{
    pfree(self);
}

GraphReader *
graph_reader_csr_new(void)
{
    GraphReader *r;

    if (!graph_store_is_loaded())
        return NULL;

    r = (GraphReader *) palloc(sizeof(GraphReader));
    r->caps = csr_caps;
    r->open_neighbors = csr_open;
    r->release = csr_release;
    return r;
}

/* ============================================================================
 * Heap reader
 *
 * Runs a SELECT against the pdb_edges view through an SPI cursor, 256
 * rows at a time, restricted to the request's graph and the statement's
 * scope.  It serves one shape: outgoing edges of exactly one type, from
 * any number of sources, without properties.
 * ============================================================================ */

typedef struct HeapIterState
{
    GraphReaderIter base;             /* must be first */

    Portal      portal;
    bool        portal_open;

    /* The batch SPI_cursor_fetch returned last. */
    SPITupleTable *tuptable;
    uint64         row_count;
    uint64         row_index;

    bool need_edge_id;

    /* The current row's edge type.  NeighborRow.edge_type points here, so
     * it's valid until the next call to next(). */
    char        edge_type_buf[NAMEDATALEN];
} HeapIterState;

static bool
heap_iter_next(GraphReaderIter *self, NeighborRow *out)
{
    HeapIterState *s = (HeapIterState *) self;
    bool        isnull;
    Datum       d;
    char       *type_str;

    if (s->row_index >= s->row_count)
    {
        if (!s->portal_open)
            return false;

        SPI_cursor_fetch(s->portal, true /* forward */, 256 /* batch */);
        s->tuptable  = SPI_tuptable;
        s->row_count = SPI_processed;
        s->row_index = 0;

        if (s->row_count == 0)
        {
            SPI_cursor_close(s->portal);
            s->portal_open = false;
            return false;
        }
    }

    /* The SELECT's columns: to_node, edge_type, edge_id. */
    d = SPI_getbinval(s->tuptable->vals[s->row_index],
                      s->tuptable->tupdesc, 1, &isnull);
    out->neighbor_id = isnull ? 0 : DatumGetInt64(d);

    type_str = SPI_getvalue(s->tuptable->vals[s->row_index],
                            s->tuptable->tupdesc, 2);
    if (type_str)
    {
        strncpy(s->edge_type_buf, type_str, sizeof(s->edge_type_buf) - 1);
        s->edge_type_buf[sizeof(s->edge_type_buf) - 1] = '\0';
        pfree(type_str);
        out->edge_type = s->edge_type_buf;
    }
    else
    {
        out->edge_type = NULL;
    }

    if (s->need_edge_id)
    {
        d = SPI_getbinval(s->tuptable->vals[s->row_index],
                          s->tuptable->tupdesc, 3, &isnull);
        out->edge_id = isnull ? 0 : DatumGetInt64(d);
    }
    else
        out->edge_id = 0;

    out->edge_props = NULL;
    out->dst_props  = NULL;

    s->row_index++;
    return true;
}

static void
heap_iter_close(GraphReaderIter *self)
{
    HeapIterState *s = (HeapIterState *) self;
    if (s->portal_open)
    {
        SPI_cursor_close(s->portal);
        s->portal_open = false;
    }
    pfree(s);
}

static GraphReaderCaps
heap_caps(GraphReader *self pg_attribute_unused())
{
    return GR_CAP_DIRECTION_RIGHT;
}

static GraphReaderIter *
heap_open(GraphReader *self pg_attribute_unused(),
          const NeighborRequest *req)
{
    HeapIterState *s;
    StringInfoData sql;
    Oid            argtypes[2];
    Datum          vals[2];
    Portal         portal;
    int            ret;
    int            i;
    char          *src_csv;

    if (req->direction != GR_DIR_RIGHT)
        return NULL;
    if (req->edge_type_count != 1)
        return NULL;
    if (req->src_count == 0)
        return NULL;
    if (req->need_edge_props || req->need_dst_props)
        return NULL;

    /* The source ids are integers, written into the SQL as literals. */
    initStringInfo(&sql);
    for (i = 0; i < req->src_count; i++)
    {
        if (i > 0)
            appendStringInfoChar(&sql, ',');
        appendStringInfo(&sql, "%lld", (long long) req->src_ids[i]);
    }
    src_csv = sql.data;

    /* The caller has connected to SPI: Expand runs inside a connection,
     * and the test function below opens one. */
    initStringInfo(&sql);
    appendStringInfo(&sql,
        "SELECT to_node, edge_type, edge_id "
        "FROM pdb_edges "
        "WHERE from_node IN (%s) AND edge_type = $2",
        src_csv);
    pdb_scope_clause(&sql, "pdb_edges", PDB_SCOPE_EDGE, req->graph_id);
    pfree(src_csv);

    argtypes[0] = INT4OID;
    argtypes[1] = TEXTOID;
    vals[0]     = Int32GetDatum(req->graph_id);
    vals[1]     = CStringGetTextDatum(req->edge_types[0]);

    portal = SPI_cursor_open_with_args("graph_reader_heap_iter",
                                        sql.data, 2, argtypes, vals,
                                        NULL, true /* read_only */, 0);
    pfree(sql.data);

    if (portal == NULL)
        return NULL;

    s = (HeapIterState *) palloc0(sizeof(HeapIterState));
    s->base.next   = heap_iter_next;
    s->base.close  = heap_iter_close;
    s->portal      = portal;
    s->portal_open = true;
    s->row_count   = 0;
    s->row_index   = 0;
    s->need_edge_id = req->need_edge_id;

    /* The first batch is fetched by the first call to next().  These two
     * lines do nothing. */
    ret = SPI_OK_SELECT;
    (void) ret;

    return (GraphReaderIter *) s;
}

static void
heap_release(GraphReader *self)
{
    pfree(self);
}

GraphReader *
graph_reader_heap_new(void)
{
    GraphReader *r = (GraphReader *) palloc(sizeof(GraphReader));
    r->caps = heap_caps;
    r->open_neighbors = heap_open;
    r->release = heap_release;
    return r;
}

/* ============================================================================
 * Overlay reader: the base plus the edges written since it was built
 *
 * The CSR reader sees only the base, so Expand can use it only while the
 * delta is empty.  The overlay reader answers the same request when the
 * delta holds changes.  It serves one shape: outgoing edges of one source
 * node, of one type or of any type, without properties.
 *
 * How it finds the recent edges depends on where pdb_edges_topology keeps
 * its rows (see "heap topology" in the contributor glossary):
 *
 *   - In the store, which is how the extension creates the table, the
 *     store holds every edge.  The reader opens a view under the
 *     statement's snapshot and emits the source's rows from it: the base
 *     with the delta's inserts and deletes applied.
 *
 *   - In a heap table, the reader emits the base's run through a CSR
 *     reader, then runs a SELECT for the source's edges whose xmin is
 *     newer than the base's build horizon.  The build guarantees that
 *     every edge with an xmin at or below the horizon is in the base, so
 *     the two parts together cover every edge.  An edge can be in both
 *     (its xmin is newer than the horizon, but it committed before the
 *     build), so the reader remembers each edge id it emits and skips a
 *     repeat.
 *
 * The constructor returns NULL when the store isn't loaded, or when the
 * base records no build horizon.  open_neighbors declines any other
 * shape.
 * ============================================================================ */

typedef struct OverlayIterState
{
    GraphReaderIter base;             /* must be first */

    /* Heap topology: the base's run, emitted first. */
    GraphReader     *csr_reader;
    GraphReaderIter *csr_iter;
    bool             csr_done;

    /* Heap topology: the SPI cursor over the edges newer than the horizon. */
    Portal           heap_portal;
    bool             heap_portal_open;
    SPITupleTable   *heap_tuptable;
    uint64           heap_row_count;
    uint64           heap_row_index;

    /* The edge ids emitted so far, so an edge found in both parts is
     * emitted once. */
    HTAB            *seen_edges;

    /* A copy of the request.  Its src_ids and edge_types still point into
     * the caller's request. */
    NeighborRequest  saved_req;
    int64            single_src;

    char             edge_type_buf[NAMEDATALEN];  /* the current heap row's type */

    /* Topology in the store: the source's rows from a view, which replace
     * both parts above. */
    bool             store_mode;
    GsDeltaView     *store_view;
    GsRow           *store_rows;
    int32            store_count;
    int32            store_pos;
    int16            store_want_type;   /* -1: any type */
} OverlayIterState;

typedef struct EdgeIdSeen { int64 edge_id; } EdgeIdSeen;

/* Fetch the next batch from the heap cursor.  Returns false when the
 * cursor has no rows left, and closes it. */
static bool
overlay_heap_fetch_batch(OverlayIterState *s)
{
    if (!s->heap_portal_open)
        return false;

    SPI_cursor_fetch(s->heap_portal, true /* forward */, 256);
    s->heap_tuptable  = SPI_tuptable;
    s->heap_row_count = SPI_processed;
    s->heap_row_index = 0;

    if (s->heap_row_count == 0)
    {
        SPI_cursor_close(s->heap_portal);
        s->heap_portal_open = false;
        return false;
    }
    return true;
}

/* Record an edge id as emitted.  Returns true the first time an id is
 * seen, so the caller emits the row, and false for a repeat. */
static bool
overlay_dedup_check_emit(OverlayIterState *s, int64 edge_id)
{
    bool found;

    /* 0 means the row carries no edge id.  Such a row can't be matched
     * against another, so it's always emitted. */
    if (edge_id == 0)
        return true;

    hash_search(s->seen_edges, &edge_id, HASH_ENTER, &found);
    return !found;
}

static bool
overlay_iter_next(GraphReaderIter *self, NeighborRow *out)
{
    OverlayIterState *s = (OverlayIterState *) self;
    bool isnull;
    Datum d;

    /* Heap topology, first part: the base's run, each edge id recorded. */
    while (!s->csr_done)
    {
        if (s->csr_iter && s->csr_iter->next(s->csr_iter, out))
        {
            (void) overlay_dedup_check_emit(s, out->edge_id);
            return true;
        }
        s->csr_done = true;
        if (s->csr_iter)
        {
            s->csr_iter->close(s->csr_iter);
            s->csr_iter = NULL;
        }
    }

    /* Topology in the store: the view's rows are the whole answer. */
    if (s->store_mode)
    {
        while (s->store_pos < s->store_count)
        {
            const GsRow *r = &s->store_rows[s->store_pos++];

            if (r->dir != 0)
                continue;                       /* outgoing edges only */
            if (s->store_want_type >= 0 && r->edge_type != s->store_want_type)
                continue;
            if (!overlay_dedup_check_emit(s, r->edge_id))
                continue;
            out->neighbor_id   = r->nbr;
            out->edge_id       = s->saved_req.need_edge_id ? r->edge_id : 0;
            out->edge_type     = (r->edge_type >= 0)
                                 ? graph_store_get_edge_type_name(r->edge_type)
                                 : NULL;
            out->edge_props    = NULL;
            out->dst_props     = NULL;
            return true;
        }
        return false;
    }

    /* Heap topology, second part: the edges newer than the horizon,
     * skipping any the base's run already emitted. */
    for (;;)
    {
        if (s->heap_row_index >= s->heap_row_count)
        {
            if (!overlay_heap_fetch_batch(s))
                return false;
        }

        while (s->heap_row_index < s->heap_row_count)
        {
            int64 nbr_id, edge_id;
            char *type_str;

            /* The SELECT's columns: to_node, edge_type, edge_id. */
            d = SPI_getbinval(s->heap_tuptable->vals[s->heap_row_index],
                              s->heap_tuptable->tupdesc, 1, &isnull);
            nbr_id = isnull ? 0 : DatumGetInt64(d);

            type_str = SPI_getvalue(s->heap_tuptable->vals[s->heap_row_index],
                                    s->heap_tuptable->tupdesc, 2);

            d = SPI_getbinval(s->heap_tuptable->vals[s->heap_row_index],
                              s->heap_tuptable->tupdesc, 3, &isnull);
            edge_id = isnull ? 0 : DatumGetInt64(d);

            s->heap_row_index++;

            if (!overlay_dedup_check_emit(s, edge_id))
            {
                if (type_str) pfree(type_str);
                continue;
            }

            out->neighbor_id = nbr_id;
            out->edge_id     = s->saved_req.need_edge_id ? edge_id : 0;

            if (type_str)
            {
                strncpy(s->edge_type_buf, type_str,
                        sizeof(s->edge_type_buf) - 1);
                s->edge_type_buf[sizeof(s->edge_type_buf) - 1] = '\0';
                pfree(type_str);
                out->edge_type = s->edge_type_buf;
            }
            else
            {
                out->edge_type = NULL;
            }

            out->edge_props    = NULL;
            out->dst_props     = NULL;
            return true;
        }
    }
}

static void
overlay_iter_close(GraphReaderIter *self)
{
    OverlayIterState *s = (OverlayIterState *) self;

    if (s->csr_iter)
    {
        s->csr_iter->close(s->csr_iter);
        s->csr_iter = NULL;
    }
    if (s->csr_reader)
    {
        s->csr_reader->release(s->csr_reader);
        s->csr_reader = NULL;
    }
    if (s->heap_portal_open)
    {
        SPI_cursor_close(s->heap_portal);
        s->heap_portal_open = false;
    }
    if (s->seen_edges)
    {
        hash_destroy(s->seen_edges);
        s->seen_edges = NULL;
    }
    if (s->store_rows)
        pfree(s->store_rows);
    if (s->store_view)
        graph_store_delta_view_close(s->store_view);
    pfree(s);
}

static GraphReaderCaps
overlay_caps(GraphReader *self pg_attribute_unused())
{
    return GR_CAP_DIRECTION_RIGHT;
}

static GraphReaderIter *
overlay_open(GraphReader *self pg_attribute_unused(),
             const NeighborRequest *req)
{
    OverlayIterState *s;
    StringInfoData    sql;
    Oid               argtypes[4];
    Datum             vals[4];
    char              nulls[4] = {' ', ' ', ' ', ' '};
    Portal            portal;
    HASHCTL           hash_ctl;
    TransactionId     horizon;

    if (req->direction != GR_DIR_RIGHT)
        return NULL;
    if (req->src_count != 1)
        return NULL;
    if (req->edge_type_count > 1)
        return NULL;
    if (req->need_edge_props || req->need_dst_props)
        return NULL;
    if (!graph_store_is_loaded())
        return NULL;

    horizon = graph_store_get_build_xid_horizon();
    if (!TransactionIdIsValid(horizon))
        return NULL;

    s = (OverlayIterState *) palloc0(sizeof(OverlayIterState));
    s->base.next  = overlay_iter_next;
    s->base.close = overlay_iter_close;
    s->saved_req  = *req;
    s->single_src = req->src_ids[0];

    if (!graph_store_topology_is_heap())
    {
        /* The store holds every edge, so the view of the source node under
         * the statement's snapshot is the whole answer: no CSR reader and
         * no heap cursor (the view's rows have no xmin to compare).  Edge
         * types resolve as in csr_open: a type the store doesn't know
         * matches nothing. */
        HASHCTL store_hash_ctl;

        memset(&store_hash_ctl, 0, sizeof(store_hash_ctl));
        store_hash_ctl.keysize   = sizeof(int64);
        store_hash_ctl.entrysize = sizeof(EdgeIdSeen);
        store_hash_ctl.hcxt      = CurrentMemoryContext;
        s->seen_edges = hash_create("overlay_seen_edges", 64, &store_hash_ctl,
                                    HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        s->store_mode = true;
        s->csr_done = true;
        s->store_want_type = -1;
        if (req->edge_type_count == 1)
        {
            s->store_want_type = graph_store_get_edge_type_id(req->edge_types[0]);
            if (s->store_want_type < 0)
                return (GraphReaderIter *) s;       /* no rows */
        }
        s->store_view  = graph_store_delta_view_open(GetActiveSnapshot());
        s->store_count = graph_store_rows_for_node(s->single_src, s->store_view,
                                                   &s->store_rows);
        return (GraphReaderIter *) s;
    }

    /* Heap topology.  The CSR reader can't decline here: the checks above
     * already declined every request it would.  If it did, the iterator
     * would emit only the recent edges, not the base's. */
    s->csr_reader = graph_reader_csr_new();
    if (s->csr_reader)
    {
        s->csr_iter = s->csr_reader->open_neighbors(s->csr_reader, req);
        if (s->csr_iter == NULL)
        {
            s->csr_reader->release(s->csr_reader);
            s->csr_reader = NULL;
        }
    }
    s->csr_done = (s->csr_iter == NULL);

    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize   = sizeof(int64);
    hash_ctl.entrysize = sizeof(EdgeIdSeen);
    hash_ctl.hcxt      = CurrentMemoryContext;
    s->seen_edges = hash_create("overlay_seen_edges", 64, &hash_ctl,
                                HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    /*
     * The edges newer than the horizon.  SQL can't compare an xid with an
     * integer, so xmin goes through text to bigint.  That order is right
     * until the database's transaction ids wrap around.
     *
     * xmin here is pdb_edges_topology's, set when the edge is created.
     * An edge's properties and weight live in pdb_edge_payload, so
     * updating them doesn't make the edge recent.
     */
    initStringInfo(&sql);
    if (req->edge_type_count == 1)
    {
        appendStringInfoString(&sql,
            "SELECT t.to_node, c.edge_type, t.edge_id "
            "FROM pdb_edges_topology t "
            "JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id "
            "WHERE t.from_node = $2 "
            "  AND c.edge_type = $3 "
            "  AND t.xmin::text::bigint > $4");
        pdb_scope_clause(&sql, "t", PDB_SCOPE_EDGE, req->graph_id);
        argtypes[0] = INT4OID;
        argtypes[1] = INT8OID;
        argtypes[2] = TEXTOID;
        argtypes[3] = INT8OID;
        vals[0] = Int32GetDatum(req->graph_id);
        vals[1] = Int64GetDatum(s->single_src);
        vals[2] = CStringGetTextDatum(req->edge_types[0]);
        vals[3] = Int64GetDatum((int64) horizon);
    }
    else
    {
        appendStringInfoString(&sql,
            "SELECT t.to_node, c.edge_type, t.edge_id "
            "FROM pdb_edges_topology t "
            "JOIN pdb_edge_type_counts c ON c.type_id = t.edge_type_id "
            "WHERE t.from_node = $2 "
            "  AND t.xmin::text::bigint > $3");
        pdb_scope_clause(&sql, "t", PDB_SCOPE_EDGE, req->graph_id);
        argtypes[0] = INT4OID;
        argtypes[1] = INT8OID;
        argtypes[2] = INT8OID;
        vals[0] = Int32GetDatum(req->graph_id);
        vals[1] = Int64GetDatum(s->single_src);
        vals[2] = Int64GetDatum((int64) horizon);
    }

    portal = SPI_cursor_open_with_args("graph_reader_overlay_iter",
                                       sql.data,
                                       (req->edge_type_count == 1) ? 4 : 3,
                                       argtypes, vals, nulls,
                                       true /* read_only */, 0);
    pfree(sql.data);

    /* SPI_cursor_open_with_args reports a failure as an error.  If it
     * ever returned NULL, the iterator would emit only the base's run and
     * miss the recent edges. */
    if (portal == NULL)
    {
        s->heap_portal_open = false;
    }
    else
    {
        s->heap_portal      = portal;
        s->heap_portal_open = true;
    }

    return (GraphReaderIter *) s;
}

static void
overlay_release(GraphReader *self)
{
    pfree(self);
}

GraphReader *
graph_reader_csr_overlay_new(void)
{
    GraphReader *r;

    if (!graph_store_is_loaded())
        return NULL;
    if (!TransactionIdIsValid(graph_store_get_build_xid_horizon()))
        return NULL;

    r = (GraphReader *) palloc(sizeof(GraphReader));
    r->caps = overlay_caps;
    r->open_neighbors = overlay_open;
    r->release = overlay_release;
    return r;
}

/* ============================================================================
 * SQL test functions
 *
 * Each builds one reader, opens it for a single source and an optional
 * edge type, and returns the rows.  test/sql/plexaridb_graph_reader.sql
 * and plexaridb_graph_reader_overlay.sql call them to check each reader on
 * its own.  How Expand combines the readers is checked by the Cypher
 * tests and the fast-path differential.
 * ============================================================================ */

PG_FUNCTION_INFO_V1(pdb_graph_reader_test_csr);
PG_FUNCTION_INFO_V1(pdb_graph_reader_test_heap);
PG_FUNCTION_INFO_V1(pdb_graph_reader_test_null);

/* Append every row the iterator emits to the tuplestore, as
 * (neighbor, edge_type). */
static void
drain_iter_to_tupstore(GraphReaderIter *iter,
                       Tuplestorestate *tupstore,
                       TupleDesc        tupdesc)
{
    NeighborRow row;
    Datum       values[2];
    bool        nulls[2];

    while (iter->next(iter, &row))
    {
        values[0] = Int64GetDatum(row.neighbor_id);
        nulls[0]  = false;

        if (row.edge_type)
        {
            values[1] = CStringGetTextDatum(row.edge_type);
            nulls[1]  = false;
        }
        else
        {
            values[1] = (Datum) 0;
            nulls[1]  = true;
        }

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }
}

/* A request for one source's outgoing edges in graph 1, of one type or of
 * any type when edge_type is NULL.  Allocated in the current memory
 * context, so it outlives an iterator opened on it in the same call. */
static NeighborRequest *
build_test_request(int64 src_id, const char *edge_type,
                   GraphReaderDir dir)
{
    NeighborRequest *req = palloc0(sizeof(NeighborRequest));
    int64 *src_arr = palloc(sizeof(int64));

    src_arr[0] = src_id;
    req->graph_id    = 1;
    req->src_ids     = src_arr;
    req->src_count   = 1;
    req->direction   = dir;

    if (edge_type)
    {
        const char **types = palloc(sizeof(char *));
        types[0] = pstrdup(edge_type);
        req->edge_types     = types;
        req->edge_type_count = 1;
    }

    return req;
}

/* pdb_graph_reader_test_csr(src bigint, edge_type text)
 *   returns setof (neighbor bigint, edge_type text)
 *
 * The CSR reader's rows for src's outgoing edges.  Returns no rows when
 * the store isn't loaded, so a test builds it first with
 * pdb_graph_store_build().  Raises an error instead when row security
 * restricts the caller on a graph table, or a Cypher statement's scope is
 * in force, because the store applies neither (gs_refuse_under_row_security). */
Datum
pdb_graph_reader_test_csr(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "src");
    ReturnSetInfo   *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc        tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext    per_query_ctx;
    MemoryContext    oldcontext;
    GraphReader     *reader;
    GraphReaderIter *iter;
    NeighborRequest *req;
    int64            src_id;
    char            *edge_type;

    gs_refuse_under_row_security();
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR, (errmsg("set-returning function called in wrong context")));
    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR, (errmsg("materialize mode required")));

    src_id    = PG_GETARG_INT64(0);
    edge_type = PG_ARGISNULL(1) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(1));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, 1, "neighbor",  INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "edge_type", TEXTOID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    reader = graph_reader_csr_new();
    if (reader == NULL)
    {
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();   /* the store isn't loaded: no rows */
    }

    req = build_test_request(src_id, edge_type, GR_DIR_RIGHT);
    iter = reader->open_neighbors(reader, req);
    if (iter != NULL)
    {
        drain_iter_to_tupstore(iter, tupstore, tupdesc);
        iter->close(iter);
    }
    reader->release(reader);

    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/* pdb_graph_reader_test_heap(src bigint, edge_type text)
 *   returns setof (neighbor bigint, edge_type text)
 *
 * The heap reader's rows for src's outgoing edges of edge_type. */
Datum
pdb_graph_reader_test_heap(PG_FUNCTION_ARGS)
{
    ReturnSetInfo   *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc        tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext    per_query_ctx;
    MemoryContext    oldcontext;
    GraphReader     *reader;
    GraphReaderIter *iter;
    NeighborRequest *req;
    int64            src_id;
    char            *edge_type;
    int              spi_ret;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR, (errmsg("set-returning function called in wrong context")));
    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR, (errmsg("materialize mode required")));

    src_id    = PG_GETARG_INT64(0);
    edge_type = text_to_cstring(PG_GETARG_TEXT_PP(1));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, 1, "neighbor",  INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "edge_type", TEXTOID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    /* The heap reader runs its SELECT through SPI. */
    spi_ret = SPI_connect();
    if (spi_ret != SPI_OK_CONNECT)
        ereport(ERROR, (errmsg("SPI_connect failed: %d", spi_ret)));

    reader = graph_reader_heap_new();
    req    = build_test_request(src_id, edge_type, GR_DIR_RIGHT);
    iter   = reader->open_neighbors(reader, req);
    if (iter != NULL)
    {
        drain_iter_to_tupstore(iter, tupstore, tupdesc);
        iter->close(iter);
    }
    reader->release(reader);

    SPI_finish();

    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/* pdb_graph_reader_test_overlay(src bigint, edge_type text)
 *   returns setof (neighbor bigint, edge_type text, edge_id bigint)
 *
 * The overlay reader's rows for src's outgoing edges, of edge_type or of
 * any type when it's NULL.  Returns no rows when the store isn't loaded
 * or its base records no build horizon.  Raises an error under row
 * security or a statement's scope, as pdb_graph_reader_test_csr does. */
PG_FUNCTION_INFO_V1(pdb_graph_reader_test_overlay);
Datum
pdb_graph_reader_test_overlay(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "src");
    ReturnSetInfo   *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc        tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext    per_query_ctx;
    MemoryContext    oldcontext;
    GraphReader     *reader;
    GraphReaderIter *iter;
    NeighborRequest *req;
    int64            src_id;
    char            *edge_type;
    int              spi_ret;
    NeighborRow      row;
    Datum            vals[3];
    bool             nulls[3];

    gs_refuse_under_row_security();
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR, (errmsg("set-returning function called in wrong context")));
    if (!(rsinfo->allowedModes & SFRM_Materialize))
        ereport(ERROR, (errmsg("materialize mode required")));

    src_id    = PG_GETARG_INT64(0);
    edge_type = PG_ARGISNULL(1) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(1));

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, 1, "neighbor",  INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, 2, "edge_type", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, 3, "edge_id",   INT8OID, -1, 0);

    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->returnMode = SFRM_Materialize;
    rsinfo->setResult  = tupstore;
    rsinfo->setDesc    = tupdesc;

    MemoryContextSwitchTo(oldcontext);

    spi_ret = SPI_connect();
    if (spi_ret != SPI_OK_CONNECT)
        ereport(ERROR, (errmsg("SPI_connect failed: %d", spi_ret)));

    reader = graph_reader_csr_overlay_new();
    if (reader == NULL)
    {
        SPI_finish();
        PDB_TUPLESTORE_DONESTORING(tupstore);
        PG_RETURN_VOID();
    }

    req = build_test_request(src_id, edge_type, GR_DIR_RIGHT);
    req->need_edge_id = true;
    iter = reader->open_neighbors(reader, req);
    if (iter != NULL)
    {
        while (iter->next(iter, &row))
        {
            memset(nulls, 0, sizeof(nulls));
            vals[0] = Int64GetDatum(row.neighbor_id);
            if (row.edge_type != NULL)
                vals[1] = CStringGetTextDatum(row.edge_type);
            else
                nulls[1] = true;
            vals[2] = Int64GetDatum(row.edge_id);
            tuplestore_putvalues(tupstore, tupdesc, vals, nulls);
        }
        iter->close(iter);
    }
    reader->release(reader);

    SPI_finish();

    PDB_TUPLESTORE_DONESTORING(tupstore);
    PG_RETURN_VOID();
}

/* pdb_graph_reader_test_null() returns boolean
 *
 * True when the null reader keeps its contract: no capabilities, every
 * request declined, and release() frees it. */
Datum
pdb_graph_reader_test_null(PG_FUNCTION_ARGS)
{
    GraphReader     *reader;
    GraphReaderIter *iter;
    NeighborRequest  req;
    int64            src_arr[1] = {0};

    reader = graph_reader_null_new();
    if (reader == NULL)
        PG_RETURN_BOOL(false);

    if (reader->caps(reader) != 0)
    {
        reader->release(reader);
        PG_RETURN_BOOL(false);
    }

    memset(&req, 0, sizeof(req));
    req.graph_id  = 1;
    req.src_ids   = src_arr;
    req.src_count = 1;
    req.direction = GR_DIR_RIGHT;

    iter = reader->open_neighbors(reader, &req);
    if (iter != NULL)
    {
        iter->close(iter);
        reader->release(reader);
        PG_RETURN_BOOL(false);
    }

    reader->release(reader);
    PG_RETURN_BOOL(true);
}
