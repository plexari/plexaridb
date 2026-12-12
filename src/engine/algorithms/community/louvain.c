/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Louvain Community Detection Algorithm
 * =====================================
 * Classic modularity-based community detection
 *
 * Algorithm:
 * 1. Phase 1 - Local Moving: Optimize modularity by moving nodes
 * 2. Phase 2 - Aggregation: Create super-graph from communities
 * 3. Repeat until convergence
 *
 * Simpler than Leiden (no refinement phase) but widely used
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "utils/hsearch.h"
#include "common/hashfn.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

/*
 * Internal Louvain graph representation.
 *
 * The caller's BIGINT node ids, which can be far larger than the node
 * count, are kept on the graph in NativeGraphNode.node_id; an HTAB maps
 * int64 → dense array index.
 * Edge target_node values are dense indices, so inner-loop traversals
 * skip the hashmap.
 */
typedef struct NativeGraphEdge {
    int32 target;          /* dense index */
    float4 weight;
} NativeGraphEdge;

typedef struct NativeGraphNode {
    int64 node_id;          /* external BIGINT id */
    int32 degree;
    float4 total_weight;
    NativeGraphEdge *edges;
    int32 edge_capacity;
} NativeGraphNode;

typedef struct NativeGraph {
    int32 node_count;
    NativeGraphNode *nodes;
    float4 total_edge_weight;
    HTAB *node_id_to_index;  /* int64 node_id → dense array index */
} NativeGraph;

typedef struct LouvainPartition {
    int32 node_count;
    int32 *node_to_community;  /* Maps node index to community ID */
    int32 community_count;
    float4 *community_weights;  /* Total weight in each community */
    float4 *community_in_weights;  /* Internal weight within community */
    int32 seed_offset;  /* Random seed offset for multi-seed ensemble */
} LouvainPartition;

/* Hash table entry for int64 node_id → array index mapping */
typedef struct NodeIndexEntry {
    int64 node_id;
    int32 array_index;
} NodeIndexEntry;

/* Forward declarations */
static NativeGraph *build_native_graph_from_spi(int64 *node_ids, int32 node_count);
static void free_native_graph(NativeGraph *graph);
static LouvainPartition *create_partition(int32 node_count);
static void free_partition(LouvainPartition *partition);
static float4 calculate_modularity(NativeGraph *graph, LouvainPartition *partition);
static float4 calculate_modularity_gain(NativeGraph *graph, LouvainPartition *partition,
                                       int32 node_idx, int32 target_community);
static bool phase1_local_moving(NativeGraph *graph, LouvainPartition *partition, float4 *modularity);
static NativeGraph *phase2_aggregate(NativeGraph *graph, LouvainPartition *partition);
static void update_partition_stats(NativeGraph *graph, LouvainPartition *partition);

/*
 * Build native graph from SPI query results
 */
