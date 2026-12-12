/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Dijkstra's Shortest Path Algorithm
 * ===================================
 * Find shortest weighted paths from a source node to all other nodes.
 *
 * Dijkstra's algorithm (1959) computes shortest paths in weighted graphs where
 * all edge weights are non-negative. It's one of the most widely-used graph
 * algorithms in computer science.
 *
 * Algorithm:
 * - Maintains a priority queue of nodes by tentative distance
 * - Greedily selects closest unvisited node
 * - Updates distances to neighbors via relaxation
 * - Guarantees optimal paths for non-negative weights
 *
 * Complexity: O((V + E) log V) with binary heap
 *
 * Use Cases:
 * - GPS navigation and route planning
 * - Network routing protocols (OSPF)
 * - Resource optimization
 * - Transportation networks
 * - Game pathfinding
 * - Supply chain optimization
 *
 * Limitations:
 * - Requires non-negative edge weights (use Bellman-Ford for negative weights)
 * - Single-source (computes from one source to all destinations)
 *
 * References:
 * - Dijkstra (1959): "A note on two problems in connexion with graphs"
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 24
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "parser/parse_func.h"   /* LookupFuncName */
#include "utils/lsyscache.h"
#include "utils/varlena.h"       /* textToQualifiedNameList */
#include <float.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_dijkstra);
PG_FUNCTION_INFO_V1(pdb_dijkstra_path);
PG_FUNCTION_INFO_V1(pdb_shortest_path_auto);
PG_FUNCTION_INFO_V1(pdb_dijkstra_bidirectional);
PG_FUNCTION_INFO_V1(pdb_sp_landmarks_build);
PG_FUNCTION_INFO_V1(pdb_sp_landmarks_query);
PG_FUNCTION_INFO_V1(pdb_sp_landmarks_stats);
PG_FUNCTION_INFO_V1(pdb_dijkstra_turn_cost);

/* Priority queue node */
typedef struct PQNode {
    int32 node_idx;
    float8 distance;
} PQNode;

/* Priority queue (min-heap) */
typedef struct PriorityQueue {
    PQNode *nodes;
    int32 *positions;  /* Position of each node in heap */
    int32 size;
    int32 capacity;
} PriorityQueue;

/*
 * Create priority queue
 */
static PriorityQueue *
create_priority_queue(int32 capacity)
{
    PriorityQueue *pq;

    pq = (PriorityQueue *) palloc(sizeof(PriorityQueue));
    pq->nodes = (PQNode *) palloc_extended(capacity * sizeof(PQNode), MCXT_ALLOC_HUGE);
    pq->positions = (int32 *) palloc_extended(capacity * sizeof(int32), MCXT_ALLOC_HUGE);
    pq->size = 0;
    pq->capacity = capacity;

    /* Initialize positions to -1 (not in queue) */
    for (int i = 0; i < capacity; i++)
        pq->positions[i] = -1;

    return pq;
}

/*
 * Free priority queue
 */
static void
free_priority_queue(PriorityQueue *pq)
{
    pfree(pq->nodes);
    pfree(pq->positions);
    pfree(pq);
}

/*
 * Swap two nodes in priority queue
 */
static void
pq_swap(PriorityQueue *pq, int32 i, int32 j)
{
    PQNode temp;

    /* Swap positions array */
    pq->positions[pq->nodes[i].node_idx] = j;
    pq->positions[pq->nodes[j].node_idx] = i;

    /* Swap nodes */
    temp = pq->nodes[i];
    pq->nodes[i] = pq->nodes[j];
    pq->nodes[j] = temp;
}

/*
 * Heapify up (bubble up)
 */
static void
pq_heapify_up(PriorityQueue *pq, int32 idx)
{
    int32 parent;

    while (idx > 0) {
        parent = (idx - 1) / 2;
        if (pq->nodes[idx].distance >= pq->nodes[parent].distance)
            break;
        pq_swap(pq, idx, parent);
        idx = parent;
    }
}

/*
 * Heapify down (bubble down)
 */
static void
pq_heapify_down(PriorityQueue *pq, int32 idx)
{
    int32 left, right, smallest;

    while (true) {
        left = 2 * idx + 1;
        right = 2 * idx + 2;
        smallest = idx;

        if (left < pq->size && pq->nodes[left].distance < pq->nodes[smallest].distance)
            smallest = left;
        if (right < pq->size && pq->nodes[right].distance < pq->nodes[smallest].distance)
            smallest = right;

        if (smallest == idx)
            break;

        pq_swap(pq, idx, smallest);
        idx = smallest;
    }
}

/*
 * Insert or update node in priority queue
 */
static void
pq_insert_or_update(PriorityQueue *pq, int32 node_idx, float8 distance)
{
    int32 pos = pq->positions[node_idx];

    if (pos == -1) {
        /* Insert new node */
        pos = pq->size++;
        pq->nodes[pos].node_idx = node_idx;
        pq->nodes[pos].distance = distance;
        pq->positions[node_idx] = pos;
        pq_heapify_up(pq, pos);
    }
    else if (distance < pq->nodes[pos].distance) {
        /* Update with better distance */
        pq->nodes[pos].distance = distance;
        pq_heapify_up(pq, pos);
    }
}

/*
 * Extract minimum from priority queue
 */
static PQNode
pq_extract_min(PriorityQueue *pq)
{
    PQNode min_node;

    if (pq->size == 0)
        elog(ERROR, "Priority queue is empty");

    min_node = pq->nodes[0];
    pq->positions[min_node.node_idx] = -1;

    pq->size--;
    if (pq->size > 0) {
        pq->nodes[0] = pq->nodes[pq->size];
        pq->positions[pq->nodes[0].node_idx] = 0;
        pq_heapify_down(pq, 0);
    }

    return min_node;
}

/*
 * Check if priority queue is empty
 */
static bool
pq_is_empty(PriorityQueue *pq)
{
    return pq->size == 0;
}

/*
 * A node's weighted neighbours from the caller's keyed source: distinct by
 * (neighbour, weight), ascending by neighbour, a NULL weight reading as 1.
 * The source carries the direction.  A negative weight is an error.
 */
static void
get_weighted_neighbors(PdbNbrSource *src, int64 node_id, int64 **neighbors, float8 **weights,
                       int32 *neighbor_count)
{
    int i;

    *neighbor_count = pdb_nbr_get(src, node_id, neighbors, weights);

    for (i = 0; i < *neighbor_count; i++) {
        /* Validate non-negative weight */
        if ((*weights)[i] < 0.0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("Dijkstra's algorithm requires non-negative edge weights, got %f", (*weights)[i])));
    }
}

/*
 * pdb_dijkstra
 *
 * Compute shortest weighted paths from source to all reachable nodes.
 *
 * Parameters:
 *   source_id: Source node ID
 *   node_ids: Array of node IDs to consider (optional, NULL = all nodes)
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *
 * Returns:
 *   TABLE (node_id BIGINT, distance DOUBLE PRECISION, predecessor BIGINT)
 *
 * Notes:
 * - Uses edge weights from the pdb_edges.weight column; a NULL weight
 *   counts as 1.0
 * - Requires non-negative edge weights
 * - Returns infinity for unreachable nodes
 * - Predecessor is NULL for source and unreachable nodes
 */
