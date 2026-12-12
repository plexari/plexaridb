/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Maximal Independent Set
 * ========================
 * Find a maximal independent set in the graph using a greedy algorithm.
 *
 * An independent set is a set of vertices with no edges between any pair.
 * A maximal independent set cannot have any more vertices added to it.
 * Finding the maximum independent set is NP-hard, but a maximal one
 * can be found greedily in O(V + E).
 *
 * Algorithm (Greedy):
 * - Process nodes in order of degree (ascending - low degree first)
 * - Add a node to the set if none of its neighbors are already in the set
 *
 * Complexity: O(V + E)
 *
 * Use Cases:
 * - Resource allocation without conflicts
 * - Scheduling non-conflicting tasks
 * - Wireless network channel assignment
 * - Protein structure prediction
 *
 * References:
 * - Luby (1986): "A simple parallel algorithm for the maximal independent set problem"
 * - Cormen et al. (2009): Introduction to Algorithms
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_independent_set);
PG_FUNCTION_INFO_V1(pdb_independent_set_size);

/*
 * Core independent set computation.
 * Returns array of node IDs in the independent set (allocated in result_ctx).
 */
static int64 *
compute_independent_set(int64 *node_ids, int32 node_count,
                        int32 *set_size_out, MemoryContext result_ctx)
{
    bool *in_set;
    bool *excluded;
    int32 *degree;
    int32 *order;
    int64 *is_result;
    int32 set_size;
    int i, j, ret;

    in_set = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    excluded = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    degree = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    order = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Compute degrees */
    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];

            CHECK_FOR_INTERRUPTS();
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) degree[j]++;
                if (node_ids[j] == to_id) degree[j]++;
            }
        }
    }

    /* Sort by degree ascending (greedy: low degree first for larger set) */
    for (i = 0; i < node_count; i++)
        order[i] = i;

    for (i = 0; i < node_count - 1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < node_count; j++) {
            if (degree[order[j]] < degree[order[i]]) {
                int32 tmp = order[i];
                order[i] = order[j];
                order[j] = tmp;
            }
        }
    }

    /* Greedy selection */
    for (i = 0; i < node_count; i++) {
        int32 v = order[i];
        CHECK_FOR_INTERRUPTS();
        if (!excluded[v]) {
            in_set[v] = true;

            /* Exclude all neighbors */
            if (ret == SPI_OK_SELECT) {
                int k;
                SPITupleTable *tuptable = SPI_tuptable;

                for (k = 0; k < (int) SPI_processed; k++) {
                    bool isnull;
                    HeapTuple tuple = tuptable->vals[k];
                    int64 from_id = DatumGetInt64(SPI_getbinval(tuple, tuptable->tupdesc, 1, &isnull));
                    int64 to_id = DatumGetInt64(SPI_getbinval(tuple, tuptable->tupdesc, 2, &isnull));
                    CHECK_FOR_INTERRUPTS();

                    if (from_id == node_ids[v]) {
                        for (j = 0; j < node_count; j++) {
                            if (node_ids[j] == to_id)
                                excluded[j] = true;
                        }
                    }
                    if (to_id == node_ids[v]) {
                        for (j = 0; j < node_count; j++) {
                            if (node_ids[j] == from_id)
                                excluded[j] = true;
                        }
                    }
                }
            }
        }
    }

    /* Collect result */
    set_size = 0;
    for (i = 0; i < node_count; i++) {
        if (in_set[i])
            set_size++;
    }

    is_result = (int64 *) MemoryContextAllocExtended(result_ctx, Max(set_size, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    j = 0;
    for (i = 0; i < node_count; i++) {
        if (in_set[i])
            is_result[j++] = node_ids[i];
    }

    pfree(in_set);
    pfree(excluded);
    pfree(degree);
    pfree(order);

    *set_size_out = set_size;
    return is_result;
}

/*
 * pdb_independent_set
 *
 * Find a maximal independent set using greedy algorithm.
 *
 * Returns:
 *   BIGINT[] - Array of vertex IDs in the independent set.
 */
Datum
pdb_independent_set(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    int64 *is_result;
    int32 set_size;
    Datum *datums;
    ArrayType *result;
    MemoryContext caller_ctx;
    int i, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    is_result = compute_independent_set(node_ids, node_count, &set_size, caller_ctx);

    SPI_finish();

    if (set_size == 0) {
        pfree(is_result);
        PG_RETURN_NULL();
    }

    datums = (Datum *) palloc_extended(set_size * sizeof(Datum), MCXT_ALLOC_HUGE);
    for (i = 0; i < set_size; i++)
        datums[i] = Int64GetDatum(is_result[i]);

    result = construct_array(datums, set_size, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);

    pfree(datums);
    pfree(is_result);

    PG_RETURN_ARRAYTYPE_P(result);
}

/*
 * pdb_independent_set_size
 *
 * Return the size of a maximal independent set.
 *
 * Returns:
 *   INTEGER - Size of the independent set.
 */
Datum
pdb_independent_set_size(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    int32 set_size;
    MemoryContext caller_ctx;
    int i, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_INT32(0);
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    compute_independent_set(node_ids, node_count, &set_size, caller_ctx);

    SPI_finish();

    PG_RETURN_INT32(set_size);
}
