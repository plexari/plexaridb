/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * graphview.h — the interface graph algorithms read a graph through
 *
 * A GraphView is an opaque handle that keeps graph algorithms apart from
 * where the graph is kept.  An algorithm calls the graphview_* functions on
 * a GraphView, and the view dispatches to its implementation: the graph
 * store for the current graph (graphview_default), a projection file
 * (graphview_projection), a property filter over another view
 * (graphview_property_filter), or a graph read through SQL
 * (graph_analytics.c).  GraphReader (graphreader.h) reads the same store a
 * row at a time for Cypher operators; a GraphView hands over whole
 * neighbor arrays.
 *
 * One algorithm implementation thus serves every source, a view over a
 * subset of another view is cheap to build, and a neighbor read costs one
 * indirect call.  The default view is per database: it reads the store of
 * MyDatabaseId.
 *
 * Lifetime:
 *   - Views are made for one query or algorithm call, allocated in
 *     CurrentMemoryContext.
 *   - The default view is a static per-backend object, so it costs no
 *     allocation.  After a write since the last build it is instead a view
 *     of the store under the caller's snapshot, kept with that snapshot's
 *     graph until the transaction ends.
 *   - The projection and filter views have constructors that may do work
 *     (map a file, compute a node allowlist); they are freed when their
 *     memory context is reset or deleted.
 *
 * What the interface leaves out:
 *   - Edge weights.  The algorithms here are unweighted; weighted
 *     variants read pdb_edges directly through SPI.
 *   - A directed read in every view.  get_neighbors is undirected: it
 *     returns both directions without saying which is which.
 *     get_directed_neighbors gives one direction, and only the default
 *     view and its snapshot form implement it.
 *   - Streaming iterators.  graphview_get_neighbors returns a palloc'd
 *     array.
 */
#ifndef PLEXARIDB_GRAPHVIEW_H
#define PLEXARIDB_GRAPHVIEW_H

#include "postgres.h"

/* Forward declarations. */
typedef struct GraphView GraphView;

/*
 * The operations every view implements.
 *
 * Conventions:
 *   - Node ids are int64, the width of pdb_nodes.node_id; counts and
 *     array positions are int32.
 *   - Returned arrays are palloc'd in CurrentMemoryContext, and the caller
 *     pfrees them.  An implementation may instead return a pointer into
 *     shared memory only when the array is read-only and stays unchanged
 *     for the GraphView's life.  The default view copies out of the mapped
 *     store.
 *   - When there is no graph to read (not loaded, not initialized), an
 *     operation returns NULL with *count = 0, and the caller reads through
 *     SPI instead.
 */
typedef struct GraphViewOps {
    /* The number of nodes visible in this view. */
    int32       (*node_count)(const GraphView *gv);

    /* Every node id, in no particular order, with *count set to the
     * length; NULL when there are none. */
    int64      *(*get_all_nodes)(const GraphView *gv, int32 *count);

    /* node_id's neighbors over the view's adjacency, which for the default
     * view is undirected (both directions), with *count set to the length;
     * NULL when there are none. */
    int64      *(*get_neighbors)(const GraphView *gv, int64 node_id, int32 *count);

    /* node_id's neighbors over edges of any of the type_count types in
     * type_ids (one type means "only edges of this exact type"), with
     * *count set to the length; NULL when there are none. */
    int64      *(*get_typed_neighbors)(const GraphView *gv, int64 node_id,
                                       const int16 *type_ids, int type_count,
                                       int32 *count);

    /* Resolve an edge type name to its int16 type id, or -1 when unknown. */
    int16       (*get_edge_type_id)(const GraphView *gv, const char *type_name);

    /* The total number of neighbor entries: the sum of the degrees, which
     * for an undirected view is twice the edge count. */
    int64       (*total_neighbors)(const GraphView *gv);

    /* The view's name, for debugging. */
    const char *(*name)(const GraphView *gv);

    /* Optional cleanup, NULL when the view owns no allocated state; called
     * when the view is freed (graphview_drop). */
    void        (*destroy)(GraphView *gv);

    /* node_id's neighbors in one direction: want_dir 0 gives the targets
     * of its outgoing edges, 1 the sources of its incoming ones.  Sets
     * *count to the length and returns NULL when there are none; sets
     * *count to -1 when the view cannot answer, and the caller then reads
     * through SQL.  Optional: NULL in a view that cannot tell directions
     * apart, which must not answer with get_neighbors instead. */
    int64      *(*get_directed_neighbors)(const GraphView *gv, int64 node_id,
                                          int8 want_dir, int32 *count);
} GraphViewOps;