Datum
pdb_dijkstra(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id");
    int64 source_id;
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    float8 *distances;
    int64 *predecessors;
    PriorityQueue *pq;
    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int i;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Get parameters */
    source_id = PG_GETARG_INT64(0);

    /* Connect to SPI early (needed for node lookup if NULL) */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    if (!PG_ARGISNULL(1)) {
        node_array = PG_GETARG_ARRAYTYPE_P(1);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes in the current graph */
        int ret;
        StringInfoData nq;
        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, get_current_graph_id());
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

    if (node_count == 0)
    {
        SPI_finish();
        PDB_SRF_RETURN_EMPTY();
    }

    /* Get direction */
    if (!PG_ARGISNULL(2)) {
        direction_text = PG_GETARG_TEXT_PP(2);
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

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "distance", FLOAT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "predecessor", INT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* SPI already connected above */

    /* Initialize distances and predecessors */
    distances = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    predecessors = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        distances[i] = INFINITY;
        predecessors[i] = -1;
    }

    /* Find source index */
    by_id = pdb_id_index_build(node_ids, node_count);
    int32 source_idx = pdb_id_index_find(by_id, source_id);
    if (source_idx == -1)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("source node " INT64_FORMAT " not found in node set", source_id)));

    /*
     * Each settled node's weighted neighbours come from one keyed read, on
     * plans prepared once for the whole search.
     */
    src = pdb_nbr_open(pdb_adj_mode(outgoing, incoming), true, PDB_NBR_KEYED);

    /* Initialize source */
    distances[source_idx] = 0.0;

    /* Create priority queue */
    pq = create_priority_queue(node_count);
    pq_insert_or_update(pq, source_idx, 0.0);

    /* Dijkstra's algorithm */
    while (!pq_is_empty(pq)) {
        CHECK_FOR_INTERRUPTS();

        PQNode current = pq_extract_min(pq);
        int32 current_idx = current.node_idx;
        float8 current_dist = current.distance;

        /* Skip if a better path has already been found */
        if (current_dist > distances[current_idx])
            continue;

        /* Get neighbors */
        int64 *neighbors;
        float8 *weights;
        int32 neighbor_count;

        get_weighted_neighbors(src, node_ids[current_idx], &neighbors, &weights, &neighbor_count);

        /* Relax edges */
        for (i = 0; i < neighbor_count; i++) {
            int32 neighbor_idx = pdb_id_index_find(by_id, neighbors[i]);
            CHECK_FOR_INTERRUPTS();

            if (neighbor_idx == -1)
                continue;  /* Neighbor not in the node set */

            float8 new_dist = current_dist + weights[i];

            if (new_dist < distances[neighbor_idx]) {
                distances[neighbor_idx] = new_dist;
                predecessors[neighbor_idx] = node_ids[current_idx];
                pq_insert_or_update(pq, neighbor_idx, new_dist);
            }
        }

        if (neighbors)
            pfree(neighbors);
        if (weights)
            pfree(weights);
    }

    /* Output results */
    for (i = 0; i < node_count; i++) {
        Datum values[3];
        bool nulls[3] = {false, false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Float8GetDatum(distances[i]);

        if (predecessors[i] == -1)
            nulls[2] = true;
        else
            values[2] = Int64GetDatum(predecessors[i]);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pdb_nbr_close(src);
    pdb_id_index_free(by_id);
    free_priority_queue(pq);
    pfree(distances);
    pfree(predecessors);
    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * Hash table entry for the source-to-target (S-T) Dijkstra searches, which
 * add a node only when the search first reaches it.  Stores distance and
 * predecessor per node, keyed by node_id.
 */
typedef struct DijkstraSTEntry {
    int64 node_id;          /* hash key */
    float8 distance;
    int64 predecessor;
    int32 heap_idx;         /* index in priority queue, or -1 */
} DijkstraSTEntry;

/*
 * Lightweight priority queue for S-T Dijkstra.
 * Uses an array-based min-heap with hash table for O(1) lookup.
 */
typedef struct STPriorityQueue {
    int64 *node_ids;
    float8 *dists;
    int32 size;
    int32 capacity;
} STPriorityQueue;

static STPriorityQueue *
st_pq_create(int32 capacity)
{
    STPriorityQueue *pq = (STPriorityQueue *) palloc(sizeof(STPriorityQueue));
    pq->node_ids = (int64 *) palloc_extended(capacity * sizeof(int64), MCXT_ALLOC_HUGE);
    pq->dists = (float8 *) palloc_extended(capacity * sizeof(float8), MCXT_ALLOC_HUGE);
    pq->size = 0;
    pq->capacity = capacity;
    return pq;
}

static void
st_pq_free(STPriorityQueue *pq)
{
    pfree(pq->node_ids);
    pfree(pq->dists);
    pfree(pq);
}

static void
st_pq_swap(STPriorityQueue *pq, HTAB *htab, int32 i, int32 j)
{
    int64 tmp_id;
    float8 tmp_d;
    bool found;
    DijkstraSTEntry *ei, *ej;

    tmp_id = pq->node_ids[i];
    tmp_d = pq->dists[i];
    pq->node_ids[i] = pq->node_ids[j];
    pq->dists[i] = pq->dists[j];
    pq->node_ids[j] = tmp_id;
    pq->dists[j] = tmp_d;

    ei = (DijkstraSTEntry *) hash_search(htab, &pq->node_ids[i], HASH_FIND, &found);
    if (found) ei->heap_idx = i;
    ej = (DijkstraSTEntry *) hash_search(htab, &pq->node_ids[j], HASH_FIND, &found);
    if (found) ej->heap_idx = j;
}

static void
st_pq_heapify_up(STPriorityQueue *pq, HTAB *htab, int32 idx)
{
    int32 parent;
    while (idx > 0) {
        parent = (idx - 1) / 2;
        if (pq->dists[idx] >= pq->dists[parent])
            break;
        st_pq_swap(pq, htab, idx, parent);
        idx = parent;
    }
}

static void
st_pq_heapify_down(STPriorityQueue *pq, HTAB *htab, int32 idx)
{
    int32 left, right, smallest;
    while (true) {
        left = 2 * idx + 1;
        right = 2 * idx + 2;
        smallest = idx;
        if (left < pq->size && pq->dists[left] < pq->dists[smallest])
            smallest = left;
        if (right < pq->size && pq->dists[right] < pq->dists[smallest])
            smallest = right;
        if (smallest == idx)
            break;
        st_pq_swap(pq, htab, idx, smallest);
        idx = smallest;
    }
}

static void
st_pq_insert_or_update(STPriorityQueue *pq, HTAB *htab,
                        int64 node_id, float8 distance)
{
    bool found;
    DijkstraSTEntry *entry;

    entry = (DijkstraSTEntry *) hash_search(htab, &node_id, HASH_FIND, &found);
    if (!found)
        return;  /* should not happen */

    if (entry->heap_idx >= 0) {
        /* Already in queue — decrease key if better */
        if (distance < pq->dists[entry->heap_idx]) {
            pq->dists[entry->heap_idx] = distance;
            st_pq_heapify_up(pq, htab, entry->heap_idx);
        }
        return;
    }

    /* Insert new */
    if (pq->size >= pq->capacity) {
        int32 new_cap = pq->capacity * 2;
        pq->node_ids = (int64 *) repalloc_huge(pq->node_ids, new_cap * sizeof(int64));
        pq->dists = (float8 *) repalloc_huge(pq->dists, new_cap * sizeof(float8));
        pq->capacity = new_cap;
    }

    entry->heap_idx = pq->size;
    pq->node_ids[pq->size] = node_id;
    pq->dists[pq->size] = distance;
    pq->size++;
    st_pq_heapify_up(pq, htab, entry->heap_idx);
}

static bool
st_pq_extract_min(STPriorityQueue *pq, HTAB *htab,
                   int64 *out_node_id, float8 *out_dist)
{
    bool found;
    DijkstraSTEntry *entry;

    if (pq->size == 0)
        return false;

    *out_node_id = pq->node_ids[0];
    *out_dist = pq->dists[0];

    entry = (DijkstraSTEntry *) hash_search(htab, out_node_id, HASH_FIND, &found);
    if (found) entry->heap_idx = -1;

    pq->size--;
    if (pq->size > 0) {
        pq->node_ids[0] = pq->node_ids[pq->size];
        pq->dists[0] = pq->dists[pq->size];
        entry = (DijkstraSTEntry *) hash_search(htab, &pq->node_ids[0], HASH_FIND, &found);
        if (found) entry->heap_idx = 0;
        st_pq_heapify_down(pq, htab, 0);
    }
    return true;
}

/*
 * pdb_dijkstra_path — S-T Dijkstra with early termination
 *
 * Uses hash-table-based dynamic node discovery instead of pre-loading all nodes.
 * Terminates as soon as target is extracted from the priority queue (optimal).
 * For graphs where target is close to source, this explores far fewer nodes
 * than the full single-source variant.
 */
Datum
pdb_dijkstra_path(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    HASHCTL hash_ctl;
    HTAB *node_htab;
    DijkstraSTEntry *entry;
    STPriorityQueue *pq;
    PdbNbrSource *src;
    bool found_target = false;
    int i;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Get direction */
    if (!PG_ARGISNULL(2)) {
        direction_text = PG_GETARG_TEXT_PP(2);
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

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "distance", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Trivial case: same node */
    if (source_id == target_id) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        values[0] = Int32GetDatum(0);
        values[1] = Int64GetDatum(source_id);
        values[2] = Float8GetDatum(0.0);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        PG_RETURN_VOID();
    }

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Initialize hash table for dynamic node tracking */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(DijkstraSTEntry);
    hash_ctl.hcxt = CurrentMemoryContext;
    node_htab = hash_create("dijkstra_st_nodes", 256, &hash_ctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    /*
     * Each settled node's weighted neighbours come from one keyed read, on
     * plans prepared once for the whole search.
     */
    src = pdb_nbr_open(pdb_adj_mode(outgoing, incoming), true, PDB_NBR_KEYED);

    /* Initialize priority queue */
    pq = st_pq_create(256);

    /* Insert source node */
    {
        bool hash_found;
        entry = (DijkstraSTEntry *) hash_search(node_htab, &source_id,
                                                 HASH_ENTER, &hash_found);
        entry->distance = 0.0;
        entry->predecessor = -1;
        entry->heap_idx = -1;
        st_pq_insert_or_update(pq, node_htab, source_id, 0.0);
    }

    /* S-T Dijkstra with early termination */
    while (pq->size > 0)
    {
        int64 current_id;
        float8 current_dist;
        int64 *neighbors;
        float8 *weights;
        int32 neighbor_count;

        CHECK_FOR_INTERRUPTS();

        if (!st_pq_extract_min(pq, node_htab, &current_id, &current_dist))
            break;

        /* Early termination: target extracted = optimal path found */
        if (current_id == target_id) {
            found_target = true;
            break;
        }

        /* Skip stale entries */
        {
            bool hash_found;
            entry = (DijkstraSTEntry *) hash_search(node_htab, &current_id,
                                                     HASH_FIND, &hash_found);
            if (!hash_found || current_dist > entry->distance)
                continue;
        }

        /* Get weighted neighbors */
        get_weighted_neighbors(src, current_id, &neighbors, &weights, &neighbor_count);

        for (i = 0; i < neighbor_count; i++) {
            float8 new_dist = current_dist + weights[i];
            bool hash_found;
            DijkstraSTEntry *nbr_entry;
            CHECK_FOR_INTERRUPTS();

            nbr_entry = (DijkstraSTEntry *) hash_search(node_htab, &neighbors[i],
                                                         HASH_ENTER, &hash_found);
            if (!hash_found) {
                /* First time seeing this node */
                nbr_entry->distance = new_dist;
                nbr_entry->predecessor = current_id;
                nbr_entry->heap_idx = -1;
                st_pq_insert_or_update(pq, node_htab, neighbors[i], new_dist);
            } else if (new_dist < nbr_entry->distance) {
                /* Found a better path */
                nbr_entry->distance = new_dist;
                nbr_entry->predecessor = current_id;
                st_pq_insert_or_update(pq, node_htab, neighbors[i], new_dist);
            }
        }

        if (neighbors) pfree(neighbors);
        if (weights) pfree(weights);
    }

    /* Reconstruct and output path */
    if (found_target) {
        int64 *path;
        float8 *path_dists;
        int32 path_len = 0;
        int32 path_cap = 256;
        int64 current;
        bool hash_found;

        /*
         * The path arrays start small and double as the walk back along the
         * predecessors needs: a path can be as long as the graph.
         */
        path = (int64 *) palloc_extended(path_cap * sizeof(int64), MCXT_ALLOC_HUGE);
        path_dists = (float8 *) palloc_extended(path_cap * sizeof(float8), MCXT_ALLOC_HUGE);

        current = target_id;
        while (current != -1) {
            entry = (DijkstraSTEntry *) hash_search(node_htab, &current,
                                                     HASH_FIND, &hash_found);
            if (!hash_found) break;
            /*
             * A path visits each node at most once, so a chain longer than
             * the nodes reached means the predecessors form a cycle.
             */
            if (path_len >= (int32) hash_get_num_entries(node_htab))
                elog(ERROR, "shortest path: the predecessor chain does not reach the source");
            if (path_len == path_cap) {
                path_cap *= 2;
                path = (int64 *) repalloc_huge(path, path_cap * sizeof(int64));
                path_dists = (float8 *) repalloc_huge(path_dists, path_cap * sizeof(float8));
            }
            path[path_len] = current;
            path_dists[path_len] = entry->distance;
            path_len++;
            if (current == source_id) break;
            current = entry->predecessor;
        }

        /* Output in forward order */
        for (i = path_len - 1; i >= 0; i--) {
            Datum values[3];
            bool nulls[3] = {false, false, false};

            values[0] = Int32GetDatum(path_len - 1 - i);
            values[1] = Int64GetDatum(path[i]);
            values[2] = Float8GetDatum(path_dists[i]);

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }

        pfree(path);
        pfree(path_dists);
    }

    /* Cleanup */
    pdb_nbr_close(src);
    st_pq_free(pq);
    hash_destroy(node_htab);
    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_dijkstra_bidirectional — Bidirectional Dijkstra for S-T shortest path
 *
 * Runs two simultaneous Dijkstra searches: forward from source and backward
 * from target.  Each node either search settles may join the two halves of
 * a path; the search stops when no shorter join can remain (step 4 below).
 * Two searches that meet in the middle usually settle far fewer nodes than
 * one search from the source.
 *
 * Algorithm (Nicholson 1966, Pohl 1971):
 *   1. Maintain two priority queues and two distance tables
 *   2. Alternate extracting mins from forward and backward queues
 *   3. Track best known path cost (mu) through any meeting node
 *   4. Terminate when top_fwd + top_bwd >= mu
 *   5. Reconstruct path through the optimal meeting node
 *
 * Returns: TABLE (step INTEGER, node_id BIGINT, distance FLOAT8)
 */
Datum
pdb_dijkstra_bidirectional(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id", 1, "target_id");
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    text *direction_text;
    char *direction = "both";
    bool dir_outgoing = true;
    bool dir_incoming = true;

    HASHCTL hash_ctl;
    HTAB *fwd_htab;       /* forward search nodes */
    HTAB *bwd_htab;       /* backward search nodes */
    STPriorityQueue *fwd_pq;
    STPriorityQueue *bwd_pq;
    DijkstraSTEntry *entry;
    PdbNbrSource *fwd_src;
    PdbNbrSource *bwd_src;
    float8 mu = INFINITY; /* best known path cost */
    int64 meeting_node = -1;
    int i;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Get direction */
    if (!PG_ARGISNULL(2)) {
        direction_text = PG_GETARG_TEXT_PP(2);
        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);

        if (strcmp(direction, "outgoing") == 0) {
            dir_outgoing = true;
            dir_incoming = false;
        } else if (strcmp(direction, "incoming") == 0) {
            dir_outgoing = false;
            dir_incoming = true;
        } else if (strcmp(direction, "both") != 0) {
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
        }
    }

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "distance", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Trivial case */
    if (source_id == target_id) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        values[0] = Int32GetDatum(0);
        values[1] = Int64GetDatum(source_id);
        values[2] = Float8GetDatum(0.0);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        PG_RETURN_VOID();
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Initialize hash tables */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(DijkstraSTEntry);
    hash_ctl.hcxt = CurrentMemoryContext;

    fwd_htab = hash_create("bidir_fwd", 256, &hash_ctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
    bwd_htab = hash_create("bidir_bwd", 256, &hash_ctl,
                           HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    fwd_pq = st_pq_create(256);
    bwd_pq = st_pq_create(256);

    /*
     * One keyed weighted source per search direction; the backward search
     * reads the edges reversed, so 'both' shares one source.
     */
    fwd_src = pdb_nbr_open(pdb_adj_mode(dir_outgoing, dir_incoming), true, PDB_NBR_KEYED);
    if (dir_outgoing && dir_incoming)
        bwd_src = fwd_src;
    else
        bwd_src = pdb_nbr_open(pdb_adj_mode(dir_incoming, dir_outgoing), true, PDB_NBR_KEYED);

    /* Insert source into forward search */
    {
        bool hash_found;
        entry = (DijkstraSTEntry *) hash_search(fwd_htab, &source_id,
                                                 HASH_ENTER, &hash_found);
        entry->distance = 0.0;
        entry->predecessor = -1;
        entry->heap_idx = -1;
        st_pq_insert_or_update(fwd_pq, fwd_htab, source_id, 0.0);
    }

    /* Insert target into backward search */
    {
        bool hash_found;
        entry = (DijkstraSTEntry *) hash_search(bwd_htab, &target_id,
                                                 HASH_ENTER, &hash_found);
        entry->distance = 0.0;
        entry->predecessor = -1;
        entry->heap_idx = -1;
        st_pq_insert_or_update(bwd_pq, bwd_htab, target_id, 0.0);
    }

    /* Alternating bidirectional search */
    while (fwd_pq->size > 0 || bwd_pq->size > 0)
    {
        CHECK_FOR_INTERRUPTS();

        /* Termination: if both queue tops sum >= best known, done */
        {
            float8 top_fwd = (fwd_pq->size > 0) ? fwd_pq->dists[0] : INFINITY;
            float8 top_bwd = (bwd_pq->size > 0) ? bwd_pq->dists[0] : INFINITY;

            if (top_fwd + top_bwd >= mu)
                break;
        }

        /* Expand forward search (one step) */
        if (fwd_pq->size > 0)
        {
            int64 current_id;
            float8 current_dist;
            int64 *neighbors;
            float8 *weights;
            int32 neighbor_count;
            bool hash_found;

            if (!st_pq_extract_min(fwd_pq, fwd_htab, &current_id, &current_dist))
                goto expand_bwd;

            /* Skip stale */
            entry = (DijkstraSTEntry *) hash_search(fwd_htab, &current_id,
                                                     HASH_FIND, &hash_found);
            if (!hash_found || current_dist > entry->distance)
                goto expand_bwd;

            /* Check if backward search has settled this node */
            {
                DijkstraSTEntry *bwd_entry;
                bwd_entry = (DijkstraSTEntry *) hash_search(bwd_htab, &current_id,
                                                             HASH_FIND, &hash_found);
                if (hash_found && bwd_entry->heap_idx == -1) {
                    float8 path_cost = current_dist + bwd_entry->distance;
                    if (path_cost < mu) {
                        mu = path_cost;
                        meeting_node = current_id;
                    }
                }
            }

            /* Expand neighbors along the requested direction */
            get_weighted_neighbors(fwd_src, current_id, &neighbors, &weights, &neighbor_count);

            for (i = 0; i < neighbor_count; i++) {
                float8 new_dist = current_dist + weights[i];
                DijkstraSTEntry *nbr_entry;
                CHECK_FOR_INTERRUPTS();

                nbr_entry = (DijkstraSTEntry *) hash_search(fwd_htab, &neighbors[i],
                                                             HASH_ENTER, &hash_found);
                if (!hash_found) {
                    nbr_entry->distance = new_dist;
                    nbr_entry->predecessor = current_id;
                    nbr_entry->heap_idx = -1;
                    st_pq_insert_or_update(fwd_pq, fwd_htab, neighbors[i], new_dist);
                } else if (new_dist < nbr_entry->distance) {
                    nbr_entry->distance = new_dist;
                    nbr_entry->predecessor = current_id;
                    st_pq_insert_or_update(fwd_pq, fwd_htab, neighbors[i], new_dist);
                }

                /* Check meeting with backward */
                {
                    DijkstraSTEntry *bwd_entry;
                    bwd_entry = (DijkstraSTEntry *) hash_search(bwd_htab, &neighbors[i],
                                                                 HASH_FIND, &hash_found);
                    if (hash_found) {
                        float8 path_cost = new_dist + bwd_entry->distance;
                        if (path_cost < mu) {
                            mu = path_cost;
                            meeting_node = neighbors[i];
                        }
                    }
                }
            }

            if (neighbors) pfree(neighbors);
            if (weights) pfree(weights);
        }

expand_bwd:
        /* Expand backward search (one step) */
        if (bwd_pq->size > 0)
        {
            int64 current_id;
            float8 current_dist;
            int64 *neighbors;
            float8 *weights;
            int32 neighbor_count;
            bool hash_found;

            if (!st_pq_extract_min(bwd_pq, bwd_htab, &current_id, &current_dist))
                continue;

            /* Skip stale */
            entry = (DijkstraSTEntry *) hash_search(bwd_htab, &current_id,
                                                     HASH_FIND, &hash_found);
            if (!hash_found || current_dist > entry->distance)
                continue;

            /* Check if forward search has settled this node */
            {
                DijkstraSTEntry *fwd_entry;
                fwd_entry = (DijkstraSTEntry *) hash_search(fwd_htab, &current_id,
                                                             HASH_FIND, &hash_found);
                if (hash_found && fwd_entry->heap_idx == -1) {
                    float8 path_cost = current_dist + fwd_entry->distance;
                    if (path_cost < mu) {
                        mu = path_cost;
                        meeting_node = current_id;
                    }
                }
            }

            /* Expand neighbors along the reverse of the requested direction */
            get_weighted_neighbors(bwd_src, current_id, &neighbors, &weights, &neighbor_count);

            for (i = 0; i < neighbor_count; i++) {
                float8 new_dist = current_dist + weights[i];
                DijkstraSTEntry *nbr_entry;
                CHECK_FOR_INTERRUPTS();

                nbr_entry = (DijkstraSTEntry *) hash_search(bwd_htab, &neighbors[i],
                                                             HASH_ENTER, &hash_found);
                if (!hash_found) {
                    nbr_entry->distance = new_dist;
                    nbr_entry->predecessor = current_id;
                    nbr_entry->heap_idx = -1;
                    st_pq_insert_or_update(bwd_pq, bwd_htab, neighbors[i], new_dist);
                } else if (new_dist < nbr_entry->distance) {
                    nbr_entry->distance = new_dist;
                    nbr_entry->predecessor = current_id;
                    st_pq_insert_or_update(bwd_pq, bwd_htab, neighbors[i], new_dist);
                }

                /* Check meeting with forward */
                {
                    DijkstraSTEntry *fwd_entry;
                    fwd_entry = (DijkstraSTEntry *) hash_search(fwd_htab, &neighbors[i],
                                                                 HASH_FIND, &hash_found);
                    if (hash_found) {
                        float8 path_cost = new_dist + fwd_entry->distance;
                        if (path_cost < mu) {
                            mu = path_cost;
                            meeting_node = neighbors[i];
                        }
                    }
                }
            }

            if (neighbors) pfree(neighbors);
            if (weights) pfree(weights);
        }
    }

    /* Reconstruct path through meeting node */
    if (meeting_node >= 0 && !isinf(mu))
    {
        int64 *fwd_path;
        int64 *bwd_path;
        float8 *fwd_dists;
        float8 *bwd_dists;
        int32 fwd_len = 0, bwd_len = 0;
        int32 fwd_cap = 256, bwd_cap = 256;
        int64 current;
        bool hash_found;
        int32 step;

        /*
         * The path arrays start small and double as the walks back along the
         * predecessors need: a path can be as long as the graph.
         */
        fwd_path = (int64 *) palloc_extended(fwd_cap * sizeof(int64), MCXT_ALLOC_HUGE);
        bwd_path = (int64 *) palloc_extended(bwd_cap * sizeof(int64), MCXT_ALLOC_HUGE);
        fwd_dists = (float8 *) palloc_extended(fwd_cap * sizeof(float8), MCXT_ALLOC_HUGE);
        bwd_dists = (float8 *) palloc_extended(bwd_cap * sizeof(float8), MCXT_ALLOC_HUGE);

        /* Forward path: source → meeting (reversed) */
        current = meeting_node;
        while (current != -1) {
            entry = (DijkstraSTEntry *) hash_search(fwd_htab, &current,
                                                     HASH_FIND, &hash_found);
            if (!hash_found) break;
            /*
             * A path visits each node at most once, so a chain longer than
             * the nodes reached means the predecessors form a cycle.
             */
            if (fwd_len >= (int32) hash_get_num_entries(fwd_htab))
                elog(ERROR, "shortest path: the predecessor chain does not reach the source");
            if (fwd_len == fwd_cap) {
                fwd_cap *= 2;
                fwd_path = (int64 *) repalloc_huge(fwd_path, fwd_cap * sizeof(int64));
                fwd_dists = (float8 *) repalloc_huge(fwd_dists, fwd_cap * sizeof(float8));
            }
            fwd_path[fwd_len] = current;
            fwd_dists[fwd_len] = entry->distance;
            fwd_len++;
            if (current == source_id) break;
            current = entry->predecessor;
        }

        /* Backward path: meeting → target (skip meeting node itself) */
        entry = (DijkstraSTEntry *) hash_search(bwd_htab, &meeting_node,
                                                 HASH_FIND, &hash_found);
        if (hash_found && entry->predecessor != -1) {
            current = entry->predecessor;
            while (current != -1) {
                entry = (DijkstraSTEntry *) hash_search(bwd_htab, &current,
                                                         HASH_FIND, &hash_found);
                if (!hash_found) break;
                /*
                 * A path visits each node at most once, so a chain longer than
                 * the nodes reached means the predecessors form a cycle.
                 */
                if (bwd_len >= (int32) hash_get_num_entries(bwd_htab))
                    elog(ERROR, "shortest path: the predecessor chain does not reach the source");
                if (bwd_len == bwd_cap) {
                    bwd_cap *= 2;
                    bwd_path = (int64 *) repalloc_huge(bwd_path, bwd_cap * sizeof(int64));
                    bwd_dists = (float8 *) repalloc_huge(bwd_dists, bwd_cap * sizeof(float8));
                }
                bwd_path[bwd_len] = current;
                bwd_dists[bwd_len] = entry->distance;
                bwd_len++;
                if (current == target_id) break;
                current = entry->predecessor;
            }
        }

        /* Output: forward path (reversed) then backward path */
        step = 0;

        /* Forward half: source → meeting (stored reversed, output forward) */
        for (i = fwd_len - 1; i >= 0; i--) {
            Datum values[3];
            bool nulls[3] = {false, false, false};
            values[0] = Int32GetDatum(step++);
            values[1] = Int64GetDatum(fwd_path[i]);
            values[2] = Float8GetDatum(fwd_dists[i]);
            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }

        /* Backward half: meeting+1 → target (compute cumulative distances) */
        for (i = 0; i < bwd_len; i++) {
            Datum values[3];
            bool nulls[3] = {false, false, false};
            /* Distance = mu - backward_distance (convert backward to forward) */
            float8 cumulative = mu - bwd_dists[i];
            values[0] = Int32GetDatum(step++);
            values[1] = Int64GetDatum(bwd_path[i]);
            values[2] = Float8GetDatum(cumulative);
            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }

        pfree(fwd_path);
        pfree(bwd_path);
        pfree(fwd_dists);
        pfree(bwd_dists);
    }

    /* Cleanup */
    if (bwd_src != fwd_src)
        pdb_nbr_close(bwd_src);
    pdb_nbr_close(fwd_src);
    st_pq_free(fwd_pq);
    st_pq_free(bwd_pq);
    hash_destroy(fwd_htab);
    hash_destroy(bwd_htab);
    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_shortest_path_auto — Automatic algorithm selection for shortest path
 *
 * Chooses between breadth-first search (BFS), bidirectional Dijkstra and A*
 * from the graph's properties and the direction asked for:
 *   1. A* (with a Euclidean heuristic) when some edge in the current graph
 *      has a weight other than NULL or 1.0, the source or the target has
 *      x and y properties, and the direction is 'both'
 *   2. Otherwise bidirectional Dijkstra when the edges are weighted or the
 *      direction is not 'outgoing'
 *   3. Otherwise BFS (unweighted edges followed outgoing)
 *
 * Returns: TABLE (algorithm TEXT, step INTEGER, node_id BIGINT, distance FLOAT8)
 */
Datum
pdb_shortest_path_auto(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id", 1, "target_id");
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    text *direction_text;
    char *direction = "both";
    bool has_weights = false;
    bool has_coords = false;
    const char *algorithm_name;
    StringInfoData query;
    int ret, i;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Get direction: one of the keywords the delegated searches take */
    if (!PG_ARGISNULL(2)) {
        direction_text = PG_GETARG_TEXT_PP(2);
        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);
    }

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(4);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "algorithm", TEXTOID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "step", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 4, "distance", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Connect to SPI and probe graph properties */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();

        /* Check for non-trivial weights in the current graph */
        initStringInfo(&query);
        appendStringInfoString(&query,
            "SELECT EXISTS(SELECT 1 FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query,
            "WHERE e.weight IS NOT NULL AND e.weight <> 1.0 LIMIT 1)");
        ret = SPI_execute(query.data, true, 1);
        pfree(query.data);
        if (ret == SPI_OK_SELECT && SPI_processed > 0) {
            bool isnull;
            has_weights = DatumGetBool(
                SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Check for spatial coordinates on source and target nodes in the current graph */
        if (has_weights) {
            initStringInfo(&query);
            appendStringInfoString(&query,
                "SELECT EXISTS("
                "  SELECT 1 FROM pdb_nodes n ");
            pdb_scope_join(&query, "n", PDB_SCOPE_NODE, gid);
            appendStringInfo(&query,
                "  WHERE n.node_id IN (" INT64_FORMAT ", " INT64_FORMAT ") "
                "  AND n.properties ? 'x' AND n.properties ? 'y'"
                "  LIMIT 1"
                ")",
                source_id,
                target_id);
            ret = SPI_execute(query.data, true, 1);
            pfree(query.data);
            if (ret == SPI_OK_SELECT && SPI_processed > 0) {
                bool isnull;
                has_coords = DatumGetBool(
                    SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
            }
        }
    }

    /*
     * Select algorithm -- prefer bidirectional for weighted S-T queries.
     * The BFS follows outgoing edges only and A* treats every edge as
     * undirected, so each serves only that direction; the bidirectional
     * Dijkstra takes any.
     */
    if (has_weights && has_coords && strcmp(direction, "both") == 0)
        algorithm_name = "astar";
    else if (has_weights || strcmp(direction, "outgoing") != 0)
        algorithm_name = "dijkstra_bidir";
    else
        algorithm_name = "bfs";

    /* Execute the chosen algorithm via SQL delegation */
    initStringInfo(&query);

    if (strcmp(algorithm_name, "bfs") == 0) {
        /* BFS: use pdb_find_shortest_path, returns integer[] of node IDs */
        appendStringInfo(&query,
            "SELECT unnest(pdb_find_shortest_path(" INT64_FORMAT ", " INT64_FORMAT "))",
            source_id, target_id);

        ret = SPI_execute(query.data, true, 0);
        pfree(query.data);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                Datum values[4];
                bool nulls[4] = {false, false, false, false};

                values[0] = CStringGetTextDatum(algorithm_name);
                values[1] = Int32GetDatum(i);
                values[2] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 1, &isnull);
                values[3] = Float8GetDatum((float8) i);  /* hop count as distance */

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    } else if (strcmp(algorithm_name, "astar") == 0) {
        /* A*: use pdb_astar_path */
        appendStringInfo(&query,
            "SELECT step, node_id, cost FROM pdb_astar_path(" INT64_FORMAT ", " INT64_FORMAT ")",
            source_id, target_id);

        ret = SPI_execute(query.data, true, 0);
        pfree(query.data);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                Datum values[4];
                bool nulls[4] = {false, false, false, false};

                values[0] = CStringGetTextDatum(algorithm_name);
                values[1] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 1, &isnull);
                values[2] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 2, &isnull);
                values[3] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 3, &isnull);

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    } else {
        /* Bidirectional Dijkstra: use pdb_dijkstra_bidirectional */
        appendStringInfo(&query,
            "SELECT step, node_id, distance FROM pdb_dijkstra_bidirectional(" INT64_FORMAT ", " INT64_FORMAT ", %s)",
            source_id, target_id, quote_literal_cstr(direction));

        ret = SPI_execute(query.data, true, 0);
        pfree(query.data);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                Datum values[4];
                bool nulls[4] = {false, false, false, false};

                values[0] = CStringGetTextDatum(algorithm_name);
                values[1] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 1, &isnull);
                values[2] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 2, &isnull);
                values[3] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 3, &isnull);

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    }

    SPI_finish();
    PG_RETURN_VOID();
}

