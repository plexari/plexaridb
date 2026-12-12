/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Label Propagation Community Detection
 * =====================================
 * Fast, near-linear time community detection algorithm.
 *
 * Algorithm (Raghavan et al., 2007):
 * 1. Initialize each node with a unique label (its index in the input)
 * 2. Iterate:
 *    - For each node (in random order):
 *      - Adopt the most frequent label among neighbors
 *      - On a tie, keep the current label if it is among the tied
 *        ones, otherwise pick one of them at random
 * 3. Stop when labels stabilize (no changes) or max iterations reached
 *
 * Characteristics:
 * - Very fast: O(m) per iteration, typically < 10 iterations
 * - Near-linear time complexity: O(m + n)
 * - Lower quality than Leiden/Louvain but much faster
 * - Random order and tie-breaking; a seed makes a run repeatable
 * - Works well on large graphs
 *
 * Use cases:
 * - Real-time community detection
 * - Very large graphs (millions of nodes)
 * - Quick exploratory analysis
 * - Streaming/dynamic graphs
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <stdlib.h>
#include <time.h>
#include "plexaridb.h"
#include "graphview.h"
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_label_propagation_communities);

/*
 * Count label frequencies among neighbors
 * Returns the most frequent label with random tie-breaking
 *
 * Random tie-breaking is critical for label propagation: without it, the
 * smallest
 * label always wins ties, causing the entire graph to converge to
 * community 0. With random tie-breaking, different regions stabilize
 * on different labels.
 */
static int
cmp_label(const void *a, const void *b)
{
    int32 x = *(const int32 *) a;
    int32 y = *(const int32 *) b;

    return (x > y) - (x < y);
}

static int32
find_most_frequent_label(int32 *neighbor_labels, int32 neighbor_count, int32 current_label)
{
    int32 max_count = 0;
    int32 *sorted;
    int32 *tied_labels;
    int32 tied_count = 0;
    int i;
    int run;

    if (neighbor_count == 0)
        return current_label;  /* No neighbors, keep current label */

    /*
     * Count each label by sorting the neighbor labels and walking the
     * runs of equal values, so the cost follows the node's degree.  An
     * array indexed by label would cost a pass over up to node_count
     * entries for every node.  The tied labels come out ascending.
     */
    sorted = (int32 *) palloc_extended(neighbor_count * sizeof(int32), MCXT_ALLOC_HUGE);
    memcpy(sorted, neighbor_labels, neighbor_count * sizeof(int32));
    if (neighbor_count > 1)
        qsort(sorted, neighbor_count, sizeof(int32), cmp_label);

    /* each run of one label: its length at its last entry */
    run = 0;
    for (i = 0; i < neighbor_count; i++) {
        run = (i > 0 && sorted[i] == sorted[i - 1]) ? run + 1 : 1;
        if (run > max_count)
            max_count = run;
    }

    /* Collect all labels tied at max count */
    tied_labels = (int32 *) palloc_extended(neighbor_count * sizeof(int32), MCXT_ALLOC_HUGE);
    run = 0;
    for (i = 0; i < neighbor_count; i++) {
        run = (i > 0 && sorted[i] == sorted[i - 1]) ? run + 1 : 1;
        if (run == max_count && (i + 1 == neighbor_count || sorted[i + 1] != sorted[i]))
            tied_labels[tied_count++] = sorted[i];
    }

    pfree(sorted);

    /* Random tie-breaking among equally frequent labels */
    if (tied_count == 1) {
        int32 result = tied_labels[0];
        pfree(tied_labels);
        return result;
    } else {
        /* If current label is among the tied, prefer it (stability) */
        for (i = 0; i < tied_count; i++) {
            if (tied_labels[i] == current_label) {
                pfree(tied_labels);
                return current_label;
            }
        }
        /* Otherwise pick randomly among tied labels */
        int32 result = tied_labels[rand() % tied_count];
        pfree(tied_labels);
        return result;
    }
}

/*
 * Get neighbor labels for a node.  Only a neighbor among the nodes being
 * labelled has a label: one outside them is skipped, so every returned
 * entry is a label (an index below node_count).  Each neighbor's position
 * comes from the id index rather than a pass over node_ids.
 */
