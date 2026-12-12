/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Harmonic Centrality
 * ===================
 * Measures node importance based on harmonic mean of distances to all other nodes.
 *
 * Harmonic centrality is a variant of closeness centrality that works better on
 * disconnected graphs. Instead of averaging distances (which gives infinity for
 * unreachable nodes), it averages the inverse distances (with unreachable = 0).
 *
 * Formula:
 *   H(v) = Σ(1 / d(v,u)) for all u ≠ v
 *   where d(v,u) is shortest path distance from v to u
 *
 * Key Advantages over Closeness Centrality:
 * - No infinity problem for disconnected graphs
 * - More intuitive interpretation (higher = more central)
 * - Better correlation with influence in real networks
 * - Works naturally with directed graphs
 *
 * Interpretation:
 * - Higher value = more central (better connected)
 * - Range: [0, n-1] where n = number of nodes
 * - Score of 0 = isolated node
 * - Score of n-1 = directly connected to all nodes
 *
 * Use Cases:
 * - Social network influence (who reaches most people quickly?)
 * - Infrastructure planning (optimal hub placement)
 * - Epidemic modeling (superspreaders)
 * - Network resilience (critical nodes)
 * - Information diffusion
 *
 * Complexity: O(V * (V+E)) - Run BFS from each node
 *
 * References:
 * - Marchiori & Latora (2000): "Harmony in the Small-World"
 * - Boldi & Vigna (2014): "Axioms for Centrality"
 * - Newman (2018): "Networks", Chapter 7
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
#include <limits.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_harmonic_centrality);

typedef struct HarmonicNodeIndex
{
    int64 node_id;
    int32 array_index;
} HarmonicNodeIndex;

/* BFS over the store's neighbor lists through GraphView, with a hash from
 * node id to index.  Valid only for the undirected direction (outgoing and
 * incoming), since the default view lists neighbors in both directions.
 * The caller passes a non-NULL GraphView. */
static void
bfs_distances_csr(GraphView *gv, int64 source_id, int64 *node_ids, int32 node_count,
                  int32 *distances, HTAB *id_to_index)
{
    int32 *queue;
    int32  queue_start = 0;
    int32  queue_end = 0;
    char  *visited;
    int32  source_idx = -1;
    HarmonicNodeIndex *hit;
    int    i;

    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    visited = (char *) palloc0(node_count);

    for (i = 0; i < node_count; i++)
        distances[i] = -1;

    hit = (HarmonicNodeIndex *) hash_search(id_to_index, &source_id, HASH_FIND, NULL);
    if (!hit)
    {
        pfree(queue);
        pfree(visited);
        return;
    }
    source_idx = hit->array_index;

    distances[source_idx] = 0;
    visited[source_idx] = 1;
    queue[queue_end++] = source_idx;

    while (queue_start < queue_end)
    {
        int32 current_idx = queue[queue_start++];
        int64 current_id = node_ids[current_idx];
        int32 current_dist = distances[current_idx];
        int32 nbr_count = 0;
        int64 *nbrs = graphview_get_neighbors(gv, current_id, &nbr_count);
        int    k;
        CHECK_FOR_INTERRUPTS();

        if (!nbrs)
            continue;

        for (k = 0; k < nbr_count; k++)
        {
            int64 nb_id = nbrs[k];
            HarmonicNodeIndex *h;
            int32 nb_idx;

            h = (HarmonicNodeIndex *) hash_search(id_to_index, &nb_id, HASH_FIND, NULL);
            if (!h)
                continue;
            nb_idx = h->array_index;

            if (!visited[nb_idx])
            {
                visited[nb_idx] = 1;
                distances[nb_idx] = current_dist + 1;
                queue[queue_end++] = nb_idx;
            }
        }
    }

    pfree(queue);
    pfree(visited);
}

/*
 * BFS to compute distances from source to all reachable nodes, on the SQL
 * path: neighbours come from a source that read the graph once, and each
 * neighbour's position from the id index rather than a pass over node_ids.
 */