/* ============================================================================
 * Landmark-Based Shortest Path Index (ALT Algorithm)
 * ============================================================================
 * Pre-computes distances from k landmark nodes to all other nodes.
 * At query time, uses triangle inequality as A* heuristic:
 *   h(u, target) = max over all landmarks L of |d(u,L) - d(target,L)|
 *
 * This gives a tight admissible heuristic that dramatically reduces the
 * search space compared to plain Dijkstra.
 *
 * References:
 *   Goldberg & Harrelson (2005): "Computing the Shortest Path: A* Search
 *   Meets Graph Theory" (ALT algorithm)
 * ============================================================================ */

/*
 * pdb_sp_landmarks_build — Build landmark index
 *
 * Selects k high-degree nodes as landmarks, runs Dijkstra from each,
 * and stores distances in pdb_sp_landmarks table.
 */
Datum
pdb_sp_landmarks_build(PG_FUNCTION_ARGS)
{
    int32 k = PG_GETARG_INT32(0);
    int ret;
    StringInfoData sql;

    if (k < 1 || k > 100)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("landmark count must be between 1 and 100, got %d", k)));

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Create/recreate landmarks table */
    SPI_execute("DROP TABLE IF EXISTS pdb_sp_landmarks", false, 0);
    SPI_execute(
        "CREATE TABLE pdb_sp_landmarks ("
        "  landmark_id BIGINT NOT NULL,"
        "  node_id BIGINT NOT NULL,"
        "  distance DOUBLE PRECISION NOT NULL,"
        "  PRIMARY KEY (landmark_id, node_id)"
        ")", false, 0);

    /* Select k landmarks: highest degree nodes in the current graph */
    initStringInfo(&sql);
    appendStringInfoString(&sql,
        "SELECT node_id, degree FROM ("
        "  SELECT n.node_id,"
        "    (SELECT count(*) FROM pdb_edges e");
    pdb_scope_join(&sql, "e", PDB_SCOPE_EDGE, get_current_graph_id());
    appendStringInfoString(&sql,
        "     WHERE e.from_node = n.node_id OR e.to_node = n.node_id) AS degree"
        "  FROM pdb_nodes n");
    pdb_scope_join(&sql, "n", PDB_SCOPE_NODE, get_current_graph_id());
    appendStringInfo(&sql,
        ") sub"
        " ORDER BY degree DESC LIMIT %d",
        k);

    ret = SPI_execute(sql.data, true, 0);
    pfree(sql.data);

    if (ret != SPI_OK_SELECT || SPI_processed == 0) {
        SPI_finish();
        PG_RETURN_INT32(0);
    }

    /*
     * Store each landmark's distances from pdb_dijkstra(), which follows
     * edges in both directions.  The landmark ids are int64 because node
     * ids are BIGINT: a narrower type would turn a large id into one that
     * pdb_dijkstra() cannot find.
     */
    {
        int32  num_landmarks = (int32) SPI_processed;
        int64 *landmark_ids  = (int64 *) palloc_extended(num_landmarks * sizeof(int64), MCXT_ALLOC_HUGE);
        int li;

        for (li = 0; li < num_landmarks; li++) {
            bool isnull;
            landmark_ids[li] = DatumGetInt64(
                SPI_getbinval(SPI_tuptable->vals[li],
                              SPI_tuptable->tupdesc, 1, &isnull));
        }

        for (li = 0; li < num_landmarks; li++) {
            CHECK_FOR_INTERRUPTS();

            initStringInfo(&sql);
            appendStringInfo(&sql,
                "INSERT INTO pdb_sp_landmarks (landmark_id, node_id, distance) "
                "SELECT " INT64_FORMAT ", node_id, distance FROM pdb_dijkstra(" INT64_FORMAT ") "
                "WHERE distance < 'infinity'::float8",
                landmark_ids[li], landmark_ids[li]);

            ret = SPI_execute(sql.data, false, 0);
            pfree(sql.data);

            if (ret != SPI_OK_INSERT)
                elog(WARNING, "Failed to insert distances for landmark " INT64_FORMAT,
                     landmark_ids[li]);
        }

        /* Create index for fast lookup */
        SPI_execute(
            "CREATE INDEX IF NOT EXISTS idx_sp_landmarks_node "
            "ON pdb_sp_landmarks (node_id)", false, 0);

        pfree(landmark_ids);

        SPI_finish();
        PG_RETURN_INT32(num_landmarks);
    }
}

