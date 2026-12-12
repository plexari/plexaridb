/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pdb_dense.h — the allocation of a dense n-by-n matrix
 *
 * Many graph algorithms hold an n-by-n matrix over the graph's nodes: an
 * adjacency matrix, a distance table, a similarity table.  Its size in
 * bytes is n * n * sizeof(element).  Computed with n an int, that product
 * wraps: at 65,536 nodes it is 0, and a little above it is a small positive
 * number, so the allocation succeeds with a short chunk and every later
 * write runs past its end.  pdb_dense_alloc computes the size in Size and
 * refuses, with an error that names the algorithm and the node count, a
 * matrix larger than PostgreSQL's ordinary allocation limit (MaxAllocSize,
 * 1 GB).
 *
 * The limit is kept on purpose rather than lifted with a huge allocation:
 * a matrix past it would hold billions of cells and run the host out of
 * memory before the algorithm finished, and it is the only thing that
 * refuses such a graph before the work starts (scripts/
 * check-store-huge-alloc.sh holds the other allocations to the same
 * reasoning).  The limit also keeps every index into the matrix in range
 * of an int: with n * n * size at most MaxAllocSize, n * n is below 2^30,
 * so i * n + j for i, j < n cannot overflow.
 *
 * scripts/check-dense-alloc.sh refuses a product of a count with itself
 * times sizeof anywhere in src/ outside this file.
 */
#ifndef PDB_DENSE_H
#define PDB_DENSE_H

#include "postgres.h"
#include "utils/memutils.h"

#include "pdb_error_codes.h"

/* The bytes of an n-by-n matrix of elem_size elements, computed without
 * wrapping; raises an error when the matrix passes the allocation limit.
 * The algorithm's name goes in the error message. */
static inline Size
pdb_dense_bytes(int64 n, Size elem_size, const char *algorithm)
{
    if (n < 0 ||
        (n > 0 && (uint64) n > (uint64) MaxAllocSize / (uint64) n / elem_size))
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("%s: a graph of " INT64_FORMAT " nodes is too large for its "
                        "n-by-n matrix", algorithm, n),
                 errhint("The matrix would hold %zu-byte cells and may take at most "
                         "%zu bytes; run the algorithm on a smaller subgraph.",
                         elem_size, (Size) MaxAllocSize),
                 PDB_ERRDETAIL(PDB_ERR_LIMIT_MEMORY)));
    return (Size) n * (Size) n * elem_size;
}

/* Allocate an n-by-n matrix of elem_size elements in ctx, zeroed when zero
 * is true.  Raises the limit error of pdb_dense_bytes instead of wrapping. */
static inline void *
pdb_dense_alloc(MemoryContext ctx, int64 n, Size elem_size, bool zero,
                const char *algorithm)
{
    Size        bytes = pdb_dense_bytes(n, elem_size, algorithm);

    return MemoryContextAllocExtended(ctx, bytes, zero ? MCXT_ALLOC_ZERO : 0);
}

#endif                          /* PDB_DENSE_H */
