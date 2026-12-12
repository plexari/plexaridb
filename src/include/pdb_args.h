/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * pdb_args.h — the NULL test of a required argument
 *
 * A SQL-callable C function none of whose arguments may be NULL is
 * declared STRICT, and PostgreSQL never calls it with one.  A function
 * with an argument that may be NULL (a NULL default, or a NULL it reads as
 * "none") cannot be STRICT, so it tests each of its other arguments before
 * it reads one: PDB_REQUIRE_ARGS(0, "query"), the first declaration of the
 * function that reads them, raises "query must not be null".  Without the
 * test a NULL text, array or jsonb is dereferenced and the backend crashes,
 * restarting every session.  scripts/check-c-null-args.sh holds every
 * declaration to one or the other.
 *
 * An array argument's elements are read through pdb_array_values: a NULL
 * element has no slot in the array's data, so a direct read of
 * ARR_DATA_PTR with the dimensions' count runs past the end.
 * scripts/check-array-reads.sh holds the algorithms to it.
 */
#ifndef PDB_ARGS_H
#define PDB_ARGS_H

#include "postgres.h"
#include "fmgr.h"
#include "utils/array.h"

#include <stdarg.h>

/* Raise an error when the call passes NULL for any listed argument.  The
 * variable arguments are (index, name) pairs ended by an index of -1; an
 * index the call does not pass (a shorter overload) is skipped.  Returns 0,
 * so the call can initialize a declaration. */
static inline int
pdb_require_args(FunctionCallInfo fcinfo, ...)
{
    va_list     ap;
    int         n;

    va_start(ap, fcinfo);
    while ((n = va_arg(ap, int)) >= 0)
    {
        const char *name = va_arg(ap, const char *);

        if (n < PG_NARGS() && PG_ARGISNULL(n))
        {
            va_end(ap);
            ereport(ERROR,
                    (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                     errmsg("%s must not be null", name)));
        }
    }
    va_end(ap);
    return 0;
}

/* Use as the first declaration of a function that reads the listed
 * arguments, so the test runs before any other initializer reads one. */
#define PDB_REQUIRE_ARGS(...) \
    int pdb_required_args_ pg_attribute_unused() = \
        pdb_require_args(fcinfo, __VA_ARGS__, -1)

/* Return the data of an array argument whose elements are all of type
 * `elemtype` and none NULL, and set *count to their number.  Any other
 * array raises an error that names the argument. */
static inline void *
pdb_array_values(ArrayType *arr, Oid elemtype, const char *name, int32 *count)
{
    if (ARR_ELEMTYPE(arr) != elemtype)
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("%s has the wrong element type", name)));
    if (ARR_HASNULL(arr) && array_contains_nulls(arr))
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("%s must not contain null elements", name)));
    *count = ArrayGetNItems(ARR_NDIM(arr), ARR_DIMS(arr));
    return ARR_DATA_PTR(arr);
}

#endif                          /* PDB_ARGS_H */