/*
 * pdb_sp_landmarks_query — Query shortest path using landmark heuristic
 *
 * A* search using landmark-based triangle inequality heuristic, over the
 * table pdb_sp_landmarks_build() writes.  Without that table it returns
 * pdb_dijkstra_path()'s answer instead.
 */
Datum
pdb_sp_landmarks_query(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);

    HASHCTL hash_ctl;
    HTAB *node_htab;
    DijkstraSTEntry *entry;
    STPriorityQueue *pq;  /* ordered by f = g + h */
    PdbNbrSource *src;
    bool found_target = false;
    int i;

    /* Landmark data for target */
    int32 num_landmarks = 0;
    int64 *lm_ids = NULL;
    float8 *lm_target_dists = NULL;
    SPIPlanPtr lm_plan = NULL;  /* freed with the SPI connection */

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "distance", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Trivial case */
    if (source_id == target_id) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        values[0] = Int32GetDatum(0);
        values[1] = Int64GetDatum(source_id);
        values[2] = Float8GetDatum(0.0);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        PG_RETURN_VOID();
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Check if landmark table exists */
    {
        int ret = SPI_execute(
            "SELECT 1 FROM pg_class WHERE relname = 'pdb_sp_landmarks' "
            "AND relnamespace = 'plexaridb'::regnamespace LIMIT 1",
            true, 1);
        if (ret != SPI_OK_SELECT || SPI_processed == 0) {
            /* No landmarks — fall back to regular S-T Dijkstra */
            StringInfoData fallback;
            initStringInfo(&fallback);
            appendStringInfo(&fallback,
                "SELECT step, node_id, distance FROM pdb_dijkstra_path(" INT64_FORMAT ", " INT64_FORMAT ")",
                source_id, target_id);

            ret = SPI_execute(fallback.data, true, 0);
            pfree(fallback.data);

            if (ret == SPI_OK_SELECT) {
                for (i = 0; i < (int) SPI_processed; i++) {
                    bool isnull;
                    Datum values[3];
                    bool nulls[3] = {false, false, false};
                    values[0] = SPI_getbinval(SPI_tuptable->vals[i],
                                              SPI_tuptable->tupdesc, 1, &isnull);
                    values[1] = SPI_getbinval(SPI_tuptable->vals[i],
                                              SPI_tuptable->tupdesc, 2, &isnull);
                    values[2] = SPI_getbinval(SPI_tuptable->vals[i],
                                              SPI_tuptable->tupdesc, 3, &isnull);
                    tuplestore_putvalues(tupstore, tupdesc, values, nulls);
                }
            }
            SPI_finish();
            PG_RETURN_VOID();
        }
    }

    /*
     * One generic plan, prepared once, reads a node's landmark distances
     * for the target and for every neighbour the search reaches.
     */
    {
        Oid         lm_argtypes[1] = {INT8OID};

        lm_plan = SPI_prepare_cursor("SELECT landmark_id, distance FROM pdb_sp_landmarks "
                                     "WHERE node_id = $1 ORDER BY landmark_id",
                                     1, lm_argtypes, CURSOR_OPT_GENERIC_PLAN);
        if (lm_plan == NULL)
            elog(ERROR, "pdb_sp_landmarks_query: SPI_prepare failed: %s",
                 SPI_result_code_string(SPI_result));
    }

    /* Load landmark distances for target node */
    {
        Datum       lm_arg[1];
        int ret;

        lm_arg[0] = Int64GetDatum(target_id);
        ret = SPI_execute_plan(lm_plan, lm_arg, NULL, true, 0);

        if (ret == SPI_OK_SELECT && SPI_processed > 0) {
            num_landmarks = (int32) SPI_processed;
            lm_ids = (int64 *) palloc_extended(num_landmarks * sizeof(int64), MCXT_ALLOC_HUGE);
            lm_target_dists = (float8 *) palloc_extended(num_landmarks * sizeof(float8), MCXT_ALLOC_HUGE);

            for (i = 0; i < num_landmarks; i++) {
                bool isnull;
                lm_ids[i] = DatumGetInt64(
                    SPI_getbinval(SPI_tuptable->vals[i],
                                  SPI_tuptable->tupdesc, 1, &isnull));
                lm_target_dists[i] = DatumGetFloat8(
                    SPI_getbinval(SPI_tuptable->vals[i],
                                  SPI_tuptable->tupdesc, 2, &isnull));
            }
        }
    }

    /* Initialize hash table and priority queue */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(DijkstraSTEntry);
    hash_ctl.hcxt = CurrentMemoryContext;
    node_htab = hash_create("landmark_query_nodes", 256, &hash_ctl,
                            HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    /*
     * Each expanded node's weighted neighbours, in both directions, come
     * from one keyed read on a plan prepared once.
     */
    src = pdb_nbr_open(PDB_ADJ_BOTH, true, PDB_NBR_KEYED);

    pq = st_pq_create(256);

    /* Insert source */
    {
        bool hash_found;
        entry = (DijkstraSTEntry *) hash_search(node_htab, &source_id,
                                                 HASH_ENTER, &hash_found);
        entry->distance = 0.0;
        entry->predecessor = -1;
        entry->heap_idx = -1;
        st_pq_insert_or_update(pq, node_htab, source_id, 0.0);  /* f = 0 + h */
    }

    /* A* with landmark heuristic */
    while (pq->size > 0) {
        int64 current_id;
        float8 current_f;
        float8 current_g;
        int64 *neighbors;
        float8 *weights;
        int32 neighbor_count;
        bool hash_found;

        CHECK_FOR_INTERRUPTS();

        if (!st_pq_extract_min(pq, node_htab, &current_id, &current_f))
            break;

        /* Get actual g-cost */
        entry = (DijkstraSTEntry *) hash_search(node_htab, &current_id,
                                                 HASH_FIND, &hash_found);
        if (!hash_found) break;
        current_g = entry->distance;

        /* Early termination */
        if (current_id == target_id) {
            found_target = true;
            break;
        }

        /* Skip stale */
        if (current_f > current_g + INFINITY / 2)
            continue;

        /* Expand neighbors */
        get_weighted_neighbors(src, current_id, &neighbors, &weights, &neighbor_count);

        for (i = 0; i < neighbor_count; i++) {
            float8 new_g = current_g + weights[i];
            float8 h = 0.0;
            float8 new_f;
            DijkstraSTEntry *nbr_entry;

            /* Compute landmark heuristic for this neighbor */
            if (num_landmarks > 0) {
                /* Look up neighbor's landmark distances */
                Datum       lm_arg[1];
                int ret, j;

                lm_arg[0] = Int64GetDatum(neighbors[i]);
                ret = SPI_execute_plan(lm_plan, lm_arg, NULL, true, 0);

                if (ret == SPI_OK_SELECT) {
                    for (j = 0; j < (int) SPI_processed && j < num_landmarks; j++) {
                        bool isnull;
                        int64 lm_id;
                        float8 d_nbr_lm;
                        int lk;
                        CHECK_FOR_INTERRUPTS();

                        lm_id = DatumGetInt64(
                            SPI_getbinval(SPI_tuptable->vals[j],
                                          SPI_tuptable->tupdesc, 1, &isnull));
                        d_nbr_lm = DatumGetFloat8(
                            SPI_getbinval(SPI_tuptable->vals[j],
                                          SPI_tuptable->tupdesc, 2, &isnull));

                        /* Find matching landmark for target */
                        for (lk = 0; lk < num_landmarks; lk++) {
                            if (lm_ids[lk] == lm_id) {
                                float8 lb = fabs(d_nbr_lm - lm_target_dists[lk]);
                                if (lb > h) h = lb;
                                break;
                            }
                        }
                    }
                }
            }

            new_f = new_g + h;

            nbr_entry = (DijkstraSTEntry *) hash_search(node_htab, &neighbors[i],
                                                         HASH_ENTER, &hash_found);
            if (!hash_found) {
                nbr_entry->distance = new_g;
                nbr_entry->predecessor = current_id;
                nbr_entry->heap_idx = -1;
                st_pq_insert_or_update(pq, node_htab, neighbors[i], new_f);
            } else if (new_g < nbr_entry->distance) {
                nbr_entry->distance = new_g;
                nbr_entry->predecessor = current_id;
                st_pq_insert_or_update(pq, node_htab, neighbors[i], new_f);
            }
        }

        if (neighbors) pfree(neighbors);
        if (weights) pfree(weights);
    }

    /* Reconstruct path */
    if (found_target) {
        int64 *path;
        float8 *path_dists;
        int32 path_len = 0;
        int32 path_cap = 256;
        int64 current;
        bool hash_found;

        /*
         * The path arrays start small and double as the walk back along the
         * predecessors needs: a path can be as long as the graph.
         */
        path = (int64 *) palloc_extended(path_cap * sizeof(int64), MCXT_ALLOC_HUGE);
        path_dists = (float8 *) palloc_extended(path_cap * sizeof(float8), MCXT_ALLOC_HUGE);

        current = target_id;
        while (current != -1) {
            entry = (DijkstraSTEntry *) hash_search(node_htab, &current,
                                                     HASH_FIND, &hash_found);
            if (!hash_found) break;
            /*
             * A path visits each node at most once, so a chain longer than
             * the nodes reached means the predecessors form a cycle.
             */
            if (path_len >= (int32) hash_get_num_entries(node_htab))
                elog(ERROR, "shortest path: the predecessor chain does not reach the source");
            if (path_len == path_cap) {
                path_cap *= 2;
                path = (int64 *) repalloc_huge(path, path_cap * sizeof(int64));
                path_dists = (float8 *) repalloc_huge(path_dists, path_cap * sizeof(float8));
            }
            path[path_len] = current;
            path_dists[path_len] = entry->distance;
            path_len++;
            if (current == source_id) break;
            current = entry->predecessor;
        }

        for (i = path_len - 1; i >= 0; i--) {
            Datum values[3];
            bool nulls[3] = {false, false, false};
            values[0] = Int32GetDatum(path_len - 1 - i);
            values[1] = Int64GetDatum(path[i]);
            values[2] = Float8GetDatum(path_dists[i]);
            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }

        pfree(path);
        pfree(path_dists);
    }

    pdb_nbr_close(src);
    st_pq_free(pq);
    hash_destroy(node_htab);
    if (lm_ids) pfree(lm_ids);
    if (lm_target_dists) pfree(lm_target_dists);
    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_sp_landmarks_stats — Show landmark index statistics
 */
Datum
pdb_sp_landmarks_stats(PG_FUNCTION_ARGS)
{
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "landmark_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "reachable_nodes", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "max_distance", FLOAT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int ret = SPI_execute(
            "SELECT landmark_id, count(*)::integer AS reachable, max(distance) "
            "FROM pdb_sp_landmarks GROUP BY landmark_id ORDER BY landmark_id",
            true, 0);

        if (ret == SPI_OK_SELECT) {
            int i;
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                Datum values[3];
                bool nulls[3] = {false, false, false};

                values[0] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 1, &isnull);
                values[1] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 2, &isnull);
                values[2] = SPI_getbinval(SPI_tuptable->vals[i],
                                          SPI_tuptable->tupdesc, 3, &isnull);

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    }

    SPI_finish();
    PG_RETURN_VOID();
}

