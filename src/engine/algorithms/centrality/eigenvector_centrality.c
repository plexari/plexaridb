/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Eigenvector Centrality Algorithm
 * ==================================
 * Measures node importance based on connections to other important nodes.
 *
 * Similar to PageRank but for undirected graphs. A node is important if
 * it's connected to other important nodes.
 *
 * Algorithm:
 * 1. Initialize all nodes with centrality = 1
 * 2. Iterate until convergence:
 *    - centrality(v) = sum of centrality(u) for all neighbors u
 *    - Normalize vector to unit length
 * 3. Return normalized centrality scores
 *
 * This is the principal eigenvector of the adjacency matrix.
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* the extension's shared declarations */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_eigenvector_centrality);

typedef struct EvcNodeIndex
{
    int64 node_id;
    int32 array_index;
} EvcNodeIndex;

/*
 * Calculate eigenvector centrality using power iteration
 */
Datum
pdb_eigenvector_centrality(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    ArrayType *node_array;
    int64 *node_ids;
    int32 node_count;
    int32 max_iterations;
    float4 tolerance;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    float8 *centrality;
    float8 *new_centrality;
    int iteration;
    bool converged __attribute__((unused));
    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int32 **nbr_idx;       /* each node's neighbours, as indexes into node_ids */
    int32 *nbr_cnt;
    int i;

    /* Get input parameters */
    if (PG_ARGISNULL(0))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_ids array cannot be NULL")));

    node_array = PG_GETARG_ARRAYTYPE_P(0);
    max_iterations = PG_GETARG_INT32(1);
    tolerance = PG_GETARG_FLOAT4(2);

    /* Extract node IDs from array */
    node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);

    if (node_count == 0)
        PDB_SRF_RETURN_EMPTY();

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "centrality", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Allocate centrality vectors */
    centrality = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    new_centrality = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* Initialize centrality to 1.0 for all nodes */
    for (i = 0; i < node_count; i++)
        centrality[i] = 1.0;

    /* When the store can answer, run the whole power iteration on its
     * neighbor lists through GraphView, without SPI.
     *
     * graphview_default() returns NULL when the store cannot answer for
     * this snapshot or row security applies; on NULL, control falls
     * through to the SQL path below. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("eigenvector_centrality", reads, lengthof(reads));
    if (gv != NULL)
    {
        HASHCTL       hash_ctl;
        HTAB         *id_to_index;
        EvcNodeIndex *entry;
        bool          found;

        memset(&hash_ctl, 0, sizeof(hash_ctl));
        hash_ctl.keysize = sizeof(int64);
        hash_ctl.entrysize = sizeof(EvcNodeIndex);
        hash_ctl.hcxt = CurrentMemoryContext;
        id_to_index = hash_create("eigenvector_id_to_index",
                                  node_count,
                                  &hash_ctl,
                                  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

        for (i = 0; i < node_count; i++)
        {
            entry = (EvcNodeIndex *) hash_search(id_to_index,
                                                 &node_ids[i],
                                                 HASH_ENTER, &found);
            if (!found)
                entry->array_index = i;
        }

        for (iteration = 0; iteration < max_iterations; iteration++)
        {
            float8 norm = 0.0;
            float8 diff = 0.0;

            CHECK_FOR_INTERRUPTS();

            for (i = 0; i < node_count; i++)
                new_centrality[i] = 0.0;

            for (i = 0; i < node_count; i++)
            {
                int32  nbr_count = 0;
                int64 *nbrs = graphview_get_distinct_neighbors(gv, node_ids[i], &nbr_count);
                int    k;
                CHECK_FOR_INTERRUPTS();

                if (!nbrs || nbr_count == 0)
                    continue;

                for (k = 0; k < nbr_count; k++)
                {
                    int64 nb_id = nbrs[k];
                    EvcNodeIndex *hit;

                    hit = (EvcNodeIndex *) hash_search(id_to_index,
                                                       &nb_id,
                                                       HASH_FIND, NULL);
                    if (hit)
                        new_centrality[i] += centrality[hit->array_index];
                }
            }

            for (i = 0; i < node_count; i++)
                norm += new_centrality[i] * new_centrality[i];
            norm = sqrt(norm);
            if (norm > 0)
            {
                for (i = 0; i < node_count; i++)
                    new_centrality[i] /= norm;
            }

            for (i = 0; i < node_count; i++)
            {
                float8 delta = fabs(new_centrality[i] - centrality[i]);
                if (delta > diff)
                    diff = delta;
            }

            for (i = 0; i < node_count; i++)
                centrality[i] = new_centrality[i];

            if (diff < tolerance)
            {
                converged = true;
                break;
            }
        }

        hash_destroy(id_to_index);
        goto emit_results;
    }
    }  /* end GraphView gv scope */

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /*
     * Each node's neighbours on the undirected graph, read once and resolved
     * to indexes before the iterations: every iteration reads the same lists.
     * A neighbour outside node_ids is dropped, and a repeated id in node_ids
     * resolves to its first index.
     */
    src = pdb_nbr_open(PDB_ADJ_BOTH, false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);
    nbr_idx = (int32 **) palloc_extended(node_count * sizeof(int32 *), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    nbr_cnt = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++)
    {
        int64 *nbrs = NULL;
        int32 count;
        int32 k;

        CHECK_FOR_INTERRUPTS();

        count = pdb_nbr_get(src, node_ids[i], &nbrs, NULL);
        if (count == 0)
            continue;

        nbr_idx[i] = (int32 *) palloc_extended(count * sizeof(int32), MCXT_ALLOC_HUGE);
        for (k = 0; k < count; k++)
        {
            int32 idx = pdb_id_index_find(by_id, nbrs[k]);

            if (idx >= 0)
                nbr_idx[i][nbr_cnt[i]++] = idx;
        }
        pfree(nbrs);
    }

    pdb_nbr_close(src);
    pdb_id_index_free(by_id);

    /* Power iteration to compute eigenvector */
    for (iteration = 0; iteration < max_iterations; iteration++)
    {
        float8 norm = 0.0;
        float8 diff = 0.0;

        /* Initialize new centrality to 0 */
        for (i = 0; i < node_count; i++)
            new_centrality[i] = 0.0;

        /* For each node, compute new centrality as sum of neighbor centralities */
        for (i = 0; i < node_count; i++)
        {
            int32 k;

            CHECK_FOR_INTERRUPTS();

            for (k = 0; k < nbr_cnt[i]; k++)
                new_centrality[i] += centrality[nbr_idx[i][k]];
        }

        /* Normalize the centrality vector to unit length */
        for (i = 0; i < node_count; i++)
            norm += new_centrality[i] * new_centrality[i];

        norm = sqrt(norm);

        if (norm > 0)
        {
            for (i = 0; i < node_count; i++)
                new_centrality[i] /= norm;
        }

        /* Check for convergence */
        for (i = 0; i < node_count; i++)
        {
            float8 delta = fabs(new_centrality[i] - centrality[i]);
            if (delta > diff)
                diff = delta;
        }

        /* Copy new centrality to current */
        for (i = 0; i < node_count; i++)
            centrality[i] = new_centrality[i];

        /* Check convergence */
        if (diff < tolerance)
        {
            converged = true;
            break;
        }
    }

    for (i = 0; i < node_count; i++)
    {
        if (nbr_idx[i])
            pfree(nbr_idx[i]);
    }
    pfree(nbr_idx);
    pfree(nbr_cnt);

    SPI_finish();

emit_results:

    /* Return results */
    for (i = 0; i < node_count; i++)
    {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Float4GetDatum((float4)centrality[i]);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(centrality);
    pfree(new_centrality);

    PG_RETURN_VOID();
}
