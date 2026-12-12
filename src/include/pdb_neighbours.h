/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pdb_neighbours.h -- an algorithm's neighbour reads on the SQL path
 *
 * When the store cannot answer (a named graph, row security, no built
 * store, a weighted read), an algorithm reads neighbours from pdb_edges
 * through SPI.  Building and planning a query for each node visited would
 * cost a plan per node, so a neighbour source answers the same reads in one
 * of two ways:
 *
 *   PDB_NBR_WHOLE  reads the scope's whole graph once, on the first read,
 *                  and serves every list from memory: for algorithms that
 *                  visit every node (k-core, colouring, centralities, sorts)
 *   PDB_NBR_KEYED  runs one keyed read per node on a generic plan prepared
 *                  once for each direction: for walks from a source that
 *                  may stop after a few nodes (shortest paths, eccentricity)
 *
 * Both answer the current graph's scope as pdb_scope_join applies it, under
 * the caller's row security.  A list is distinct and ascending by neighbour
 * id; a weighted list is distinct by (neighbour, weight), so parallel edges
 * of different weights each appear, as SELECT DISTINCT neighbor, weight
 * would return them.  The caller opens, reads and closes a source under one
 * SPI connection.
 */
#ifndef PDB_NEIGHBOURS_H
#define PDB_NEIGHBOURS_H

#include "postgres.h"

/* Which neighbours a node's list holds. */
typedef enum PdbAdjMode
{
    PDB_ADJ_OUT,                /* its targets */
    PDB_ADJ_IN,                 /* its sources */
    PDB_ADJ_BOTH                /* both: the undirected graph */
} PdbAdjMode;

typedef enum PdbNbrStrategy
{
    PDB_NBR_WHOLE,
    PDB_NBR_KEYED
} PdbNbrStrategy;

typedef struct PdbNbrSource PdbNbrSource;

/* Return the mode for a pair of direction flags, at least one of them
 * true. */
extern PdbAdjMode pdb_adj_mode(bool outgoing, bool incoming);

/* Open a neighbour source.  `weighted` reads each edge's weight column
 * (NULL read as 1) and is valid only with PDB_NBR_KEYED; any other
 * strategy raises an error. */
extern PdbNbrSource *pdb_nbr_open(PdbAdjMode mode, bool weighted, PdbNbrStrategy strategy);

/*
 * A keyed source whose weight is weight_sql, an SQL expression over the edge
 * (alias e, or its bare columns) read as float8.  The caller builds the
 * expression from trusted parts: it is planned as written.
 */
extern PdbNbrSource *pdb_nbr_open_weight_expr(PdbAdjMode mode, const char *weight_sql);

/*
 * Return the number of node_id's neighbours, with their ids in *ids and,
 * when the source is weighted and weights is not NULL, their weights in
 * *weights.  Both arrays are palloc'd in the current memory context, and
 * are NULL when the count is 0.
 */
extern int32 pdb_nbr_get(PdbNbrSource *src, int64 node_id, int64 **ids, float8 **weights);

extern void pdb_nbr_close(PdbNbrSource *src);

/*
 * Finds a node id's index in a caller's array by binary search of a sorted
 * copy, rather than a pass over the array: a pass per neighbour would make
 * a walk over the graph quadratic.  A repeated id resolves to its first
 * index, and an id not in the array to -1.  The index is allocated in the
 * current memory context.
 */
typedef struct PdbIdIndex PdbIdIndex;

extern PdbIdIndex *pdb_id_index_build(const int64 *ids, int32 count);
extern int32 pdb_id_index_find(const PdbIdIndex *index, int64 id);
extern void pdb_id_index_free(PdbIdIndex *index);

#endif                          /* PDB_NEIGHBOURS_H */