struct GraphView {
    const GraphViewOps *ops;
    void               *state;      /* the implementation's own state */
};

/* ============================================================================
 * The functions algorithms call, one per operation.
 * ============================================================================ */

static inline int32
graphview_node_count(const GraphView *gv)
{
    return gv->ops->node_count(gv);
}

static inline int64 *
graphview_get_all_nodes(const GraphView *gv, int32 *count)
{
    return gv->ops->get_all_nodes(gv, count);
}

static inline int64 *
graphview_get_neighbors(const GraphView *gv, int64 node_id, int32 *count)
{
    return gv->ops->get_neighbors(gv, node_id, count);
}

/* The neighbors of node_id as a set: ascending, each once.  A run holds one
 * entry per relationship, so parallel and reciprocal relationships repeat a
 * neighbor; an algorithm whose SQL path reads DISTINCT neighbors reads this,
 * and scripts/check-distinct-neighbors.sh holds them to it. */
extern int64 *graphview_get_distinct_neighbors(const GraphView *gv, int64 node_id,
                                               int32 *count);

/* One relationship, as two indexes into a node list: a <= b from the
 * undirected readers, the source a and the target b from the directed one. */
typedef struct GraphPair
{
    int32   a;
    int32   b;
} GraphPair;

/*
 * The graph as a sorted node list and its undirected pairs, the same arrays
 * whether read from the store or through SQL: ids ascending, and each pair
 * once, lowest first, however many parallel or reciprocal relationships it
 * has.  A greedy algorithm's answer depends on the order it meets the graph
 * in, so one that reads these answers alike on both paths.  gv is what
 * graphview_default() returned, NULL for the SQL path, and both calls take
 * the same one.  self_pairs keeps a node's relationship to itself, which
 * only a cover algorithm has to answer for.  Both arrays are palloc'd in the
 * current memory context.
 */
extern int64 *graphview_sorted_nodes(const GraphView *gv, int32 *count);
extern GraphPair *graphview_undirected_pairs(const GraphView *gv, const int64 *node_ids,
                                             int32 node_count, bool self_pairs,
                                             int32 *count);

/*
 * The undirected multigraph the same way: every relationship once, as a pair
 * of indexes into node_ids with a <= b, in ascending (a, b) order -- a
 * relationship repeated, or one of an antiparallel pair, is its own pair, and
 * a self-loop is one pair (a, a).  A node's degree over these pairs counts
 * each relationship at both ends and a self-loop twice, as the store's
 * neighbour lists do.  Relationships with an end outside node_ids are left
 * out.  gv and the arrays are as for graphview_undirected_pairs.
 */
extern GraphPair *graphview_undirected_multipairs(const GraphView *gv, const int64 *node_ids,
                                                  int32 node_count, int32 *count);

/*
 * Each node's degree in that multigraph, for the nodes of
 * graphview_sorted_nodes (returned in *node_ids, *node_count of them): every
 * relationship counts at both ends and a self-loop twice.  The same on both
 * paths.  Both arrays are palloc'd in the current memory context.
 */
extern int32 *graphview_multigraph_degrees(const GraphView *gv, int64 **node_ids,
                                           int32 *node_count);

/*
 * The directed multigraph the same way: every relationship once, as the
 * pair (source, target) of indexes into node_ids, in ascending (a, b) order;
 * a repeated relationship is its own pair and a self-loop is one pair
 * (a, a).  A view with no directed read gives the SQL path's answer.
 * Relationships with an end outside node_ids are left out.  gv and the
 * arrays are as for graphview_undirected_pairs.
 */
extern GraphPair *graphview_directed_pairs(const GraphView *gv, const int64 *node_ids,
                                           int32 node_count, int32 *count);

/* Which way an algorithm follows a relationship. */
typedef enum GraphDirection
{
    GRAPH_DIR_OUTGOING,         /* from its source to its target */
    GRAPH_DIR_INCOMING,         /* from its target to its source */
    GRAPH_DIR_BOTH              /* both ways */
} GraphDirection;

/* 'outgoing' (or 'out'), 'incoming' (or 'in') or 'both', in any letter
 * case (pdb_direction_cstring); anything else is an error. */
extern GraphDirection graphview_parse_direction(const char *direction);

/*
 * The relationships as an algorithm following them in one direction meets
 * them: each as the pair (from, to) of indexes into node_ids, in ascending
 * (a, b) order.  Outgoing gives graphview_directed_pairs; incoming each pair
 * reversed; both each relationship in both directions.  A self-loop is one
 * pair in every direction.  The same on both paths.
 */