static int32 *
get_neighbor_labels(GraphView *gv, PdbNbrSource *src, const PdbIdIndex *by_id, int64 node_id,
                    int32 *labels, int32 *neighbor_count)
{
    int32 *neighbor_labels = NULL;
    int32 count = 0;
    int i;

    /* Read the neighbors from the store when the caller has a view of it:
     * graphview_default(), or for a caller row security restricts the
     * masked view of what its policies admit */
    {
    if (gv != NULL)
    {
        int32 gs_count;
        int64 *gs_nbrs = graphview_get_distinct_neighbors(gv, node_id, &gs_count);

        if (gs_nbrs && gs_count > 0)
        {
            neighbor_labels = (int32 *) palloc_extended(gs_count * sizeof(int32), MCXT_ALLOC_HUGE);
            count = 0;

            for (i = 0; i < gs_count; i++)
            {
                int32 idx = pdb_id_index_find(by_id, gs_nbrs[i]);
                CHECK_FOR_INTERRUPTS();

                if (idx >= 0)
                    neighbor_labels[count++] = labels[idx];
            }

            *neighbor_count = count;
            return neighbor_labels;
        }

        *neighbor_count = 0;
        return NULL;
    }
    }  /* end GraphView gv scope */

    /* the SQL path: the graph read once, every list from memory */
    {
        int64 *nbrs = NULL;
        int32 nbr_count = pdb_nbr_get(src, node_id, &nbrs, NULL);

        if (nbr_count > 0) {
            neighbor_labels = (int32 *) palloc_extended(nbr_count * sizeof(int32), MCXT_ALLOC_HUGE);

            for (i = 0; i < nbr_count; i++) {
                int32 idx = pdb_id_index_find(by_id, nbrs[i]);
                CHECK_FOR_INTERRUPTS();

                if (idx >= 0)
                    neighbor_labels[count++] = labels[idx];
            }
            pfree(nbrs);
        }

        *neighbor_count = count;
        return neighbor_labels;
    }
}

/*
 * Shuffle array for random processing order
 */
static void
shuffle_array(int32 *array, int32 count)
{
    int i;
    for (i = count - 1; i > 0; i--) {
        int j = rand() % (i + 1);
        int32 temp = array[i];
        array[i] = array[j];
        array[j] = temp;
    }
}

/*
 * The propagation itself, over the view when the caller has one (the
 * default view, or the masked view of a restricted caller) and else over
 * the SQL path's source: every node starts with its own label and, in a
 * shuffled order each round, takes its neighbours' most frequent one.  The
 * order comes from rand(), seeded once by the caller, so both paths shuffle
 * alike.
 */
static void
lpa_compute(GraphView *gv, PdbNbrSource *src, const int64 *node_ids, int32 node_count,
            int32 max_iterations, int32 *labels, int32 *processing_order)
{
    PdbIdIndex *by_id = pdb_id_index_build((int64 *) node_ids, node_count);
    int iteration;
    bool changed;
    int i;


    elog(DEBUG1, "Label Propagation: Starting with %d nodes, max_iterations=%d",
         node_count, max_iterations);

    /* Main label propagation loop */
    for (iteration = 0; iteration < max_iterations; iteration++) {
        changed = false;

        /* Shuffle processing order for better convergence */
        shuffle_array(processing_order, node_count);

        /* Process each node in random order */
        for (i = 0; i < node_count; i++) {
            int32 node_idx = processing_order[i];
            int64 node_id = node_ids[node_idx];
            int32 *neighbor_labels_array;
            int32 neighbor_count;
            int32 most_frequent_label;

            CHECK_FOR_INTERRUPTS();

            /* Get labels of neighbors */
            neighbor_labels_array = get_neighbor_labels(
                gv, src, by_id, node_id, labels, &neighbor_count
            );

            if (neighbor_count > 0) {
                /* Find most frequent label among neighbors */
                most_frequent_label = find_most_frequent_label(
                    neighbor_labels_array, neighbor_count, labels[node_idx]
                );

                /* Asynchronous update, as in Raghavan et al.: the new label
                 * applies at once, so later nodes in this iteration see it.
                 * Synchronous updates can oscillate between two labels on
                 * bipartite structure. */
                if (most_frequent_label != labels[node_idx]) {
                    labels[node_idx] = most_frequent_label;
                    changed = true;
                }
            }
            if (neighbor_labels_array != NULL)
                pfree(neighbor_labels_array);
        }

        elog(DEBUG1, "Label Propagation: Iteration %d complete, changed=%d",
             iteration + 1, changed);

        /* Check for convergence */
        if (!changed) {
            elog(DEBUG1, "Label Propagation: Converged after %d iterations", iteration + 1);
            break;
        }
    }

    pdb_id_index_free(by_id);
}