/* ============================================================================
 * EDGE-EXPANDED DIJKSTRA WITH TURN COSTS
 *
 * Standard Dijkstra operates on a node graph: state = node_id.
 * Turn-cost Dijkstra operates on an edge-expanded graph: state = (node_id, edge_type).
 * Each state represents "arriving at node_id via an edge of type edge_type".
 *
 * When transitioning from state (v, type_in) to neighbor w via edge of type_out,
 * the cost is: edge_weight(v,w) + turn_cost_fn(type_in, type_out, v).
 *
 * The turn_cost_fn is a user-defined PostgreSQL function:
 *   fn(from_type TEXT, to_type TEXT, via_node BIGINT) RETURNS FLOAT8
 *
 * Returns the shortest path considering both edge weights and turn penalties.
 * ============================================================================ */

/*
 * Edge-expanded state key: (node_id, edge_type_hash).  The key is hashed
 * as bytes, so every key is zeroed before its fields are set: the padding
 * after type_hash takes part in the hash.
 */
typedef struct TurnCostKey {
    int64 node_id;
    uint32 type_hash;     /* hash of incoming edge type string */
} TurnCostKey;

typedef struct TurnCostEntry {
    TurnCostKey key;
    float8 distance;
    TurnCostKey predecessor;
    int32 heap_idx;
    char edge_type[64];   /* incoming edge type (for turn cost lookup) */
} TurnCostEntry;