static NativeGraph *
build_native_graph_from_spi(int64 *node_ids, int32 node_count)
{
    NativeGraph *graph;
    HASHCTL hash_ctl;
    StringInfoData query;
    int ret, i;

    graph = palloc0(sizeof(NativeGraph));
    graph->node_count = node_count;
    graph->nodes = palloc_extended(node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    graph->total_edge_weight = 0.0;

    /* Create hash table for int64 node_id → dense index mapping */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int64);
    hash_ctl.entrysize = sizeof(NodeIndexEntry);
    hash_ctl.hcxt = CurrentMemoryContext;
    graph->node_id_to_index = hash_create("louvain_node_index",
                                          node_count,
                                          &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    /* Build node ID mapping */
    for (i = 0; i < node_count; i++)
    {
        NodeIndexEntry *entry;
        bool found;

        graph->nodes[i].node_id = node_ids[i];
        graph->nodes[i].degree = 0;
        graph->nodes[i].total_weight = 0.0;
        graph->nodes[i].edges = NULL;
        graph->nodes[i].edge_capacity = 0;

        entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index,
                                               &node_ids[i],
                                               HASH_ENTER,
                                               &found);
        entry->array_index = i;
    }

    /* Load edges */
    int gid = get_current_graph_id();
    initStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT e.from_node, e.to_node, COALESCE(e.weight, 1.0)::REAL as weight "
        "FROM pdb_edges_undirected e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
    appendStringInfoString(&query,
        "WHERE e.from_node = ANY($1) AND e.to_node = ANY($1)");

    /* The query built above is discarded: this one inlines the ids as
     * integer literals in two IN lists instead of binding a parameter. */
    resetStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT e.from_node, e.to_node, COALESCE(e.weight, 1.0)::REAL as weight "
        "FROM pdb_edges_undirected e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
    appendStringInfoString(&query,
        "WHERE e.from_node IN (");
    for (i = 0; i < node_count; i++)
    {
        if (i > 0) appendStringInfo(&query, ",");
        appendStringInfo(&query, INT64_FORMAT, node_ids[i]);
    }
    appendStringInfo(&query, ") AND e.to_node IN (");
    for (i = 0; i < node_count; i++)
    {
        if (i > 0) appendStringInfo(&query, ",");
        appendStringInfo(&query, INT64_FORMAT, node_ids[i]);
    }
    appendStringInfo(&query, ")");

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret == SPI_OK_SELECT)
    {
        for (i = 0; i < SPI_processed; i++)
        {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];

            CHECK_FOR_INTERRUPTS();
            int64 from_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            float4 weight = DatumGetFloat4(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
            NodeIndexEntry *from_entry, *to_entry;
            NativeGraphNode *from_node_ptr;
            NativeGraphEdge *edge;

            /* Find source node */
            from_entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index,
                                                        &from_node,
                                                        HASH_FIND,
                                                        NULL);
            to_entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index,
                                                      &to_node,
                                                      HASH_FIND,
                                                      NULL);

            if (!from_entry || !to_entry)
                continue;

            from_node_ptr = &graph->nodes[from_entry->array_index];

            /* Expand edge array if needed */
            if (from_node_ptr->degree >= from_node_ptr->edge_capacity)
            {
                int32 new_capacity = (from_node_ptr->edge_capacity == 0) ? 8 : from_node_ptr->edge_capacity * 2;
                from_node_ptr->edges = (from_node_ptr->edges == NULL)
                    ? palloc_extended(new_capacity * sizeof(NativeGraphEdge), MCXT_ALLOC_HUGE)
                    : repalloc_huge(from_node_ptr->edges, new_capacity * sizeof(NativeGraphEdge));
                from_node_ptr->edge_capacity = new_capacity;
            }

            /* Add edge */
            edge = &from_node_ptr->edges[from_node_ptr->degree];
            edge->target = to_entry->array_index;
            edge->weight = weight;

            from_node_ptr->degree++;
            from_node_ptr->total_weight += weight;
            graph->total_edge_weight += weight;
        }
    }

    return graph;
}

/*
 * Free native graph
 */
static void
free_native_graph(NativeGraph *graph)
{
    int i;

    if (!graph)
        return;

    for (i = 0; i < graph->node_count; i++)
    {
        if (graph->nodes[i].edges)
            pfree(graph->nodes[i].edges);
    }

    if (graph->nodes)
        pfree(graph->nodes);
    if (graph->node_id_to_index)
        hash_destroy(graph->node_id_to_index);
    pfree(graph);
}

/*
 * Create initial partition (each node in its own community)
 */