static void
bfs_distances(PdbNbrSource *src, const PdbIdIndex *by_id, int64 source_id,
              int64 *node_ids, int32 node_count, int32 *distances)
{
    int32 *queue;
    int32 queue_start = 0;
    int32 queue_end = 0;
    int32 *visited;
    int32 source_idx;
    int i;

    /* Initialize */
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    visited = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++)
        distances[i] = -1;  /* -1 means unreachable */

    /* Find source index */
    source_idx = pdb_id_index_find(by_id, source_id);

    if (source_idx == -1) {
        pfree(queue);
        pfree(visited);
        return;
    }

    /* Start BFS from source */
    distances[source_idx] = 0;
    visited[source_idx] = 1;
    queue[queue_end++] = source_idx;

    while (queue_start < queue_end) {
        int32 current_idx = queue[queue_start++];
        int64 current_id = node_ids[current_idx];
        int32 current_dist = distances[current_idx];
        int64 *nbrs = NULL;
        int32 nbr_count;

        /* Get neighbors */
        nbr_count = pdb_nbr_get(src, current_id, &nbrs, NULL);

        /* Process each neighbor */
        for (i = 0; i < nbr_count; i++) {
            int32 neighbor_idx;
            CHECK_FOR_INTERRUPTS();

            neighbor_idx = pdb_id_index_find(by_id, nbrs[i]);

            if (neighbor_idx == -1)
                continue;  /* Neighbor not in the node set */

            /* If not visited, add to queue */
            if (!visited[neighbor_idx]) {
                visited[neighbor_idx] = 1;
                distances[neighbor_idx] = current_dist + 1;
                queue[queue_end++] = neighbor_idx;
            }
        }

        if (nbrs)
            pfree(nbrs);
    }

    pfree(queue);
    pfree(visited);
}

/*
 * pdb_harmonic_centrality
 *
 * Compute harmonic centrality for all nodes.
 *
 * Harmonic centrality is the sum of inverse distances to all other nodes.
 * Unlike closeness centrality, it handles disconnected graphs gracefully
 * by treating unreachable nodes as having 0 contribution (instead of infinity).
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze (NULL = all nodes)
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *   normalize: Whether to normalize by (n-1) to get [0,1] range (default false)
 *
 * Returns:
 *   TABLE (node_id BIGINT, harmonic_centrality REAL)
 *
 * Interpretation:
 *   - Higher score = more central (better connected to rest of network)
 *   - Unnormalized range: [0, n-1] where n = number of nodes
 *   - Normalized range: [0, 1]
 *   - Score of 0 = isolated node
 *   - Score of n-1 (or 1.0 normalized) = connected to all nodes at distance 1
 *
 * Examples:
 *   -- Find most central nodes
 *   SELECT * FROM pdb_harmonic_centrality()
 *   ORDER BY harmonic_centrality DESC
 *   LIMIT 10;
 *
 *   -- Compare with closeness centrality
 *   SELECT
 *     h.node_id,
 *     h.harmonic_centrality,
 *     c.closeness_centrality
 *   FROM pdb_harmonic_centrality() h
 *   JOIN pdb_closeness_centrality() c ON h.node_id = c.node_id
 *   ORDER BY h.harmonic_centrality DESC;
 *
 *   -- Normalized scores [0,1]
 *   SELECT * FROM pdb_harmonic_centrality(NULL, 'both', true)
 *   ORDER BY harmonic_centrality DESC;
 */
