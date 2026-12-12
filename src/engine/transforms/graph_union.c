/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Set Operations
 * ====================
 * Compare the relationship sets of two subgraphs of the current graph.
 *
 * Each function takes two arrays of node ids and compares the subgraphs
 * they induce: the relationships of the current graph whose endpoints are
 * both in the array.
 *
 * Provides:
 * - Jaccard similarity of the two relationship sets: |E1 ∩ E2| / |E1 ∪ E2|
 * - Edge edit distance: relationships in one subgraph but not the other
 *
 * Use Cases:
 * - Temporal network analysis (how much did the network change?)
 * - Comparing graph snapshots before/after an event
 * - Measuring network evolution
 *
 * References:
 * - Bunke & Shearer (1998): "A graph distance metric based on the maximal common subgraph"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "pdb_args.h"    /* pdb_array_values(): the elements of an array argument */

PG_FUNCTION_INFO_V1(pdb_edge_jaccard);
PG_FUNCTION_INFO_V1(pdb_graph_edit_distance);

/*
 * pdb_edge_jaccard
 *
 * Compute Jaccard similarity between edges of two node sets.
 * Uses the induced subgraphs of the two given node arrays.
 *
 * Parameters:
 *   set_a: array of node IDs forming first subgraph
 *   set_b: array of node IDs forming second subgraph
 *
 * Returns Jaccard similarity of the edge sets (treating edges as undirected).
 */
Datum
pdb_edge_jaccard(PG_FUNCTION_ARGS)
{
    ArrayType *arr_a = PG_GETARG_ARRAYTYPE_P(0);
    ArrayType *arr_b = PG_GETARG_ARRAYTYPE_P(1);
    int32 na, nb;
    int i, j;
    int64 *set_a, *set_b;
    int num_edges, edges_a, edges_b, edges_both, edges_union;

    /* A NULL element names no node and is refused. */
    set_a = (int64 *) pdb_array_values(arr_a, INT8OID, "set_a", &na);
    set_b = (int64 *) pdb_array_values(arr_b, INT8OID, "set_b", &nb);

    /* This reads pdb_edges through SPI, not the graph store: SQL returns
     * each relationship once, in its stored direction, while the store's
     * neighbor lists hold each relationship once per endpoint.  Counting
     * from the store would need its own deduplication, which would count
     * a pair stored in both directions differently. */

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        StringInfoData q;
        int gid = get_current_graph_id();
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "edge_jaccard: failed to load edges");
        pfree(q.data);
    }

    num_edges = SPI_processed;
    edges_a = 0;
    edges_b = 0;
    edges_both = 0;

    for (i = 0; i < num_edges; i++) {
        bool isnull, in_a, in_b, from_in_b;
        int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        CHECK_FOR_INTERRUPTS();

        in_a = false;
        in_b = false;

        for (j = 0; j < na; j++) {
            if (set_a[j] == fn) { in_a = true; break; }
        }
        if (in_a) {
            in_a = false;
            for (j = 0; j < na; j++) {
                if (set_a[j] == tn) { in_a = true; break; }
            }
        }

        from_in_b = false;
        for (j = 0; j < nb; j++) {
            if (set_b[j] == fn) { from_in_b = true; break; }
        }
        if (from_in_b) {
            for (j = 0; j < nb; j++) {
                if (set_b[j] == tn) { in_b = true; break; }
            }
        }

        if (in_a) edges_a++;
        if (in_b) edges_b++;
        if (in_a && in_b) edges_both++;
    }

    SPI_finish();

    edges_union = edges_a + edges_b - edges_both;
    if (edges_union == 0)
        PG_RETURN_FLOAT8(0.0);

    PG_RETURN_FLOAT8((float8)edges_both / edges_union);
}

/*
 * pdb_graph_edit_distance
 *
 * Compute the edge edit distance between induced subgraphs of two node sets.
 * Edit distance = edges in A but not B + edges in B but not A.
 *
 * Parameters:
 *   set_a: array of node IDs forming first subgraph
 *   set_b: array of node IDs forming second subgraph
 */
Datum
pdb_graph_edit_distance(PG_FUNCTION_ARGS)
{
    ArrayType *arr_a = PG_GETARG_ARRAYTYPE_P(0);
    ArrayType *arr_b = PG_GETARG_ARRAYTYPE_P(1);
    int32 na, nb;
    int i, j, k;
    int64 *set_a, *set_b;
    int num_edges, edges_a, edges_b, edges_both;
    int32 only_a, only_b;

    /* A NULL element names no node and is refused. */
    set_a = (int64 *) pdb_array_values(arr_a, INT8OID, "set_a", &na);
    set_b = (int64 *) pdb_array_values(arr_b, INT8OID, "set_b", &nb);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        StringInfoData q;
        int gid = get_current_graph_id();
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "edit_distance: failed to load edges");
        pfree(q.data);
    }

    num_edges = SPI_processed;
    edges_a = 0;
    edges_b = 0;
    edges_both = 0;

    for (i = 0; i < num_edges; i++) {
        bool isnull, in_a, in_b;
        int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        in_a = false;
        in_b = false;

        for (j = 0; j < na; j++) {
            CHECK_FOR_INTERRUPTS();
            if (set_a[j] == fn) {
                for (k = 0; k < na; k++) {
                    if (set_a[k] == tn) { in_a = true; break; }
                }
                break;
            }
        }

        for (j = 0; j < nb; j++) {
            CHECK_FOR_INTERRUPTS();
            if (set_b[j] == fn) {
                for (k = 0; k < nb; k++) {
                    if (set_b[k] == tn) { in_b = true; break; }
                }
                break;
            }
        }

        if (in_a) edges_a++;
        if (in_b) edges_b++;
        if (in_a && in_b) edges_both++;
    }

    SPI_finish();

    only_a = edges_a - edges_both;
    only_b = edges_b - edges_both;

    PG_RETURN_INT32(only_a + only_b);
}
