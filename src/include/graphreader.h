/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graphreader.h — read a node's neighbors one row at a time
 *
 * A GraphReader gives Cypher's Expand the neighbors of a set of source
 * nodes as a stream of rows: the caller asks what the reader can do
 * (caps), opens an iterator for a request, calls next() until it returns
 * false, and closes the iterator.  A reader that can't answer a request
 * exactly declines it by returning NULL from open_neighbors, and the
 * caller reads the neighbors another way.
 *
 * graph_reader.c holds four readers, described at their constructors
 * below: the CSR (compressed sparse row) reader and the overlay reader,
 * which Expand uses, and the heap and null readers, which only the SQL
 * test functions use.
 *
 * GraphView (graphview.h) reads the same store for graph algorithms, a
 * whole neighbor array at a time; GraphReader is for operators that
 * consume rows.
 */

#ifndef GRAPHREADER_H
#define GRAPHREADER_H

#include "postgres.h"
#include "utils/jsonb.h"

/* Which of a source node's edges to follow.  The values match CypherRelDir,
 * declared again here so this header doesn't include cypher_plan.h. */
typedef enum GraphReaderDir
{
    GR_DIR_RIGHT = 0,    /* edges leaving the source: (src)-->(dst) */
    GR_DIR_LEFT  = 1,    /* edges arriving at it: (src)<--(dst) */
    GR_DIR_BOTH  = 2     /* both: (src)--(dst) */
} GraphReaderDir;

/* What a reader can filter on, as bits caps() ORs together.  A reader that
 * sets a bit must apply the matching part of every request.  A reader that
 * doesn't apply a filter must leave its bit clear, so a caller never
 * relies on a filter that wasn't applied.
 *
 * Today the readers set direction bits only.  The bits from
 * GR_CAP_LABEL_FILTER on are named for filters no reader applies yet. */
typedef enum GraphReaderCaps
{
    GR_CAP_DIRECTION_RIGHT = 1 << 0,
    GR_CAP_DIRECTION_LEFT  = 1 << 1,
    GR_CAP_DIRECTION_BOTH  = 1 << 2,
    GR_CAP_LABEL_FILTER    = 1 << 3,  /* a label on the neighbor */
    GR_CAP_INDEXED_PROP    = 1 << 4,  /* WHERE on an indexed property */
    GR_CAP_INLINE_PROP     = 1 << 5,  /* a pattern's {key: value} */
    GR_CAP_PUSHED_WHERE    = 1 << 6,  /* any WHERE predicate */
    GR_CAP_CLOSURE         = 1 << 7,  /* a neighbor the query already bound */
    GR_CAP_LIMIT           = 1 << 8,
} GraphReaderCaps;

/* What one open_neighbors call asks for.  The caller owns it and keeps it,
 * with the arrays it points to, until the iterator is closed: an iterator
 * may read the request on every call to next(). */
typedef struct NeighborRequest
{
    int32           graph_id;        /* the graph the statement reads; the
                                      * readers that run SQL restrict rows
                                      * to it */
    const int64    *src_ids;         /* source node ids, without duplicates */
    int             src_count;
    GraphReaderDir  direction;

    /* The edge types to follow.  None (NULL, or a count of 0) means every
     * type. */
    const char    **edge_types;
    int             edge_type_count;

    /* What each row must carry.  A reader may leave out what the caller
     * didn't ask for.  Every reader sets neighbor_id, and sets edge_type
     * whenever it knows the edge's type. */
    bool            need_edge_id;
    bool            need_edge_props;
    bool            need_dst_props;

    /* A row limit.  Only a reader that sets GR_CAP_LIMIT applies it, and
     * none does yet, so the caller enforces its own limit. */
    int64           limit;
} NeighborRequest;

/* One neighbor, as next() returns it.  Its pointers are valid only until
 * the next call to next(), so a caller that keeps a value copies it. */
typedef struct NeighborRow
{
    int64       neighbor_id;
    int64       edge_id;             /* 0 unless need_edge_id */
    const char *edge_type;           /* NULL when the reader doesn't know
                                      * the edge's type */
    Jsonb      *edge_props;          /* NULL unless need_edge_props */
    Jsonb      *dst_props;           /* NULL unless need_dst_props */
} NeighborRow;

/* Each reader defines its own iterator struct, which starts with a
 * GraphReaderIter. */
typedef struct GraphReaderIter GraphReaderIter;
typedef struct GraphReader     GraphReader;

/* An open iterator, used through its two function pointers. */
struct GraphReaderIter
{
    /* Write the next row into *out and return true, or return false when
     * there are no more rows.  The iterator doesn't keep out. */
    bool (*next)(GraphReaderIter *self, NeighborRow *out);

    /* Free the iterator and anything it holds open (an SPI cursor, a view
     * of the store).  Call it once for every iterator opened.  Expand
     * calls it after the last row; when an error ends the statement
     * first, the transaction's cleanup frees the iterator's memory and
     * cursor instead. */
    void (*close)(GraphReaderIter *self);
};

/* A reader.  Expand creates one for each read and releases it after. */
struct GraphReader
{
    /* The filters this reader applies (GraphReaderCaps).  A caller can
     * check them before opening; open_neighbors checks the request
     * itself either way and declines what the reader can't answer. */
    GraphReaderCaps (*caps)(GraphReader *self);

    /* Open an iterator for the request, allocated in the current memory
     * context.  Returns NULL when this reader can't answer the request
     * exactly, and the caller then reads the neighbors another way.  The
     * caller closes the returned iterator with close(). */
    GraphReaderIter *(*open_neighbors)(GraphReader *self,
                                       const NeighborRequest *req);

    /* Free the reader.  A reader holds no state of its own; its iterators
     * hold the cursors and views. */
    void (*release)(GraphReader *self);
};

/* Each constructor returns a reader allocated in the current memory
 * context, or NULL when the reader can't work at all right now. */

/* The CSR reader reads each source's run from the store's base, so it sees
 * no change made since the base was built: Expand uses it only while the
 * delta is empty.  It follows any direction and filters by edge type, and
 * declines a request that needs properties.  Returns NULL when the store
 * isn't loaded. */
extern GraphReader *graph_reader_csr_new(void);

/* The heap reader runs a SELECT against pdb_edges through SPI, so it sees
 * what SQL sees and applies the statement's scope.  It answers outgoing
 * edges of exactly one type, from any number of sources, without
 * properties, and declines anything else.  The caller must be connected to
 * SPI.  Only pdb_graph_reader_test_heap() uses it. */
extern GraphReader *graph_reader_heap_new(void);

/* The overlay reader answers what the CSR reader does, plus the edges
 * written since the base was built, so Expand can use it while the delta
 * holds changes.  It answers outgoing edges of one source, of one type or
 * of every type, without properties, and declines anything else.
 *
 * When pdb_edges_topology is in the store, as the extension creates it,
 * the rows come from a view of the store under the statement's snapshot.
 * When the table is a heap, the base's run comes first, then a SELECT for
 * the edges newer than the base's build horizon, with each edge id
 * emitted once (graph_reader.c explains why an edge can appear in both).
 * That SELECT runs through SPI, so the caller must be connected.
 *
 * Returns NULL when the store isn't loaded, or when its base records no
 * build horizon. */
extern GraphReader *graph_reader_csr_overlay_new(void);

/* The null reader advertises nothing and declines every request.  Only
 * pdb_graph_reader_test_null() uses it, to check that contract. */
extern GraphReader *graph_reader_null_new(void);

#endif /* GRAPHREADER_H */