/* Priority queue for turn-cost Dijkstra */
typedef struct TCPriorityQueue {
    TurnCostKey *keys;
    float8 *dists;
    int32 size;
    int32 capacity;
} TCPriorityQueue;

static uint32
hash_edge_type(const char *type)
{
    uint32 h = 5381;
    if (!type) return 0;
    while (*type)
        h = ((h << 5) + h) + (unsigned char)*type++;
    return h;
}

static TCPriorityQueue *
tc_pq_create(int32 capacity)
{
    TCPriorityQueue *pq = palloc(sizeof(TCPriorityQueue));
    pq->keys = palloc_extended(capacity * sizeof(TurnCostKey), MCXT_ALLOC_HUGE);
    pq->dists = palloc_extended(capacity * sizeof(float8), MCXT_ALLOC_HUGE);
    pq->size = 0;
    pq->capacity = capacity;
    return pq;
}

static void
tc_pq_ensure_capacity(TCPriorityQueue *pq)
{
    if (pq->size >= pq->capacity) {
        int32 new_cap = pq->capacity * 2;
        pq->keys = repalloc_huge(pq->keys, new_cap * sizeof(TurnCostKey));
        pq->dists = repalloc_huge(pq->dists, new_cap * sizeof(float8));
        pq->capacity = new_cap;
    }
}

