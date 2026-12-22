/* Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * pdb_graph_segment.h — the on-disk format of fold segments
 *
 * A fold moves committed delta entries out of shared memory.  A minor fold,
 * which runs only with plexaridb.segmented_store on, writes them to a
 * segment file beside the base instead of rewriting the base, and reads
 * then merge the base with the open segments.  A segment is a sorted,
 * sparse CSR of its own: the distinct nodes that own entries, each owner's
 * run of directed entries, and a bloom filter over the owners.  The filter
 * is required: a segment covers a small fraction of the nodes, so nearly
 * every probe misses, and without the filter each miss would pay a
 * cache-missing binary search in every segment.
 *
 * Entries are directed, two per delta edge (owner = source with dir 0,
 * owner = target with dir 1), matching the base's layout, which stores
 * each edge at both endpoints, so a merged read touches one run per source
 * per node.  An owner's run keeps the journal's order and its operations
 * apply in that order, so deleting an edge id and adding it again
 * survives the round trip.
 */
#ifndef PDB_GRAPH_SEGMENT_H
#define PDB_GRAPH_SEGMENT_H

#include "postgres.h"

/* One directed entry as stored on disk: 32 bytes, padded explicitly. */
typedef struct GsSegEntry
{
    int64   neighbor;
    int64   edge_id;
    int16   edge_type;      /* edge type registry id; -1 when unresolved */
    int8    dir;            /* 0 = owner->neighbor, 1 = neighbor->owner */
    int8    op;             /* DELTA_OP_ADD / DELTA_OP_DEL (graph_store.c) */
    int32   graph_id;       /* the graph the edge was written in */
    int8    in_default;     /* whether the edge is in the default graph */
    int8    pad1;
    int16   pad2;
    int32   pad;            /* keeps the entry 32 bytes; writers zero it */
} GsSegEntry;

/* The base a segment was written over, and the journal position it reaches.
 * A segment is read only beside that base: over another one, its entries
 * would bring back what a later build took out.  The build id tells one
 * base from every other; the counts stand in for it where the base carries
 * none (0), as a base of an older format may, and where the segment is of the
 * version before it named one (GsSegment.names_base). */
typedef struct GsSegFingerprint
{
    int32   base_node_count;
    uint32 base_build_id;
    int64   base_total_neighbors;
    int64   base_sum_degree_squared;
    uint32  journal_seq;        /* the journal position this fold consumed
                                 * up to; replay starts after the newest
                                 * valid segment's position, so a folded
                                 * entry is never applied twice */
    uint32  journal_reserved;
    int64   journal_offset;
} GsSegFingerprint;

/* An open (mmap'd) segment. */
typedef struct GsSegment
{
    void       *map;
    size_t      map_size;
    int64       entry_count;
    int64       node_count;
    const int64 *nodes;         /* sorted distinct owners */
    const int64 *offs;          /* node_count + 1 */
    const GsSegEntry *entries;  /* entry_count */
    const uint64 *bloom;
    uint64      bloom_mask;     /* the filter's bit count minus 1 */
    GsSegFingerprint fp;
    bool names_base; /* fp.base_build_id is recorded */
} GsSegment;

/* What the writer takes: one directed entry with its owner. */
typedef struct GsSegInput
{
    int64       node;           /* owner */
    GsSegEntry  e;
} GsSegInput;

extern void gs_segment_write(const char *path, GsSegInput *in, int64 n,
                             const GsSegFingerprint *fp);
extern bool gs_segment_open(const char *path, GsSegment *seg);
extern void gs_segment_close(GsSegment *seg);
/* Set *start and *end to the bounds of node's run, as indices into
 * seg->entries.  Returns false when the node has no run; the bloom filter
 * screens the node before the binary search. */
extern bool gs_segment_lookup(const GsSegment *seg, int64 node,
                              int64 *start, int64 *end);

#endif