/* One restricted call: the propagation over the masked view of what the
 * caller's policies admit.  The labels are the caller's arrays, so there is
 * nothing to copy out. */
typedef struct LpaMasked
{
    const int64 *node_ids;
    int32       node_count;
    int32       max_iterations;
    int32      *labels;
    int32      *processing_order;
} LpaMasked;

static bool
lpa_masked_run(GsMasks *m, void *arg)
{
    LpaMasked  *lm = arg;

    lpa_compute(graphview_for_caller(m), NULL, lm->node_ids, lm->node_count,
                lm->max_iterations, lm->labels, lm->processing_order);
    return true;
}

static void
lpa_masked_emit(void *arg)
{
    (void) arg;
}

/*
 * pdb_label_propagation_communities
 *
 * Detect communities using label propagation algorithm.
 * Very fast (near-linear time) but lower quality than Leiden/Louvain.
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze
 *   max_iterations: Maximum number of iterations (default 10)
 *   seed: Random seed for reproducibility (default -1 for random)
 *
 * Returns:
 *   TABLE (node_id BIGINT, community_id INTEGER)
 */
Datum
pdb_label_propagation_communities(PG_FUNCTION_ARGS)
{
    ArrayType *node_array;
    int64 *node_ids;
    int32 node_count;
    int32 max_iterations;
    int32 seed;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    int32 *labels;           /* Current label for each node (updated in-place) */
    int32 *processing_order; /* Random order for processing nodes */
    int i;
    PdbNbrSource *src;
    LpaMasked lm;
    /* every relation the SQL path reads (pdb_adjacency_load) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};

    /* Get input parameters */
    if (PG_ARGISNULL(0))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_ids array cannot be NULL")));

    node_array = PG_GETARG_ARRAYTYPE_P(0);
    max_iterations = PG_ARGISNULL(1) ? 10 : PG_GETARG_INT32(1);
    seed = PG_ARGISNULL(2) ? -1 : PG_GETARG_INT32(2);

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "community_id", INT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Initialize random seed */
    if (seed >= 0)
        srand(seed);
    else
        srand(time(NULL));

    /* Allocate arrays */
    labels = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    processing_order = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Initialize each node with its own label (node index) */
    for (i = 0; i < node_count; i++) {
        labels[i] = i;
        processing_order[i] = i;
    }

    /* A caller row security restricts reads the store over what its
     * policies admit, where it can; otherwise, and for every other caller
     * the store does not answer, the SQL path reads pdb_edges. */
    memset(&lm, 0, sizeof(lm));
    lm.node_ids = node_ids;
    lm.node_count = node_count;
    lm.max_iterations = max_iterations;
    lm.labels = labels;
    lm.processing_order = processing_order;
    if (!algo_under_row_security("label_propagation", reads, lengthof(reads),
                                 lpa_masked_run, lpa_masked_emit, &lm))
    {
        /* Connect to SPI */
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        /* undirected neighbours, read from pdb_edges only when the store cannot answer */
        src = pdb_nbr_open(PDB_ADJ_BOTH, false, PDB_NBR_WHOLE);
        lpa_compute(graphview_default(), src, node_ids, node_count, max_iterations,
                    labels, processing_order);
        pdb_nbr_close(src);
        SPI_finish();
    }

    /* Return results */
    for (i = 0; i < node_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Int32GetDatum(labels[i]);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(labels);
    pfree(processing_order);

    PG_RETURN_VOID();
}