/* Simple insert (lazy deletion — no decrease-key, insert duplicates) */
static void
tc_pq_insert(TCPriorityQueue *pq, TurnCostKey key, float8 dist)
{
    int32 idx;

    tc_pq_ensure_capacity(pq);
    idx = pq->size++;
    pq->keys[idx] = key;
    pq->dists[idx] = dist;

    /* Heapify up */
    while (idx > 0) {
        int32 parent = (idx - 1) / 2;
        if (pq->dists[parent] <= pq->dists[idx])
            break;
        { TurnCostKey tk = pq->keys[parent]; pq->keys[parent] = pq->keys[idx]; pq->keys[idx] = tk; }
        { float8 td = pq->dists[parent]; pq->dists[parent] = pq->dists[idx]; pq->dists[idx] = td; }
        idx = parent;
    }
}

static bool
tc_pq_extract_min(TCPriorityQueue *pq, TurnCostKey *out_key, float8 *out_dist)
{
    if (pq->size == 0)
        return false;

    *out_key = pq->keys[0];
    *out_dist = pq->dists[0];

    pq->size--;
    if (pq->size > 0) {
        int32 idx = 0;
        pq->keys[0] = pq->keys[pq->size];
        pq->dists[0] = pq->dists[pq->size];
        /* Heapify down */
        while (true) {
            int32 smallest = idx;
            int32 left = 2 * idx + 1;
            int32 right = 2 * idx + 2;
            if (left < pq->size && pq->dists[left] < pq->dists[smallest])
                smallest = left;
            if (right < pq->size && pq->dists[right] < pq->dists[smallest])
                smallest = right;
            if (smallest == idx) break;
            { TurnCostKey tk = pq->keys[smallest]; pq->keys[smallest] = pq->keys[idx]; pq->keys[idx] = tk; }
            { float8 td = pq->dists[smallest]; pq->dists[smallest] = pq->dists[idx]; pq->dists[idx] = td; }
            idx = smallest;
        }
    }
    return true;
}

/*
 * The read of a node's edges with their types (scoped to the current graph
 * via pdb_edge_scope), prepared once per call: the walk runs it once per
 * (node, arriving type) state it settles.
 */