Datum
pdb_harmonic_centrality(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;
    bool normalize = false;

    float8 *centralities;
    int32 *distances;
    int i, j;
    int gid = get_current_graph_id();

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI early */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get parameters */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        int ret;
        StringInfoData nq;

        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq,
            "ORDER BY n.node_id");
        ret = SPI_execute(nq.data, true, 0);
        pfree(nq.data);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count > 0) {
            node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            for (i = 0; i < node_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            }
        }
    }

    if (node_count == 0) {
        SPI_finish();
        PDB_SRF_RETURN_EMPTY();
    }

    /* Get direction */
    if (!PG_ARGISNULL(1)) {
        direction_text = PG_GETARG_TEXT_PP(1);
        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);

        if (strcmp(direction, "outgoing") == 0) {
            outgoing = true;
            incoming = false;
        } else if (strcmp(direction, "incoming") == 0) {
            outgoing = false;
            incoming = true;
        } else if (strcmp(direction, "both") != 0) {
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
        }
    }

    /* Get normalize flag */
    if (!PG_ARGISNULL(2))
        normalize = PG_GETARG_BOOL(2);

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "harmonic_centrality", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Allocate arrays */
    centralities = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    distances = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Read neighbors from the store through GraphView when it can answer.
     * Only the undirected case can, since the default view lists neighbors
     * in both directions; a directed request takes the SQL path below. */
    {
    GraphView *gv = (outgoing && incoming) ? graphview_default() : NULL;
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL && outgoing && incoming)
        gv = algo_view_under_row_security("harmonic_centrality", reads, lengthof(reads));
    if (gv != NULL)
    {
        HASHCTL  hash_ctl;
        HTAB    *id_to_index;
        bool     found;

        memset(&hash_ctl, 0, sizeof(hash_ctl));
        hash_ctl.keysize = sizeof(int64);
        hash_ctl.entrysize = sizeof(HarmonicNodeIndex);
        hash_ctl.hcxt = CurrentMemoryContext;
        id_to_index = hash_create("harmonic_id_to_index",
                                  node_count,
                                  &hash_ctl,
                                  HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
        for (i = 0; i < node_count; i++)
        {
            HarmonicNodeIndex *e;
            e = (HarmonicNodeIndex *) hash_search(id_to_index,
                                                  &node_ids[i],
                                                  HASH_ENTER, &found);
            if (!found)
                e->array_index = i;
        }

        for (i = 0; i < node_count; i++)
        {
            float8 sum = 0.0;

            CHECK_FOR_INTERRUPTS();
            bfs_distances_csr(gv, node_ids[i], node_ids, node_count, distances, id_to_index);
            for (j = 0; j < node_count; j++)
            {
                if (i != j && distances[j] > 0)
                    sum += 1.0 / (float8) distances[j];
            }
            centralities[i] = sum;
        }
        hash_destroy(id_to_index);
    }
    else
    {
        /* Compute harmonic centrality for each node (SPI fallback) */
        PdbNbrSource *src = pdb_nbr_open(pdb_adj_mode(outgoing, incoming), false, PDB_NBR_WHOLE);
        PdbIdIndex *by_id = pdb_id_index_build(node_ids, node_count);

        for (i = 0; i < node_count; i++) {
            float8 sum = 0.0;

            CHECK_FOR_INTERRUPTS();

            /* Run BFS from node i to get distances to all other nodes */
            bfs_distances(src, by_id, node_ids[i], node_ids, node_count, distances);

            /* Sum inverse distances */
            for (j = 0; j < node_count; j++) {
                if (i != j && distances[j] > 0) {
                    sum += 1.0 / (float8)distances[j];
                }
            }

            centralities[i] = sum;
        }

        pdb_nbr_close(src);
        pdb_id_index_free(by_id);
    }
    }  /* end GraphView gv scope */

    /* Normalize if requested */
    if (normalize && node_count > 1) {
        float8 norm_factor = 1.0 / (float8)(node_count - 1);
        for (i = 0; i < node_count; i++) {
            centralities[i] *= norm_factor;
        }
    }

    /* Output results */
    for (i = 0; i < node_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Float4GetDatum((float4)centralities[i]);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(centralities);
    pfree(distances);
    SPI_finish();

    PG_RETURN_VOID();
}