extern GraphPair *graphview_oriented_pairs(const GraphView *gv, const int64 *node_ids,
                                           int32 node_count, GraphDirection direction,
                                           int32 *count);

/* One direction's neighbours, or NULL with *count = -1 when the view has
 * no directed read or cannot answer; the caller then takes its SQL path. */
static inline int64 *
graphview_get_directed_neighbors(const GraphView *gv, int64 node_id,
                                 int8 want_dir, int32 *count)
{
    if (gv->ops->get_directed_neighbors == NULL)
    {
        *count = -1;
        return NULL;
    }
    return gv->ops->get_directed_neighbors(gv, node_id, want_dir, count);
}

static inline int64 *
graphview_get_typed_neighbors(const GraphView *gv, int64 node_id,
                              const int16 *type_ids, int type_count,
                              int32 *count)
{
    return gv->ops->get_typed_neighbors(gv, node_id, type_ids, type_count, count);
}

static inline int16
graphview_get_edge_type_id(const GraphView *gv, const char *type_name)
{
    return gv->ops->get_edge_type_id(gv, type_name);
}

static inline int64
graphview_total_neighbors(const GraphView *gv)
{
    return gv->ops->total_neighbors(gv);
}

static inline const char *
graphview_name(const GraphView *gv)
{
    return gv->ops->name(gv);
}

extern void graphview_drop(GraphView *gv);

/* ============================================================================
 * Constructors.
 * ============================================================================ */

/*
 * graphview_default — the view of the graph store for the current graph
 * (whatever plexaridb.current_graph is set to).
 *
 * When the base alone answers the caller's snapshot, this returns a static
 * view with no allocation.  After a write since the build it returns a view
 * of the store under the caller's snapshot, valid until the transaction
 * ends.  It returns NULL when row security restricts the caller (the store
 * holds every row, so the SQL path must apply the policies) or when the
 * store cannot answer the snapshot at all; the algorithm then reads
 * through SPI.
 */
extern GraphView *graphview_default(void);

/*
 * graphview_for_caller — the view of the store a restricted caller's
 * policies admit, from that caller's masks (GsMasks, plexaridb.h; built by
 * gs_visibility_masks inside algo_under_row_security, its only source).
 * The base alone, its admitted nodes in ascending id and, of each, the
 * admitted relationships' entries as the default view reads them, in both
 * directions or one, of any type or some.  A node not admitted has no
 * neighbours, as the SQL form finds none for it.  It is the masks' only
 * view: built in the current memory context and valid while the masks are.
 */
struct GsMasks;
extern GraphView *graphview_for_caller(struct GsMasks *m);

/*
 * graphview_projection — a view of one of the caller's named projections,
 * the files projection_store.h describes.
 *
 * The projection must already exist (built by pdb_projection_create() or
 * pdb_mem_project()).  Returns NULL when the caller has no projection of
 * this name; the caller then builds it first or falls back to
 * graphview_default().
 *
 * The view reads the one projection file it found when made, and is valid
 * only until the transaction that made it ends: its CSR handle points into
 * a mapping kept that long.
 *
 * The returned view is allocated in CurrentMemoryContext and freed by
 * graphview_drop() (or automatically when the context is reset).
 */
extern GraphView *graphview_projection(const char *name);

/*
 * graphview_property_filter — a view that filters another view's nodes
 * and edges by a predicate written in jsonb.
 *
 * The predicate language, a syntax tree in jsonb:
 *
 *   leaf:
 *     {"property": "<name>", "op": "=|!=|<|<=|>|>=|in", "value": <val>}
 *     {"label": "<label>"}            shorthand for has-label
 *     {"edge_type": "<type>"}         applies only to edge predicates
 *   compound:
 *     {"and": [<pred>, ...]}
 *     {"or":  [<pred>, ...]}
 *     {"not": <pred>}
 *
 * The configuration, in jsonb:
 *   {"node": <node-pred>, "edge": <edge-pred>}    -- either may be omitted
 *
 * The node predicate is applied when the view is made: an SPI scan
 * computes the allowed nodes as a sorted int64 array, intersected with the
 * base view's nodes.  The edge predicate is applied on each neighbor read.
 *
 * The base view is borrowed, not owned: the caller keeps it alive and must
 * not drop it before this view.  A NULL base means graphview_default().
 *
 * Raises an error on a malformed configuration, and returns NULL when the
 * base view is unavailable.  The view is allocated in CurrentMemoryContext.
 */
struct Jsonb; /* declared here so this header need not include utils/jsonb.h */
extern GraphView *graphview_property_filter(GraphView *base,
                                             struct Jsonb *config);

#endif /* PLEXARIDB_GRAPHVIEW_H */