static SPIPlanPtr
prepare_typed_neighbors(bool outgoing, bool incoming)
{
    StringInfoData query;
    int gid = get_current_graph_id();
    Oid argtypes[1] = {INT8OID};
    SPIPlanPtr plan;

    initStringInfo(&query);

    if (outgoing && incoming) {
        appendStringInfoString(&query,
            "SELECT DISTINCT "
            "  CASE WHEN e.from_node = $1 THEN e.to_node ELSE e.from_node END AS neighbor, "
            "  e.weight, e.edge_type "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query, "WHERE e.from_node = $1 OR e.to_node = $1");
    } else if (outgoing) {
        appendStringInfoString(&query,
            "SELECT e.to_node AS neighbor, e.weight, e.edge_type FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query, "WHERE e.from_node = $1");
    } else {
        appendStringInfoString(&query,
            "SELECT e.from_node AS neighbor, e.weight, e.edge_type FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfoString(&query, "WHERE e.to_node = $1");
    }

    /*
     * PostgreSQL's plan cache chooses between a generic and a custom plan.
     * On the default graph it settles on a generic plan, planned once.  On
     * a named graph a generic plan would hash the whole graph-membership
     * join into every read, so it plans a custom plan for each node.
     */
    plan = SPI_prepare(query.data, 1, argtypes);
    if (plan == NULL)
        elog(ERROR, "pdb_dijkstra_turn_cost: SPI_prepare failed: %s",
             SPI_result_code_string(SPI_result));
    pfree(query.data);
    return plan;
}

/* Fetch a node's edges with their types on the prepared read */
static void
get_typed_neighbors(SPIPlanPtr plan, int64 node_id, int64 **neighbors, float8 **weights,
                    char ***edge_types, int32 *count)
{
    Datum args[1];
    int ret, i;

    args[0] = Int64GetDatum(node_id);
    ret = SPI_execute_plan(plan, args, NULL, true, 0);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "SPI_execute failed");

    *count = SPI_processed;
    if (*count > 0) {
        *neighbors = palloc_extended(*count * sizeof(int64), MCXT_ALLOC_HUGE);
        *weights = palloc_extended(*count * sizeof(float8), MCXT_ALLOC_HUGE);
        *edge_types = palloc_extended(*count * sizeof(char *), MCXT_ALLOC_HUGE);

        for (i = 0; i < *count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];

            (*neighbors)[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            (*weights)[i] = isnull ? 1.0 : DatumGetFloat4(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            if (isnull) (*weights)[i] = 1.0;

            {
                char *et = SPI_getvalue(tuple, SPI_tuptable->tupdesc, 3);
                (*edge_types)[i] = et ? pstrdup(et) : pstrdup("");
            }
        }
    } else {
        *neighbors = NULL;
        *weights = NULL;
        *edge_types = NULL;
    }
}

/*
 * The caller's turn-cost function, resolved once to the one function of
 * that name taking (text, text, bigint), and a plan that calls it by its
 * quoted, schema-qualified name with the arguments bound.  The name is
 * never placed into SQL as given.  Runs under an open SPI connection.
 */
static SPIPlanPtr
prepare_turn_cost(text *fn_text)
{
    Oid         argtypes[3] = {TEXTOID, TEXTOID, INT8OID};
    Oid         fn_oid;
    char       *qname;
    char       *query;
    SPIPlanPtr  plan;

    fn_oid = LookupFuncName(textToQualifiedNameList(fn_text), 3, argtypes, false);
    qname = quote_qualified_identifier(get_namespace_name(get_func_namespace(fn_oid)),
                                       get_func_name(fn_oid));
    query = psprintf("SELECT %s($1, $2, $3)::float8", qname);
    plan = SPI_prepare(query, 3, argtypes);
    if (plan == NULL)
        elog(ERROR, "could not plan the turn-cost call: %s",
             SPI_result_code_string(SPI_result));
    pfree(query);
    return plan;
}

/* One turn's cost from the prepared turn-cost call; NULL counts as 0. */
static float8
eval_turn_cost(SPIPlanPtr plan, const char *from_type, const char *to_type,
               int64 via_node)
{
    Datum       args[3];
    int         ret;
    float8      cost = 0.0;

    args[0] = CStringGetTextDatum(from_type);
    args[1] = CStringGetTextDatum(to_type);
    args[2] = Int64GetDatum(via_node);

    ret = SPI_execute_plan(plan, args, NULL, true, 1);

    if (ret == SPI_OK_SELECT && SPI_processed > 0) {
        bool isnull;
        Datum val = SPI_getbinval(SPI_tuptable->vals[0],
                                  SPI_tuptable->tupdesc, 1, &isnull);
        if (!isnull)
            cost = DatumGetFloat8(val);
    }
    SPI_freetuptable(SPI_tuptable);
    pfree(DatumGetPointer(args[0]));
    pfree(DatumGetPointer(args[1]));

    return cost;
}

/*
 * pdb_dijkstra_turn_cost — Shortest path with user-defined turn costs
 */
Datum
pdb_dijkstra_turn_cost(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id", 1, "target_id");
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    text *fn_text;
    SPIPlanPtr turn_plan;
    SPIPlanPtr typed_plan;      /* freed with the SPI connection */
    char *direction = "both";
    bool outgoing = true, incoming = true;

    HASHCTL hash_ctl;
    HTAB *state_htab;
    TCPriorityQueue *pq;
    TurnCostKey found_key;
    bool found_target = false;
    int i;
    int max_states = 50000;
    int states_explored = 0;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx, oldcontext;

    /* The turn-cost function's name: resolved once SPI is connected */
    if (PG_ARGISNULL(2))
        ereport(ERROR,
                (errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
                 errmsg("turn_cost_fn must not be null")));
    fn_text = PG_GETARG_TEXT_PP(2);

    /* Get direction */
    if (!PG_ARGISNULL(3)) {
        text *dir_text = PG_GETARG_TEXT_PP(3);
        direction = pdb_direction_text(dir_text, PDB_DIRECTION_WORDS_LONG);
        if (strcmp(direction, "outgoing") == 0) { outgoing = true; incoming = false; }
        else if (strcmp(direction, "incoming") == 0) { outgoing = false; incoming = true; }
    }

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;
    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(4);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "distance", FLOAT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 4, "edge_type", TEXTOID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;
    MemoryContextSwitchTo(oldcontext);

    /* Trivial case */
    if (source_id == target_id) {
        Datum values[4];
        bool nulls[4] = {false, false, false, true};
        values[0] = Int32GetDatum(0);
        values[1] = Int64GetDatum(source_id);
        values[2] = Float8GetDatum(0.0);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        PG_RETURN_VOID();
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    turn_plan = prepare_turn_cost(fn_text);
    typed_plan = prepare_typed_neighbors(outgoing, incoming);

    /* Hash table for edge-expanded states */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(TurnCostKey);
    hash_ctl.entrysize = sizeof(TurnCostEntry);
    hash_ctl.hcxt = CurrentMemoryContext;
    state_htab = hash_create("tc_dijkstra_states", 512, &hash_ctl,
                             HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    pq = tc_pq_create(512);

    /* Insert source state: (source, "") — no incoming edge */
    {
        TurnCostKey src_key;
        TurnCostEntry *entry;
        bool hash_found;

        memset(&src_key, 0, sizeof(src_key));
        src_key.node_id = source_id;
        src_key.type_hash = hash_edge_type("");
        entry = (TurnCostEntry *) hash_search(state_htab, &src_key,
                                               HASH_ENTER, &hash_found);
        entry->distance = 0.0;
        memset(&entry->predecessor, 0, sizeof(entry->predecessor));
        entry->predecessor.node_id = -1;
        entry->heap_idx = -1;
        strlcpy(entry->edge_type, "", sizeof(entry->edge_type));

        tc_pq_insert(pq, src_key, 0.0);
    }

    memset(&found_key, 0, sizeof(found_key));

    /* Edge-expanded Dijkstra */
    while (pq->size > 0 && states_explored < max_states)
    {
        TurnCostKey current_key;
        float8 current_dist;
        TurnCostEntry *cur_entry;
        bool hash_found;
        int64 *neighbors;
        float8 *weights;
        char **etypes;
        int32 nbr_count;

        CHECK_FOR_INTERRUPTS();

        if (!tc_pq_extract_min(pq, &current_key, &current_dist))
            break;

        /* Lazy deletion: skip stale entries */
        cur_entry = (TurnCostEntry *) hash_search(state_htab, &current_key,
                                                    HASH_FIND, &hash_found);
        if (!hash_found || current_dist > cur_entry->distance + 1e-10)
            continue;

        states_explored++;

        /* Early termination: reached target */
        if (current_key.node_id == target_id) {
            found_target = true;
            found_key = current_key;
            break;
        }

        /* Get typed neighbors */
        get_typed_neighbors(typed_plan, current_key.node_id, &neighbors, &weights,
                            &etypes, &nbr_count);

        for (i = 0; i < nbr_count; i++) {
            float8 turn_cost = 0.0;
            float8 new_dist;
            TurnCostKey nbr_key;
            TurnCostEntry *nbr_entry;
            CHECK_FOR_INTERRUPTS();

            /* Compute turn cost if an incoming edge type is present */
            if (cur_entry->edge_type[0] != '\0') {
                turn_cost = eval_turn_cost(turn_plan, cur_entry->edge_type,
                                          etypes[i], current_key.node_id);
            }

            new_dist = current_dist + weights[i] + turn_cost;

            memset(&nbr_key, 0, sizeof(nbr_key));
            nbr_key.node_id = neighbors[i];
            nbr_key.type_hash = hash_edge_type(etypes[i]);

            nbr_entry = (TurnCostEntry *) hash_search(state_htab, &nbr_key,
                                                        HASH_ENTER, &hash_found);
            if (!hash_found || new_dist < nbr_entry->distance) {
                nbr_entry->distance = new_dist;
                nbr_entry->predecessor = current_key;
                nbr_entry->heap_idx = -1;
                strlcpy(nbr_entry->edge_type, etypes[i],
                        sizeof(nbr_entry->edge_type));
                tc_pq_insert(pq, nbr_key, new_dist);
            }

            pfree(etypes[i]);
        }

        if (neighbors) pfree(neighbors);
        if (weights) pfree(weights);
        if (etypes) pfree(etypes);
    }

    /* Reconstruct and output path */
    if (found_target) {
        TurnCostKey *path_keys;
        int path_len = 0;
        int path_cap = 256;
        TurnCostKey current;

        /*
         * The path arrays start small and double as the walk back along the
         * predecessors needs: a path can be as long as the graph.
         */
        path_keys = palloc_extended(path_cap * sizeof(TurnCostKey), MCXT_ALLOC_HUGE);
        current = found_key;

        while (current.node_id != -1) {
            bool hash_found;
            TurnCostEntry *entry;

            entry = (TurnCostEntry *) hash_search(state_htab, &current,
                                                    HASH_FIND, &hash_found);
            if (!hash_found) break;

            /*
             * A path visits each node at most once, so a chain longer than
             * the nodes reached means the predecessors form a cycle.
             */
            if (path_len >= (int32) hash_get_num_entries(state_htab))
                elog(ERROR, "shortest path: the predecessor chain does not reach the source");
            if (path_len == path_cap) {
                path_cap *= 2;
                path_keys = repalloc_huge(path_keys, path_cap * sizeof(TurnCostKey));
            }
            path_keys[path_len++] = current;
            if (current.node_id == source_id) break;
            current = entry->predecessor;
        }

        /* Output in forward order */
        for (i = path_len - 1; i >= 0; i--) {
            Datum values[4];
            bool nulls[4] = {false, false, false, false};
            bool hash_found;
            TurnCostEntry *entry;

            entry = (TurnCostEntry *) hash_search(state_htab, &path_keys[i],
                                                    HASH_FIND, &hash_found);
            values[0] = Int32GetDatum(path_len - 1 - i);
            values[1] = Int64GetDatum(path_keys[i].node_id);
            values[2] = Float8GetDatum(hash_found ? entry->distance : 0.0);

            if (entry->edge_type[0] != '\0')
                values[3] = CStringGetTextDatum(entry->edge_type);
            else
                nulls[3] = true;

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }

        pfree(path_keys);
    }

    pfree(pq->keys);
    pfree(pq->dists);
    pfree(pq);
    hash_destroy(state_htab);
    SPI_finish();

    PG_RETURN_VOID();
}