static LouvainPartition *
create_partition(int32 node_count)
{
    LouvainPartition *partition;
    int i;

    partition = palloc0(sizeof(LouvainPartition));
    partition->node_count = node_count;
    partition->community_count = node_count;
    partition->node_to_community = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    partition->community_weights = palloc_extended(node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    partition->community_in_weights = palloc_extended(node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* Initialize: each node in its own community */
    for (i = 0; i < node_count; i++)
    {
        partition->node_to_community[i] = i;
    }

    return partition;
}

/*
 * Free partition
 */
static void
free_partition(LouvainPartition *partition)
{
    if (!partition)
        return;

    if (partition->node_to_community)
        pfree(partition->node_to_community);
    if (partition->community_weights)
        pfree(partition->community_weights);
    if (partition->community_in_weights)
        pfree(partition->community_in_weights);
    pfree(partition);
}

/*
 * Update partition statistics (community weights)
 */
static void
update_partition_stats(NativeGraph *graph, LouvainPartition *partition)
{
    int i, j;

    /* Reset stats */
    memset(partition->community_weights, 0, partition->node_count * sizeof(float4));
    memset(partition->community_in_weights, 0, partition->node_count * sizeof(float4));

    /* Calculate community weights */
    for (i = 0; i < graph->node_count; i++)
    {
        NativeGraphNode *node = &graph->nodes[i];
        int32 comm = partition->node_to_community[i];
        CHECK_FOR_INTERRUPTS();

        partition->community_weights[comm] += node->total_weight;

        /* Calculate internal edges */
        for (j = 0; j < node->degree; j++)
        {
            int32 neighbor_idx = node->edges[j].target;
            int32 neighbor_comm = partition->node_to_community[neighbor_idx];

            if (comm == neighbor_comm)
            {
                partition->community_in_weights[comm] += node->edges[j].weight;
            }
        }
    }
}

/*
 * Calculate modularity using the community-based formula:
 *   Q = Σ_c [ L_c/(2m) - (S_c/(2m))^2 ]
 *
 * where:
 *   L_c = sum of edge weights within community c (both directions)
 *   S_c = sum of node degrees in community c
 *   2m  = total_edge_weight (already 2m from undirected view)
 *
 * A per-edge sum would subtract k_i*k_j/(2m) only for node pairs joined
 * by an edge; the modularity null model subtracts it for every pair in
 * the same community, which this per-community form does.
 */
static float4
calculate_modularity(NativeGraph *graph, LouvainPartition *partition)
{
    float4 modularity = 0.0;
    float4 m2 = graph->total_edge_weight;  /* = 2m */
    int c;

    if (m2 == 0.0)
        return 0.0;

    /* Ensure partition stats are current */
    update_partition_stats(graph, partition);

    for (c = 0; c < partition->node_count; c++)
    {
        float4 in_c = partition->community_in_weights[c];
        float4 tot_c = partition->community_weights[c];

        if (tot_c > 0.0)
        {
            modularity += (in_c / m2) - (tot_c / m2) * (tot_c / m2);
        }
    }

    return modularity;
}

/*
 * Calculate modularity gain for moving node from current community to target.
 *
 * Standard Louvain ΔQ formula:
 *   ΔQ = [k_i_in_B/m - Σ_tot_B * k_i / (2m²)]
 *      - [k_i_in_A/m - (Σ_tot_A - k_i) * k_i / (2m²)]
 *
 * where m = m2/2, and all weights are from the directed adjacency list
 * (each undirected edge counted twice).
 */
static float4
calculate_modularity_gain(NativeGraph *graph, LouvainPartition *partition,
                         int32 node_idx, int32 target_community)
{
    NativeGraphNode *node = &graph->nodes[node_idx];
    int32 current_community = partition->node_to_community[node_idx];
    float4 m2 = graph->total_edge_weight;  /* = 2m */
    float4 ki_in_target = 0.0;   /* Edges from node to target community */
    float4 ki_in_current = 0.0;  /* Edges from node to current community */
    float4 sigma_tot_target = partition->community_weights[target_community];
    float4 sigma_tot_current = partition->community_weights[current_community];
    float4 ki = node->total_weight;
    float4 gain_add, gain_remove;
    int j;

    if (m2 == 0.0 || current_community == target_community)
        return 0.0;

    /* Sum edge weights to current and target communities */
    for (j = 0; j < node->degree; j++)
    {
        int32 neighbor_idx = node->edges[j].target;
        int32 neighbor_comm = partition->node_to_community[neighbor_idx];
        float4 weight = node->edges[j].weight;

        if (neighbor_comm == target_community)
            ki_in_target += weight;
        if (neighbor_comm == current_community)
            ki_in_current += weight;
    }

    /* Gain from adding to target community */
    gain_add = (ki_in_target / m2) - (sigma_tot_target * ki) / (m2 * m2);

    /* Gain from removing from current community
     * (sigma_tot_current - ki) because we're removing ki from it */
    gain_remove = (ki_in_current / m2) - ((sigma_tot_current - ki) * ki) / (m2 * m2);

    return gain_add - gain_remove;
}

/*
 * Phase 1: Local moving phase
 * Returns true if any moves were made
 */
static bool
phase1_local_moving(NativeGraph *graph, LouvainPartition *partition, float4 *modularity)
{
    bool improved = false;
    bool local_improvement;
    int pass = 0;
    int max_passes = 50;  /* at most 50 passes over the nodes */

    update_partition_stats(graph, partition);

    do
    {
        local_improvement = false;
        int i;

        /* Randomize node processing order (reduces sensitivity to node ordering) */
        {
            int32 *order = palloc_extended(graph->node_count * sizeof(int32), MCXT_ALLOC_HUGE);
            int32 oi;
            for (oi = 0; oi < graph->node_count; oi++) order[oi] = oi;
            {
                srandom(partition->seed_offset + 97 + pass);  /* Different shuffle each pass */
                for (oi = graph->node_count - 1; oi > 0; oi--) {
                    int32 rj = random() % (oi + 1);
                    int32 tmp = order[oi]; order[oi] = order[rj]; order[rj] = tmp;
                }
            }
            for (oi = 0; oi < graph->node_count; oi++) {
                CHECK_FOR_INTERRUPTS();
                i = order[oi];
            NativeGraphNode *node = &graph->nodes[i];
            int32 current_comm = partition->node_to_community[i];
            int32 best_comm = current_comm;
            float4 best_gain = 0.0;
            int j;
            bool *tried = palloc_extended(partition->node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            /* Try moving to each unique neighbor's community */
            for (j = 0; j < node->degree; j++)
            {
                int32 neighbor_idx = node->edges[j].target;
                int32 neighbor_comm = partition->node_to_community[neighbor_idx];
                float4 gain;
                CHECK_FOR_INTERRUPTS();

                if (neighbor_comm == current_comm || tried[neighbor_comm])
                    continue;

                tried[neighbor_comm] = true;
                gain = calculate_modularity_gain(graph, partition, i, neighbor_comm);

                if (gain > best_gain)
                {
                    best_gain = gain;
                    best_comm = neighbor_comm;
                }
            }

            pfree(tried);

            /* Move when the best gain is positive */
            if (best_comm != current_comm && best_gain > 0.0)
            {
                partition->node_to_community[i] = best_comm;
                local_improvement = true;
                improved = true;

                /* Update stats incrementally */
                update_partition_stats(graph, partition);
            }
            } /* end for oi */
            pfree(order);
        } /* end random order block */

        pass++;
    } while (local_improvement && pass < max_passes);

    *modularity = calculate_modularity(graph, partition);

    return improved;
}

/*
 * Phase 2: Aggregate communities into super-graph
 */
static NativeGraph *
phase2_aggregate(NativeGraph *graph, LouvainPartition *partition)
{
    NativeGraph *super_graph;
    HASHCTL hash_ctl;
    int32 *community_to_supernode;
    int32 super_node_count = 0;
    int i, j;

    /* Map communities to super-nodes */
    community_to_supernode = palloc_extended(partition->node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < partition->node_count; i++)
        community_to_supernode[i] = -1;

    for (i = 0; i < graph->node_count; i++)
    {
        int32 comm = partition->node_to_community[i];
        if (community_to_supernode[comm] == -1)
            community_to_supernode[comm] = super_node_count++;
    }

    /* Create super-graph */
    super_graph = palloc0(sizeof(NativeGraph));
    super_graph->node_count = super_node_count;
    super_graph->nodes = palloc_extended(super_node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    super_graph->total_edge_weight = 0.0;

    /* Create hash table */
    memset(&hash_ctl, 0, sizeof(hash_ctl));
    hash_ctl.keysize = sizeof(int32);
    hash_ctl.entrysize = sizeof(NodeIndexEntry);
    hash_ctl.hcxt = CurrentMemoryContext;
    super_graph->node_id_to_index = hash_create("louvain_super_index",
                                                 super_node_count,
                                                 &hash_ctl,
                                                 HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);

    /* Initialize super-nodes */
    for (i = 0; i < super_node_count; i++)
    {
        NodeIndexEntry *entry;
        bool found;

        super_graph->nodes[i].node_id = i;
        super_graph->nodes[i].degree = 0;
        super_graph->nodes[i].total_weight = 0.0;
        super_graph->nodes[i].edges = NULL;
        super_graph->nodes[i].edge_capacity = 0;

        entry = (NodeIndexEntry *) hash_search(super_graph->node_id_to_index,
                                               &i,
                                               HASH_ENTER,
                                               &found);
        entry->array_index = i;
    }

    /* Aggregate edges */
    for (i = 0; i < graph->node_count; i++)
    {
        NativeGraphNode *node = &graph->nodes[i];
        int32 source_comm = partition->node_to_community[i];
        int32 source_super = community_to_supernode[source_comm];

        for (j = 0; j < node->degree; j++)
        {
            int32 target_idx = node->edges[j].target;
            int32 target_comm = partition->node_to_community[target_idx];
            int32 target_super = community_to_supernode[target_comm];
            float4 weight = node->edges[j].weight;
            NativeGraphNode *super_node = &super_graph->nodes[source_super];
            CHECK_FOR_INTERRUPTS();

            /* Always count weight for total_weight (includes self-loops) */
            super_node->total_weight += weight;
            super_graph->total_edge_weight += weight;

            /* Skip self-loops in edge list (intra-community edges become
             * self-loops in the super-graph). They contribute to node
             * weight but not to inter-community edge structure. */
            if (source_super == target_super)
                continue;

            /* Find or add inter-community edge */
            {
                NativeGraphEdge *edge;
                int k;
                bool edge_found = false;

                for (k = 0; k < super_node->degree; k++)
                {
                    if (super_node->edges[k].target == target_super)
                    {
                        super_node->edges[k].weight += weight;
                        edge_found = true;
                        break;
                    }
                }

                if (!edge_found)
                {
                    if (super_node->degree >= super_node->edge_capacity)
                    {
                        int32 new_capacity = (super_node->edge_capacity == 0) ? 8 : super_node->edge_capacity * 2;
                        super_node->edges = (super_node->edges == NULL)
                            ? palloc_extended(new_capacity * sizeof(NativeGraphEdge), MCXT_ALLOC_HUGE)
                            : repalloc_huge(super_node->edges, new_capacity * sizeof(NativeGraphEdge));
                        super_node->edge_capacity = new_capacity;
                    }

                    edge = &super_node->edges[super_node->degree];
                    edge->target = target_super;
                    edge->weight = weight;
                    super_node->degree++;
                }
            }
        }
    }

    pfree(community_to_supernode);
    return super_graph;
}

/*
 * Main Louvain algorithm
 */
PG_FUNCTION_INFO_V1(pdb_louvain_communities);

Datum
pdb_louvain_communities(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = PG_GETARG_ARRAYTYPE_P(0);
    float4 resolution __attribute__((unused)) = PG_GETARG_FLOAT4(1);
    int32 max_iterations = PG_GETARG_INT32(2);

    Datum *node_datums;
    int64 *node_ids;
    int32 node_count;
    int32 ni;
    NativeGraph *graph;
    LouvainPartition *partition;
    float4 modularity = 0.0;
    float4 prev_modularity __attribute__((unused)) = -1.0;
    int iteration = 0;
    bool improved;
    int32 *original_node_to_community;  /* Maps original nodes to final communities */

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Extract bigint node IDs */
    deconstruct_array(node_array, INT8OID, 8, true, 'd',
                     &node_datums, NULL, &node_count);
    if (node_count == 0)
        PDB_SRF_RETURN_EMPTY();
    node_ids = palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (ni = 0; ni < node_count; ni++)
        node_ids[ni] = DatumGetInt64(node_datums[ni]);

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "community_id", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "modularity", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "Louvain: SPI_connect failed");

    /* Multi-seed ensemble: run Louvain with different random seeds and keep
     * the partition with highest modularity. Build graph from SPI once and
     * deep-copy for each seed to avoid redundant SPI round-trips.
     *
     * Early termination: skip remaining seeds if Q > 0.4 (very good partition
     * unlikely to be beaten). This makes single-seed the common case on
     * well-structured graphs. */
    {
        static const int32 ensemble_seeds[] = {0, 1000, 2000};
        int num_seeds = 3;
        int32 *best_mapping = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        float4 best_mod = -1.0;
        int seed_idx;

        original_node_to_community = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

        /* Build graph ONCE from SPI — reuse for all seeds */
        NativeGraph *base_graph = build_native_graph_from_spi(node_ids, node_count);

        for (seed_idx = 0; seed_idx < num_seeds; seed_idx++)
        {
            float4 seed_mod;

            CHECK_FOR_INTERRUPTS();

            /* Deep-copy the base graph for this seed (Phase 2 destroys it) */
            graph = palloc0(sizeof(NativeGraph));
            graph->node_count = base_graph->node_count;
            graph->total_edge_weight = base_graph->total_edge_weight;
            graph->nodes = palloc_extended(graph->node_count * sizeof(NativeGraphNode), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            {
                HASHCTL hash_ctl;
                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(NodeIndexEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                graph->node_id_to_index = hash_create("louvain_copy",
                                                       graph->node_count,
                                                       &hash_ctl,
                                                       HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            }
            for (int ci = 0; ci < graph->node_count; ci++) {
                NativeGraphNode *src = &base_graph->nodes[ci];
                NativeGraphNode *dst = &graph->nodes[ci];
                NodeIndexEntry *entry;
                bool found;

                dst->node_id = src->node_id;
                dst->degree = src->degree;
                dst->total_weight = src->total_weight;
                dst->edge_capacity = src->degree;
                if (src->degree > 0) {
                    dst->edges = palloc_extended(src->degree * sizeof(NativeGraphEdge), MCXT_ALLOC_HUGE);
                    memcpy(dst->edges, src->edges, src->degree * sizeof(NativeGraphEdge));
                }
                entry = (NodeIndexEntry *) hash_search(graph->node_id_to_index,
                                                        &dst->node_id, HASH_ENTER, &found);
                entry->array_index = ci;
            }

            partition = create_partition(node_count);
            partition->seed_offset = ensemble_seeds[seed_idx];
            modularity = 0.0;
            iteration = 0;

            for (int i = 0; i < node_count; i++)
                original_node_to_community[i] = i;

            /* Run Louvain for this seed */
            while (iteration < max_iterations)
            {
                improved = phase1_local_moving(graph, partition, &modularity);

                if (iteration == 0) {
                    for (int ri = 0; ri < node_count; ri++)
                        original_node_to_community[ri] = partition->node_to_community[ri];
                }

                if (!improved || iteration >= 2)
                    break;

                prev_modularity = modularity;

                if (iteration < max_iterations - 1)
                {
                    int32 max_comm = graph->node_count;
                    int32 *c2s = palloc_extended(max_comm * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                    int32 sc = 0;
                    int32 ri;
                    for (ri = 0; ri < max_comm; ri++) c2s[ri] = -1;
                    for (ri = 0; ri < graph->node_count; ri++) {
                        int32 c = partition->node_to_community[ri];
                        if (c >= 0 && c < max_comm && c2s[c] == -1)
                            c2s[c] = sc++;
                    }
                    for (ri = 0; ri < node_count; ri++) {
                        int32 walking = original_node_to_community[ri];
                        if (walking >= 0 && walking < graph->node_count) {
                            int32 comm = partition->node_to_community[walking];
                            if (comm >= 0 && comm < max_comm && c2s[comm] >= 0)
                                original_node_to_community[ri] = c2s[comm];
                        }
                    }
                    pfree(c2s);

                    NativeGraph *super_graph = phase2_aggregate(graph, partition);
                    free_native_graph(graph);
                    graph = super_graph;

                    free_partition(partition);
                    partition = create_partition(graph->node_count);
                    partition->seed_offset = ensemble_seeds[seed_idx];
                }
                iteration++;
            }

            /* Evaluate on original graph (reuse base_graph, don't rebuild) */
            {
                LouvainPartition *eval_part = create_partition(node_count);
                for (int fi = 0; fi < node_count; fi++)
                    eval_part->node_to_community[fi] = original_node_to_community[fi];
                seed_mod = calculate_modularity(base_graph, eval_part);
                free_partition(eval_part);
            }

            elog(LOG, "Louvain seed %d: Q=%.6f (best=%.6f)",
                 ensemble_seeds[seed_idx], seed_mod, best_mod);

            if (seed_mod > best_mod) {
                best_mod = seed_mod;
                memcpy(best_mapping, original_node_to_community, node_count * sizeof(int32));
            }

            free_native_graph(graph);
            free_partition(partition);

            /* Early termination: if Q > 0.4, this is already a very good
             * partition and additional seeds rarely improve it */
            if (best_mod > 0.4f) {
                elog(LOG, "Louvain: early termination at seed %d (Q=%.4f > 0.4)",
                     seed_idx, best_mod);
                break;
            }
        }

        free_native_graph(base_graph);

        /* Use best seed's result */
        modularity = best_mod;
        memcpy(original_node_to_community, best_mapping, node_count * sizeof(int32));
        pfree(best_mapping);
    }

    /* Normalize community IDs to 0, 1, 2, ... */
    {
        int32 *community_renumber = palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 next_community_id = 0;
        int i;

        for (i = 0; i < node_count; i++)
            community_renumber[i] = -1;

        for (i = 0; i < node_count; i++)
        {
            int32 orig_comm = original_node_to_community[i];
            if (orig_comm >= 0 && orig_comm < node_count && community_renumber[orig_comm] == -1)
                community_renumber[orig_comm] = next_community_id++;
        }

        for (i = 0; i < node_count; i++)
        {
            int32 orig_comm = original_node_to_community[i];
            if (orig_comm >= 0 && orig_comm < node_count)
                original_node_to_community[i] = community_renumber[orig_comm];
            else
                original_node_to_community[i] = next_community_id++;
        }

        pfree(community_renumber);
    }

    /* Return results using the tracked original node mappings */
    {
        int i;
        for (i = 0; i < node_count; i++)
        {
            Datum values[3];
            bool nulls[3] = {false, false, false};

            values[0] = Int64GetDatum(node_ids[i]);
            values[1] = Int32GetDatum(original_node_to_community[i]);
            values[2] = Float4GetDatum(modularity);

            tuplestore_putvalues(tupstore, tupdesc, values, nulls);
        }
    }

    /* Cleanup (graph and partition already freed in ensemble loop) */
    pfree(original_node_to_community);
    SPI_finish();

    PG_RETURN_VOID();
}
